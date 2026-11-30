import AppKit
import Foundation
import Testing
import Synchronization
import notify
@testable import Yieldd

@Test
func powerSourceReadsOnlyOnStartupAndPowerChanges() async throws {
    let notification = "dev.yieldd.test.power." + UUID().uuidString
    let reads = Mutex(0)
    let source = AgentPowerSource(notifications: [notification], refreshTTL: nil) {
        testPowerStatus(onBattery: reads.withLock { $0 += 1; return $0 > 1 })
    }
    for _ in 0..<100 { #expect(source.status().source != .battery) }
    #expect(reads.withLock { $0 } == 1)
    try #require(notify_post(notification) == NOTIFY_STATUS_OK)
    let deadline = ContinuousClock.now + .seconds(2)
    while source.status().source != .battery && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(source.status().source == .battery)
    #expect(reads.withLock { $0 } == 2)
}

@Test
func willSleepCanFinishWhileAnotherThreadHoldsThePolicyLock() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let blockNext = Mutex(false)
    let inPolicy = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let slept = DispatchSemaphore(value: 0)
    let control = ConnectedAgentControl(directory: fixture.directory, currentDate: {
        let block = blockNext.withLock { value in defer { value = false }; return value }
        if block {
            inPolicy.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        return Date()
    }, notificationName: nil)
    blockNext.withLock { $0 = true }
    DispatchQueue.global().async { control.recordError("test") }
    defer { release.signal() }
    try #require(inPolicy.wait(timeout: .now() + 2) == .success)
    DispatchQueue.global().async {
        control.sleepCoordinator.handleSystemWillSleep()
        slept.signal()
    }
    #expect(slept.wait(timeout: .now() + 1) == .success)
}

@Test
func batteryPolicyGatesNewAssignmentsAndPreservesManualPause() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let battery = Mutex(false)
    let control = ConnectedAgentControl(directory: fixture.directory, powerStatus: { testPowerStatus(onBattery: battery.withLock { $0 }) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.markReady()
    #expect(control.beginAssignment(worker: "macos-0", offer: controlOffer(.macOS, slot: 0)))
    #expect(try control.request("pause-on-battery").pauseOnBattery == true)
    battery.withLock { $0 = true }
    #expect(!control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    #expect(control.snapshot.activeAssignments == 1)
    #expect(control.snapshot.pausedByBattery == true)
    let relaunched = ConnectedAgentControl(directory: fixture.directory, powerStatus: { testPowerStatus(onBattery: true) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    #expect(relaunched.isPaused)
    _ = try control.request("pause")
    battery.withLock { $0 = false }
    #expect(control.isPaused)
    #expect(try !control.request("resume").paused)
    battery.withLock { $0 = true }
    #expect(try !control.request("allow-on-battery").paused)
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
}

@MainActor @Test
func companionCanPauseManuallyWhileBatteryPolicyIsActive() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let battery = Mutex(true)
    let control = ConnectedAgentControl(directory: fixture.directory, powerStatus: { testPowerStatus(onBattery: battery.withLock { $0 }) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    _ = try control.request("pause-on-battery")
    let model = CompanionModel { try control.request($0) }
    await model.update()
    let delegate = CompanionDelegate(model: model)
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    let item = try #require(menu.item(withTitle: "Pause New Jobs"))
    #expect(menu.item(withTitle: "Allow New Jobs on Battery") != nil)
    let action = try #require(item.action)
    #expect(NSApplication.shared.sendAction(action, to: item.target, from: item))
    let deadline = ContinuousClock.now + .seconds(2)
    while model.snapshot?.manuallyPaused != true && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    battery.withLock { $0 = false }
    #expect(control.isPaused)
    #expect(try !control.request("resume").paused)
}

@Test
func oldAgentSnapshotsOmitBatteryPreferences() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let data = try JSONEncoder().encode(fixture.control.snapshot)
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    for field in ["pauseOnBattery", "pausedByBattery", "manuallyPaused"] { json.removeValue(forKey: field) }
    let decoded = try JSONDecoder().decode(AgentControlSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.pauseOnBattery == nil && decoded.pausedByBattery == nil && decoded.manuallyPaused == nil)
}

@Test
func batteryPreferenceFollowsMarkerAfterDirectorySyncFailure() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
    let control = ConnectedAgentControl(directory: alias, powerStatus: { testPowerStatus(onBattery: true) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    for (command, expected) in [("pause-on-battery", true), ("allow-on-battery", false)] {
        // The marker operation succeeds through the alias. Directory sync rejects a symlink.
        #expect(throws: POSIXError.self) { try control.request(command) }
        #expect(control.isPaused == expected)
        #expect(ConnectedAgentControl(directory: fixture.directory, powerStatus: { testPowerStatus(onBattery: true) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil).isPaused == expected)
        let restarted = ConnectedAgentControl(directory: alias, powerStatus: { testPowerStatus(onBattery: true) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
        #expect(throws: POSIXError.self) { try restarted.request(command) }
        #expect(throws: POSIXError.self) { try control.request(command) }
    }
}

@MainActor @Test
func companionPauseCanFinishBeforeAnOlderStatusReply() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let started = Mutex(false)
    let release = DispatchSemaphore(value: 0)
    let timedOut = Mutex(false)
    let model = CompanionModel { command in
        let result = try fixture.control.request(command)
        if command == "status" {
            started.withLock { $0 = true }
            guard release.wait(timeout: .now() + 2) == .success else {
                timedOut.withLock { $0 = true }
                throw AgentControlError.unavailable
            }
        }
        return result
    }
    let status = Task { await model.update() }
    let deadline = ContinuousClock.now + .seconds(2)
    while !started.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
    try #require(started.withLock { $0 })
    #expect(await model.update() == nil)
    #expect(await model.update("pause") == nil)
    #expect(model.snapshot?.manuallyPaused == true)
    release.signal()
    #expect(await status.value == nil)
    #expect(!timedOut.withLock { $0 })
    #expect(model.snapshot?.manuallyPaused == true && model.error == nil)
}

@MainActor @Test
func openCompanionMenuReplacesOfflineActionsWhenTheAgentRecovers() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let available = Mutex(false)
    let model = CompanionModel { command in
        guard available.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try fixture.control.request(command)
    }
    await model.update()
    let delegate = CompanionDelegate(model: model)
    let menu = NSMenu()
    delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Check Again") != nil)
    available.withLock { $0 = true }
    delegate.menuWillOpen(menu)
    let deadline = ContinuousClock.now + .seconds(2)
    while menu.item(withTitle: "Pause New Jobs") == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(menu.item(withTitle: "Pause New Jobs") != nil)
    #expect(menu.item(withTitle: "Check Again") == nil)
    delegate.menuDidClose(menu)
}

@MainActor @Test
func companionPreservesExplicitRejectionsAcrossSuccessfulPolls() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let model = CompanionModel { command in
        if command == "pause-on-battery" { throw AgentControlError.rejected("Could not save the battery preference.") }
        return try fixture.control.request(command)
    }
    #expect(await model.update("pause-on-battery") != nil)
    #expect(await model.update() == nil)
    #expect(model.error == "Could not save the battery preference.")
    model.dismissRejection()
    #expect(model.error == nil)
}

@MainActor @Test
func companionClearsLostReplyErrorWhenItReadsTheCommittedPause() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let model = CompanionModel { command in
        let snapshot = try fixture.control.request(command)
        if command == "pause" { throw AgentControlError.unavailable }
        return snapshot
    }
    await model.update()
    await model.update("pause")
    #expect(model.error != nil)
    await model.update()
    #expect(model.error == nil)
    #expect(model.snapshot?.manuallyPaused == true)
}

@Test
func connectedPauseSerializesAdmissionAndDrainsOnlyAfterCleanup() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let control = fixture.control
    #expect(!control.snapshot.ready)
    _ = try control.request("pause")
    #expect(!control.snapshot.drained)
    control.markReady()
    #expect(control.snapshot.drained)
    _ = try control.request("resume")
    #expect(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    #expect(try !control.request("pause").drained)
    #expect(!control.beginAssignment(worker: "linux-1", offer: controlOffer(.linux, slot: 1)))
    #expect(control.snapshot.activeAssignments == 1)
    control.finishAssignment(worker: "linux-0")
    #expect(control.snapshot.drained)
    #expect(ConnectedAgentControl(directory: fixture.directory).snapshot.paused)
    _ = try control.request("resume")
    #expect(!ConnectedAgentControl(directory: fixture.directory).snapshot.paused)
    #expect(throws: AgentControlError.self) { try control.request("discard") }
}

@Test
func connectedControlRoundTripsThroughAnonymousXPC() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let listener = NSXPCListener.anonymous()
    let endpoint = AgentControlEndpoint(control: fixture.control, listener: listener)
    endpoint.start()
    defer { endpoint.stop() }
    fixture.control.markReady()
    let paused = try requestAgentControl("pause", connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
    #expect(paused.paused && paused.drained)
    let resumed = try requestAgentControl("resume", connection: NSXPCConnection(listenerEndpoint: listener.endpoint))
    #expect(!resumed.paused)
}

@Test
func connectedClientDeclinesAnOfferReceivedDuringPauseWithoutAcceptingIt() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    var declined = false
    var released = false
    let offer = try ConnectedOffer(owner: "01234567-89ab-4def-8123-456789abcdef",
        runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef", repository: "owner/repo", platform: "linux", architecture: "arm64")
    #expect(throws: CancellationError.self) {
        try runConnectedClient(checkCancellation: { if declined { throw CancellationError() } }, recover: {},
            acquire: { RunnerMemoryReservation(allocation: .full, bytes: 1) }, release: { _ in released = true },
            poll: { _ = try fixture.control.request("pause"); return offer },
            decline: { _ in declined = true }, run: { _, _, _ in Issue.record("Paused offer must not execute") },
            wait: { _ in }, retrying: { _ in }, paused: { fixture.control.snapshot.paused },
            beginAssignment: { fixture.control.beginAssignment(worker: "linux-0", offer: $0) },
            finishAssignment: { fixture.control.finishAssignment(worker: "linux-0") })
    }
    #expect(declined && released && fixture.control.snapshot.drained)
}

@Test
func cacheServiceRestartFailureRetriesBeforeAdvertisingCapacity() {
    var events: [String] = []
    var attempts = 0
    #expect(throws: CancellationError.self) {
        try runConnectedClient(checkCancellation: {}, recover: { events.append("recover") },
            acquire: { Issue.record("Unexpected reservation"); return nil }, release: { _ in },
            prepareToPoll: {
                attempts += 1
                if attempts == 1 { throw POSIXError(.ENOSPC) }
            }, poll: { events.append("poll"); throw CancellationError() },
            decline: { _ in Issue.record("Unexpected offer") }, run: { _, _, _ in Issue.record("Unexpected job") },
            wait: { delay in #expect(delay == 5); events.append("wait") },
            retrying: { error in #expect((error as? POSIXError)?.code == .ENOSPC); events.append("retry") })
    }
    #expect(attempts == 2)
    #expect(events == ["recover", "retry", "wait", "poll"])
}

@Test(arguments: [false, true])
func connectedDrainWaitsForRetryingCleanupBeforeReleasingAssignment(combined: Bool) throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    var recovering = false
    var recovered = false
    var attempts = 0
    let offer = try ConnectedOffer(owner: "01234567-89ab-4def-8123-456789abcdef",
        runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef", repository: "owner/repo", platform: "linux", architecture: "arm64")
    #expect(throws: CancellationError.self) {
        try runConnectedClient(checkCancellation: { if recovered { throw CancellationError() } }, recover: {
            if recovering {
                #expect(!fixture.control.snapshot.drained)
                attempts += 1
                if attempts == 1 { throw ConnectedRunnerError.transport }
                recovered = true
            }
        }, acquire: { RunnerMemoryReservation(allocation: .full, bytes: 1) }, release: { _ in },
            poll: { offer }, decline: { _ in Issue.record("Unexpected decline") }, run: { _, _, _ in
                _ = try fixture.control.request("pause")
                recovering = true
                if combined {
                    throw RunnerSessionError.operationAndCleanupFailed(operation: ConnectedExecutionError.revoked,
                        cleanup: [.init(step: .githubRunner, error: ConnectedRunnerError.transport)])
                }
                throw ConnectedRunnerError.transport
            }, wait: { _ in }, retrying: { _ in }, paused: { fixture.control.snapshot.paused },
            beginAssignment: { fixture.control.beginAssignment(worker: "linux-0", offer: $0) },
            finishAssignment: { fixture.control.finishAssignment(worker: "linux-0") })
    }
    #expect(attempts == 2)
    #expect(fixture.control.snapshot.drained)
}

@Test(arguments: [false, true])
func drainDetectsResumePauseRaceAndAgentRestart(restart: Bool) throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    #expect(fixture.control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    var current = fixture.control
    #expect(throws: AgentControlError.self) {
        try waitForAgentDrain(request: { try current.request($0) }, wait: {
            if restart {
                current = ConnectedAgentControl(directory: fixture.directory)
                current.markReady()
            } else {
                _ = try current.request("resume")
                _ = try current.request("pause")
                current.finishAssignment(worker: "linux-0")
            }
        })
    }
}

