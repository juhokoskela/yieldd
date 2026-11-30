import AppKit
import Foundation
import notify
import Synchronization
import Testing
@testable import Yieldd

private let testOfferLinux = try! ConnectedOffer(
    owner: "01234567-89ab-4def-8123-456789abcdef",
    runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef",
    repository: "owner/repo",
    platform: "linux",
    architecture: "arm64",
    slot: 0
)

private let testOfferLinuxSecond = try! ConnectedOffer(
    owner: "01234567-89ab-4def-8123-456789abcdef",
    runner: "yieldd-bootstrap-11234567-89ab-4def-8123-456789abcdef",
    repository: "owner/repo",
    platform: "linux",
    architecture: "arm64",
    slot: 0
)

@Test
func preStartOfflineGraceIsShorterAndWidensAfterJobStart() throws {
    var now: TimeInterval = 100
    let observedRun = Mutex<Int64?>(nil)
    let auth = ConnectedExecutionAuthorization(
        renewWithMetadata: { _, _ in
            throw ConnectedRunnerError.transport
        },
        checkCancellation: {},
        currentTime: { now },
        onWorkflowRunID: { id in observedRun.withLock { $0 = id } }
    )
    auth.start(testOfferLinux, authorizedAt: auth.captureTimestamp())
    now = 159
    try auth.check()
    now = 160
    #expect(throws: ConnectedExecutionError.expired) { try auth.check() }

    auth.stop()
    now = 200
    auth.start(testOfferLinux, authorizedAt: auth.captureTimestamp())
    try auth.markJobStarted()
    now = 499
    try auth.check()
    now = 500
    #expect(throws: ConnectedExecutionError.expired) { try auth.check() }
}

@Test
func authorizationAbortRejectsStaleRunnerUUIDAndRecordsWorkflowRunID() throws {
    let observedRun = Mutex<Int64?>(nil)
    let auth = ConnectedExecutionAuthorization(
        renewWithMetadata: { _, _ in
            ConnectedAuthorizationRenewal(shouldContinue: true, workflowRunID: 424242)
        },
        checkCancellation: {},
        currentTime: { 10 },
        onWorkflowRunID: { id in observedRun.withLock { $0 = id } }
    )
    auth.start(testOfferLinux, authorizedAt: auth.captureTimestamp())
    try auth.check()
    #expect(observedRun.withLock { $0 } == 424242)

    // Stale click for a different runner UUID must be rejected harmlessly.
    #expect(!auth.abort(reason: .reclaimed, expectedRunner: testOfferLinuxSecond.runner))
    try auth.check()

    // Matching runner UUID aborts immediately.
    #expect(auth.abort(reason: .reclaimed, expectedRunner: testOfferLinux.runner))
    #expect(throws: ConnectedExecutionError.reclaimed) { try auth.check() }
}

@Test
func meetingModeEnforcesSingleLinuxSlotACPowerAndThermalBackoff() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-mode-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let power = Mutex(HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false))
    let thermal = Mutex(HostThermalState.nominal)
    let darkWake = Mutex(false)
    let now = Mutex<TimeInterval>(0)

    let control = ConnectedAgentControl(
        directory: directory,
        powerStatus: { power.withLock { $0 } },
        thermalState: { thermal.withLock { $0 } },
        isDarkWake: { darkWake.withLock { $0 } },
        currentMonotonicTime: { now.withLock { $0 } },
        hardwareProfile: HostHardwareProfile(modelIdentifier: "Mac16,7", logicalCPUs: 16),
        notificationName: nil
    )
    control.markReady()

    let enableCmd = try AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 4).encodedCommand()
    let enabled = try control.request(enableCmd)
    #expect(enabled.meetingMode == true)
    #expect(enabled.meetingModeCPUs == 4)

    // macOS jobs are deferred to hosted overflow in Meeting Mode.
    #expect(!control.canPoll(platform: .macOS))
    #expect(!control.beginAssignment(worker: "macOS-0", offer: controlOffer(.macOS, slot: 0)))

    // Only 1 Linux slot can be admitted atomically.
    #expect(control.canPoll(platform: .linux))
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    #expect(!control.beginAssignment(worker: "linux-1", offer: controlOffer(.linux, slot: 1)))
    control.finishAssignment(worker: "linux-0")

    // Unknown power or draining charger fails closed in Meeting Mode.
    power.withLock { $0 = HostPowerStatus(source: .unknown, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false) }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    power.withLock { $0 = HostPowerStatus(source: .ac, batteryPercent: 80, lowPowerMode: false, drainingOnAC: true) }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    power.withLock { $0 = HostPowerStatus(source: .ac, batteryPercent: 80, lowPowerMode: false, drainingOnAC: false) }

    // Fair thermal state steps 4 -> 2 vCPUs decrease-only; serious pauses admissions.
    thermal.withLock { $0 = .fair }
    #expect(control.effectiveLinuxCPUs == 2)
    for cpus in [2, 4] {
        _ = try control.request(AgentControlRequest(action: "meeting-mode", cpus: cpus).encodedCommand())
        #expect(control.canPoll(platform: .linux))
        #expect(control.effectiveLinuxCPUs == 2)
    }
    thermal.withLock { $0 = .serious }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    thermal.withLock { $0 = .nominal }

    // DarkWake blocks new admissions.
    darkWake.withLock { $0 = true }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    darkWake.withLock { $0 = false }

    // Advance past 10-minute thermal hold-down.
    now.withLock { $0 += 601 }
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
}

@Test
func reclaimPausesAndAbortsAllWhileAbortJobTargetsExactRunnerWithoutPausing() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reclaim-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let control = ConnectedAgentControl(directory: directory, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    let workers = [
        ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0),
    ]
    control.configure(workers: workers, memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let aborted = Mutex<[(ConnectedExecutionError, String?)]>([])
    let severed = Mutex(false)
    let done = DispatchSemaphore(value: 0)
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { reason, expected in
            aborted.withLock { $0.append((reason, expected)) }
            done.signal()
            return true
        },
        severNetwork: { _ in severed.withLock { $0 = true } },
        applyCPUQuota: { _, _ in }
    ))

    // Stale runner UUID is rejected cleanly.
    let staleAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: testOfferLinuxSecond.runner).encodedCommand()
    #expect(throws: AgentControlError.self) { try control.request(staleAbort) }
    #expect(!control.isPaused)

    // Exact runner UUID aborts without pausing the agent.
    let validAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: testOfferLinux.runner).encodedCommand()
    let afterAbort = try control.request(validAbort)
    #expect(!afterAbort.paused)
    #expect(done.wait(timeout: .now() + 2) == .success)
    #expect(aborted.withLock { $0.last?.0 == .operatorAborted && $0.last?.1 == testOfferLinux.runner })

    // Global reclaim pauses durably and aborts active jobs.
    let afterReclaim = try control.request("reclaim")
    #expect(afterReclaim.paused && afterReclaim.manuallyPaused == true)
    #expect(done.wait(timeout: .now() + 2) == .success)

    // System sleep latches sleep interruption and severs network concurrently.
    control.sleepCoordinator.handleSystemWillSleep()
    #expect(severed.withLock { $0 })
    #expect(aborted.withLock { $0.last?.0 == .sleepInterrupted })
}

@Test(arguments: [HostPowerSource.ac, .battery])
func lowPowerModeBlocksNewWorkWithBatteryWorkEnabled(source: HostPowerSource) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let control = ConnectedAgentControl(directory: directory,
        powerStatus: { HostPowerStatus(source: source, batteryPercent: 85, lowPowerMode: true, drainingOnAC: false) },
        thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.markReady()
    _ = try control.request("allow-on-battery")
    let status = try control.request("resume")
    #expect(status.admissionSummary.contains("Low Power Mode"))
    #expect(!control.canPoll(platform: .linux))
}

