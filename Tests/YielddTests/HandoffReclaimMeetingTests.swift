import AppKit
import Foundation
import notify
import Synchronization
import Testing
@testable import Yieldd

private let offerLinux = testOffer(.linux)
private let offerLinuxSecond = testOffer(.linux, runner: testRunnerSecond)

private final class ContainerCLIExecutor: ProcessExecuting, @unchecked Sendable {
    let requests = Mutex<[ProcessRequest]>([])
    var onDelete: (() -> Void)?
    var listOutput = ""
    func execute(_ request: ProcessRequest) throws -> ProcessResult {
        requests.withLock { $0.append(request) }
        if request.arguments.starts(with: ["machine", "inspect"]) {
            let id = request.arguments[2]
            let socket = requests.withLock { list in
                list.first(where: { $0.arguments.starts(with: ["machine", "create"]) }).flatMap { req -> String? in
                    guard let idx = req.arguments.firstIndex(of: "--network-socket"), idx + 1 < req.arguments.count else { return nil }
                    return req.arguments[idx + 1]
                } ?? ""
            }
            return linuxInspection(id: RunnerID(value: id), socket: socket)
        }
        if request.arguments.starts(with: ["machine", "list"]) { return processResult(stdout: listOutput) }
        if request.arguments.starts(with: ["machine", "delete"]) { onDelete?() }
        return processResult()
    }
}

private func startStubbornRelay(prefix: String) throws -> (relay: RunnerNetworkRelay, dir: URL, script: URL) {
    let shortID = String(UUID().uuidString.prefix(8))
    let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(shortID)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let script = URL(fileURLWithPath: "/tmp/\(prefix)-script-\(shortID).sh")
    try writeExecutable(at: script, contents: "#!/bin/sh\ntrap '' TERM\nprintf '{\"version\":2,\"ssh\":\"%s.ssh\"}\\n' \"$2\"\nexec /bin/sleep 30\n")
    return (try RunnerNetworkRelay.start(executableURL: script, directory: dir, startupTimeout: 5), dir, script)
}

@Test
func preStartOfflineGraceIsShorterAndWidensAfterJobStart() throws {
    var now: TimeInterval = 100
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw ConnectedRunnerError.transport }, checkCancellation: {}, currentTime: { now })
    auth.start(offerLinux)
    now = 159; try auth.check()
    now = 160; #expect(throws: ConnectedExecutionError.expired) { try auth.check() }
    auth.stop()
    now = 200; auth.start(offerLinux); try auth.markJobStarted()
    now = 499; try auth.check()
    now = 500; #expect(throws: ConnectedExecutionError.expired) { try auth.check() }
}

@Test
func authorizationAbortPrepareAnchoringAndGenerationIsolation() throws {
    let observedRun = Mutex<Int64?>(nil)
    let auth = ConnectedExecutionAuthorization(
        renewWithMetadata: { _, _ in .init(shouldContinue: true, workflowRunID: 424242) },
        checkCancellation: {}, currentTime: { 10 }, onWorkflowRunID: { id in observedRun.withLock { $0 = id } })
    auth.start(offerLinux); try auth.check()
    #expect(observedRun.withLock { $0 } == 424242)
    #expect(!auth.abort(reason: .reclaimed, expectedRunner: offerLinuxSecond.runner))
    try auth.check()
    #expect(auth.abort(reason: .reclaimed, expectedRunner: offerLinux.runner))
    #expect(throws: ConnectedExecutionError.reclaimed) { try auth.check() }

    // Abort after prepare() latches and survives start().
    var now: TimeInterval = 100
    let prep = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}, currentTime: { now })
    prep.prepare(runner: offerLinux.runner)
    let acceptedAt = prep.captureTimestamp()
    now += 75
    #expect(prep.abort(reason: .reclaimed, expectedRunner: offerLinux.runner))
    prep.start(offerLinux, authorizedAt: acceptedAt)
    #expect(throws: ConnectedExecutionError.reclaimed) { try prep.check() }
    prep.stop()

    // markJobStarted anchors to lastAuthorizedAt + 300, never now + 300.
    now = 100
    let anchor = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw ConnectedRunnerError.transport }, checkCancellation: {}, currentTime: { now })
    anchor.start(offerLinux)
    now = 155; try anchor.markJobStarted()
    now = 399; try anchor.check()
    now = 400; #expect(throws: ConnectedExecutionError.expired) { try anchor.check() }
    anchor.stop()

    // Late renewal from job A cannot revoke or leak workflowRunID onto job B.
    let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    let leakedRuns = Mutex<[Int64]>([])
    let gen = ConnectedExecutionAuthorization(
        renewWithMetadata: { offer, _ in
            guard offer.runner == offerLinux.runner else { return .init(shouldContinue: true) }
            started.signal(); _ = release.wait(timeout: .now() + 5)
            return .init(shouldContinue: false, workflowRunID: 99999)
        }, checkCancellation: {}, currentTime: { 100 }, onWorkflowRunID: { id in leakedRuns.withLock { $0.append(id) } })
    gen.start(offerLinux)
    Thread.detachNewThread { _ = try? gen.check(); done.signal() }
    #expect(started.wait(timeout: .now() + 2) == .success)
    gen.stop(); gen.start(offerLinuxSecond); release.signal()
    #expect(done.wait(timeout: .now() + 2) == .success)
    try gen.check()
    #expect(leakedRuns.withLock { $0 }.isEmpty)
}

@Test
func meetingModeEnforcesSingleLinuxSlotACPowerAndThermalBackoff() throws {
    let f = try AgentControlFixture()
    let enabled = try f.meetingMode(enabled: true, cpus: 4)
    #expect(enabled.meetingMode == true && enabled.meetingModeCPUs == 4)
    #expect(!f.control.canPoll(platform: .macOS))
    #expect(!f.control.beginAssignment(worker: "macOS-0", offer: testOffer(.macOS)))
    #expect(f.control.canPoll(platform: .linux))
    #expect(f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux, slot: 0)))
    #expect(!f.control.beginAssignment(worker: "linux-1", offer: testOffer(.linux, slot: 1)))
    f.control.finishAssignment(worker: "linux-0")

    for badPower in [hostPower(.unknown, percent: nil), hostPower(.ac, percent: 80, drainingOnAC: true)] {
        f.power.withLock { $0 = badPower }
        #expect(!f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
    }
    f.power.withLock { $0 = hostPower(.ac, percent: 80) }

    f.thermal.withLock { $0 = .fair }
    #expect(f.control.effectiveLinuxCPUs == 2)
    for cpus in [2, 4] {
        _ = try f.meetingMode(cpus: cpus)
        #expect(f.control.canPoll(platform: .linux) && f.control.effectiveLinuxCPUs == 2)
    }
    f.thermal.withLock { $0 = .serious }
    #expect(!f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
    f.thermal.withLock { $0 = .nominal }
    f.darkWake.withLock { $0 = true }
    #expect(!f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
    f.darkWake.withLock { $0 = false }
    f.advance(601)
    #expect(f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
}