@Test(arguments: [true, false])
func timedPauseInterruptsDrainEvenIfCleanupJustFinished(restoreIndefinitePause: Bool) throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    #expect(fixture.control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    #expect(throws: AgentControlError.self) {
        try waitForAgentDrain(request: fixture.control.request, wait: {
            _ = try fixture.control.request(AgentControlRequest(action: "pause", durationSeconds: 60).encodedCommand())
            if restoreIndefinitePause { _ = try fixture.control.request("pause") }
            fixture.control.finishAssignment(worker: "linux-0")
        })
    }
}

@Test
func timedResumeCommitsEvenWhenPolicyCleanupFails() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let policy = fixture.directory.appendingPathComponent("connected-agent-policy.json")
    let control = fixture.control
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 3600).encodedCommand())
    let stalePolicy = try Data(contentsOf: policy)
    try FileManager.default.removeItem(at: policy)
    try FileManager.default.createDirectory(at: policy, withIntermediateDirectories: false)
    let resumed = try control.request("resume")
    #expect(resumed.manuallyPaused == false && resumed.pausedUntil == nil)
    #expect(resumed.resumeGeneration == paused.resumeGeneration + 1)
    #expect(resumed.lastError != nil)
    try FileManager.default.removeItem(at: policy)
    try writePrivateRunnerFile(stalePolicy, to: policy)
    let restarted = ConnectedAgentControl(directory: fixture.directory).snapshot
    #expect(restarted.manuallyPaused == false && restarted.pausedUntil == nil)
    let reclaimed = try control.request("reclaim")
    #expect(reclaimed.manuallyPaused == true && reclaimed.pausedUntil == nil)
    #expect(ConnectedAgentControl(directory: fixture.directory).snapshot.pausedUntil == nil)
}