@Test
func onlyAttributableSlotFailuresReachQuarantineThreshold() {
    var failures = ConnectedSlotFailures()
    func quarantines(_ error: any Error, assignment: Bool = true) -> Bool {
        failures.shouldQuarantine(error, attemptingAssignment: assignment)
    }
    #expect(!quarantines(ConnectedRunnerError.transport))
    #expect(!quarantines(RunnerAssignmentError.pickupTimedOut))
    #expect(!quarantines(ConnectedExecutionError.reclaimed))
    let listener = RunnerAssignmentError.listenerFailed(1, output: "could not start")
    #expect(!quarantines(listener, assignment: false))
    #expect(!quarantines(listener))
    #expect(!quarantines(listener))
    #expect(!quarantines(RunnerAssignmentError.pickupTimedOut))
    #expect(!quarantines(listener))
    #expect(!quarantines(listener))
    #expect(quarantines(listener))
    let invalid = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "invalid response"))
    for _ in 0..<4 { #expect(!quarantines(invalid, assignment: false)) }
    #expect(quarantines(ConnectedRunnerError.invalidOffer, assignment: false))
    failures = ConnectedSlotFailures()
    #expect(quarantines(ConnectedRunnerError.invalidJIT))
}

@Test
func manualPauseRetriesDirectorySyncOnSubsequentCalls() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pause-sync-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let alias = directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
    let control = ConnectedAgentControl(directory: alias, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    #expect(throws: POSIXError.self) { try control.request("pause") }
    // Second call must STILL fail instead of falsely reporting durable success.
    #expect(throws: POSIXError.self) { try control.request("pause") }
}

@Test
func timedPauseExpiresAutomatically() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timed-pause-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Mutex(Date(timeIntervalSince1970: 2_000_000))
    let control = ConnectedAgentControl(
        directory: directory,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { .nominal },
        isDarkWake: { false },
        currentDate: { now.withLock { $0 } },
        notificationName: nil
    )
    control.markReady()
    let cmd = try AgentControlRequest(action: "pause", durationSeconds: 1800).encodedCommand()
    let paused = try control.request(cmd)
    #expect(paused.paused && paused.pausedUntil != nil)
    let reclaimed = try control.request("reclaim")
    #expect(reclaimed.pausedUntil == paused.pausedUntil)
    now.withLock { $0 = $0.addingTimeInterval(1801) }
    #expect(!control.isPaused)
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
}

@MainActor @Test
func companionSurfacesUnavailableDiagnosticsAndReclaimMenu() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("companion-ux-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let report = AgentStatusReport(
        registration: .requiresApproval,
        configuration: nil,
        live: nil,
        unavailableReason: "unavailable",
        lastFailure: AgentReportedError(message: "Keychain locked")
    )
    let suite = "dev.yieldd.tests.history." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func offlineModel(_ report: AgentStatusReport) -> CompanionModel {
        CompanionModel(request: { _ in throw AgentControlError.unavailable },
                       loadDiagnostics: { report }, defaults: defaults)
    }
    let offline = offlineModel(report)
    await offline.update()
    #expect(offline.admission == "Approval required in Login Items")
    #expect(offline.visibleFailure?.message == "Keychain locked")
    offline.dismissFailure()
    let relaunched = offlineModel(report)
    await relaunched.update()
    #expect(relaunched.visibleFailure == nil)
    let newer = offlineModel(AgentStatusReport(registration: .enabled, configuration: nil, live: nil,
        unavailableReason: "unavailable", lastFailure: AgentReportedError(message: "New failure", occurredAt: Date().addingTimeInterval(60))))
    await newer.update()
    #expect(newer.visibleFailure?.message == "New failure")

    let control = ConnectedAgentControl(directory: directory, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))
    control.recordWorkflowRun(worker: "linux-0", runID: 777)
    control.session(worker: "linux-0", state: .jobStarted(RunnerID(value: testOfferLinux.runner)))

    let releaseHistory = DispatchSemaphore(value: 0)
    let onlineModel = CompanionModel(request: { try control.request($0) }, loadRecordedFailure: {
        _ = releaseHistory.wait(timeout: .now() + 3)
        return report.lastFailure
    })
    await onlineModel.update()
    #expect(onlineModel.snapshot?.instanceID == control.snapshot.instanceID)
    #expect(onlineModel.visibleFailure == nil)
    releaseHistory.signal()
    let deadline = ContinuousClock.now + .seconds(2)
    while onlineModel.visibleFailure == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(onlineModel.visibleFailure == report.lastFailure)
    let delegate = CompanionDelegate(model: onlineModel)
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Reclaim Compute Now") != nil)
    #expect(menu.item(withTitle: "Meeting Mode") != nil)
    let workerRow = try #require(menu.item(withTitle: "Linux"))
    let submenu = try #require(workerRow.submenu)
    #expect(submenu.item(withTitle: "Open GitHub Run…") != nil)
    #expect(submenu.item(withTitle: "Abort Job") != nil)
    control.session(worker: "linux-0", state: .interrupted(RunnerID(value: testOfferLinux.runner), reason: .operatorAborted))
    control.finishAssignment(worker: "linux-0")
    await onlineModel.update()
    delegate.menuNeedsUpdate(menu)
    let idleMenu = try #require(menu.item(withTitle: "Linux")?.submenu)
    let copied = try #require(idleMenu.item(withTitle: "Copy Runner Details")?.representedObject as? String)
    #expect(copied.contains(testOfferLinux.runner))
    #expect(copied.contains("an operator request"))
    #expect(copied.contains("/actions/runs/777"))
}

@Test
func startupOwnershipLockPreventsDestroyingAnotherProcessGuest() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ownership-guard-\(UUID().uuidString)")
    let leaseStore = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = ConnectedRunnerStore(directory: directory, platform: .linux, slot: 0)
    try store.save(ConnectedLease(server: "http://127.0.0.1:18080", deviceID: "01234567-89ab-4def-8123-456789abcdef", offer: testOfferLinux))

    let containerResolved = Mutex(false)
    let tokenLoaded = Mutex(false)
    try withRunnerOwnership(in: leaseStore.directory, connected: true) { _ in
        let stop = RunnerPoolStop()
        #expect(throws: RunnerOwnershipError.alreadyRunning) {
            try runConnectedService(
                server: URL(string: "http://127.0.0.1:18080")!,
                deviceID: "01234567-89ab-4def-8123-456789abcdef",
                loadToken: {
                    tokenLoaded.withLock { $0 = true }
                    return "token"
                },
                platforms: [.linux],
                template: nil,
                stop: stop,
                stateDirectory: directory,
                resolveContainer: {
                    containerResolved.withLock { $0 = true }
                    return URL(fileURLWithPath: "/usr/bin/true")
                },
                requireSupportedHost: {}
            )
        }
    }
    #expect(!containerResolved.withLock { $0 })
    #expect(!tokenLoaded.withLock { $0 })
    #expect(try store.load() != nil)
}

@Test
func darkWakeCapabilitiesClassifierAndMonitorStopSafety() {
    #expect(!SystemPowerMonitor.isDarkWakeCapabilities(nil))
    #expect(!SystemPowerMonitor.isDarkWakeCapabilities(0x0))
    #expect(!SystemPowerMonitor.isDarkWakeCapabilities(0xF))  // CPU + Graphics + Audio + Network (full wake)
    #expect(!SystemPowerMonitor.isDarkWakeCapabilities(0x3))  // CPU + Graphics
    #expect(SystemPowerMonitor.isDarkWakeCapabilities(0x1))   // CPU only (DarkWake)
    #expect(SystemPowerMonitor.isDarkWakeCapabilities(0x5))   // CPU + Audio, no Graphics (DarkWake)

    let monitor = SystemPowerMonitor(onWillSleep: {}, onDidWake: {})
    _ = monitor.start()
    DispatchQueue.concurrentPerform(iterations: 8) { _ in
        monitor.stop()
    }
}

@Test
func agentPowerSourceRefreshesAfterTTLExpiry() {
    let now = Mutex<TimeInterval>(100)
    let onBattery = Mutex(false)
    let source = AgentPowerSource(
        notifications: ["dev.yieldd.test.power.\(UUID().uuidString)"],
        refreshTTL: 10,
        observeLowPowerMode: false,
        currentTime: { now.withLock { $0 } },
        readStatus: {
            HostPowerStatus(source: onBattery.withLock { $0 } ? .battery : .ac, batteryPercent: 90, lowPowerMode: false, drainingOnAC: false)
        }
    )
    #expect(source.status().source == .ac)
    onBattery.withLock { $0 = true }
    now.withLock { $0 = 105 }
    #expect(source.status().source == .ac) // Still within 10s TTL
    now.withLock { $0 = 110 }
    #expect(source.status().source == .battery)  // Refreshed on TTL expiry
}