@Test
func reclaimPausesAndAbortsAllWhileAbortJobTargetsExactRunnerWithoutPausing() throws {
    let f = try AgentControlFixture(liveClock: true, linuxSlots: 1)
    #expect(f.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let aborted = Mutex<[(ConnectedExecutionError, String?)]>([]), severed = Mutex(false), done = DispatchSemaphore(value: 0)
    f.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { reason, expected in aborted.withLock { $0.append((reason, expected)) }; done.signal(); return true },
        severNetwork: { _ in severed.withLock { $0 = true } }, applyCPUQuota: { _, _ in }))

    let staleAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: offerLinuxSecond.runner).encodedCommand()
    #expect(throws: AgentControlError.self) { try f.control.request(staleAbort) }
    #expect(!f.control.isPaused)

    let validAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: offerLinux.runner).encodedCommand()
    let afterAbort = try f.control.request(validAbort)
    #expect(!afterAbort.paused && done.wait(timeout: .now() + 2) == .success)
    #expect(aborted.withLock { $0.last?.0 == .operatorAborted && $0.last?.1 == offerLinux.runner })

    let afterReclaim = try f.control.request("reclaim")
    #expect(afterReclaim.paused && afterReclaim.manuallyPaused == true && done.wait(timeout: .now() + 2) == .success)

    f.control.sleepCoordinator.handleSystemWillSleep()
    #expect(severed.withLock { $0 } && aborted.withLock { $0.last?.0 == .sleepInterrupted })
}

@Test(arguments: [HostPowerSource.ac, .battery])
func lowPowerModeBlocksNewWorkWithBatteryWorkEnabled(source: HostPowerSource) throws {
    let f = try AgentControlFixture(power: hostPower(source, percent: 85, lowPower: true))
    _ = try f.control.request("allow-on-battery")
    let status = try f.control.request("resume")
    #expect(status.admissionSummary.contains("Low Power Mode") && !f.control.canPoll(platform: .linux))
}