@Test
func failedUnlinkPreservesTimedPauseAndRetriesOnMonotonicTime() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let wall = Mutex(Date())
    let elapsed = Mutex<TimeInterval>(0)
    let control = ConnectedAgentControl(directory: fixture.directory,
        currentDate: { wall.withLock { $0 } }, currentMonotonicTime: { elapsed.withLock { $0 } }, notificationName: nil)
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 3600).encodedCommand())
    let expiry = try #require(paused.pausedUntil)
    let marker = fixture.directory.appendingPathComponent("connected-agent.paused")
    try FileManager.default.removeItem(at: marker)
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
    #expect(throws: POSIXError.self) { try control.request("resume") }
    let restarted = ConnectedAgentControl(directory: fixture.directory).snapshot
    #expect(restarted.manuallyPaused == true && restarted.pausedUntil == expiry)

    wall.withLock { $0 = expiry }
    let failed = control.snapshot
    #expect(failed.manuallyPaused == true && failed.lastError != nil && failed.pausedUntil == expiry)
    try FileManager.default.removeItem(at: marker)
    try Data().write(to: marker)
    elapsed.withLock { $0 = 4 }
    for offset in [7200.0, -7200.0] {
        wall.withLock { $0 = expiry.addingTimeInterval(offset) }
        #expect(control.snapshot.manuallyPaused == true)
    }
    elapsed.withLock { $0 = 5 }
    let resumed = control.snapshot
    #expect(resumed.manuallyPaused == false && resumed.pausedUntil == nil)
}