@Test
func admissionWaitsForPowerChangeAlreadyBeingSampled() throws {
    let name = "dev.yieldd.test.power." + UUID().uuidString
    let reads = Mutex(0)
    let sampling = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let result = Mutex<HostPowerSource?>(nil)
    let source = AgentPowerSource(notifications: [name], readStatus: {
        let first = reads.withLock { $0 += 1; return $0 == 1 }
        if !first {
            sampling.signal()
            _ = release.wait(timeout: .now() + 3)
        }
        return HostPowerStatus(source: first ? .ac : .battery, batteryPercent: 80,
                               lowPowerMode: false, drainingOnAC: false)
    })
    try #require(notify_post(name) == NOTIFY_STATUS_OK)
    try #require(sampling.wait(timeout: .now() + 2) == .success)
    DispatchQueue.global().async {
        let power = source.status().source
        result.withLock { $0 = power }
        finished.signal()
    }
    #expect(finished.wait(timeout: .now() + 0.05) == .timedOut)
    release.signal()
    try #require(finished.wait(timeout: .now() + 2) == .success)
    #expect(result.withLock { $0 } == .battery)
}

@Test
func powerNotificationWinsOverSlowTTLRefresh() throws {
    let name = "dev.yieldd.test.power." + UUID().uuidString
    let now = Mutex<TimeInterval>(0)
    let reads = Mutex(0)
    let ttlReading = DispatchSemaphore(value: 0)
    let finishTTL = DispatchSemaphore(value: 0)
    let published = DispatchSemaphore(value: 0)
    let source = AgentPowerSource(notifications: [name], currentTime: { now.withLock { $0 } },
        onStatusChange: { published.signal() }, readStatus: {
            let read = reads.withLock { $0 += 1; return $0 }
            if read == 2 {
                ttlReading.signal()
                _ = finishTTL.wait(timeout: .now() + 3)
            }
            return HostPowerStatus(source: read <= 2 ? .ac : .battery, batteryPercent: 90,
                lowPowerMode: false, drainingOnAC: false)
        })
    now.withLock { $0 = 20 }
    DispatchQueue.global().async { _ = source.status() }
    try #require(ttlReading.wait(timeout: .now() + 2) == .success)
    try #require(notify_post(name) == NOTIFY_STATUS_OK)
    finishTTL.signal()
    try #require(published.wait(timeout: .now() + 2) == .success)
    #expect(source.status().source == .battery)
}

@Test
func authorizationPrepareAbortAnchoringAndGenerationIsolation() throws {
    // 1. Abort during /accept (after prepare, before start) latches and survives start().
    var now: TimeInterval = 100
    let auth = ConnectedExecutionAuthorization(
        renewWithMetadata: { _, _ in ConnectedAuthorizationRenewal(shouldContinue: true) },
        checkCancellation: {},
        currentTime: { now }
    )
    auth.prepare(runner: testOfferLinux.runner)
    let acceptedAt = auth.captureTimestamp()
    now += 75
    #expect(auth.abort(reason: .reclaimed, expectedRunner: testOfferLinux.runner))
    auth.start(testOfferLinux, authorizedAt: acceptedAt)
    #expect(throws: ConnectedExecutionError.reclaimed) { try auth.check() }
    auth.stop()

    // 2. markJobStarted anchors deadline to lastAuthorizedAt + 300, never now + 300.
    now = 100
    let auth2 = ConnectedExecutionAuthorization(
        renewWithMetadata: { _, _ in throw ConnectedRunnerError.transport },
        checkCancellation: {},
        currentTime: { now }
    )
    auth2.start(testOfferLinux, authorizedAt: auth2.captureTimestamp()) // lastAuthorizedAt = 100, deadline = 160
    now = 155
    try auth2.markJobStarted()      // deadline must become 100 + 300 = 400 (NOT 155 + 300 = 455)
    now = 399
    try auth2.check()
    now = 400
    #expect(throws: ConnectedExecutionError.expired) { try auth2.check() }
    auth2.stop()

    // 3. Late renewal from job A cannot revoke or leak workflowRunID onto job B.
    let renewalStarted = DispatchSemaphore(value: 0)
    let allowRenewalFinish = DispatchSemaphore(value: 0)
    let leakedRuns = Mutex<[Int64]>([])
    let auth3 = ConnectedExecutionAuthorization(
        renewWithMetadata: { offer, _ in
            if offer.runner == testOfferLinux.runner {
                renewalStarted.signal()
                _ = allowRenewalFinish.wait(timeout: .now() + 5)
                return ConnectedAuthorizationRenewal(shouldContinue: false, workflowRunID: 99999)
            }
            return ConnectedAuthorizationRenewal(shouldContinue: true)
        },
        checkCancellation: {},
        currentTime: { 100 },
        onWorkflowRunID: { id in leakedRuns.withLock { $0.append(id) } }
    )
    auth3.start(testOfferLinux, authorizedAt: auth3.captureTimestamp())
    let threadDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        _ = try? auth3.check()
        threadDone.signal()
    }
    #expect(renewalStarted.wait(timeout: .now() + 2) == .success)
    auth3.stop()
    auth3.start(testOfferLinuxSecond, authorizedAt: auth3.captureTimestamp())
    allowRenewalFinish.signal()
    #expect(threadDone.wait(timeout: .now() + 2) == .success)
    try auth3.check()
    #expect(leakedRuns.withLock { $0 }.isEmpty)
}

@Test
func meetingModeBatteryGateTimerPreservationAndLiveThermalReconciliation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-reconcile-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let power = Mutex(HostPowerStatus(source: .battery, batteryPercent: 80, lowPowerMode: false, drainingOnAC: false))
    let thermal = Mutex(HostThermalState.nominal)
    let now = Mutex(Date(timeIntervalSince1970: 3_000_000))

    let control = ConnectedAgentControl(
        directory: directory,
        powerStatus: { power.withLock { $0 } },
        thermalState: { thermal.withLock { $0 } },
        isDarkWake: { false },
        currentDate: { now.withLock { $0 } },
        hardwareProfile: HostHardwareProfile(modelIdentifier: "Mac16,7", logicalCPUs: 16),
        notificationName: nil
    )
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)

    // With pauseOnBattery == false, Meeting Mode still denies battery admissions.
    let enable = try AgentControlRequest(action: "meeting-mode", durationSeconds: 1800, enabled: true, cpus: 4).encodedCommand()
    let snapOnBattery = try control.request(enable)
    #expect(snapOnBattery.pauseOnBattery == false)
    #expect(snapOnBattery.pausedByBattery == true)
    #expect(snapOnBattery.admissionReasons?.contains(.battery) == true)
    #expect(!control.canPoll(platform: .linux))

    // Switch to AC power and start a Linux assignment.
    power.withLock { $0 = HostPowerStatus(source: .ac, batteryPercent: 80, lowPowerMode: false, drainingOnAC: false) }
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let appliedQuotas = Mutex<[Int]>([])
    let quotaEvent = DispatchSemaphore(value: 0)
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true },
        severNetwork: { _ in },
        applyCPUQuota: { _, resolveCPUs in
            guard let cpus = resolveCPUs() else { return }
            appliedQuotas.withLock { $0.append(cpus) }
            quotaEvent.signal()
        }
    ))

    // CPU-only change (enabled: nil) preserves active meetingMode and meetingModeUntil.
    let originalUntil = try #require(snapOnBattery.meetingModeUntil)
    let cpuOnly = try AgentControlRequest(action: "meeting-mode", cpus: 2).encodedCommand()
    let afterCPU = try control.request(cpuOnly)
    #expect(afterCPU.meetingMode == true)
    #expect(afterCPU.meetingModeUntil == originalUntil)
    #expect(afterCPU.meetingModeConfiguredCPUs == 2)
    #expect(afterCPU.meetingModeCPUs == 2)
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(appliedQuotas.withLock { $0.last } == 2)

    // Switch back to 4 vCPUs, then transition thermal -> .fair and verify live step-down to 2.
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", cpus: 4).encodedCommand())
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(appliedQuotas.withLock { $0.last } == 4)

    thermal.withLock { $0 = .fair }
    control.reconcilePolicies()
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(appliedQuotas.withLock { $0.last } == 2)
    let cappedSnap = control.snapshot
    #expect(cappedSnap.meetingModeConfiguredCPUs == 4)
    #expect(cappedSnap.meetingModeCPUs == 2)

    // Advance past meetingModeUntil and verify running Linux guest is restored to 4 vCPUs.
    thermal.withLock { $0 = .nominal }
    now.withLock { $0 = originalUntil.addingTimeInterval(5) }
    control.reconcilePolicies()
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(appliedQuotas.withLock { $0.last } == 4)
    #expect(control.snapshot.meetingMode == false)
}