@Test
func onlyAttributableSlotFailuresReachQuarantineThreshold() {
    var failures = ConnectedSlotFailures()
    func quarantines(_ error: any Error, assignment: Bool = true) -> Bool { failures.shouldQuarantine(error, attemptingAssignment: assignment) }
    #expect(!quarantines(ConnectedRunnerError.transport))
    #expect(!quarantines(RunnerAssignmentError.pickupTimedOut))
    #expect(!quarantines(ConnectedExecutionError.reclaimed))
    let listener = RunnerAssignmentError.listenerFailed(1, output: "could not start")
    #expect(!quarantines(listener, assignment: false))
    for _ in 0..<2 { #expect(!quarantines(listener)) }
    #expect(!quarantines(RunnerAssignmentError.pickupTimedOut))
    for _ in 0..<2 { #expect(!quarantines(listener)) }
    #expect(quarantines(listener))
    let invalid = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "invalid response"))
    for _ in 0..<4 { #expect(!quarantines(invalid, assignment: false)) }
    #expect(quarantines(ConnectedRunnerError.invalidOffer, assignment: false))
    failures = ConnectedSlotFailures()
    #expect(quarantines(ConnectedRunnerError.invalidJIT))
}

@Test
func manualPauseSyncRetryTimedPauseAndCommandValidation() throws {
    let temp = try TempDirectory(prefix: "pause-sync")
    _ = try RunnerLeaseStore(directory: temp.url)
    let alias = temp.child("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: temp.url)
    let bad = ConnectedAgentControl(directory: alias, powerStatus: { hostPower() }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    for _ in 0..<2 { #expect(throws: POSIXError.self) { try bad.request("pause") } }

    let f = try AgentControlFixture(now: Date(timeIntervalSince1970: 2_000_000))
    let paused = try f.control.request(AgentControlRequest(action: "pause", durationSeconds: 1800).encodedCommand())
    #expect(paused.paused && paused.pausedUntil != nil)
    #expect(try f.control.request("reclaim").pausedUntil == paused.pausedUntil)
    f.advance(1801)
    #expect(!f.control.isPaused && f.control.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))

    for badArgs in [["--minutes", "0"], ["--minutes", "-5"]] {
        #expect(throws: Error.self) { var c = try AgentPauseCommand.parse(badArgs); try c.validate() }
    }
    for badArgs in [["--minutes", "0"], ["--minutes", "20000"]] {
        #expect(throws: Error.self) { var c = try AgentReclaimCommand.parse(badArgs); try c.validate() }
    }
    #expect(throws: AgentControlError.self) { try f.control.request(AgentControlRequest(action: "meeting-mode").encodedCommand()) }
}

@MainActor @Test
func companionSurfacesUnavailableDiagnosticsReclaimMenuAndGuardsStaleErrors() async throws {
    let f = try AgentControlFixture(liveClock: true, linuxSlots: 1)
    let report = AgentStatusReport(registration: .requiresApproval, configuration: nil, live: nil,
                                   unavailableReason: "unavailable", lastFailure: AgentReportedError(message: "Keychain locked"))
    let suite = "dev.yieldd.tests.history." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func offlineModel(_ report: AgentStatusReport) -> CompanionModel {
        CompanionModel(request: { _ in throw AgentControlError.unavailable }, loadDiagnostics: { report }, defaults: defaults)
    }
    let offline = offlineModel(report)
    await offline.update()
    #expect(offline.admission == "Approval required in Login Items" && offline.visibleFailure?.message == "Keychain locked")
    offline.dismissFailure()
    let relaunched = offlineModel(report); await relaunched.update()
    #expect(relaunched.visibleFailure == nil)
    let newer = offlineModel(.init(registration: .enabled, configuration: nil, live: nil, unavailableReason: "unavailable",
                                   lastFailure: AgentReportedError(message: "New failure", occurredAt: Date().addingTimeInterval(60))))
    await newer.update()
    #expect(newer.visibleFailure?.message == "New failure")

    #expect(f.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    f.control.recordWorkflowRun(worker: "linux-0", runID: 777)
    f.control.session(worker: "linux-0", state: .jobStarted(RunnerID(value: offerLinux.runner)))

    let releaseHistory = DispatchSemaphore(value: 0)
    let onlineModel = CompanionModel(request: { try f.control.request($0) }, loadRecordedFailure: {
        _ = releaseHistory.wait(timeout: .now() + 3); return report.lastFailure
    })
    await onlineModel.update()
    #expect(onlineModel.snapshot?.instanceID == f.control.snapshot.instanceID && onlineModel.visibleFailure == nil)
    releaseHistory.signal()
    let deadline = ContinuousClock.now + .seconds(2)
    while onlineModel.visibleFailure == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(onlineModel.visibleFailure == report.lastFailure)
    let delegate = CompanionDelegate(model: onlineModel)
    let menu = NSMenu(); delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Reclaim Compute Now") != nil && menu.item(withTitle: "Meeting Mode") != nil)
    let submenu = try #require(menu.item(withTitle: "Linux")?.submenu)
    #expect(submenu.item(withTitle: "Open GitHub Run…") != nil && submenu.item(withTitle: "Abort Job") != nil)
    f.control.session(worker: "linux-0", state: .interrupted(RunnerID(value: offerLinux.runner), reason: .operatorAborted))
    f.control.finishAssignment(worker: "linux-0")
    await onlineModel.update(); delegate.menuNeedsUpdate(menu)
    let copied = try #require(menu.item(withTitle: "Linux")?.submenu?.item(withTitle: "Copy Runner Details")?.representedObject as? String)
    #expect(copied.contains(offerLinux.runner) && copied.contains("an operator request") && copied.contains("/actions/runs/777"))

    // Thermal visible change detection + hide battery toggle in Meeting Mode + stale error guard
    let snapNominal = f.control.snapshot
    f.thermal.withLock { $0 = .fair }
    let snapFair = f.control.snapshot
    #expect(snapFair.hasVisibleChanges(from: snapNominal) && !snapNominal.hasVisibleChanges(from: snapNominal))
    _ = try f.meetingMode(enabled: true, cpus: 2)
    let mmModel = CompanionModel(request: { try f.control.request($0) }, loadDiagnostics: { nil })
    await mmModel.update()
    let mmMenu = NSMenu(); CompanionDelegate(model: mmModel).menuNeedsUpdate(mmMenu)
    #expect(mmMenu.item(withTitle: "Allow New Jobs on Battery") == nil && mmMenu.item(withTitle: "Pause New Jobs on Battery") == nil)

    let diagEntered = Mutex(false), releaseDiag = DispatchSemaphore(value: 0), firstRefresh = Mutex(true)
    let raceModel = CompanionModel(
        request: { cmd in
            if cmd == "status" && firstRefresh.withLock({ let was = $0; $0 = false; return was }) { throw AgentControlError.unavailable }
            return try f.control.request(cmd)
        },
        loadDiagnostics: {
            diagEntered.withLock { $0 = true }; _ = releaseDiag.wait(timeout: .now() + 5)
            return AgentStatusReport(registration: .enabled, configuration: nil, live: nil, unavailableReason: "stale", lastFailure: nil)
        })
    let refreshTask = Task { await raceModel.update() }
    let dl = ContinuousClock.now + .seconds(2)
    while !diagEntered.withLock({ $0 }) && ContinuousClock.now < dl { try await Task.sleep(for: .milliseconds(5)) }
    #expect(diagEntered.withLock { $0 })
    _ = await raceModel.update("status")
    #expect(raceModel.snapshot != nil)
    releaseDiag.signal()
    _ = await refreshTask.value
    #expect(raceModel.snapshot != nil && raceModel.error == nil && raceModel.unavailableReport == nil)
}

@Test
func startupOwnershipLockAndSinglePassRecoveryOrder() throws {
    let temp = try TempDirectory(prefix: "ownership")
    let leaseStore = try RunnerLeaseStore(directory: temp.url)
    let store = ConnectedRunnerStore(directory: temp.url, platform: .linux, slot: 0)
    try store.save(ConnectedLease(server: "http://127.0.0.1:18080", deviceID: testOwnerUUID, offer: offerLinux))

    let containerResolved = Mutex(false), tokenLoaded = Mutex(false)
    try withRunnerOwnership(in: leaseStore.directory, connected: true) { _ in
        #expect(throws: RunnerOwnershipError.alreadyRunning) {
            try runConnectedService(server: URL(string: "http://127.0.0.1:18080")!, deviceID: testOwnerUUID,
                loadToken: { tokenLoaded.withLock { $0 = true }; return "token" },
                platforms: [.linux], template: nil, stop: RunnerPoolStop(), stateDirectory: temp.url,
                resolveContainer: { containerResolved.withLock { $0 = true }; return URL(fileURLWithPath: "/usr/bin/true") },
                requireSupportedHost: {})
        }
    }
    try #expect(!containerResolved.withLock { $0 } && !tokenLoaded.withLock { $0 } && store.load() != nil)

    let steps = Mutex<[String]>([])
    struct KeychainLocked: Error {}
    let fakeContainer = temp.child("fake-container.sh")
    try writeExecutable(at: fakeContainer, contents: "#!/bin/sh\nexit 0\n")
    #expect(throws: KeychainLocked.self) {
        try recoverConnectedPlatforms(directory: temp.url, server: URL(string: "http://127.0.0.1:18080")!, deviceID: testOwnerUUID,
            loadToken: { steps.withLock { $0.append("loadToken") }; throw KeychainLocked() },
            confirmation: nil, stop: RunnerPoolStop(),
            resolveContainer: { steps.withLock { $0.append("destroyLocal") }; return fakeContainer })
    }
    #expect(steps.withLock { $0 } == ["destroyLocal", "loadToken"])
}

@Test
func darkWakePowerSourceAndNotificationEdgeCases() throws {
    for (caps, expected): (UInt32?, Bool) in [(nil, false), (0x0, false), (0xF, false), (0x3, false), (0x1, true), (0x5, true)] {
        #expect(SystemPowerMonitor.isDarkWakeCapabilities(caps) == expected)
    }
    let monitor = SystemPowerMonitor(onWillSleep: {}, onDidWake: {})
    _ = monitor.start()
    DispatchQueue.concurrentPerform(iterations: 8) { _ in monitor.stop() }

    // TTL expiry
    let now = Mutex<TimeInterval>(100), onBattery = Mutex(false)
    let ttlSource = AgentPowerSource(notifications: ["dev.yieldd.test.power.\(UUID().uuidString)"], refreshTTL: 10,
        observeLowPowerMode: false, currentTime: { now.withLock { $0 } },
        readStatus: { hostPower(onBattery.withLock { $0 } ? .battery : .ac, percent: 90) })
    #expect(ttlSource.status().source == .ac)
    onBattery.withLock { $0 = true }; now.withLock { $0 = 105 }
    #expect(ttlSource.status().source == .ac)
    now.withLock { $0 = 110 }
    #expect(ttlSource.status().source == .battery)

    // Waits for in-flight power change sampling
    let name1 = "dev.yieldd.test.power." + UUID().uuidString
    let reads1 = Mutex(0), sampling = DispatchSemaphore(value: 0), release1 = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
    let result = Mutex<HostPowerSource?>(nil)
    let src1 = AgentPowerSource(notifications: [name1], readStatus: {
        let first = reads1.withLock { $0 += 1; return $0 == 1 }
        if !first { sampling.signal(); _ = release1.wait(timeout: .now() + 3) }
        return hostPower(first ? .ac : .battery, percent: 80)
    })
    try #require(notify_post(name1) == NOTIFY_STATUS_OK)
    try #require(sampling.wait(timeout: .now() + 2) == .success)
    DispatchQueue.global().async { result.withLock { $0 = src1.status().source }; finished.signal() }
    #expect(finished.wait(timeout: .now() + 0.05) == .timedOut)
    release1.signal()
    try #require(finished.wait(timeout: .now() + 2) == .success)
    #expect(result.withLock { $0 } == .battery)

    // Notification wins over slow TTL refresh
    let name2 = "dev.yieldd.test.power." + UUID().uuidString
    let now2 = Mutex<TimeInterval>(0), reads2 = Mutex(0)
    let ttlReading = DispatchSemaphore(value: 0), finishTTL = DispatchSemaphore(value: 0), published = DispatchSemaphore(value: 0)
    let src2 = AgentPowerSource(notifications: [name2], currentTime: { now2.withLock { $0 } }, onStatusChange: { published.signal() }, readStatus: {
        let read = reads2.withLock { $0 += 1; return $0 }
        if read == 2 { ttlReading.signal(); _ = finishTTL.wait(timeout: .now() + 3) }
        return hostPower(read <= 2 ? .ac : .battery, percent: 90)
    })
    now2.withLock { $0 = 20 }
    DispatchQueue.global().async { _ = src2.status() }
    try #require(ttlReading.wait(timeout: .now() + 2) == .success)
    try #require(notify_post(name2) == NOTIFY_STATUS_OK)
    finishTTL.signal()
    try #require(published.wait(timeout: .now() + 2) == .success)
    #expect(src2.status().source == .battery)
}

@Test
func meetingModeQuotasTimersThermalReconciliationAndExpiryRestore() throws {
    // 1. Battery gate + CPU-only timer preservation + live thermal reconciliation + expiry restore
    let f = try AgentControlFixture(power: hostPower(.battery, percent: 80), now: Date(timeIntervalSince1970: 3_000_000), linuxSlots: 1)
    let snapOnBattery = try f.meetingMode(enabled: true, cpus: 4, duration: 1800)
    #expect(snapOnBattery.pauseOnBattery == false && snapOnBattery.pausedByBattery == true && snapOnBattery.admissionReasons?.contains(.battery) == true && !f.control.canPoll(platform: .linux))
    f.power.withLock { $0 = hostPower(.ac, percent: 80) }
    #expect(f.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let applied = Mutex<[Int]>([]), quotaEvent = DispatchSemaphore(value: 0)
    f.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, resolve in guard let c = resolve() else { return }; applied.withLock { $0.append(c) }; quotaEvent.signal() }))
    let originalUntil = try #require(snapOnBattery.meetingModeUntil)
    let afterCPU = try f.meetingMode(cpus: 2)
    #expect(afterCPU.meetingMode == true && afterCPU.meetingModeUntil == originalUntil && afterCPU.meetingModeConfiguredCPUs == 2 && afterCPU.meetingModeCPUs == 2)
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success && applied.withLock { $0.last } == 2)
    _ = try f.meetingMode(cpus: 4); #expect(quotaEvent.wait(timeout: .now() + 2) == .success && applied.withLock { $0.last } == 4)
    f.thermal.withLock { $0 = .fair }; f.control.reconcilePolicies()
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success && applied.withLock { $0.last } == 2)
    #expect(f.control.snapshot.meetingModeConfiguredCPUs == 4 && f.control.snapshot.meetingModeCPUs == 2)
    f.thermal.withLock { $0 = .nominal }; f.now.withLock { $0 = originalUntil.addingTimeInterval(5) }; f.control.reconcilePolicies()
    #expect(quotaEvent.wait(timeout: .now() + 2) == .success && applied.withLock { $0.last } == 4 && f.control.snapshot.meetingMode == false)

    // 2. Serialized quota writes bound to runner + thermal hold-down restore
    let f2 = try AgentControlFixture(now: Date(timeIntervalSince1970: 4_000_000), linuxSlots: 1)
    #expect(f2.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let firstStarted = DispatchSemaphore(value: 0), allowFirst = DispatchSemaphore(value: 0), done2 = DispatchSemaphore(value: 0)
    let applied2 = Mutex<[(Int, String?)]>([]), blockFirst = Mutex(true)
    f2.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { runner, resolve in
            guard let cpus = resolve() else { return }
            if cpus == 2 && blockFirst.withLock({ let b = $0; $0 = false; return b }) { firstStarted.signal(); _ = allowFirst.wait(timeout: .now() + 5) }
            applied2.withLock { $0.append((cpus, runner)) }; done2.signal()
        }))
    _ = try f2.meetingMode(cpus: 2); Thread.sleep(forTimeInterval: 0.05)
    #expect(applied2.withLock { $0 }.isEmpty)
    _ = try f2.meetingMode(enabled: true, cpus: 2); #expect(firstStarted.wait(timeout: .now() + 2) == .success)
    for cpus in [4, 2] { _ = try f2.meetingMode(cpus: cpus) }
    _ = try f2.meetingMode(enabled: false); allowFirst.signal()
    #expect(done2.wait(timeout: .now() + 2) == .success && done2.wait(timeout: .now() + 2) == .success)
    let hist = applied2.withLock { $0 }
    #expect(hist.count == 2 && hist[0] == (2, offerLinux.runner) && hist[1] == (4, offerLinux.runner))
    _ = try f2.meetingMode(enabled: true, cpus: 4); #expect(done2.wait(timeout: .now() + 2) == .success)
    f2.thermal.withLock { $0 = .fair }; f2.control.reconcilePolicies()
    #expect(done2.wait(timeout: .now() + 2) == .success && applied2.withLock { $0.last?.0 } == 2)
    f2.thermal.withLock { $0 = .nominal }; f2.advance(601); f2.control.reconcilePolicies()
    #expect(done2.wait(timeout: .now() + 2) == .success && applied2.withLock { $0.last?.0 } == 4)

    // 3. Stale thermal cap cleared + Settings change at expiry restores quota + throwing request restores quota
    let f3 = try AgentControlFixture(now: Date(timeIntervalSince1970: 6_000_000), linuxSlots: 1)
    f3.thermal.withLock { $0 = .serious }; _ = f3.control.snapshot
    f3.thermal.withLock { $0 = .fair }; f3.advance(601); _ = f3.control.snapshot
    f3.thermal.withLock { $0 = .nominal }
    let en3 = try f3.meetingMode(enabled: true, cpus: 4, duration: 600)
    #expect(en3.meetingMode == true && en3.meetingModeCPUs == 4 && f3.control.effectiveLinuxCPUs == 4)
    #expect(f3.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let applied3 = Mutex<[Int]>([]), ev3 = DispatchSemaphore(value: 0)
    f3.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, resolve in guard let c = resolve() else { return }; applied3.withLock { $0.append(c) }; ev3.signal() }))
    _ = try f3.meetingMode(cpus: 2); #expect(ev3.wait(timeout: .now() + 2) == .success && applied3.withLock { $0.last } == 2)
    f3.advance(601)
    #expect((try f3.meetingMode(cpus: 2)).meetingMode == false && ev3.wait(timeout: .now() + 2) == .success && applied3.withLock { $0.last } == 4)

    _ = try f3.meetingMode(enabled: true, cpus: 2, duration: 60)
    #expect(ev3.wait(timeout: .now() + 2) == .success && f3.control.snapshot.workers.first?.finishingForMeeting == true)
    f3.advance(61)
    let staleAbort = try AgentControlRequest(action: "abort-job", worker: "linux-0", runner: offerLinuxSecond.runner).encodedCommand()
    #expect(throws: AgentControlError.self) { try f3.control.request(staleAbort) }
    #expect(ev3.wait(timeout: .now() + 2) == .success && applied3.withLock { $0.last } == 4 && f3.control.snapshot.workers.first?.finishingForMeeting == nil)
    _ = try f3.meetingMode(enabled: true, duration: 60); f3.advance(61)
    #expect((try f3.meetingMode(enabled: true)).workers.first?.finishingForMeeting == true)
}