@Test
func timedReclaimStillAbortsAndAutomaticallyExpiresWhenDirectorySyncFails() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let syncCalls = Mutex(0)
    let expiry = DispatchSemaphore(value: 0)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        synchronizePauseDirectory: { directory in
            let call = syncCalls.withLock { count in count += 1; return count }
            // Call 1 syncs the policy file; fail call 2 (marker sync after createMarker).
            if call == 2 { throw POSIXError(.EIO) }
            try synchronizeRunnerState(directory)
            if call >= 3 { expiry.signal() }
        }, notificationName: nil)
    control.markReady()
    let aborted = Mutex<[String]>([])
    for slot in 0..<2 {
        let worker = "linux-" + String(slot)
        try #require(control.beginAssignment(worker: worker, offer: controlOffer(.linux, slot: slot)))
        control.sleepCoordinator.register(worker: worker, handler: AgentSlotControlHandler(
            abort: { reason, _ in
                if reason == .reclaimed { aborted.withLock { $0.append(worker) } }
                return true
            }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    }
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 0.2).encodedCommand()
    #expect(throws: POSIXError(.EIO)) { try control.request(command) }
    #expect(aborted.withLock { $0.sorted() } == ["linux-0", "linux-1"])
    // Reading a snapshot would itself reconcile the expiry. Wait for the timer to unlink and sync.
    #expect(expiry.wait(timeout: .now() + 3) == .success)
    #expect(control.snapshot.manuallyPaused == false)
}