@Test
func sleepHandlerLatchesAbortFirstAndBoundsParallelRelaySevers() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sleep-order-\(UUID().uuidString)")
    _ = try? RunnerLeaseStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }

    let control = ConnectedAgentControl(directory: directory, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    let events = Mutex<[String]>([])
    for slot in 0..<4 {
        control.sleepCoordinator.register(worker: "linux-\(slot)", handler: AgentSlotControlHandler(
            abort: { reason, _ in
                events.withLock { $0.append("abort-\(slot)-\(reason)") }
                return true
            },
            severNetwork: { _ in
                events.withLock { $0.append("sever-\(slot)") }
                Thread.sleep(forTimeInterval: 1.5)
            },
            applyCPUQuota: { _, _ in }
        ))
    }

    let start = continuousMonotonicSeconds()
    control.sleepCoordinator.handleSystemWillSleep()
    let elapsed = continuousMonotonicSeconds() - start
    #expect(elapsed < 1.4)

    let recorded = events.withLock { $0 }
    // All 4 aborts must be latched before any severNetwork finishes/runs in parallel.
    #expect(recorded.prefix(4).allSatisfy { $0.hasPrefix("abort-") })
}

@Test
func appleContainerGracefulStopRunsEvenWhenCancelled() throws {
    final class RecordingExecutor: ProcessExecuting, @unchecked Sendable {
        let requests = Mutex<[ProcessRequest]>([])
        func execute(_ request: ProcessRequest) throws -> ProcessResult {
            requests.withLock { $0.append(request) }
            if request.arguments.starts(with: ["machine", "inspect"]) {
                let id = request.arguments[2]
                let socket = requests.withLock {
                    $0.first(where: { $0.arguments.starts(with: ["machine", "create"]) })
                        .flatMap { req -> String? in
                            guard let idx = req.arguments.firstIndex(of: "--network-socket"),
                                  idx + 1 < req.arguments.count else { return nil }
                            return req.arguments[idx + 1]
                        } ?? ""
                }
                let json = "[{\"id\":\"\(id)\",\"homeMount\":\"none\",\"networkSocket\":\"\(socket)\"}]"
                return ProcessResult(stdout: Data(json.utf8), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        }
    }
    final class DummyRelay: RunnerNetworkRelaying, @unchecked Sendable {
        let socketURL: URL
        let sshSocketURL: URL
        init(socketURL: URL, sshSocketURL: URL) {
            self.socketURL = socketURL
            self.sshSocketURL = sshSocketURL
        }
        var isRunning: Bool { true }
        func check() throws {}
        func stop(deadline: DispatchTime?) throws {}
    }
    struct DummyNetwork: RunnerNetworking {
        let dir: URL
        func start(for id: RunnerID, checkCancellation: () throws -> Void) throws -> any RunnerNetworkRelaying {
            DummyRelay(socketURL: dir.appendingPathComponent("relay.sock"), sshSocketURL: dir.appendingPathComponent("ssh.sock"))
        }
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("graceful-stop-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let cancelled = Mutex(false)
    let executor = RecordingExecutor()
    let backend = try AppleContainerBackend(
        containerURL: URL(fileURLWithPath: "/usr/bin/true"),
        executor: executor,
        stateDirectory: dir,
        loadStorage: { nil },
        network: DummyNetwork(dir: dir),
        checkCancellation: { if cancelled.withLock({ $0 }) { throw CancellationError() } },
        dockerReadiness: DockerReadiness(wait: { _ in }, checkCancellation: {})
    )
    let id = RunnerID(value: testOfferLinux.runner)
    try backend.create(id: id, memory: .full)

    // Cancel authorization / pool stop, then verify gracefulStopRunner still issues non-cancellable stop.
    cancelled.withLock { $0 = true }
    backend.gracefulStopRunner(id)

    let stopRequests = executor.requests.withLock { list in
        list.filter { $0.arguments.suffix(2) == ["yieldd-runner-control", "stop"] }
    }
    #expect(stopRequests.count == 1)
    #expect(stopRequests[0].cancellable == false)
}

@Test
func hoistedSlotReservationIsReleasedOnRecoveryAfterNonTransientCleanupFailure() throws {
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    let slotReservation = ConnectedSlotReservation()
    var runAttempts = 0
    var recoverAttempts = 0
    struct CleanupBoom: Error {}

    // First runConnectedClient exits with a non-transient cleanup failure, leaving reservation held.
    #expect(throws: CleanupBoom.self) {
        try runConnectedClient(
            checkCancellation: {},
            recover: { recoverAttempts += 1 },
            acquire: { try memory.tryAcquire(reserving: RunnerPlatform.linux.memoryReservationBytes) },
            release: memory.release,
            poll: { runAttempts == 0 ? testOfferLinux : nil },
            decline: { _ in },
            run: { _, _, _ in
                runAttempts += 1
                throw CleanupBoom()
            },
            wait: { _ in },
            retrying: { _ in },
            slotReservation: slotReservation
        )
    }
    #expect(memory.status.reservedBytes == RunnerPlatform.linux.memoryReservationBytes)
    #expect(slotReservation.reservation != nil)

    // Next loop iteration recovers and releases the exact hoisted reservation back to 0.
    #expect(throws: CancellationError.self) {
        try runConnectedClient(
            checkCancellation: {
                if recoverAttempts >= 2 { throw CancellationError() }
            },
            recover: { recoverAttempts += 1 },
            acquire: { nil },
            release: memory.release,
            poll: { nil },
            decline: { _ in },
            run: { _, _, _ in },
            wait: { _ in },
            retrying: { _ in },
            slotReservation: slotReservation
        )
    }
    #expect(memory.status.reservedBytes == 0)
    #expect(slotReservation.reservation == nil)
}

@Test
func connectedRunnerValidatesProtocolBeforeCPUQuotaAndToleratesExit2() throws {
    final class OrderedBackend: RunnerBackend {
        let platform = RunnerPlatform.linux
        var steps: [String] = []
        func create(id: RunnerID, memory: RunnerMemoryAllocation) throws { steps.append("create") }
        func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                  outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
            if arguments.count == 2 && arguments[1] == "--protocol-version" {
                steps.append("protocol-\(arguments[0])")
                return ProcessResult(stdout: Data("2\n".utf8), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if arguments.first == "yieldd-configure-runner" {
                steps.append("configure")
                return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if arguments == ["yieldd-runner-control", "start"] {
                steps.append("start")
                return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if arguments == ["yieldd-runner-control", "status"] {
                return ProcessResult(stdout: Data("{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":0}\n".utf8),
                                     stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        }
        func applyResolvedCPUQuota(_ resolve: () -> Int?, on id: RunnerID) throws {
            guard let cpus = resolve() else { return }
            steps.append("cpu-\(cpus)")
            let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: ["cpu"])
            let res = ProcessResult(stdout: Data(), stderr: Data("usage\n".utf8), terminationReason: .exit, terminationStatus: 2)
            throw ProcessExecutionError.nonZeroExit(request: req, result: res)
        }
        func destroy(_ id: RunnerID) throws { steps.append("destroy") }
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cpu-compat-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let backend = OrderedBackend()
    let store = ConnectedRunnerStore(directory: dir, platform: .linux, slot: 0)
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
    var warnings: [String] = []
    let runner = ConnectedRunner(
        backend: backend,
        store: store,
        server: "http://127.0.0.1:18080",
        deviceID: "01234567-89ab-4def-8123-456789abcdef",
        accept: { _ in
            let runnerJSON = try JSONSerialization.data(withJSONObject: [
                "AgentName": testOfferLinux.runner,
                "WorkFolder": "_work",
                "Ephemeral": "True",
            ]).base64EncodedString()
            return try JSONEncoder().encode([".runner": runnerJSON, ".credentials": "e30="]).base64EncodedString()
        },
        complete: { _ in },
        authorization: auth,
        wait: { _ in },
        initialLinuxCPUs: { 2 },
        onWarning: { warnings.append($0) }
    )
    try runner.run(testOfferLinux, memory: .full)

    let protocolIndex = try #require(backend.steps.lastIndex(where: { $0.hasPrefix("protocol-") }))
    let cpuIndex = try #require(backend.steps.firstIndex(of: "cpu-2"))
    let configureIndex = try #require(backend.steps.firstIndex(of: "configure"))
    #expect(protocolIndex < cpuIndex)
    #expect(cpuIndex < configureIndex)
    #expect(warnings.count == 1)
    #expect(warnings[0].contains("does not support runtime CPU quotas"))
}

@Test
func idleWorkerUpdatesDoNotSpamStateChangeNotifications() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notify-spam-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let notificationName = "dev.yieldd.test.state.\(UUID().uuidString)"
    let count = Mutex(0)
    var token: Int32 = 0
    let queue = DispatchQueue(label: "dev.yieldd.test.notify")
    #expect(notify_register_dispatch(notificationName, &token, queue) { _ in
        count.withLock { $0 += 1 }
    } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    let control = ConnectedAgentControl(directory: dir, notificationName: notificationName)
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    control.connection(worker: "linux-0", state: .connected, error: nil)
    control.update(worker: "linux-0", phase: .idle)

    Thread.sleep(forTimeInterval: 0.1)
    let baseline = count.withLock { $0 }

    // Repeated unchanged idle/connected updates must not post notifications.
    for _ in 0..<20 {
        control.update(worker: "linux-0", phase: .idle)
        control.connection(worker: "linux-0", state: .connected, error: nil)
    }
    Thread.sleep(forTimeInterval: 0.1)
    #expect(count.withLock { $0 } == baseline)
}

@Test
func meetingModeQuotaWritesAreSerializedBoundToRunnerAndRestoredOnThermalAndTimerExpiry() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quota-serial-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let thermal = Mutex(HostThermalState.nominal)
    let now = Mutex<TimeInterval>(0)
    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { thermal.withLock { $0 } },
        isDarkWake: { false },
        currentMonotonicTime: { now.withLock { $0 } },
        notificationName: nil
    )
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let firstStarted = DispatchSemaphore(value: 0)
    let allowFirstFinish = DispatchSemaphore(value: 0)
    let applied = Mutex<[(Int, String?)]>([])
    let done = DispatchSemaphore(value: 0)
    let blockFirst = Mutex(true)

    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true },
        severNetwork: { _ in },
        applyCPUQuota: { runner, resolveCPUs in
            guard let cpus = resolveCPUs() else { return }
            if cpus == 2 && blockFirst.withLock({ $0 }) {
                blockFirst.withLock { $0 = false }
                firstStarted.signal()
                _ = allowFirstFinish.wait(timeout: .now() + 5)
            }
            applied.withLock { $0.append((cpus, runner)) }
            done.signal()
        }
    ))

    // CPU-only change while Meeting Mode is OFF must not invoke applyCPUQuota.
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", cpus: 2).encodedCommand())
    Thread.sleep(forTimeInterval: 0.05)
    #expect(applied.withLock { $0 }.isEmpty)

    // Enable Meeting Mode (2 vCPUs) and hold that write in flight while disabling Meeting Mode (4 vCPUs).
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 2).encodedCommand())
    #expect(firstStarted.wait(timeout: .now() + 2) == .success)
    for cpus in [4, 2] {
        _ = try control.request(try AgentControlRequest(action: "meeting-mode", cpus: cpus).encodedCommand())
    }
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", enabled: false).encodedCommand())
    allowFirstFinish.signal()

    #expect(done.wait(timeout: .now() + 2) == .success)
    #expect(done.wait(timeout: .now() + 2) == .success)
    let history = applied.withLock { $0 }
    #expect(history.count == 2)
    #expect(history[0].0 == 2 && history[0].1 == testOfferLinux.runner)
    #expect(history[1].0 == 4 && history[1].1 == testOfferLinux.runner)

    // Thermal hold-down expiry restores running Linux guest from 2 back to 4 vCPUs.
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 4).encodedCommand())
    #expect(done.wait(timeout: .now() + 2) == .success)
    thermal.withLock { $0 = .fair }
    control.reconcilePolicies()
    #expect(done.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last?.0 } == 2)

    thermal.withLock { $0 = .nominal }
    now.withLock { $0 += 601 }
    control.reconcilePolicies()
    #expect(done.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last?.0 } == 4)
}