@Test
func timedMeetingModeExpiresViaScheduledTimerAndParallelGuestsDoNotBlockEachOther() throws {
    let f = try AgentControlFixture(liveClock: true, linuxSlots: 1)
    #expect(f.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let restored = DispatchSemaphore(value: 0), applied = Mutex<[Int]>([])
    f.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, resolve in
            guard let c = resolve() else { return }
            applied.withLock { $0.append(c) }
            if c == 4 { restored.signal() }
        }))
    _ = try f.meetingMode(enabled: true, cpus: 2, duration: 0.1)
    #expect(restored.wait(timeout: .now() + 3) == .success && f.control.snapshot.meetingMode == false && applied.withLock { $0.last } == 4)

    // Slow guest must not delay another guest's quota update
    let f2 = try AgentControlFixture(linuxSlots: 2)
    let arrived = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    defer { release.signal(); release.signal() }
    for slot in 0..<2 {
        let offer = testOffer(.linux, runner: "yieldd-bootstrap-" + UUID().uuidString.lowercased(), slot: slot)
        #expect(f2.control.beginAssignment(worker: "linux-\(slot)", offer: offer))
        f2.control.sleepCoordinator.register(worker: "linux-\(slot)", handler: .init(
            abort: { _, _ in false }, severNetwork: { _ in },
            applyCPUQuota: { _, resolve in guard resolve() == 2 else { return }; arrived.signal(); _ = release.wait(timeout: .now() + 5) }))
    }
    _ = try f2.meetingMode(enabled: true, cpus: 2)
    #expect(arrived.wait(timeout: .now() + 2) == .success && arrived.wait(timeout: .now() + 2) == .success)
}