@Test
func reclaimRestoresPauseMarkerAfterFailedResumeSync() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let failSync = Mutex(false)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        synchronizePauseDirectory: { directory in
            if failSync.withLock({ $0 }) { throw POSIXError(.EIO) }
            try synchronizeRunnerState(directory)
        }, notificationName: nil)
    _ = try control.request("pause")
    failSync.withLock { $0 = true }
    #expect(throws: POSIXError(.EIO)) { try control.request("resume") }
    #expect(control.snapshot.manuallyPaused == true)
    failSync.withLock { $0 = false }
    let reclaimed = try control.request("reclaim")
    #expect(reclaimed.manuallyPaused == true)
    #expect(ConnectedAgentControl(directory: fixture.directory).snapshot.manuallyPaused == true)
}

@Test
func timedReclaimPolicyWriteFailureWhileAlreadyPausedDoesNotAbortActiveJob() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.linux(containerURL: fixture.directory)], memory: mem, report: { _, _ in })
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        notificationName: nil)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    let aborted = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in aborted.withLock { $0 = true }; return true },
        severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    _ = try control.request("pause")
    let policy = fixture.directory.appendingPathComponent("connected-agent-policy.json")
    try FileManager.default.createDirectory(at: policy, withIntermediateDirectories: false)
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 1800).encodedCommand()
    #expect(throws: (any Error).self) { try control.request(command) }
    #expect(!aborted.withLock { $0 })
    let snapshot = control.snapshot
    #expect(snapshot.manuallyPaused == true && snapshot.pausedUntil == nil)
    let worker = try #require(snapshot.workers.first { $0.id == "linux-0" })
    #expect(worker.reclaiming == nil)
}