@Test
func timedMeetingModeExpiresAutomaticallyViaScheduledTimer() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-timer-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { .nominal },
        isDarkWake: { false },
        notificationName: nil
    )
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let restored = DispatchSemaphore(value: 0)
    let applied = Mutex<[Int]>([])
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true },
        severNetwork: { _ in },
        applyCPUQuota: { _, resolveCPUs in
            guard let cpus = resolveCPUs() else { return }
            applied.withLock { $0.append(cpus) }
            if cpus == 4 { restored.signal() }
        }
    ))

    _ = try control.request(try AgentControlRequest(action: "meeting-mode", durationSeconds: 0.1, enabled: true, cpus: 2).encodedCommand())
    // Do NOT poll snapshot or canPoll — the scheduled timer must automatically expire and restore 4 vCPUs.
    #expect(restored.wait(timeout: .now() + 3) == .success)
    #expect(control.snapshot.meetingMode == false)
    #expect(applied.withLock { $0.last } == 4)
}

@Test
func wallClockJumpsLeaveWakeAndThermalHoldDownsOnTheirOriginalDeadlines() throws {
    let fixture = try StorageFixture()
    defer { fixture.remove() }
    let wall = Mutex(Date())
    let elapsed = Mutex<TimeInterval>(0)
    let thermal = Mutex(HostThermalState.fair)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { thermal.withLock { $0 } },
        isDarkWake: { false }, currentDate: { wall.withLock { $0 } },
        currentMonotonicTime: { elapsed.withLock { $0 } }, notificationName: nil)
    _ = try control.request(AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 4).encodedCommand())
    control.sleepCoordinator.handleSystemDidWake()
    thermal.withLock { $0 = .nominal }
    elapsed.withLock { $0 = 29 }
    for jump in [86_400.0, -172_800.0] {
        wall.withLock { $0.addTimeInterval(jump) }
        #expect(control.snapshot.admissionReasons?.contains(.wakeHoldDown) == true)
        #expect(control.effectiveLinuxCPUs == 2)
    }
    elapsed.withLock { $0 = 30 }
    #expect(control.snapshot.admissionReasons?.contains(.wakeHoldDown) == false)
    elapsed.withLock { $0 = 599 }
    #expect(control.effectiveLinuxCPUs == 2)
    elapsed.withLock { $0 = 600 }
    #expect(control.effectiveLinuxCPUs == 4)
}