@Test
func wallClockJumpsLeaveWakeAndThermalHoldDownsOnTheirOriginalDeadlines() throws {
    let fixture = try AgentControlFixture(thermal: .fair)
    let control = fixture.control
    _ = try fixture.meetingMode(enabled: true, cpus: 4)
    control.sleepCoordinator.handleSystemDidWake()
    fixture.thermal.withLock { $0 = .nominal }
    fixture.elapsed.withLock { $0 = 29 }
    for jump in [86_400.0, -172_800.0] {
        fixture.now.withLock { $0.addTimeInterval(jump) }
        #expect(control.snapshot.admissionReasons?.contains(.wakeHoldDown) == true)
        #expect(control.effectiveLinuxCPUs == 2)
    }
    fixture.elapsed.withLock { $0 = 30 }
    #expect(control.snapshot.admissionReasons?.contains(.wakeHoldDown) == false)
    fixture.elapsed.withLock { $0 = 599 }
    #expect(control.effectiveLinuxCPUs == 2)
    fixture.elapsed.withLock { $0 = 600 }
    #expect(control.effectiveLinuxCPUs == 4)
}

@Test
func sleepCoordinatorOrderingWakeHoldDownNonBlockingPowerAndReclaimUUID() throws {
    // 1. Aborts latch before parallel relay severs & bounded duration
    let f = try AgentControlFixture()
    let events = Mutex<[String]>([])
    for slot in 0..<4 {
        f.control.sleepCoordinator.register(worker: "linux-\(slot)", handler: .init(
            abort: { reason, _ in events.withLock { $0.append("abort-\(slot)-\(reason)") }; return true },
            severNetwork: { _ in events.withLock { $0.append("sever-\(slot)") }; Thread.sleep(forTimeInterval: 1.5) }, applyCPUQuota: { _, _ in }))
    }
    let t0 = continuousMonotonicSeconds()
    f.control.sleepCoordinator.handleSystemWillSleep()
    #expect(continuousMonotonicSeconds() - t0 < 1.4)
    #expect(events.withLock { $0 }.prefix(4).allSatisfy { $0.hasPrefix("abort-") })

    // 2. Foreground sleep coordinator aborts, severs, holds across sleep, 30s after wake
    let foreground = try AgentControlFixture()
    let coord = foreground.control.sleepCoordinator
    coord.setStateCallbacks(onWillSleep: nil, onDidWake: nil)
    let auth = ConnectedExecutionAuthorization { _, _ in throw TestFailure.unexpectedBackendCall } checkCancellation: {}
    let severed = Mutex(false)
    coord.register(worker: "linux-0", handler: .init(
        abort: { auth.abort(reason: $0, expectedRunner: $1) }, severNetwork: { _ in severed.withLock { $0 = true } }, applyCPUQuota: { _, _ in }))
    auth.prepare(runner: offerLinux.runner)
    #expect(coord.beginAssignment())
    coord.handleSystemWillSleep()
    #expect(severed.withLock { $0 } && coord.isPausedForWake() && !coord.beginAssignment())
    #expect(throws: ConnectedExecutionError.sleepInterrupted) { try auth.check() }
    foreground.advance(3600); #expect(coord.isPausedForWake() && !coord.beginAssignment())
    coord.handleSystemDidWake()
    foreground.advance(15); #expect(coord.isPausedForWake() && !coord.beginAssignment())
    foreground.advance(16); #expect(!coord.isPausedForWake() && coord.beginAssignment())

    // 3. Sleep handler never blocks on slow powerStatus()
    let temp = try TempDirectory(prefix: "sleep-nonblock")
    _ = try RunnerLeaseStore(directory: temp.url)
    let now3 = Mutex<TimeInterval>(0)
    let powerEntered = DispatchSemaphore(value: 0), releasePower = DispatchSemaphore(value: 0), blockPower = Mutex(true)
    let ctl = ConnectedAgentControl(directory: temp.url, powerStatus: {
        if blockPower.withLock({ let b = $0; $0 = false; return b }) { powerEntered.signal(); _ = releasePower.wait(timeout: .now() + 5) }
        return hostPower()
    }, thermalState: { .nominal }, isDarkWake: { false }, currentMonotonicTime: { now3.withLock { $0 } }, notificationName: nil)
    ctl.markReady()
    let aborted3 = Mutex(false)
    ctl.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { reason, _ in if reason == .sleepInterrupted { aborted3.withLock { $0 = true } }; return true }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    let pollDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread { _ = ctl.isPaused; pollDone.signal() }
    #expect(powerEntered.wait(timeout: .now() + 2) == .success)
    let t1 = continuousMonotonicSeconds()
    ctl.sleepCoordinator.handleSystemWillSleep()
    #expect(continuousMonotonicSeconds() - t1 < 0.5 && aborted3.withLock { $0 })
    releasePower.signal(); #expect(pollDone.wait(timeout: .now() + 2) == .success)
    now3.withLock { $0 += 3600 }; #expect(!ctl.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
    ctl.sleepCoordinator.handleSystemDidWake()
    now3.withLock { $0 += 15 }; #expect(!ctl.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))
    now3.withLock { $0 += 16 }; #expect(ctl.beginAssignment(worker: "linux-0", offer: testOffer(.linux)))

    // 4. Reclaim captures runner UUID and never aborts replacement after resume
    let f4 = try AgentControlFixture(linuxSlots: 1)
    #expect(f4.control.beginAssignment(worker: "linux-0", offer: offerLinux))
    let auth4 = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
    auth4.start(offerLinux)
    let abortEntered = DispatchSemaphore(value: 0), allowAbort = DispatchSemaphore(value: 0), reclaimDone = DispatchSemaphore(value: 0)
    let captured = Mutex<[String?]>([])
    f4.control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { reason, expected in captured.withLock { $0.append(expected) }; abortEntered.signal(); _ = allowAbort.wait(timeout: .now() + 5); return auth4.abort(reason: reason, expectedRunner: expected) },
        severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    Thread.detachNewThread { _ = try? f4.control.request("reclaim"); reclaimDone.signal() }
    #expect(abortEntered.wait(timeout: .now() + 2) == .success)
    f4.control.finishAssignment(worker: "linux-0"); auth4.stop()
    _ = try f4.control.request("resume")
    auth4.start(offerLinuxSecond); #expect(f4.control.beginAssignment(worker: "linux-0", offer: offerLinuxSecond))
    allowAbort.signal()
    #expect(reclaimDone.wait(timeout: .now() + 2) == .success && captured.withLock { $0 } == [offerLinux.runner])
    try auth4.check()
}

