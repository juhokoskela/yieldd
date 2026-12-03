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
func timedResumeCommitsEvenWhenPolicyCleanupFails() throws {
    let fixture = try AgentControlFixture()
    let policy = fixture.temp.child("connected-agent-policy.json")
    let control = fixture.control
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 3600).encodedCommand())
    let stalePolicy = try Data(contentsOf: policy)
    try FileManager.default.removeItem(at: policy)
    try FileManager.default.createDirectory(at: policy, withIntermediateDirectories: false)
    let resumed = try control.request("resume")
    #expect(resumed.manuallyPaused == false && resumed.pausedUntil == nil)
    #expect(resumed.resumeGeneration == paused.resumeGeneration + 1 && resumed.lastError != nil)

    try FileManager.default.removeItem(at: policy)
    try writePrivateRunnerFile(stalePolicy, to: policy)
    let restarted = ConnectedAgentControl(directory: fixture.temp.url).snapshot
    #expect(restarted.manuallyPaused == false && restarted.pausedUntil == nil)
    let reclaimed = try control.request("reclaim")
    #expect(reclaimed.manuallyPaused == true && reclaimed.pausedUntil == nil)
    #expect(ConnectedAgentControl(directory: fixture.temp.url).snapshot.pausedUntil == nil)
}

@Test
func failedUnlinkPreservesTimedPauseAndRetriesOnMonotonicTime() throws {
    let fixture = try AgentControlFixture(now: Date())
    let control = fixture.control
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 3600).encodedCommand())
    let expiry = try #require(paused.pausedUntil)
    let marker = fixture.temp.child("connected-agent.paused")
    try FileManager.default.removeItem(at: marker)
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
    #expect(throws: POSIXError.self) { try control.request("resume") }
    let restarted = ConnectedAgentControl(directory: fixture.temp.url).snapshot
    #expect(restarted.manuallyPaused == true && restarted.pausedUntil == expiry)

    fixture.now.withLock { $0 = expiry }
    let failed = control.snapshot
    #expect(failed.manuallyPaused == true && failed.lastError != nil && failed.pausedUntil == expiry)
    try FileManager.default.removeItem(at: marker)
    try Data().write(to: marker)
    fixture.elapsed.withLock { $0 = 4 }
    for offset in [7200.0, -7200.0] {
        fixture.now.withLock { $0 = expiry.addingTimeInterval(offset) }
        #expect(control.snapshot.manuallyPaused == true)
    }
    fixture.elapsed.withLock { $0 = 5 }
    let resumed = control.snapshot
    #expect(resumed.manuallyPaused == false && resumed.pausedUntil == nil)
}

@Test
func updatingATimedPauseSyncsOnlyTheChangedPolicy() throws {
    let syncs = Mutex(0)
    let fixture = try AgentControlFixture(synchronizePauseDirectory: { directory in
        try synchronizeRunnerState(directory)
        syncs.withLock { $0 += 1 }
    })
    for (action, duration, expectedSyncs) in [("pause", 60.0, 2), ("pause", 120.0, 1), ("reclaim", 180.0, 1)] {
        syncs.withLock { $0 = 0 }
        let command = try AgentControlRequest(action: action, durationSeconds: duration).encodedCommand()
        let snapshot = try fixture.control.request(command)
        #expect(snapshot.pausedUntil == fixture.now.withLock { $0.addingTimeInterval(duration) })
        #expect(syncs.withLock { $0 } == expectedSyncs)
    }
}