@Test
func foregroundSleepCoordinatorAbortsSeversAndEnforcesWakeHoldDown() throws {
    let now = Mutex<TimeInterval>(0)
    let coordinator = ConnectedSleepCoordinator(currentMonotonicTime: { now.withLock { $0 } })
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
    let severed = Mutex(false)
    coordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { reason, expected in auth.abort(reason: reason, expectedRunner: expected) },
        severNetwork: { _ in severed.withLock { $0 = true } },
        applyCPUQuota: { _, _ in }
    ))

    // Prepare runner atomically before admission; sleep immediately after admission must abort it.
    auth.prepare(runner: testOfferLinux.runner)
    #expect(coordinator.beginAssignment())
    coordinator.handleSystemWillSleep()
    #expect(severed.withLock { $0 })
    #expect(throws: ConnectedExecutionError.sleepInterrupted) { try auth.check() }
    #expect(coordinator.isPausedForWake())
    #expect(!coordinator.beginAssignment())

    // Even after a 1-hour sleep, admission stays closed until didWake arrives.
    now.withLock { $0 += 3600 }
    #expect(coordinator.isPausedForWake())
    #expect(!coordinator.beginAssignment())

    // didWake starts the 30s hold-down countdown.
    coordinator.handleSystemDidWake()
    now.withLock { $0 += 15 }
    #expect(coordinator.isPausedForWake())
    #expect(!coordinator.beginAssignment())

    // Hold-down expires 30s after didWake.
    now.withLock { $0 += 16 }
    #expect(!coordinator.isPausedForWake())
    #expect(coordinator.beginAssignment())
}

@Test
func staleThermalCapDoesNotPinFreshMeetingModeAndSettingsAtExpiryRestoresQuota() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("round3-policy-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let thermal = Mutex(HostThermalState.nominal)
    let now = Mutex(Date(timeIntervalSince1970: 6_000_000))
    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { thermal.withLock { $0 } },
        isDarkWake: { false },
        currentDate: { now.withLock { $0 } },
        hardwareProfile: HostHardwareProfile(modelIdentifier: "Mac16,7", logicalCPUs: 16),
        notificationName: nil
    )
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)

    // 1. Serious thermal while Meeting Mode is OFF -> cools to .fair -> hold-down expires -> cools to .nominal.
    thermal.withLock { $0 = .serious }
    _ = control.snapshot
    thermal.withLock { $0 = .fair }
    now.withLock { $0 = $0.addingTimeInterval(601) }
    _ = control.snapshot
    thermal.withLock { $0 = .nominal }
    let enabled = try control.request(try AgentControlRequest(action: "meeting-mode", durationSeconds: 600, enabled: true, cpus: 4).encodedCommand())
    #expect(enabled.meetingMode == true)
    #expect(enabled.meetingModeCPUs == 4)
    #expect(control.effectiveLinuxCPUs == 4)

    // 2. Active Linux guest capped at 2 vCPUs; clock advances past meetingModeUntil and a Settings CPU change arrives first.
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))
    let applied = Mutex<[Int]>([])
    let quotaEvent = DispatchSemaphore(value: 0)
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true },
        severNetwork: { _ in },
        applyCPUQuota: { _, resolveCPUs in
            guard let cpus = resolveCPUs() else { return }
            applied.withLock { $0.append(cpus) }
            quotaEvent.signal()
        }
    ))
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", cpus: 2).encodedCommand())
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last } == 2)

    now.withLock { $0 = $0.addingTimeInterval(601) }
    let afterExpiryPrefChange = try control.request(try AgentControlRequest(action: "meeting-mode", cpus: 2).encodedCommand())
    #expect(afterExpiryPrefChange.meetingMode == false)
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last } == 4)
}

@Test
func reclaimCapturesRunnerUUIDAndDoesNotAbortReplacementAfterResume() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reclaim-uuid-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let control = ConnectedAgentControl(directory: dir, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
    auth.start(testOfferLinux, authorizedAt: auth.captureTimestamp())

    let abortEntered = DispatchSemaphore(value: 0)
    let allowAbort = DispatchSemaphore(value: 0)
    let capturedExpected = Mutex<[String?]>([])
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { reason, expected in
            capturedExpected.withLock { $0.append(expected) }
            abortEntered.signal()
            _ = allowAbort.wait(timeout: .now() + 5)
            return auth.abort(reason: reason, expectedRunner: expected)
        },
        severNetwork: { _ in },
        applyCPUQuota: { _, _ in }
    ))

    let reclaimDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        _ = try? control.request("reclaim")
        reclaimDone.signal()
    }
    #expect(abortEntered.wait(timeout: .now() + 2) == .success)

    // While reclaim's abort is in flight, finish job A, resume, and start replacement job B on the same slot.
    control.finishAssignment(worker: "linux-0")
    auth.stop()
    _ = try control.request("resume")
    auth.start(testOfferLinuxSecond, authorizedAt: auth.captureTimestamp())
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinuxSecond))

    // Unblock reclaim's queued abort and confirm replacement job B is untouched.
    allowAbort.signal()
    #expect(reclaimDone.wait(timeout: .now() + 2) == .success)
    #expect(capturedExpected.withLock { $0 } == [testOfferLinux.runner])
    try auth.check()
}

@Test
func throwingRequestAfterMeetingModeExpiryStillDispatchesQuotaRestore() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("throw-restore-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Mutex(Date(timeIntervalSince1970: 7_000_000))
    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { .nominal },
        isDarkWake: { false },
        currentDate: { now.withLock { $0 } },
        notificationName: nil
    )
    control.markReady()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    #expect(control.beginAssignment(worker: "linux-0", offer: testOfferLinux))

    let applied = Mutex<[Int]>([])
    let quotaEvent = DispatchSemaphore(value: 0)
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true },
        severNetwork: { _ in },
        applyCPUQuota: { _, resolveCPUs in
            guard let cpus = resolveCPUs() else { return }
            applied.withLock { $0.append(cpus) }
            quotaEvent.signal()
        }
    ))

    _ = try control.request(try AgentControlRequest(action: "meeting-mode", durationSeconds: 60, enabled: true, cpus: 2).encodedCommand())
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last } == 2)

    #expect(control.snapshot.workers.first?.finishingForMeeting == true)
    // Expire meetingModeUntil, then hit a throwing request (stale abort-job).
    now.withLock { $0 = $0.addingTimeInterval(61) }
    let staleAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: testOfferLinuxSecond.runner).encodedCommand()
    #expect(throws: AgentControlError.self) { try control.request(staleAbort) }

    // The 4-vCPU restore triggered by expiry must still have been dispatched!
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success)
    #expect(applied.withLock { $0.last } == 4)
    #expect(control.snapshot.workers.first?.finishingForMeeting == nil)
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", durationSeconds: 60, enabled: true).encodedCommand())
    now.withLock { $0 = $0.addingTimeInterval(61) }
    let renewed = try control.request(try AgentControlRequest(action: "meeting-mode", enabled: true).encodedCommand())
    #expect(renewed.workers.first?.finishingForMeeting == true)

}