@Test
func appleContainerGracefulStopAndTeardownCPUQuotaGuard() throws {
    let dir = try TempDirectory(prefix: "container-stop")
    let cancelled = Mutex(false), executor = ContainerCLIExecutor()
    let backend = try makeLinuxBackend(containerURL: URL(fileURLWithPath: "/usr/bin/true"), executor: executor,
        stateDirectory: dir.url, network: BackendNetwork(directory: dir.url),
        checkCancellation: { if cancelled.withLock({ $0 }) { throw CancellationError() } },
        dockerReadiness: DockerReadiness(wait: { _ in }, checkCancellation: {}))
    let id = RunnerID(value: offerLinux.runner)
    try backend.create(id: id, memory: .full)
    cancelled.withLock { $0 = true }
    backend.gracefulStopRunner(id)
    let stopReqs = executor.requests.withLock { $0.filter { $0.arguments.suffix(2) == ["yieldd-runner-control", "stop"] } }
    #expect(stopReqs.count == 1 && stopReqs[0].cancellable == false)

    // Teardown blocks concurrent CPU quota immediately
    let dir2 = try TempDirectory(prefix: "teardown-quota")
    let delEntered = DispatchSemaphore(value: 0), allowDel = DispatchSemaphore(value: 0), destroyDone = DispatchSemaphore(value: 0)
    let exec2 = ContainerCLIExecutor()
    exec2.listOutput = "\(offerLinux.runner)\n"
    exec2.onDelete = { delEntered.signal(); _ = allowDel.wait(timeout: .now() + 5) }
    let backend2 = try makeLinuxBackend(containerURL: URL(fileURLWithPath: "/usr/bin/true"), executor: exec2,
        stateDirectory: dir2.url, network: BackendNetwork(directory: dir2.url),
        dockerReadiness: DockerReadiness(wait: { _ in }, checkCancellation: {}))
    try backend2.create(id: id, memory: .full)
    Thread.detachNewThread { _ = try? backend2.destroy(id); destroyDone.signal() }
    #expect(delEntered.wait(timeout: .now() + 2) == .success)
    #expect(throws: AppleContainerBackendError.notReady(id)) { try backend2.applyResolvedCPUQuota({ 2 }, on: id) }
    allowDel.signal(); #expect(destroyDone.wait(timeout: .now() + 2) == .success)
    #expect(exec2.requests.withLock { $0.filter { $0.arguments.contains("cpu") } }.isEmpty)
}