@Test
func timedReclaimStillAbortsAndAutomaticallyExpiresWhenDirectorySyncFails() throws {
    let syncCalls = Mutex(0), expiry = DispatchSemaphore(value: 0)
    let fixture = try AgentControlFixture(liveClock: true, synchronizePauseDirectory: { directory in
        let call = syncCalls.withLock { $0 += 1; return $0 }
        // The policy was published on call 1. Fail the marker sync on call 2.
        if call == 2 { throw POSIXError(.EIO) }
        try synchronizeRunnerState(directory)
        if call >= 3 { expiry.signal() }
    }, linuxSlots: 2)
    let control = fixture.control, aborted = Mutex<[String]>([])
    for (slot, runner) in [testRunnerName, testRunnerSecond].enumerated() {
        let worker = "linux-" + String(slot)
        try #require(control.beginAssignment(worker: worker, offer: testOffer(runner: runner, slot: slot)))
        control.sleepCoordinator.register(worker: worker, handler: .init(
            abort: { reason, expectedRunner in
                if reason == .reclaimed, expectedRunner == runner { aborted.withLock { $0.append(worker) } }
                return true
            }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    }
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 0.2).encodedCommand()
    #expect(throws: POSIXError(.EIO)) { try control.request(command) }
    #expect(aborted.withLock { $0.sorted() } == ["linux-0", "linux-1"])
    // Reading a snapshot would reconcile the expiry. Wait for the timer to remove the marker.
    #expect(expiry.wait(timeout: .now() + 3) == .success)
    #expect(control.snapshot.manuallyPaused == false)
    #expect(!FileManager.default.fileExists(atPath: fixture.temp.child("connected-agent.paused").path))
}

@Test(arguments: [false, true])
func reclaimRestoresPauseMarkerAfterFailedResumeSync(timed: Bool) throws {
    let failSync = Mutex(false)
    let fixture = try AgentControlFixture(now: Date(), synchronizePauseDirectory: { directory in
        if failSync.withLock({ $0 }) { throw POSIXError(.EIO) }
        try synchronizeRunnerState(directory)
    })
    let control = fixture.control
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: timed ? 1800 : nil).encodedCommand())
    failSync.withLock { $0 = true }
    #expect(throws: POSIXError(.EIO)) { try control.request("resume") }
    #expect(control.snapshot.manuallyPaused == true)
    failSync.withLock { $0 = false }
    #expect(try control.request("reclaim").manuallyPaused == true)
    let reopened = ConnectedAgentControl(directory: fixture.temp.url).snapshot
    #expect(reopened.manuallyPaused == true && reopened.pausedUntil == paused.pausedUntil)
}

@Test
func timedReclaimPolicyWriteFailureWhileAlreadyPausedDoesNotAbortActiveJob() throws {
    let fixture = try AgentControlFixture(linuxSlots: 1)
    let control = fixture.control, aborted = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in aborted.withLock { $0 = true }; return true }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    _ = try control.request("pause")
    try FileManager.default.createDirectory(at: fixture.temp.child("connected-agent-policy.json"), withIntermediateDirectories: false)
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 1800).encodedCommand()
    #expect(throws: POSIXError.self) { try control.request(command) }
    #expect(!aborted.withLock { $0 })
    let snapshot = control.snapshot
    #expect(snapshot.manuallyPaused == true && snapshot.pausedUntil == nil)
    let worker = try #require(snapshot.workers.first)
    #expect(worker.reclaiming == nil)
}

@Test
func plainReclaimPreRenameFailureWithIdenticalTimedPolicyDoesNotAbortActiveJob() throws {
    let fixture = try AgentControlFixture(linuxSlots: 1)
    let control = fixture.control, aborted = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in aborted.withLock { $0 = true }; return true }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 1800).encodedCommand())
    let deadline = try #require(paused.pausedUntil)

    // The existing policy matches the request. Deny temporary-file creation before rename.
    try #require(chmod(fixture.temp.url.path, 0o500) == 0)
    #expect(throws: POSIXError.self) { try control.request("reclaim") }
    try #require(chmod(fixture.temp.url.path, 0o700) == 0)
    #expect(!aborted.withLock { $0 })
    let snapshot = control.snapshot
    #expect(snapshot.manuallyPaused == true && snapshot.pausedUntil == deadline)
    let worker = try #require(snapshot.workers.first)
    #expect(worker.reclaiming == nil)
}