@Test
func startupNonExit2QuotaFailureWarnsAndContinuesAssignment() throws {
    final class FailingQuotaBackend: RunnerBackend {
        let platform = RunnerPlatform.linux
        var ranJob = false
        func create(id: RunnerID, memory: RunnerMemoryAllocation) throws {}
        func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                  outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
            if arguments.count == 2 && arguments[1] == "--protocol-version" {
                return ProcessResult(stdout: Data("2\n".utf8), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if arguments == ["yieldd-runner-control", "start"] {
                ranJob = true
                return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if arguments == ["yieldd-runner-control", "status"] {
                return ProcessResult(stdout: Data("{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":0}\n".utf8),
                                     stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        }
        func applyResolvedCPUQuota(_ resolve: () -> Int?, on id: RunnerID) throws {
            guard let cpus = resolve() else { return }
            let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: ["cpu"])
            let res = ProcessResult(stdout: Data(), stderr: Data("cgroup unavailable\n".utf8), terminationReason: .exit, terminationStatus: 1)
            throw ProcessExecutionError.nonZeroExit(request: req, result: res)
        }
        func destroy(_ id: RunnerID) throws {}
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("quota-warn-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let backend = FailingQuotaBackend()
    let store = ConnectedRunnerStore(directory: dir, platform: .linux, slot: 0)
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
    var warnings: [String] = []
    let runner = ConnectedRunner(
        backend: backend,
        store: store,
        server: "http://127.0.0.1:18080",
        deviceID: "01234567-89ab-4def-8123-456789abcdef",
        accept: { _ in
            let runnerJSON = try JSONSerialization.data(withJSONObject: [
                "AgentName": testOfferLinux.runner,
                "WorkFolder": "_work",
                "Ephemeral": "True",
            ]).base64EncodedString()
            return try JSONEncoder().encode([".runner": runnerJSON, ".credentials": "e30="]).base64EncodedString()
        },
        complete: { _ in },
        authorization: auth,
        wait: { _ in },
        initialLinuxCPUs: { 2 },
        onWarning: { warnings.append($0) }
    )
    try runner.run(testOfferLinux, memory: .full)
    #expect(backend.ranJob)
    #expect(warnings.count == 1)
    #expect(warnings[0].contains("Failed to apply initial Linux CPU quota"))
}

@Test
func connectedAgentControlSleepDoesNotBlockOnPowerQueryAndHoldsUntilWake() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sleep-nonblock-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let now = Mutex<TimeInterval>(0)
    let powerEntered = DispatchSemaphore(value: 0)
    let releasePower = DispatchSemaphore(value: 0)
    let blockPower = Mutex(true)

    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: {
            if blockPower.withLock({ $0 }) {
                blockPower.withLock { $0 = false }
                powerEntered.signal()
                _ = releasePower.wait(timeout: .now() + 5)
            }
            return HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false)
        },
        thermalState: { .nominal },
        isDarkWake: { false },
        currentMonotonicTime: { now.withLock { $0 } },
        notificationName: nil
    )
    control.markReady()

    let aborted = Mutex(false)
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { reason, _ in
            if reason == .sleepInterrupted { aborted.withLock { $0 = true } }
            return true
        },
        severNetwork: { _ in },
        applyCPUQuota: { _, _ in }
    ))

    let pollDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        _ = control.isPaused
        pollDone.signal()
    }
    #expect(powerEntered.wait(timeout: .now() + 2) == .success)

    // handleSystemWillSleep must complete immediately without waiting for blocked powerStatus().
    let start = continuousMonotonicSeconds()
    control.sleepCoordinator.handleSystemWillSleep()
    #expect(continuousMonotonicSeconds() - start < 0.5)
    #expect(aborted.withLock { $0 })

    releasePower.signal()
    #expect(pollDone.wait(timeout: .now() + 2) == .success)

    // Even after 1 hour asleep, admission stays closed until didWake arrives.
    now.withLock { $0 += 3600 }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))

    control.sleepCoordinator.handleSystemDidWake()
    now.withLock { $0 += 15 }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))

    now.withLock { $0 += 16 }
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
}

@Test
func networkRelayStopBudgetKillsStubbornProcessWithinDeadline() throws {
    let shortID = String(UUID().uuidString.prefix(8))
    let dir = URL(fileURLWithPath: "/tmp/yr-\(shortID)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }

    let script = URL(fileURLWithPath: "/tmp/yr-script-\(shortID).sh")
    let body = """
    #!/bin/sh
    trap '' TERM
    printf '{"version":2,"ssh":"%s.ssh"}\\n' "$2"
    exec /bin/sleep 30
    """
    try Data(body.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }

    let relay = try RunnerNetworkRelay.start(executableURL: script, directory: dir, startupTimeout: 5)
    #expect(relay.isRunning)

    let start = continuousMonotonicSeconds()
    try relay.stop(deadline: .now() + .milliseconds(800))
    let elapsed = continuousMonotonicSeconds() - start
    #expect(elapsed < 1.2)
    #expect(!relay.isRunning)
}

@Test
func pauseAndReclaimCommandsRejectInvalidMinutesAndAmbiguousMeetingMode() throws {
    #expect(throws: Error.self) {
        var cmd = try AgentPauseCommand.parse(["--minutes", "0"])
        try cmd.validate()
    }
    #expect(throws: Error.self) {
        var cmd = try AgentPauseCommand.parse(["--minutes", "-5"])
        try cmd.validate()
    }
    #expect(throws: Error.self) {
        var cmd = try AgentReclaimCommand.parse(["--minutes", "0"])
        try cmd.validate()
    }
    #expect(throws: Error.self) {
        var cmd = try AgentReclaimCommand.parse(["--minutes", "20000"])
        try cmd.validate()
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-meeting-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let control = ConnectedAgentControl(directory: dir, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    let ambiguous = try AgentControlRequest(action: "meeting-mode").encodedCommand()
    #expect(throws: AgentControlError.self) { try control.request(ambiguous) }
}

@MainActor @Test
func companionGuardsStaleRefreshErrorsHidesBatteryToggleInMeetingModeAndDetectsThermalChange() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("companion-fixes-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let thermal = Mutex(HostThermalState.nominal)
    let control = ConnectedAgentControl(
        directory: dir,
        powerStatus: { HostPowerStatus(source: .ac, batteryPercent: 100, lowPowerMode: false, drainingOnAC: false) },
        thermalState: { thermal.withLock { $0 } },
        isDarkWake: { false },
        notificationName: nil
    )
    control.markReady()

    let snapNominal = control.snapshot
    thermal.withLock { $0 = .fair }
    let snapFair = control.snapshot
    #expect(snapFair.hasVisibleChanges(from: snapNominal))
    #expect(!snapNominal.hasVisibleChanges(from: snapNominal))

    // Hide "Allow New Jobs on Battery" while Meeting Mode is active.
    _ = try control.request(try AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 2).encodedCommand())
    let model = CompanionModel(request: { try control.request($0) }, loadDiagnostics: { nil })
    await model.update()
    let delegate = CompanionDelegate(model: model)
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Allow New Jobs on Battery") == nil)
    #expect(menu.item(withTitle: "Pause New Jobs on Battery") == nil)

    // Stale refresh error must NOT overwrite a newer successful send() even across await loadDiagnostics().
    let diagEntered = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let diagEnteredFlag = Mutex(false)
    let releaseDiag = DispatchSemaphore(value: 0)
    let firstRefresh = Mutex(true)
    let raceModel = CompanionModel(
        request: { command in
            if command == "status" && firstRefresh.withLock({ $0 }) {
                firstRefresh.withLock { $0 = false }
                throw AgentControlError.unavailable
            }
            return try control.request(command)
        },
        loadDiagnostics: {
            diagEnteredFlag.withLock { $0 = true }
            diagEntered.withLock { cont in
                cont?.resume()
                cont = nil
            }
            _ = releaseDiag.wait(timeout: .now() + 5)
            return AgentStatusReport(registration: .enabled, configuration: nil, live: nil,
                                     unavailableReason: "stale", lastFailure: nil)
        }
    )
    let refreshTask = Task { await raceModel.update() }
    await withCheckedContinuation { continuation in
        let already = diagEnteredFlag.withLock { $0 }
        if already {
            continuation.resume()
        } else {
            diagEntered.withLock { $0 = continuation }
            if diagEnteredFlag.withLock({ $0 }) {
                diagEntered.withLock { cont in
                    cont?.resume()
                    cont = nil
                }
            }
        }
    }
    _ = await raceModel.update("status")
    #expect(raceModel.snapshot != nil)
    releaseDiag.signal()
    _ = await refreshTask.value
    #expect(raceModel.snapshot != nil)
    #expect(raceModel.error == nil)
    #expect(raceModel.unavailableReport == nil)
}

@Test
func repeatedIdenticalConnectionErrorsDoNotSpamNotifications() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("err-dedup-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let notificationName = "dev.yieldd.test.errdedup.\(UUID().uuidString)"
    let count = Mutex(0)
    var token: Int32 = 0
    let queue = DispatchQueue(label: "dev.yieldd.test.errdedup")
    #expect(notify_register_dispatch(notificationName, &token, queue) { _ in
        count.withLock { $0 += 1 }
    } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    let control = ConnectedAgentControl(directory: dir, notificationName: notificationName)
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * 1_024 * 1_024 * 1_024)
    control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: 0)], memory: memory)
    control.connection(worker: "linux-0", state: .retrying, error: "transient outage")

    Thread.sleep(forTimeInterval: 0.1)
    let baseline = count.withLock { $0 }

    for _ in 0..<15 {
        control.connection(worker: "linux-0", state: .retrying, error: "transient outage")
    }
    Thread.sleep(forTimeInterval: 0.1)
    #expect(count.withLock { $0 } == baseline)
}