@Test
func hoistedSlotReservationIsReleasedOnRecoveryAfterNonTransientCleanupFailure() throws {
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 48 * .gib)
    let slotReservation = ConnectedSlotReservation()
    var runAttempts = 0, recoverAttempts = 0
    struct CleanupBoom: Error {}
    #expect(throws: CleanupBoom.self) {
        try runTestConnectedClient(recover: { recoverAttempts += 1 },
            acquire: { try memory.tryAcquire(reserving: RunnerPlatform.linux.memoryReservationBytes) },
            release: memory.release, poll: { runAttempts == 0 ? offerLinux : nil }, decline: { _ in },
            run: { _, _, _ in runAttempts += 1; throw CleanupBoom() }, slotReservation: slotReservation)
    }
    #expect(memory.status.reservedBytes == RunnerPlatform.linux.memoryReservationBytes && slotReservation.reservation != nil)
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(checkCancellation: { if recoverAttempts >= 2 { throw CancellationError() } },
            recover: { recoverAttempts += 1 }, acquire: { nil }, release: memory.release, decline: { _ in }, slotReservation: slotReservation)
    }
    #expect(memory.status.reservedBytes == 0 && slotReservation.reservation == nil)
}

@Test(arguments: [2, 1])
func connectedRunnerCPUQuotaOrderingAndFailureTolerance(exitCode: Int32) throws {
    final class QuotaBackend: RunnerBackend {
        let platform = RunnerPlatform.linux
        let exitCode: Int32
        var steps: [String] = []
        init(exitCode: Int32) { self.exitCode = exitCode }
        func create(id: RunnerID, memory: RunnerMemoryAllocation) throws { steps.append("create") }
        func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                  outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
            if arguments.count == 2 && arguments[1] == "--protocol-version" { steps.append("protocol-\(arguments[0])"); return processResult(stdout: "2\n") }
            if arguments.first == "yieldd-configure-runner" { steps.append("configure") }
            if arguments == ["yieldd-runner-control", "start"] { steps.append("start") }
            if arguments == ["yieldd-runner-control", "status"] { return processResult(stdout: "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":0}\n") }
            return processResult()
        }
        func applyResolvedCPUQuota(_ resolve: () -> Int?, on id: RunnerID) throws {
            guard let cpus = resolve() else { return }
            steps.append("cpu-\(cpus)")
            throw ProcessExecutionError.nonZeroExit(request: ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: ["cpu"]),
                                                    result: processResult(stderr: exitCode == 2 ? "usage\n" : "cgroup unavailable\n", status: exitCode))
        }
        func destroy(_ id: RunnerID) throws { steps.append("destroy") }
    }
    let dir = try TempDirectory(prefix: "cpu-compat")
    _ = try RunnerLeaseStore(directory: dir.url)
    let backend = QuotaBackend(exitCode: exitCode)
    var warnings: [String] = []
    let runner = ConnectedRunner(backend: backend, store: ConnectedRunnerStore(directory: dir.url, platform: .linux, slot: 0),
        server: "http://127.0.0.1:18080", deviceID: testOwnerUUID, accept: { _ in try testJIT() }, complete: { _ in },
        authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}),
        wait: { _ in }, initialLinuxCPUs: { 2 }, onWarning: { warnings.append($0) })
    try runner.run(offerLinux, memory: .full)
    let pIdx = try #require(backend.steps.lastIndex(where: { $0.hasPrefix("protocol-") }))
    let cIdx = try #require(backend.steps.firstIndex(of: "cpu-2"))
    let cfgIdx = try #require(backend.steps.firstIndex(of: "configure"))
    #expect(pIdx < cIdx && cIdx < cfgIdx && backend.steps.contains("start") && warnings.count == 1)
    #expect(warnings[0].contains(exitCode == 2 ? "does not support runtime CPU quotas" : "Failed to apply initial Linux CPU quota"))
}

@Test(arguments: [false, true])
func unchangedWorkerUpdatesDoNotSpamNotifications(connectionErrors: Bool) throws {
    let notif = "dev.yieldd.test.dedup.\(UUID().uuidString)"
    let count = Mutex(0), queue = DispatchQueue(label: "dev.yieldd.test.notify")
    var token: Int32 = 0
    #expect(notify_register_dispatch(notif, &token, queue) { _ in count.withLock { $0 += 1 } } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }
    let f = try AgentControlFixture(notificationName: notif, ready: false, linuxSlots: 1)
    if connectionErrors { f.control.connection(worker: "linux-0", state: .retrying, error: "transient outage") }
    else { f.control.connection(worker: "linux-0", state: .connected, error: nil); f.control.update(worker: "linux-0", phase: .idle) }
    Thread.sleep(forTimeInterval: 0.1)
    let baseline = count.withLock { $0 }
    for _ in 0..<15 {
        if connectionErrors { f.control.connection(worker: "linux-0", state: .retrying, error: "transient outage") }
        else { f.control.update(worker: "linux-0", phase: .idle); f.control.connection(worker: "linux-0", state: .connected, error: nil) }
    }
    Thread.sleep(forTimeInterval: 0.1)
    #expect(count.withLock { $0 } == baseline)
}

@Test
func networkRelayStopBudgetKillsStubbornProcessWithinDeadline() throws {
    let (relay, dir, script) = try startStubbornRelay(prefix: "yr")
    defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: script) }
    #expect(relay.isRunning)
    let start = continuousMonotonicSeconds()
    try relay.stop(deadline: .now() + .milliseconds(800))
    #expect(continuousMonotonicSeconds() - start < 1.2 && !relay.isRunning)
}

