import AppKit
import Foundation
import Synchronization
import Testing
import notify
@testable import Yieldd

private func pollUntil(isolation: isolated (any Actor)? = #isolation, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
}

@Test
func powerSourceReadsOnlyOnStartupAndPowerChanges() async throws {
    let notification = "dev.yieldd.test.power." + UUID().uuidString
    let reads = Mutex(0)
    let source = AgentPowerSource(notifications: [notification], refreshTTL: nil) {
        hostPower(reads.withLock { $0 += 1; return $0 > 1 } ? .battery : .ac, percent: nil)
    }
    for _ in 0..<100 { #expect(source.status().source != .battery) }
    #expect(reads.withLock { $0 } == 1)
    try #require(notify_post(notification) == NOTIFY_STATUS_OK)
    try await pollUntil { source.status().source == .battery }
    #expect(source.status().source == .battery && reads.withLock { $0 } == 2)
}

@Test
func willSleepCanFinishWhileAnotherThreadHoldsThePolicyLock() throws {
    let temp = try TempDirectory(prefix: "sleep-lock")
    _ = try RunnerLeaseStore(directory: temp.url)
    let blockNext = Mutex(false)
    let inPolicy = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), slept = DispatchSemaphore(value: 0)
    let control = ConnectedAgentControl(directory: temp.url, currentDate: {
        if blockNext.withLock({ v in defer { v = false }; return v }) {
            inPolicy.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        return Date()
    }, notificationName: nil)
    blockNext.withLock { $0 = true }
    DispatchQueue.global().async { control.recordError("test") }
    defer { release.signal() }
    try #require(inPolicy.wait(timeout: .now() + 2) == .success)
    DispatchQueue.global().async { control.sleepCoordinator.handleSystemWillSleep(); slept.signal() }
    #expect(slept.wait(timeout: .now() + 1) == .success)
}

@Test
func batteryPolicyGatesNewAssignmentsAndPreservesManualPause() throws {
    let fx = try AgentControlFixture()
    #expect(fx.control.beginAssignment(worker: "macos-0", offer: testOffer(.macOS)))
    #expect(try fx.control.request("pause-on-battery").pauseOnBattery == true)
    fx.power.withLock { $0 = hostPower(.battery) }
    #expect(!fx.control.beginAssignment(worker: "linux-0", offer: testOffer()))
    #expect(fx.control.snapshot.activeAssignments == 1 && fx.control.snapshot.pausedByBattery == true)
    let relaunched = ConnectedAgentControl(directory: fx.temp.url, powerStatus: { hostPower(.battery) },
        thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    #expect(relaunched.isPaused)
    _ = try fx.control.request("pause")
    fx.power.withLock { $0 = hostPower(.ac) }
    #expect(fx.control.isPaused)
    #expect(try !fx.control.request("resume").paused)
    fx.power.withLock { $0 = hostPower(.battery) }
    #expect(try !fx.control.request("allow-on-battery").paused)
    #expect(fx.control.beginAssignment(worker: "linux-0", offer: testOffer()))
}

@MainActor @Test
func companionCanPauseManuallyWhileBatteryPolicyIsActive() async throws {
    let fx = try AgentControlFixture(power: hostPower(.battery))
    _ = try fx.control.request("pause-on-battery")
    let model = CompanionModel { try fx.control.request($0) }
    await model.update()
    let delegate = CompanionDelegate(model: model), menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    let item = try #require(menu.item(withTitle: "Pause New Jobs"))
    #expect(menu.item(withTitle: "Allow New Jobs on Battery") != nil)
    #expect(NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item))
    try await pollUntil { model.snapshot?.manuallyPaused == true }
    fx.power.withLock { $0 = hostPower(.ac) }
    try #expect(fx.control.isPaused && !fx.control.request("resume").paused)
}

@Test
func oldAgentSnapshotsOmitBatteryPreferences() throws {
    let fx = try AgentControlFixture()
    var json = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(fx.control.snapshot)) as? [String: Any])
    for field in ["pauseOnBattery", "pausedByBattery", "manuallyPaused"] { json.removeValue(forKey: field) }
    let decoded = try JSONDecoder().decode(AgentControlSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.pauseOnBattery == nil && decoded.pausedByBattery == nil && decoded.manuallyPaused == nil)
}