@Test
func timedReclaimSyncFailureWhileAlreadyPausedStillAbortsAndNotifies() throws {
    let notification = "dev.yieldd.test.reclaim-sync." + UUID().uuidString
    let failSync = Mutex(false), aborted = Mutex(false)
    let fixture = try AgentControlFixture(now: Date(), synchronizePauseDirectory: { directory in
        if failSync.withLock({ $0 }) { throw POSIXError(.EIO) }
        try synchronizeRunnerState(directory)
    }, notificationName: notification, linuxSlots: 1)
    let control = fixture.control
    try #require(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { reason, _ in
            if reason == .reclaimed { aborted.withLock { $0 = true } }
            return true
        }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    _ = try control.request("pause")
    let notified = DispatchSemaphore(value: 0)
    var token: Int32 = 0
    try #require(notify_register_dispatch(notification, &token, .global()) { _ in notified.signal() } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    failSync.withLock { $0 = true }
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 1800).encodedCommand()
    #expect(throws: POSIXError(.EIO)) { try control.request(command) }
    #expect(aborted.withLock { $0 } && notified.wait(timeout: .now() + 2) == .success)
    let snapshot = control.snapshot
    let reopened = ConnectedAgentControl(directory: fixture.temp.url).snapshot
    #expect(snapshot.pausedUntil != nil && reopened.pausedUntil == snapshot.pausedUntil)
    let worker = try #require(snapshot.workers.first)
    #expect(worker.reclaiming == true)
}

@Test
func meetingModePreRenameFailureLeavesLiveStateUntouched() throws {
    let fixture = try AgentControlFixture(linuxSlots: 1)
    let control = fixture.control, quotaSynced = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in }, applyCPUQuota: { _, _ in quotaSynced.withLock { $0 = true } }))

    try #require(chmod(fixture.temp.url.path, 0o500) == 0)
    #expect(throws: POSIXError.self) { try fixture.meetingMode(enabled: true, cpus: 2, duration: 1800) }
    try #require(chmod(fixture.temp.url.path, 0o700) == 0)

    let snapshot = control.snapshot
    #expect(snapshot.meetingMode == false && snapshot.meetingModeUntil == nil && !quotaSynced.withLock { $0 })
    let worker = try #require(snapshot.workers.first)
    #expect(worker.finishingForMeeting == nil)
}

@Test
func meetingModePostRenameSyncFailureCommitsLiveStateQuotasAndNotification() throws {
    let notification = "dev.yieldd.test.meeting-sync." + UUID().uuidString
    let fixture = try AgentControlFixture(now: Date(), synchronizePauseDirectory: { _ in throw POSIXError(.EIO) },
        notificationName: notification, linuxSlots: 1)
    let control = fixture.control, appliedCPUs = Mutex<Int?>(nil), quotaApplied = DispatchSemaphore(value: 0)
    try #require(control.beginAssignment(worker: "linux-0", offer: testOffer()))
    control.sleepCoordinator.register(worker: "linux-0", handler: .init(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, resolve in
            appliedCPUs.withLock { $0 = resolve() }
            quotaApplied.signal()
        }))
    let notified = DispatchSemaphore(value: 0)
    var token: Int32 = 0
    try #require(notify_register_dispatch(notification, &token, .global()) { _ in notified.signal() } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    #expect(throws: POSIXError(.EIO)) { try fixture.meetingMode(enabled: true, cpus: 2, duration: 0.2) }
    #expect(notified.wait(timeout: .now() + 2) == .success && quotaApplied.wait(timeout: .now() + 2) == .success)
    #expect(appliedCPUs.withLock { $0 } == 2)
    let snapshot = control.snapshot
    let reopened = ConnectedAgentControl(directory: fixture.temp.url, currentDate: { fixture.now.withLock { $0 } },
                                        notificationName: nil).snapshot
    #expect(snapshot.meetingMode == true && reopened.meetingMode == true)
    #expect(snapshot.meetingModeCPUs == 2 && reopened.meetingModeCPUs == 2)
    #expect(snapshot.meetingModeUntil != nil && reopened.meetingModeUntil == snapshot.meetingModeUntil)
    let worker = try #require(snapshot.workers.first)
    #expect(worker.finishingForMeeting == true)

    fixture.advance(1)
    #expect(quotaApplied.wait(timeout: .now() + 3) == .success)
    #expect(appliedCPUs.withLock { $0 } == AppleContainerBackend.virtualCPUs)
    #expect(control.snapshot.meetingMode == false)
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