@Test
func plainReclaimPreRenameFailureWithIdenticalTimedPolicyDoesNotAbortActiveJob() throws {
    let fixture = try AgentControlFixture()
    defer {
        _ = Darwin.chmod(fixture.directory.path, 0o700)
        fixture.remove()
    }
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.linux(containerURL: fixture.directory)], memory: mem, report: { _, _ in })
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        notificationName: nil)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    let aborted = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in aborted.withLock { $0 = true }; return true },
        severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    let paused = try control.request(AgentControlRequest(action: "pause", durationSeconds: 1800).encodedCommand())
    let deadline = try #require(paused.pausedUntil)
    // Make the directory read-only so temp-file creation fails with EACCES before rename,
    // even though the exact same timed policy bytes are already on disk.
    try #require(Darwin.chmod(fixture.directory.path, 0o500) == 0)
    #expect(throws: POSIXError.self) { try control.request("reclaim") }
    try #require(Darwin.chmod(fixture.directory.path, 0o700) == 0)
    #expect(!aborted.withLock { $0 })
    let snapshot = control.snapshot
    #expect(snapshot.manuallyPaused == true && snapshot.pausedUntil == deadline)
    let worker = try #require(snapshot.workers.first { $0.id == "linux-0" })
    #expect(worker.reclaiming == nil)
}

@Test
func timedReclaimSyncFailureWhileAlreadyPausedStillAbortsAndNotifies() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let notification = "dev.yieldd.test.reclaim-sync." + UUID().uuidString
    let notified = DispatchSemaphore(value: 0)
    var token: Int32 = 0
    try #require(notify_register_dispatch(notification, &token, DispatchQueue.global()) { _ in
        notified.signal()
    } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.linux(containerURL: fixture.directory)], memory: mem, report: { _, _ in })
    let failSync = Mutex(false)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        synchronizePauseDirectory: { directory in
            if failSync.withLock({ $0 }) { throw POSIXError(.EIO) }
            try synchronizeRunnerState(directory)
        }, notificationName: notification)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    let aborted = Mutex(false)
    try #require(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { reason, _ in
            if reason == .reclaimed { aborted.withLock { $0 = true } }
            return true
        }, severNetwork: { _ in }, applyCPUQuota: { _, _ in }))
    _ = try control.request("pause")
    try #require(notified.wait(timeout: .now() + 2) == .success)
    while notified.wait(timeout: .now()) == .success {}

    failSync.withLock { $0 = true }
    let command = try AgentControlRequest(action: "reclaim", durationSeconds: 1800).encodedCommand()
    #expect(throws: POSIXError(.EIO)) { try control.request(command) }
    #expect(aborted.withLock { $0 })
    #expect(notified.wait(timeout: .now() + 2) == .success)
    let snapshot = control.snapshot
    let reopened = ConnectedAgentControl(directory: fixture.directory).snapshot
    #expect(snapshot.pausedUntil != nil && reopened.pausedUntil == snapshot.pausedUntil)
    let worker = try #require(snapshot.workers.first { $0.id == "linux-0" })
    #expect(worker.reclaiming == true)
}

@Test
func meetingModePreRenameFailureLeavesLiveStateUntouched() throws {
    let fixture = try AgentControlFixture()
    defer {
        _ = Darwin.chmod(fixture.directory.path, 0o700)
        fixture.remove()
    }
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.linux(containerURL: fixture.directory)], memory: mem, report: { _, _ in })
    let quotaSynced = Mutex(false)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        notificationName: nil)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    try #require(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, _ in quotaSynced.withLock { $0 = true } }))

    try #require(Darwin.chmod(fixture.directory.path, 0o500) == 0)
    let command = try AgentControlRequest(action: "meeting-mode", durationSeconds: 1800, enabled: true, cpus: 2).encodedCommand()
    #expect(throws: POSIXError.self) { try control.request(command) }
    try #require(Darwin.chmod(fixture.directory.path, 0o700) == 0)

    let snapshot = control.snapshot
    #expect(snapshot.meetingMode == false)
    #expect(snapshot.meetingModeUntil == nil)
    #expect(!quotaSynced.withLock { $0 })
    let worker = try #require(snapshot.workers.first { $0.id == "linux-0" })
    #expect(worker.finishingForMeeting == nil)
}