@Test
func batteryPreferenceFollowsMarkerAfterDirectorySyncFailure() throws {
    let fx = try AgentControlFixture()
    let alias = fx.temp.child("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fx.temp.url)
    let makeCtl: (URL) -> ConnectedAgentControl = {
        ConnectedAgentControl(directory: $0, powerStatus: { hostPower(.battery) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    }
    let control = makeCtl(alias)
    for (command, expected) in [("pause-on-battery", true), ("allow-on-battery", false)] {
        #expect(throws: POSIXError.self) { try control.request(command) }
        #expect(control.isPaused == expected && makeCtl(fx.temp.url).isPaused == expected)
        #expect(throws: POSIXError.self) { try makeCtl(alias).request(command) }
        #expect(throws: POSIXError.self) { try control.request(command) }
    }
}

@MainActor @Test
func companionPauseCanFinishBeforeAnOlderStatusReply() async throws {
    let fx = try AgentControlFixture()
    let started = Mutex(false), timedOut = Mutex(false), release = DispatchSemaphore(value: 0)
    let model = CompanionModel { command in
        let result = try fx.control.request(command)
        if command == "status" {
            started.withLock { $0 = true }
            guard release.wait(timeout: .now() + 2) == .success else { timedOut.withLock { $0 = true }; throw AgentControlError.unavailable }
        }
        return result
    }
    let status = Task { await model.update() }
    try await pollUntil { started.withLock { $0 } }
    try #require(started.withLock { $0 })
    #expect(await model.update() == nil)
    #expect(await model.update("pause") == nil)
    #expect(model.snapshot?.manuallyPaused == true)
    release.signal()
    #expect(await status.value == nil && !timedOut.withLock { $0 } && model.snapshot?.manuallyPaused == true && model.error == nil)
}

@MainActor @Test
func openCompanionMenuReplacesOfflineActionsWhenTheAgentRecovers() async throws {
    let fx = try AgentControlFixture()
    let available = Mutex(false)
    let model = CompanionModel { command in
        guard available.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try fx.control.request(command)
    }
    await model.update()
    let delegate = CompanionDelegate(model: model), menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Check Again") != nil)
    available.withLock { $0 = true }
    delegate.menuWillOpen(menu)
    try await pollUntil { menu.item(withTitle: "Pause New Jobs") != nil }
    #expect(menu.item(withTitle: "Pause New Jobs") != nil && menu.item(withTitle: "Check Again") == nil)
    delegate.menuDidClose(menu)
}

@MainActor @Test
func openCompanionMenuDropsLiveActionsWhileOfflineDiagnosticsArePending() async throws {
    let fixture = try AgentControlFixture()
    let online = Mutex(true), reads = Mutex(0), release = DispatchSemaphore(value: 0)
    let model = CompanionModel(request: { command in
        guard online.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try fixture.control.request(command)
    }, loadDiagnostics: {
        reads.withLock { $0 += 1 }
        _ = release.wait(timeout: .now() + 8)
        return AgentStatusReport(registration: .requiresApproval, configuration: nil, live: nil,
                                 unavailableReason: "unavailable", lastFailure: nil)
    })
    await model.update()
    let menu = NSMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    try #require(menu.item(withTitle: "Pause New Jobs") != nil)
    online.withLock { $0 = false }
    delegate.menuWillOpen(menu)
    defer {
        release.signal()
        delegate.menuDidClose(menu)
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    }

    try await pollUntil { reads.withLock { $0 } > 0 && menu.item(withTitle: "Check Again") != nil }
    #expect(menu.item(withTitle: "Pause New Jobs") == nil)
    let retry = try #require(menu.item(withTitle: "Check Again"))
    #expect(await model.update() != nil)
    online.withLock { $0 = true }
    #expect(NSApplication.shared.sendAction(try #require(retry.action), to: retry.target, from: retry))
    try await pollUntil { menu.item(withTitle: "Pause New Jobs") != nil }
    #expect(menu.item(withTitle: "Pause New Jobs") != nil && menu.item(withTitle: "Check Again") == nil)
    #expect(reads.withLock { $0 } == 1)
}

@MainActor @Test(arguments: [false, true], [false, true])
func companionCoalescesDiagnosticsAcrossConnectionChanges(startsOnline: Bool, endsOnline: Bool) async throws {
    let fixture = try AgentControlFixture(), online = Mutex(startsOnline)
    let reads = Mutex((active: 0, peak: 0, sources: [String]()))
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    @Sendable func read(_ source: String) -> AgentReportedError {
        let count = reads.withLock {
            $0.active += 1
            $0.peak = max($0.peak, $0.active)
            $0.sources.append(source)
            return $0.sources.count
        }
        if count == 1 { _ = release.wait(timeout: .now() + 8) }
        reads.withLock { $0.active -= 1 }
        return AgentReportedError(message: "\(source) \(count)")
    }

    let model = CompanionModel(request: { command in
        guard online.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try fixture.control.request(command)
    }, loadDiagnostics: {
        AgentStatusReport(registration: .requiresApproval, configuration: nil, live: nil,
                          unavailableReason: "unavailable", lastFailure: read("offline"))
    }, loadRecordedFailure: { read("live") })
    var published: [String] = []
    model.historyChanged = { [weak model] in
        if let message = model?.recordedFailure?.message { published.append(message) }
    }
    await model.update()
    try await pollUntil { reads.withLock { $0.active == 1 } }
    try #require(reads.withLock { $0.active == 1 })
    let initialRead = try #require(model.diagnosticsTask)

    for cycle in 0..<8 {
        online.withLock { $0 = false }
        #expect(await model.update() != nil && model.snapshot == nil)
        online.withLock { $0 = true }
        #expect(await model.update(cycle.isMultiple(of: 2) ? "pause" : "status") == nil && model.snapshot != nil)
    }
    if !endsOnline {
        online.withLock { $0 = false }
        #expect(await model.update() != nil && model.snapshot == nil)
    }
    #expect(reads.withLock { $0.sources.count } == 1)
    release.signal()
    await initialRead.value
    await model.diagnosticsTask?.value

    let finalSource = endsOnline ? "live" : "offline"
    #expect(reads.withLock { $0.peak } == 1)
    #expect(reads.withLock { $0.sources } == [startsOnline ? "live" : "offline", finalSource])
    #expect(published == ["\(finalSource) 2"])
    #expect(model.unavailableReport?.lastFailure?.message == (endsOnline ? nil : "offline 2"))
}

@MainActor @Test
func companionPublishesOnlyChangedOfflineDiagnostics() async {
    let registration = Mutex(AgentRegistrationState.notRegistered)
    let model = CompanionModel(request: { _ in throw AgentControlError.unavailable }, loadDiagnostics: {
        AgentStatusReport(registration: registration.withLock { $0 }, configuration: nil, live: nil,
                          unavailableReason: nil, lastFailure: nil)
    })
    var updates: [AgentRegistrationState] = []
    model.historyChanged = { [weak model] in
        if let state = model?.unavailableReport?.registration { updates.append(state) }
    }
    for state: AgentRegistrationState in [.notRegistered, .notRegistered, .requiresApproval, .requiresApproval] {
        registration.withLock { $0 = state }
        await model.update()
        await model.diagnosticsTask?.value
    }
    #expect(updates == [.notRegistered, .requiresApproval])
}

@MainActor @Test
func companionRejectionPersistenceAndLostReplyRecovery() async throws {
    let fx = try AgentControlFixture()
    let rejectModel = CompanionModel { cmd in
        if cmd == "pause-on-battery" { throw AgentControlError.rejected("Could not save the battery preference.") }
        return try fx.control.request(cmd)
    }
    #expect(await rejectModel.update("pause-on-battery") != nil)
    #expect(await rejectModel.update() == nil)
    #expect(rejectModel.error == "Could not save the battery preference.")
    rejectModel.dismissRejection()
    #expect(rejectModel.error == nil)

    let lostModel = CompanionModel { cmd in
        let snap = try fx.control.request(cmd)
        if cmd == "pause" { throw AgentControlError.unavailable }
        return snap
    }
    await lostModel.update(); await lostModel.update("pause")
    #expect(lostModel.error != nil)
    await lostModel.update()
    #expect(lostModel.error == nil && lostModel.snapshot?.manuallyPaused == true)
}

@Test
func connectedPauseSerializesAdmissionDrainsAfterCleanupAndRoundTripsXPC() throws {
    let fx = try AgentControlFixture(ready: false)
    let control = fx.control
    #expect(!control.snapshot.ready)
    _ = try control.request("pause")
    #expect(!control.snapshot.drained)
    control.markReady()
    #expect(control.snapshot.drained)
    _ = try control.request("resume")
    #expect(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    #expect(try !control.request("pause").drained)
    #expect(!control.beginAssignment(worker: "linux-1", offer: testOffer(slot: 1)))
    #expect(control.snapshot.activeAssignments == 1)
    control.finishAssignment(worker: "linux-0")
    #expect(control.snapshot.drained && ConnectedAgentControl(directory: fx.temp.url).snapshot.paused)
    _ = try control.request("resume")
    #expect(!ConnectedAgentControl(directory: fx.temp.url).snapshot.paused)
    #expect(throws: AgentControlError.self) { try control.request("discard") }

    let listener = NSXPCListener.anonymous()
    let endpoint = AgentControlEndpoint(control: control, listener: listener)
    endpoint.start(); defer { endpoint.stop() }
    let paused = try requestAgentControl("pause", connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
    #expect(paused.paused && paused.drained)
    #expect(try !requestAgentControl("resume", connection: NSXPCConnection(listenerEndpoint: listener.endpoint)).paused)
}

@Test
func connectedClientDeclinesPausedOfferRetriesPrepareFailureAndCompletesDrain() throws {
    let fx = try AgentControlFixture()
    var declined = false, released = false
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(checkCancellation: { if declined { throw CancellationError() } },
            release: { _ in released = true },
            poll: { _ = try fx.control.request("pause"); return testOffer() },
            decline: { _ in declined = true }, run: { _, _, _ in Issue.record("Paused offer must not execute") },
            paused: { fx.control.snapshot.paused },
            beginAssignment: { fx.control.beginAssignment(worker: "linux-0", offer: $0) },
            finishAssignment: { fx.control.finishAssignment(worker: "linux-0") })
    }
    #expect(declined && released && fx.control.snapshot.drained)

    var events: [String] = [], attempts = 0
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(recover: { events.append("recover") },
            acquire: { Issue.record("Unexpected reservation"); return nil },
            prepareToPoll: { attempts += 1; if attempts == 1 { throw POSIXError(.ENOSPC) } },
            poll: { events.append("poll"); throw CancellationError() },
            run: { _, _, _ in Issue.record("Unexpected job") },
            wait: { #expect($0 == 5); events.append("wait") },
            retrying: { #expect(($0 as? POSIXError)?.code == .ENOSPC); events.append("retry") })
    }
    #expect(attempts == 2 && events == ["recover", "retry", "wait", "poll"])

    let fx2 = try AgentControlFixture()
    var finished = false
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(checkCancellation: { if finished { throw CancellationError() } },
            poll: { testOffer() }, run: { _, _, release in
                _ = try fx2.control.request("pause")
                #expect(!fx2.control.snapshot.drained)
                release()
                #expect(!fx2.control.snapshot.drained)
            }, paused: { fx2.control.snapshot.paused },
            beginAssignment: { fx2.control.beginAssignment(worker: "linux-0", offer: $0) },
            finishAssignment: {
                if fx2.control.snapshot.activeAssignments > 0 { finished = true }
                fx2.control.finishAssignment(worker: "linux-0")
            })
    }
    #expect(fx2.control.snapshot.drained)
}

@Test(arguments: [false, true])
func connectedDrainWaitsForRetryingCleanupBeforeReleasingAssignment(combined: Bool) throws {
    let fx = try AgentControlFixture()
    var recovering = false, recovered = false, attempts = 0
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(checkCancellation: { if recovered { throw CancellationError() } }, recover: {
            if recovering {
                #expect(!fx.control.snapshot.drained)
                attempts += 1
                if attempts == 1 { throw ConnectedRunnerError.transport }
                recovered = true
            }
        }, poll: { testOffer() }, run: { _, _, _ in
            _ = try fx.control.request("pause")
            recovering = true
            if combined {
                throw RunnerSessionError.operationAndCleanupFailed(operation: ConnectedExecutionError.revoked,
                    cleanup: [.init(step: .githubRunner, error: ConnectedRunnerError.transport)])
            }
            throw ConnectedRunnerError.transport
        }, paused: { fx.control.snapshot.paused },
        beginAssignment: { fx.control.beginAssignment(worker: "linux-0", offer: $0) },
        finishAssignment: { fx.control.finishAssignment(worker: "linux-0") })
    }
    #expect(attempts == 2 && fx.control.snapshot.drained)
}

@Test(arguments: [false, true])
func drainDetectsResumePauseRaceAndAgentRestart(restart: Bool) throws {
    let fx = try AgentControlFixture()
    #expect(fx.control.beginAssignment(worker: "linux-0", offer: testOffer()))
    var current = fx.control
    #expect(throws: AgentControlError.self) {
        try waitForAgentDrain(request: { try current.request($0) }, wait: {
            if restart { current = ConnectedAgentControl(directory: fx.temp.url); current.markReady() }
            else { _ = try current.request("resume"); _ = try current.request("pause"); current.finishAssignment(worker: "linux-0") }
        })
    }
}

@Test(arguments: [true, false])
func timedPauseInterruptsDrainEvenIfCleanupJustFinished(restoreIndefinitePause: Bool) throws {
    let fx = try AgentControlFixture()
    #expect(fx.control.beginAssignment(worker: "linux-0", offer: testOffer()))
    #expect(throws: AgentControlError.self) {
        try waitForAgentDrain(request: fx.control.request, wait: {
            _ = try fx.control.request(AgentControlRequest(action: "pause", durationSeconds: 60).encodedCommand())
            if restoreIndefinitePause { _ = try fx.control.request("pause") }
            fx.control.finishAssignment(worker: "linux-0")
        })
    }
}

@Test
func connectedControlRejectsMissingInstallationAndKeepsUnexpectedPauseMarkersSafe() throws {
    let fx = try AgentControlFixture()
    #expect(throws: AgentControlError.self) { try requireInstalledConnectedAgent(in: fx.temp.url) }
    try FileManager.default.createSymbolicLink(at: fx.temp.child("connected-agent.paused"), withDestinationURL: fx.temp.child("missing"))
    _ = try fx.control.request("pause")
    #expect(ConnectedAgentControl(directory: fx.temp.url).snapshot.paused)
    _ = try fx.control.request("resume")
    #expect(!ConnectedAgentControl(directory: fx.temp.url).snapshot.paused)
}

@MainActor @Test
func companionControlsTheAgentOverXPCAndRecoversFromLostContact() async throws {
    let fx = try AgentControlFixture()
    let listener = NSXPCListener.anonymous()
    let control = AgentControlEndpoint(control: fx.control, listener: listener)
    control.start(); defer { control.stop() }
    let endpoint = listener.endpoint, available = Mutex(false)
    let model = CompanionModel { cmd in
        guard available.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try requestAgentControl(cmd, connection: NSXPCConnection(listenerEndpoint: endpoint))
    }
    await model.update()
    #expect(model.snapshot == nil && model.error != nil && model.idleRefreshInterval == .seconds(60))
    available.withLock { $0 = true }
    await model.update()
    #expect(model.snapshot?.ready == true && model.error == nil && model.idleRefreshInterval == .seconds(30))
    #expect(fx.control.beginAssignment(worker: "linux-0", offer: testOffer()))
    await model.update()
    #expect(model.idleRefreshInterval == .seconds(5))
    fx.control.finishAssignment(worker: "linux-0")
    await model.update("pause")
    #expect(fx.control.isPaused && model.admission == "New jobs paused")
    await model.update("resume")
    #expect(!fx.control.isPaused)
    await model.update("pause-on-battery")
    #expect(model.snapshot?.pauseOnBattery == true)
}

@Test
func quarantineSummaryPreservesHealthySiblingAvailability() throws {
    let fx = try AgentControlFixture()
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * .gib, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.unavailable(.macOS, reason: "template missing"), .linux(containerURL: fx.temp.url)],
        memory: mem, report: { _, _ in })
    fx.control.configure(workers: workers, memory: mem)
    fx.control.recordSlotFault("template missing", worker: try #require(workers.first { $0.backend.platform == .macOS }).id)
    #expect(fx.control.snapshot.admissionSummary == "Accepting new jobs")
    for w in workers where w.backend.platform == .linux { fx.control.recordSlotFault("guest protocol incompatible", worker: w.id) }
    #expect(fx.control.snapshot.ready && fx.control.snapshot.admissionSummary == "No eligible workers available")
}