@Test
func singlePassRecoveryDestroysLocalGuestBeforeRequiringToken() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("single-pass-rec-\(UUID().uuidString)")
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = ConnectedRunnerStore(directory: dir, platform: .linux, slot: 0)
    try store.save(ConnectedLease(server: "http://127.0.0.1:18080", deviceID: "01234567-89ab-4def-8123-456789abcdef", offer: testOfferLinux))

    let steps = Mutex<[String]>([])
    struct KeychainLocked: Error {}
    let fakeContainer = dir.appendingPathComponent("fake-container.sh")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeContainer)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeContainer.path)

    #expect(throws: KeychainLocked.self) {
        try recoverConnectedPlatforms(
            directory: dir,
            server: URL(string: "http://127.0.0.1:18080")!,
            deviceID: "01234567-89ab-4def-8123-456789abcdef",
            loadToken: {
                steps.withLock { $0.append("loadToken") }
                throw KeychainLocked()
            },
            confirmation: nil,
            stop: RunnerPoolStop(),
            resolveContainer: {
                steps.withLock { $0.append("destroyLocal") }
                return fakeContainer
            }
        )
    }
    #expect(steps.withLock { $0 } == ["destroyLocal", "loadToken"])
}

@Test(arguments: [true, false])
func sleepDeadlineShortensInFlightOrdinaryRelayStop(expired: Bool) throws {
    let shortID = String(UUID().uuidString.prefix(8))
    let dir = URL(fileURLWithPath: "/tmp/yr2-\(shortID)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }

    let script = URL(fileURLWithPath: "/tmp/yr2-script-\(shortID).sh")
    let body = """
    #!/bin/sh
    trap '' TERM
    printf '{"version":2,"ssh":"%s.ssh"}\\n' "$2"
    exec /bin/sleep 30
    """
    try Data(body.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: script) }

    let relay = try RunnerNetworkRelay.start(executableURL: script, directory: dir, startupTimeout: 5)
    #expect(relay.isRunning)

    // Start an ordinary teardown (deadline: nil, 1s stage1 + 1s stage2) FIRST.
    let ordinaryDone = DispatchSemaphore(value: 0)
    let ordinaryError = Mutex<String?>(nil)
    Thread.detachNewThread {
        do { try relay.stop(deadline: nil) } catch { ordinaryError.withLock { $0 = String(describing: error) } }
        ordinaryDone.signal()
    }
    Thread.sleep(forTimeInterval: 0.1)

    // Sleep arrives while ordinary stop holds relay.lock; sleep must shorten it and exit with relay dead.
    let start = continuousMonotonicSeconds()
    do {
        try relay.stop(deadline: expired ? .now() : .now() + .milliseconds(800))
    } catch RunnerNetworkRelayError.stopTimedOut where expired {}
    let elapsed = continuousMonotonicSeconds() - start
    #expect(elapsed < 0.9)
    #expect(ordinaryDone.wait(timeout: .now() + 2) == .success)
    #expect(ordinaryError.withLock { $0 } == nil)
    #expect(!relay.isRunning)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
}

@Test
func appleContainerTeardownBlocksConcurrentCPUQuotaImmediately() throws {
    final class PausingDeleteExecutor: ProcessExecuting, @unchecked Sendable {
        let deleteEntered = DispatchSemaphore(value: 0)
        let allowDelete = DispatchSemaphore(value: 0)
        let requests = Mutex<[ProcessRequest]>([])
        func execute(_ request: ProcessRequest) throws -> ProcessResult {
            requests.withLock { $0.append(request) }
            if request.arguments.starts(with: ["machine", "inspect"]) {
                let id = request.arguments[2]
                let socket = requests.withLock {
                    $0.first(where: { $0.arguments.starts(with: ["machine", "create"]) })
                        .flatMap { req -> String? in
                            guard let idx = req.arguments.firstIndex(of: "--network-socket"),
                                  idx + 1 < req.arguments.count else { return nil }
                            return req.arguments[idx + 1]
                        } ?? ""
                }
                let json = "[{\"id\":\"\(id)\",\"homeMount\":\"none\",\"networkSocket\":\"\(socket)\"}]"
                return ProcessResult(stdout: Data(json.utf8), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if request.arguments.starts(with: ["machine", "list"]) {
                return ProcessResult(stdout: Data("\(testOfferLinux.runner)\n".utf8), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            if request.arguments.starts(with: ["machine", "delete"]) {
                deleteEntered.signal()
                _ = allowDelete.wait(timeout: .now() + 5)
            }
            return ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        }
    }
    final class DummyRelay: RunnerNetworkRelaying, @unchecked Sendable {
        let socketURL: URL
        let sshSocketURL: URL
        init(socketURL: URL, sshSocketURL: URL) {
            self.socketURL = socketURL
            self.sshSocketURL = sshSocketURL
        }
        var isRunning: Bool { true }
        func check() throws {}
        func stop(deadline: DispatchTime?) throws {}
    }
    struct DummyNetwork: RunnerNetworking {
        let dir: URL
        func start(for id: RunnerID, checkCancellation: () throws -> Void) throws -> any RunnerNetworkRelaying {
            DummyRelay(socketURL: dir.appendingPathComponent("relay.sock"), sshSocketURL: dir.appendingPathComponent("ssh.sock"))
        }
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("teardown-quota-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let executor = PausingDeleteExecutor()
    let backend = try AppleContainerBackend(
        containerURL: URL(fileURLWithPath: "/usr/bin/true"),
        executor: executor,
        stateDirectory: dir,
        loadStorage: { nil },
        network: DummyNetwork(dir: dir),
        checkCancellation: {},
        dockerReadiness: DockerReadiness(wait: { _ in }, checkCancellation: {})
    )
    let id = RunnerID(value: testOfferLinux.runner)
    try backend.create(id: id, memory: .full)

    let destroyDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        _ = try? backend.destroy(id)
        destroyDone.signal()
    }
    #expect(executor.deleteEntered.wait(timeout: .now() + 2) == .success)

    // While deletion is paused, concurrent quota updates must be rejected with .notReady and never exec `cpu`.
    #expect(throws: AppleContainerBackendError.notReady(id)) {
        try backend.applyResolvedCPUQuota({ 2 }, on: id)
    }

    executor.allowDelete.signal()
    #expect(destroyDone.wait(timeout: .now() + 2) == .success)

    let cpuRequests = executor.requests.withLock { list in
        list.filter { $0.arguments.contains("cpu") }
    }
    #expect(cpuRequests.isEmpty)
}

@Test
func slowGuestDoesNotDelayAnotherGuestsQuota() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    _ = try RunnerLeaseStore(directory: dir)
    defer { try? FileManager.default.removeItem(at: dir) }
    let control = ConnectedAgentControl(directory: dir, powerStatus: { testPowerStatus(onBattery: false) },
        thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    let workers = (0..<2).map { ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/container")), slot: $0) }
    control.configure(workers: workers, memory: RunnerMemoryAdmission())
    control.markReady()
    let arrived = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal(); release.signal() }
    for worker in workers {
        let offer = try ConnectedOffer(owner: testOfferLinux.owner, runner: "yieldd-bootstrap-" + UUID().uuidString.lowercased(),
            repository: "owner/repo", platform: "linux", architecture: "arm64", slot: worker.slot)
        #expect(control.beginAssignment(worker: worker.id, offer: offer))
        control.sleepCoordinator.register(worker: worker.id, handler: AgentSlotControlHandler(abort: { _, _ in false },
            severNetwork: { _ in }, applyCPUQuota: { _, resolve in
                guard resolve() == 2 else { return }
                arrived.signal()
                _ = release.wait(timeout: .now() + 5)
            }))
    }
    _ = try control.request(AgentControlRequest(action: "meeting-mode", enabled: true, cpus: 2).encodedCommand())
    #expect(arrived.wait(timeout: .now() + 2) == .success)
    #expect(arrived.wait(timeout: .now() + 2) == .success)
}