@Test
func meetingModePostRenameSyncFailureCommitsLiveStateQuotasAndNotification() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let notification = "dev.yieldd.test.meeting-sync." + UUID().uuidString
    let notified = DispatchSemaphore(value: 0)
    var token: Int32 = 0
    try #require(notify_register_dispatch(notification, &token, DispatchQueue.global()) { _ in
        notified.signal()
    } == NOTIFY_STATUS_OK)
    defer { notify_cancel(token) }

    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.linux(containerURL: fixture.directory)], memory: mem, report: { _, _ in })
    let quotaApplied = DispatchSemaphore(value: 0)
    let appliedCPUs = Mutex<Int?>(nil)
    let failSync = Mutex(true)
    let control = ConnectedAgentControl(directory: fixture.directory,
        powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false },
        synchronizePauseDirectory: { directory in
            if failSync.withLock({ $0 }) { throw POSIXError(.EIO) }
            try synchronizeRunnerState(directory)
        }, notificationName: notification)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    try #require(control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    control.sleepCoordinator.register(worker: "linux-0", handler: AgentSlotControlHandler(
        abort: { _, _ in true }, severNetwork: { _ in },
        applyCPUQuota: { _, resolve in
            appliedCPUs.withLock { $0 = resolve() }
            quotaApplied.signal()
        }))
    while notified.wait(timeout: .now()) == .success {}

    let command = try AgentControlRequest(action: "meeting-mode", durationSeconds: 1800, enabled: true, cpus: 2).encodedCommand()
    #expect(throws: POSIXError(.EIO)) { try control.request(command) }
    #expect(notified.wait(timeout: .now() + 2) == .success)
    #expect(quotaApplied.wait(timeout: .now() + 2) == .success)
    #expect(appliedCPUs.withLock { $0 } == 2)

    let snapshot = control.snapshot
    let reopened = ConnectedAgentControl(directory: fixture.directory).snapshot
    #expect(snapshot.meetingMode == true && reopened.meetingMode == true)
    #expect(snapshot.meetingModeCPUs == 2 && reopened.meetingModeCPUs == 2)
    #expect(snapshot.meetingModeUntil != nil && reopened.meetingModeUntil == snapshot.meetingModeUntil)
    let worker = try #require(snapshot.workers.first { $0.id == "linux-0" })
    #expect(worker.finishingForMeeting == true)
}

@Test
func connectedControlRejectsMissingInstallationAndKeepsUnexpectedPauseMarkersSafe() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    #expect(throws: AgentControlError.self) { try requireInstalledConnectedAgent(in: fixture.directory) }
    let marker = fixture.directory.appendingPathComponent("connected-agent.paused")
    try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: fixture.directory.appendingPathComponent("missing"))
    _ = try fixture.control.request("pause")
    #expect(ConnectedAgentControl(directory: fixture.directory).snapshot.paused)
    _ = try fixture.control.request("resume")
    #expect(!ConnectedAgentControl(directory: fixture.directory).snapshot.paused)
}