@Test(arguments: [true, false])
func sleepDeadlineShortensInFlightOrdinaryRelayStop(expired: Bool) throws {
    let (relay, dir, script) = try startStubbornRelay(prefix: "yr2")
    defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: script) }
    let ordinaryDone = DispatchSemaphore(value: 0), ordinaryError = Mutex<String?>(nil)
    Thread.detachNewThread {
        do { try relay.stop(deadline: nil) } catch { ordinaryError.withLock { $0 = String(describing: error) } }
        ordinaryDone.signal()
    }
    Thread.sleep(forTimeInterval: 0.1)
    let start = continuousMonotonicSeconds()
    do { try relay.stop(deadline: expired ? .now() : .now() + .milliseconds(800)) } catch RunnerNetworkRelayError.stopTimedOut where expired {}
    #expect(continuousMonotonicSeconds() - start < 0.9 && ordinaryDone.wait(timeout: .now() + 2) == .success)
    #expect(ordinaryError.withLock { $0 } == nil && !relay.isRunning && !FileManager.default.fileExists(atPath: dir.path))
}

@Test
func unreadableLeaseJournalNeverConfirmsAbsence() throws {
    let dir = try TempDirectory(prefix: "journal-load-err")
    _ = try RunnerLeaseStore(directory: dir.url)
    let store = ConnectedRunnerStore(directory: dir.url, platform: .linux, slot: 0)
    #expect(confirmNoPersistedLease(in: store))
    try store.save(ConnectedLease(server: "https://coordinator.example", deviceID: testOwnerUUID, offer: offerLinux))
    #expect(!confirmNoPersistedLease(in: store))
    // Make the persisted lease non-private (0o644) so store.load() throws invalidState; capacity must NOT be released.
    try #require(chmod(store.file.path, 0o644) == 0)
    #expect(throws: (any Error).self) { _ = try store.load() }
    #expect(!confirmNoPersistedLease(in: store))
    try #require(chmod(store.file.path, 0o600) == 0)
    try store.clear()
    #expect(confirmNoPersistedLease(in: store))
}

@Test
func reclaimAndAbortJobLatchAbortBeforeWakingWorkers() throws {
    for action in ["reclaim", "abort-job"] {
        let dir = try TempDirectory(prefix: "abort-order-\(action)")
        _ = try RunnerLeaseStore(directory: dir.url)
        let stop = RunnerPoolStop()
        let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {})
        auth.start(offerLinux)
        let control = ConnectedAgentControl(directory: dir.url, powerStatus: { hostPower() },
            thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
        control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/container")), slot: 0)],
                          memory: RunnerMemoryAdmission(physicalMemoryBytes: 48 * .gib), stop: stop)
        control.markReady()
        #expect(control.beginAssignment(worker: "linux-0", offer: offerLinux))
        control.session(worker: "linux-0", state: .jobStarted(RunnerID(value: offerLinux.runner)))

        let abortStarted = DispatchSemaphore(value: 0), releaseAbort = DispatchSemaphore(value: 0)
        let woke = DispatchSemaphore(value: 0), sawAbortOnWake = Mutex<ConnectedExecutionError?>(nil)
        control.sleepCoordinator.register(worker: "linux-0", handler: .init(
            abort: { reason, expected in
                abortStarted.signal()
                _ = releaseAbort.wait(timeout: .now() + 5)
                let aborted = auth.abort(reason: reason, expectedRunner: expected)
                if aborted { stop.wake() }
                return aborted
            },
            severNetwork: { _ in }, applyCPUQuota: { _, _ in }))

        let waiting = DispatchSemaphore(value: 0)
        let checks = Mutex<Int>(0)
        Thread.detachNewThread {
            try? stop.wait(for: 5, while: {
                let n = checks.withLock { $0 += 1; return $0 }
                if n == 1 { waiting.signal() }
                do { try auth.check(); return true }
                catch let error as ConnectedExecutionError { sawAbortOnWake.withLock { $0 = error }; return false }
                catch { return false }
            })
            woke.signal()
        }
        try #require(waiting.wait(timeout: .now() + 2) == .success)
        Thread.sleep(forTimeInterval: 0.05)

        let reqDone = DispatchSemaphore(value: 0)
        let command = action == "reclaim"
            ? "reclaim"
            : String(decoding: try JSONEncoder().encode(AgentControlRequest(action: "abort-job", worker: "linux-0", runner: offerLinux.runner)), as: UTF8.self)
        Thread.detachNewThread { _ = try? control.request(command); reqDone.signal() }
        // While abort is still executing, notifyAdmissionChanged() must NOT have woken the worker yet.
        try #require(abortStarted.wait(timeout: .now() + 2) == .success)
        #expect(checks.withLock { $0 } == 1)
        #expect(woke.wait(timeout: .now() + 0.05) == .timedOut)
        releaseAbort.signal()
        try #require(woke.wait(timeout: .now() + 2) == .success)
        try #require(reqDone.wait(timeout: .now() + 2) == .success)
        #expect(sawAbortOnWake.withLock { $0 } == (action == "reclaim" ? .reclaimed : .operatorAborted))
    }
}

@Test
func applyLinuxCPUQuotaResolvesRunnerInsideQuotaLock() throws {
    final class RecordingQuotaBackend: RunnerBackend, Sendable {
        let platform = RunnerPlatform.linux
        let applied = Mutex<[String]>([])
        func create(id: RunnerID, memory: RunnerMemoryAllocation) throws {}
        func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?, outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
            ProcessResult(stdout: Data(), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        }
        func destroy(_ id: RunnerID) throws {}
        func applyResolvedCPUQuota(_ resolveCPUs: () -> Int?, on id: RunnerID) throws {
            if resolveCPUs() != nil { applied.withLock { $0.append(id.value) } }
        }
    }
    let backend = RecordingQuotaBackend()
    let quotaLock = NSLock()
    let activeID = Mutex<RunnerID?>(RunnerID(value: offerLinux.runner))
    let resolvedUnderLock = Mutex(false)
    let done = DispatchSemaphore(value: 0)
    quotaLock.lock()
    Thread.detachNewThread {
        applyLinuxCPUQuota(backend: backend, quotaLock: quotaLock, resolveID: {
            // Verify resolveID runs while quotaLock is held (a non-recursive NSLock cannot be re-acquired).
            resolvedUnderLock.withLock { $0 = !quotaLock.try() }
            return activeID.withLock { $0 }
        }, initial: false, resolveCPUs: { 2 }, onApplied: { _ in }, onWarning: { _, _ in })
        done.signal()
    }
    Thread.sleep(forTimeInterval: 0.05)
    // Simulate slot turnover while the quota caller is waiting on quotaLock.
    activeID.withLock { $0 = RunnerID(value: offerLinuxSecond.runner) }
    quotaLock.unlock()
    try #require(done.wait(timeout: .now() + 2) == .success)
    #expect(resolvedUnderLock.withLock { $0 })
    #expect(backend.applied.withLock { $0 } == [offerLinuxSecond.runner])
}