@Test
func connectedDrainCompletesAfterASuccessfulAssignmentAndCleanup() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    let offer = try ConnectedOffer(owner: "01234567-89ab-4def-8123-456789abcdef",
        runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef", repository: "owner/repo", platform: "linux", architecture: "arm64")
    var finished = false
    #expect(throws: CancellationError.self) {
        try runConnectedClient(checkCancellation: { if finished { throw CancellationError() } }, recover: {},
            acquire: { RunnerMemoryReservation(allocation: .full, bytes: 1) }, release: { _ in },
            poll: { offer }, decline: { _ in Issue.record("Unexpected decline") }, run: { _, _, release in
                _ = try fixture.control.request("pause")
                #expect(!fixture.control.snapshot.drained)
                release()
                #expect(!fixture.control.snapshot.drained)
            }, wait: { _ in }, retrying: { _ in }, paused: { fixture.control.snapshot.paused },
            beginAssignment: { fixture.control.beginAssignment(worker: "linux-0", offer: $0) }, finishAssignment: {
                if fixture.control.snapshot.activeAssignments > 0 { finished = true }
                fixture.control.finishAssignment(worker: "linux-0")
            })
    }
    #expect(fixture.control.snapshot.drained)
}

private struct AgentControlFixture {
    let directory: URL
    let control: ConnectedAgentControl
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-control-\(UUID().uuidString)")
        _ = try RunnerLeaseStore(directory: directory)
        control = ConnectedAgentControl(directory: directory)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor @Test
func companionControlsTheAgentOverXPCAndRecoversFromLostContact() async throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    fixture.control.markReady()
    let listener = NSXPCListener.anonymous()
    let control = AgentControlEndpoint(control: fixture.control, listener: listener)
    control.start()
    defer { control.stop() }
    let endpoint = listener.endpoint
    let available = Mutex(false)
    let model = CompanionModel { command in
        guard available.withLock({ $0 }) else { throw AgentControlError.unavailable }
        return try requestAgentControl(command, connection: NSXPCConnection(listenerEndpoint: endpoint))
    }
    await model.update()
    #expect(model.snapshot == nil && model.error != nil)
    #expect(model.idleRefreshInterval == .seconds(60))
    available.withLock { $0 = true }
    await model.update()
    #expect(model.snapshot?.ready == true && model.error == nil)
    #expect(model.idleRefreshInterval == .seconds(30))
    #expect(fixture.control.beginAssignment(worker: "linux-0", offer: controlOffer(.linux, slot: 0)))
    await model.update()
    #expect(model.idleRefreshInterval == .seconds(5))
    fixture.control.finishAssignment(worker: "linux-0")
    await model.update("pause")
    #expect(fixture.control.isPaused)
    #expect(model.admission == "New jobs paused")
    await model.update("resume")
    #expect(!fixture.control.isPaused)
    await model.update("pause-on-battery")
    #expect(model.snapshot?.pauseOnBattery == true)
}

@Test
func quarantineSummaryPreservesHealthySiblingAvailability() throws {
    let fixture = try AgentControlFixture()
    defer { fixture.remove() }
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024, readMemoryPressure: { .normal })
    let workers = connectedWorkers(backends: [.unavailable(.macOS, reason: "template missing"), .linux(containerURL: fixture.directory)],
        memory: mem, report: { _, _ in })
    let control = ConnectedAgentControl(directory: fixture.directory, powerStatus: { testPowerStatus(onBattery: false) }, thermalState: { .nominal }, isDarkWake: { false }, notificationName: nil)
    control.configure(workers: workers, memory: mem)
    control.markReady()
    let mac = try #require(workers.first { $0.backend.platform == .macOS })
    control.recordSlotFault("template missing", worker: mac.id)
    #expect(control.snapshot.admissionSummary == "Accepting new jobs")
    for worker in workers where worker.backend.platform == .linux {
        control.recordSlotFault("guest protocol incompatible", worker: worker.id)
    }
    #expect(control.snapshot.ready)
    #expect(control.snapshot.admissionSummary == "No eligible workers available")
}

func controlOffer(_ platform: RunnerPlatform, slot: Int) -> ConnectedOffer {
    try! ConnectedOffer(owner: "01234567-89ab-4def-8123-456789abcdef",
        runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef", repository: "owner/repo",
        platform: platform.rawValue.lowercased(), architecture: "arm64", slot: slot)
}

func testPowerStatus(onBattery: Bool) -> HostPowerStatus {
    HostPowerStatus(source: onBattery ? .battery : .ac, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false)
}
