import ArgumentParser
import Foundation
import Synchronization
import Testing
@testable import Yieldd

private let connectedOffer = testOffer(.linux)

@Test(arguments: [60.0, 75.0])
func slowAcceptanceExpiresBeforeRunnerCreation(_ latency: TimeInterval) throws {
    let fixture = try ConnectedFixture()
    let backend = ConnectedBackend()
    var now: TimeInterval = 100
    var acknowledged = false
    var renewals = 0
    var failure: ConnectedExecutionError?
    let runner = fixture.runner(backend: backend, accept: { _ in
        now += latency
        return try testJIT()
    }, complete: { _ in acknowledged = true }, renew: { _, _ in
        renewals += 1
        return true
    }, currentTime: { now })
    runner.preStartFailed = { failure = $0 as? ConnectedExecutionError }
    try runner.run(connectedOffer, memory: .constrained)
    #expect(failure == .expired)
    #expect(renewals == 0 && backend.creates == 0)
    #expect(acknowledged)
    #expect(try fixture.store.load() == nil)
}

@Test(arguments: [false, true])
func slowAcceptanceLeavesRemainingGraceForRenewal(online: Bool) throws {
    let fixture = try ConnectedFixture(), backend = ConnectedBackend()
    var now: TimeInterval = 0, renewals = 0
    var failure: ConnectedExecutionError?
    let runner = fixture.runner(backend: backend, accept: { _ in now = 50; return try testJIT() }, complete: { _ in },
        renew: { _, _ in renewals += 1; if !online { throw ConnectedRunnerError.transport }; return true },
        currentTime: { now })
    runner.preStartFailed = { failure = $0 as? ConnectedExecutionError }
    backend.onOperation = { now = 60 }
    try runner.run(connectedOffer, memory: .constrained)
    #expect(renewals == 1 && backend.creates == 1 && backend.destroyed)
    #expect(failure == (online ? nil : .expired))
    #expect((backend.statusPolls == 1) == online)
}

@Test(arguments: [false, true])
func connectedRunnerDestroysGuestAfterOfflineGraceDespiteGuestStatus(started: Bool) throws {
    let f = try ConnectedFixture()
    let backend = ConnectedBackend()
    backend.statuses = ["{\"phase\":\"listening\",\"jobStarted\":\(started)}", #"{"phase":"exited","jobStarted":true,"exitStatus":0}"#]
    var now: TimeInterval = 0, acknowledged = false, stopped = false
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in acknowledged = true },
                          wait: { _ in now += 300 }, renew: { _, _ in throw ConnectedRunnerError.transport }, currentTime: { now })
    runner.stateChanged = { if case .executionStopped = $0 { stopped = true } }
    try runner.run(connectedOffer, memory: .constrained)
    try #expect(backend.statuses.count == 1 && stopped && now == 300 && backend.destroyed && acknowledged && (f.store.load() == nil))
}

@Test(arguments: ["success", "accept", "run", "cancel", "destroy", "acknowledge"])
func connectedRunnerHoldsSleepAssertionThroughCleanup(_ stage: String) throws {
    let f = try ConnectedFixture()
    let id = RunnerID(value: "yieldd-bootstrap-\(UUID().uuidString.lowercased())")
    let offer = testOffer(.linux, runner: id.value)
    let backend = ConnectedBackend(failure: stage == "run" ? .run : stage == "destroy" ? .destroy : nil)
    backend.onOperation = { try expectRunnerPreventsIdleSleep(id) }
    let runner = f.runner(backend: backend,
        accept: { _ in try expectRunnerPreventsIdleSleep(id); if stage == "accept" { throw TestFailure.runnerJob }; return try testJIT(runner: id.value) },
        complete: { _ in try expectRunnerPreventsIdleSleep(id); if stage == "acknowledge" { throw TestFailure.githubCleanup } },
        check: { try expectRunnerPreventsIdleSleep(id); if stage == "cancel" { throw CancellationError() } })
    #expect(try runnerSleepAssertions(id).isEmpty)
    var preStartFailures = 0
    runner.preStartFailed = { _ in preStartFailures += 1 }
    switch stage {
    case "success": try runner.run(offer, memory: .constrained)
    case "cancel": #expect(throws: CancellationError.self) { try runner.run(offer, memory: .constrained) }
    case "destroy": #expect(throws: TestFailure.machineCleanup) { try runner.run(offer, memory: .constrained) }
    case "acknowledge": #expect(throws: TestFailure.githubCleanup) { try runner.run(offer, memory: .constrained) }
    default: #expect(throws: TestFailure.runnerJob) { try runner.run(offer, memory: .constrained) }
    }
    if ["destroy", "acknowledge", "success"].contains(stage) { #expect(preStartFailures == 0) }
    #expect(try runnerSleepAssertions(id).isEmpty)
}

@Test
func connectedRunnerRevocationAndCancellationCleanupErrors() throws {
    let f = try ConnectedFixture()
    let backend = ConnectedBackend(failure: .destroy)
    var now: TimeInterval = 0, releases = 0
    backend.statuses = [#"{"phase":"listening","jobStarted":true}"#]
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() },
        complete: { _ in Issue.record("Destruction must precede acknowledgement") },
        wait: { _ in now += 30 }, renew: { _, _ in now == 0 }, currentTime: { now })
    do {
        try runner.run(connectedOffer, memory: .full, releaseCapacity: { releases += 1 })
        Issue.record("Expected destruction failure")
    } catch let RunnerSessionError.operationAndCleanupFailed(op, cleanup) {
        #expect(op as? ConnectedExecutionError == .revoked && cleanup.count == 1 && cleanup.first?.step == .machine && cleanup.first?.error as? TestFailure == .machineCleanup)
    }
    try #expect(releases == 0 && backend.creates == 1 && (f.store.load() != nil))

    let f2 = try ConnectedFixture()
    let runner2 = f2.runner(backend: ConnectedBackend(failure: .destroy), accept: { _ in "" },
                            complete: { _ in throw TestFailure.githubCleanup }, check: { throw CancellationError() })
    do {
        try runner2.run(connectedOffer, memory: .full)
        Issue.record("Expected operation and cleanup errors")
    } catch let RunnerSessionError.operationAndCleanupFailed(op, cleanup) {
        #expect(op is CancellationError && cleanup.map(\.step) == [.githubRunner] && cleanup.first?.error as? TestFailure == .githubCleanup)
    }
    #expect(try f2.store.load() != nil)
}

@Test(arguments: [false, true])
func connectedRecoveryReleasesSleepAssertionAfterDestruction(_ fail: Bool) throws {
    let f = try ConnectedFixture()
    let id = RunnerID(value: "yieldd-bootstrap-\(UUID().uuidString.lowercased())")
    let offer = testOffer(.linux, runner: id.value)
    try f.store.save(ConnectedLease(server: "https://example.com/", deviceID: testOwnerUUID, offer: offer))
    let backend = ConnectedBackend(failure: fail ? .destroy : nil)
    backend.onOperation = { try expectRunnerPreventsIdleSleep(id) }
    let runner = f.runner(backend: backend, accept: { _ in throw TestFailure.unexpectedBackendCall },
                          complete: { _ in try expectRunnerPreventsIdleSleep(id) })
    if fail { #expect(throws: TestFailure.machineCleanup) { try runner.recover() } } else { try runner.recover() }
    #expect(try runnerSleepAssertions(id).isEmpty)
}

@Test
func connectedJITAndCLIValidation() throws {
    try validateConnectedJIT(testJIT(), runner: connectedOffer.runner)
    try validateConnectedJIT(testJIT(settings: ["agentName": connectedOffer.runner, "workFolder": "_work", "ephemeral": true]), runner: connectedOffer.runner)
    for fields: [String: Any] in [
        ["AgentName": "other", "WorkFolder": "_work", "Ephemeral": "True"],
        ["AgentName": connectedOffer.runner, "WorkFolder": "../escape", "Ephemeral": "True"],
        ["AgentName": connectedOffer.runner, "WorkFolder": "_work", "Ephemeral": 1],
        ["AgentName": connectedOffer.runner, "agentName": "other", "WorkFolder": "_work", "Ephemeral": "True"],
    ] { #expect(throws: ConnectedRunnerError.invalidJIT) { try validateConnectedJIT(testJIT(settings: fields), runner: connectedOffer.runner) } }
    for bad in ["not-base64", String(repeating: "x", count: 1_024 * 1_024 + 1), "e30="] {
        #expect(throws: ConnectedRunnerError.invalidJIT) { try validateConnectedJIT(bad, runner: connectedOffer.runner) }
    }
    for input in [".env", ".path", ".runner_migrated", "../outside", "invalid-encoding", "missing-credentials"] {
        var files = try JSONDecoder().decode([String: String].self, from: try #require(Data(base64Encoded: testJIT())))
        if input == "missing-credentials" { files.removeValue(forKey: ".credentials") }
        else if input == "invalid-encoding" { files[".credentials"] = "not-base64" }
        else { files[input] = Data("untrusted".utf8).base64EncodedString() }
        #expect(throws: ConnectedRunnerError.invalidJIT) { try validateConnectedJIT(try JSONEncoder().encode(files).base64EncodedString(), runner: connectedOffer.runner) }
    }
    for unsafe in ["http://example.com", "https://user:pass@example.com", "https://example.com/path", "https://example.com?token=x", "https://example.com#x", "file:///tmp/test"] {
        #expect(throws: ConnectedRunnerError.invalidServer) { try ConnectedHTTPClient.serverURL(unsafe) }
    }
    for canonical in ["HTTPS://EXAMPLE.com", "https://example.com:443", "https://example.com/"] {
        #expect(try ConnectedHTTPClient.serverURL(canonical).absoluteString == "https://example.com/")
    }
    _ = try ConnectedHTTPClient.serverURL("http://127.0.0.1:8787")
    let base = ["--server", "https://example.com", "--device-id", testOwnerUUID]
    var cmd = try ConnectCommand.parse(base)
    try cmd.validate()
    cmd.deviceID = "other"; #expect(throws: ValidationError.self) { try cmd.validate() }
    var badServer = try ConnectCommand.parse(base); badServer.server = "http://example.com"
    #expect(throws: ValidationError.self) { try badServer.validate() }
    #expect(throws: ConnectedRunnerError.invalidToken) { try ConnectedHTTPClient.validateToken("too-short") }
    #expect(try ConnectCommand.parse(base).platforms == [.linux])
    #expect(try ConnectCommand.parse(base + ["--platform", "macos", "--macos-template", "/VM.bundle"]).platforms == [.macOS])
    #expect(try ConnectCommand.parse(base + ["--platform", "linux", "--platform", "macos", "--macos-template", "/VM.bundle"]).platforms == [.linux, .macOS])
    for (args, message) in [
        (["--platform", "macos"], "--platform macos and --macos-template must be supplied together."),
        (["--macos-template", "/VM.bundle"], "--platform macos and --macos-template must be supplied together."),
        (["--platform", "macos", "--macos-template", "relative.bundle"], "--macos-template must be an absolute path."),
        (["--platform", "linux", "--platform", "linux"], "Specify each platform only once."),
    ] {
        do { _ = try ConnectCommand.parse(base + args); Issue.record("Expected failure") }
        catch { #expect(ConnectCommand.message(for: error) == message) }
    }
    var offerFields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(connectedOffer)) as? [String: Any])
    offerFields["architecture"] = "x64"
    #expect(throws: ConnectedRunnerError.invalidOffer) {
        try JSONDecoder().decode(ConnectedOffer.self, from: JSONSerialization.data(withJSONObject: offerFields))
    }
    for slot in [-1, 16] {
        #expect(throws: ConnectedRunnerError.invalidOffer) {
            try ConnectedOffer(owner: testOwnerUUID, runner: testRunnerName, repository: "owner/repo", platform: "linux", architecture: "arm64", slot: slot)
        }
    }
}

@Test
func connectedJournalAtomicityPermissionsAndVersionCompatibility() throws {
    let f = try ConnectedFixture()
    let lease = ConnectedLease(server: "https://example.com/", deviceID: testOwnerUUID, offer: connectedOffer)
    var store = f.store; let publish = store.publish; var published = false
    store.publish = { src, dst in
        try #expect(permissions(of: src) == 0o600 && (JSONDecoder().decode(ConnectedLease.self, from: Data(contentsOf: src)) == lease) && (f.store.load() == nil))
        try publish(src, dst)
        #expect(try f.store.load() == lease); published = true; throw TestFailure.runnerJob
    }
    #expect(throws: TestFailure.runnerJob) { try store.save(lease) }
    try #expect(published && (f.store.load() == lease) && (FileManager.default.contentsOfDirectory(atPath: f.directory.path) == ["connected-runner.json"]))

    // Failed publication preserves previous lease
    let prev = ConnectedLease(server: "https://old.example.com/", deviceID: testOwnerUUID, offer: connectedOffer)
    let next = ConnectedLease(server: "https://new.example.com/", deviceID: testOwnerUUID, offer: connectedOffer)
    try f.store.save(prev)
    store.publish = { _, _ in throw TestFailure.runnerJob }
    #expect(throws: TestFailure.runnerJob) { try store.save(next) }
    try #expect(f.store.load() == prev && (FileManager.default.contentsOfDirectory(atPath: f.directory.path) == ["connected-runner.json"]))
    try f.store.save(next); #expect(try f.store.load() == next)

    // Old journal without worker slot requires previous version recovery
    var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.store.file)) as? [String: Any])
    var offer = try #require(json["offer"] as? [String: Any]); offer.removeValue(forKey: "slot"); json["offer"] = offer
    let old = try JSONSerialization.data(withJSONObject: json); try old.write(to: f.store.file)
    #expect(throws: ConnectedRunnerError.previousVersionState) { try f.store.load() }
    try #expect(Data(contentsOf: f.store.file) == old && ConnectedRunnerStore.hasRecovery(in: f.directory))
}

@Test
func connectedRunnerLifecyclePersistenceAndCapacityReporting() throws {
    let f = try ConnectedFixture(), backend = ConnectedBackend()
    var acknowledged = false, released = false, reported = false
    let runner = f.runner(backend: backend, accept: { offer in #expect(try f.store.load()?.offer == offer); return try testJIT() },
        complete: { _ throws in try #expect(backend.destroyed && (f.store.load() != nil)); acknowledged = true })
    runner.stateChanged = { if $0 == .capacityReleased(RunnerID(value: connectedOffer.runner)) { #expect(released); reported = true } }
    try runner.run(connectedOffer, memory: .constrained, releaseCapacity: { released = true })
    try #expect(acknowledged && reported && (f.store.load() == nil) && backend.configuration == ["yieldd-configure-runner", "--jit"])
    let delivered = try #require(backend.payload.flatMap { String(data: $0, encoding: .utf8) })
    try validateConnectedJIT(String(delivered.dropLast()), runner: connectedOffer.runner)

    // Failed journal publication releases capacity without creating guest
    let f2 = try ConnectedFixture(), b2 = ConnectedBackend()
    var s2 = f2.store; s2.publish = { _, _ in throw TestFailure.runnerJob }
    let r2 = ConnectedRunner(backend: b2, store: s2, server: "https://example.com/", deviceID: testOwnerUUID,
        accept: { _ in throw TestFailure.unexpectedBackendCall }, complete: { _ in Issue.record("Unexpected complete") },
        authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}), wait: { _ in })
    var rel2 = 0
    #expect(throws: TestFailure.runnerJob) { try r2.run(connectedOffer, memory: .full, releaseCapacity: { rel2 += 1 }) }
    #expect(rel2 == 1 && b2.creates == 0)
}

@Test(arguments: ["accept", "configure", "run", "cancel"])
func connectedRunnerCleansUpBeforePropagatingFailure(_ stage: String) throws {
    let f = try ConnectedFixture()
    let backend = ConnectedBackend(failure: stage == "configure" ? .configure : stage == "run" ? .run : nil)
    var acknowledged = false, releases = 0
    let runner = f.runner(backend: backend,
        accept: { _ in if stage == "accept" { throw TestFailure.runnerJob }; return try testJIT() },
        complete: { _ in acknowledged = true }, check: { if stage == "cancel" { throw CancellationError() } })
    if stage == "cancel" { #expect(throws: CancellationError.self) { try runner.run(connectedOffer, memory: .full, releaseCapacity: { releases += 1 }) } }
    else { #expect(throws: TestFailure.runnerJob) { try runner.run(connectedOffer, memory: .full, releaseCapacity: { releases += 1 }) } }
    try #expect(releases == 1 && backend.destroyed == (stage != "accept" && stage != "cancel") && acknowledged && (f.store.load() == nil))
}

@Test(arguments: ConnectedFailureKind.allCases)
func connectedRunnerContainsFailureOnlyAfterJobStartAndConfirmedCleanup(_ kind: ConnectedFailureKind) throws {
    let f = try ConnectedFixture(), backend = ConnectedBackend()
    if kind == .listener { backend.statuses = [#"{"phase":"listening","jobStarted":true}"#, #"{"phase":"exited","jobStarted":true,"exitStatus":1}"#] }
    else { backend.failAfterJobStart(kind.error) }
    var events: [RunnerSessionState] = [], releases = 0
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() },
        complete: { _ throws in try #expect(backend.destroyed && releases == 1 && (f.store.load() != nil)) }, wait: { #expect($0 == 2) })
    runner.stateChanged = { events.append($0) }
    try runner.run(connectedOffer, memory: .full, releaseCapacity: { releases += 1 })
    try #expect(backend.destroyed && releases == 1 && (f.store.load() == nil))
    #expect(events.contains(.executionStopped(RunnerID(value: connectedOffer.runner), reason: describeError(kind.error))))
    #expect(events.last == .cleanupCompleted(RunnerID(value: connectedOffer.runner)))
}

@Test(arguments: ["destroy", "acknowledge", "journal"])
func connectedGuestFailureDoesNotHideCleanupFailure(_ stage: String) throws {
    let f = try ConnectedFixture()
    let backend = ConnectedBackend(failure: stage == "destroy" ? .destroy : nil)
    backend.failAfterJobStart(ConnectedFailureKind.timeout.error)
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in
        if stage == "acknowledge" { throw ConnectedRunnerError.http(403, request: "POST /v1/complete (linux ARM64 slot 0)") }
        if stage == "journal" { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.directory.path) }
    }, wait: { #expect($0 == 2) })
    var releases = 0
    do { try runner.run(connectedOffer, memory: .full, releaseCapacity: { releases += 1 }); Issue.record("Expected failure") }
    catch let RunnerSessionError.operationAndCleanupFailed(op, cleanup) {
        let failure = try #require(op as? ConnectedAssignmentFailure)
        #expect(describeError(failure.underlying) == describeError(ConnectedFailureKind.timeout.error))
        #expect(cleanup.map(\.step) == [stage == "destroy" ? .machine : stage == "acknowledge" ? .githubRunner : .leaseRecord])
    }
    try #expect(releases == (stage == "destroy" ? 0 : 1) && ConnectedRunnerStore.hasRecovery(in: f.directory) && (f.store.load()?.offer == connectedOffer))
}

@Test
func connectedGuestFailureWaitsForAcknowledgementAndDoesNotCancelSibling() throws {
    let f = try ConnectedFixture(), backend = ConnectedBackend()
    backend.failAfterJobStart(ConnectedFailureKind.timeout.error)
    let next = testOffer(.linux, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())")
    var acks = 0, polls = 0, releases = 0, retries = 0
    let runner = f.runner(backend: backend, accept: { try testJIT(runner: $0.runner) }, complete: { _ in
        acks += 1
        if acks == 1 { throw ConnectedRunnerError.transport }
        if acks == 2 { throw ConnectedRunnerError.http(503, request: "POST /v1/complete (linux ARM64 slot 0)") }
    }, wait: { #expect($0 == 2) })
    #expect(throws: ConnectedLoopTestStop.finished) {
        try runTestConnectedClient(recover: { try runner.recover() }, release: { _ in releases += 1 }, poll: {
            polls += 1; if polls == 1 { return connectedOffer }
            try #expect(acks >= 3 && (f.store.load() == nil))
            if polls == 2 { backend.statusFailure = nil; backend.statuses = [#"{"phase":"exited","jobStarted":true,"exitStatus":0}"#]; return next }
            throw ConnectedLoopTestStop.finished
        }, run: { try runner.run($0, memory: $1, releaseCapacity: $2) }, wait: { #expect($0 == 5) }, retrying: { _ in retries += 1 })
    }
    try #expect(polls == 3 && backend.creates == 2 && backend.destroys == 2 && releases == 2 && acks == 4 && retries == 1 && (f.store.load() == nil))

    // Guest timeout does not cancel healthy sibling
    let f2 = try ConnectedFixture()
    let overlap = TestBarrier(expected: 2), cleaned = DispatchSemaphore(value: 0), continued = Mutex(false), siblingFinished = Mutex(false)
    let offers = (0..<2).map { testOffer(.linux, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: $0) }
    try RunnerPool(stop: RunnerPoolStop()).run(slots: offers) { offer, stop in
        defer { if offer.slot == 0 { cleaned.signal() } }
        let b = ConnectedBackend()
        b.onStatus = { [unowned b] in
            guard b.statusPolls == 2 else { return }
            try overlap.arrive()
            if offer.slot == 1 { try #require(cleaned.wait(timeout: .now() + 5) == .success); try stop.check() }
        }
        if offer.slot == 0 { b.failAfterJobStart(ConnectedFailureKind.timeout.error) }
        else { b.statuses.insert(#"{"phase":"listening","jobStarted":true}"#, at: 0) }
        let store = ConnectedRunnerStore(directory: f2.directory, slot: offer.slot)
        let r = ConnectedRunner(backend: b, store: store, server: "https://example.com/", deviceID: offer.owner,
            accept: { try testJIT(runner: $0.runner) }, complete: { _ in #expect(b.destroyed) },
            authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: stop.check),
            wait: { #expect($0 == 2); try stop.check() })
        var polled = false
        do {
            try runTestConnectedClient(checkCancellation: stop.check, recover: { try r.recover() }, poll: {
                if polled { #expect(try store.load() == nil); if offer.slot == 0 { continued.withLock { $0 = true }; cleaned.signal() }; throw ConnectedLoopTestStop.finished }
                polled = true; return offer
            }, run: { try r.run($0, memory: $1, releaseCapacity: $2); if offer.slot == 1 { siblingFinished.withLock { $0 = true } } },
            wait: { _ in Issue.record("Unexpected backoff") }, retrying: { _ in Issue.record("Unexpected retry") })
        } catch ConnectedLoopTestStop.finished {}
        try stop.check(); #expect(b.creates == 1 && b.destroyed)
    }
    #expect(continued.withLock { $0 } && siblingFinished.withLock { $0 } && !ConnectedRunnerStore.hasRecovery(in: f2.directory))
}

private enum ConnectedLoopTestStop: Error { case finished }

enum ConnectedFailureKind: CaseIterable {
    case timeout, exit, signal, status, relay, stoppedVM, failedVM, listener
    var error: any Error {
        let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/container"), arguments: ["machine", "run", "--", "yieldd-runner-control", "status"], timeout: 10)
        switch self {
        case .exit: return ProcessExecutionError.nonZeroExit(request: req, result: processResult(status: 1))
        case .signal: return ProcessExecutionError.terminatedBySignal(request: req, result: processResult(status: 9))
        case .status: return RunnerAssignmentError.invalidStatus
        case .relay: return RunnerNetworkRelayError.exited(status: 1)
        case .stoppedVM: return MacOSVirtualizationProbeError.stoppedUnexpectedly
        case .failedVM: return MacOSVirtualizationProbeError.virtualMachineFailed(POSIXError(.EIO))
        case .listener: return RunnerAssignmentError.listenerFailed(1, output: "")
        case .timeout: return ProcessExecutionError.timedOut(request: req, result: processResult())
        }
    }
}

@Test(arguments: ["startup", "cancel", "host"])
func connectedAssignmentIsolationPreservesFatalFailures(_ stage: String) throws {
    let f = try ConnectedFixture(), backend = ConnectedBackend()
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/container"), arguments: [])
    let failure: any Error = stage == "cancel" ? ProcessExecutionError.cancelled(request: req, result: processResult(), underlying: CancellationError())
        : stage == "host" ? ProcessExecutionError.launchFailed(request: req, underlying: POSIXError(.ENOENT)) : ConnectedFailureKind.timeout.error
    if stage == "startup" { backend.configurationFailure = failure } else { backend.failAfterJobStart(failure) }
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in }, wait: { #expect($0 == 2) })
    let error = try #require(#expect(throws: (any Error).self) { try runner.run(connectedOffer, memory: .full) })
    try #expect(describeError(error) == describeError(failure) && backend.destroyed && (f.store.load() == nil))
}

enum ConnectedPreJobFailure: CaseIterable { case start, transport, pickup, noJob, listener, status, stoppedVM }

@Test(arguments: ConnectedPreJobFailure.allCases)
func connectedPreJobFailuresStopPollingInsteadOfReacceptingDemand(_ stage: ConnectedPreJobFailure) throws {
    let f = try ConnectedFixture(), backend = ConnectedBackend()
    var now: TimeInterval = 0
    let expected: any Error
    switch stage {
    case .start: expected = ConnectedFailureKind.timeout.error; backend.startFailure = expected
    case .transport: expected = ConnectedFailureKind.timeout.error; backend.statusFailure = expected
    case .pickup: expected = RunnerAssignmentError.pickupTimedOut; backend.statuses = Array(repeating: #"{"phase":"listening","jobStarted":false}"#, count: 10); backend.onStatus = { now += 30 }
    case .noJob, .listener:
        backend.statuses = ["{\"phase\":\"exited\",\"jobStarted\":false,\"exitStatus\":\(stage == .listener ? 1 : 0)}"]
        expected = stage == .listener ? RunnerAssignmentError.listenerFailed(1, output: "") : RunnerAssignmentError.exitedWithoutJob
    case .stoppedVM: expected = MacOSVirtualizationProbeError.stoppedUnexpectedly; backend.statusFailure = expected
    case .status: expected = RunnerAssignmentError.invalidStatus; backend.statuses = ["invalid status"]
    }
    var ack = false, waits: [TimeInterval] = [], polls = 0
    let runner = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in ack = true }, wait: { waits.append($0) }, currentTime: { now })
    let error = try #require(#expect(throws: (any Error).self) {
        try runTestConnectedClient(recover: { try runner.recover() },
            poll: { polls += 1; if polls > 1 { throw ConnectedLoopTestStop.finished }; return connectedOffer },
            run: { try runner.run($0, memory: $1, releaseCapacity: $2) },
            wait: { _ in Issue.record("Unexpected backoff") }, retrying: { _ in Issue.record("Unexpected retry") })
    })
    try #expect(describeError(error) == describeError(expected) && polls == 1 && backend.destroyed && ack && (f.store.load() == nil))
    #expect(waits == (stage == .pickup ? Array(repeating: 0.5, count: 9) + [0] : []))
}

@Test
func authorizationExpirationPermanentRenewalAndPrecedence() throws {
    // Late combined start+exit cannot complete expired assignment
    let f = try ConnectedFixture(), b1 = ConnectedBackend()
    var now: TimeInterval = 0, events: [RunnerSessionState] = []
    let r1 = ConnectedRunner(backend: b1, store: f.store, server: "https://example.com/", deviceID: testOwnerUUID,
        accept: { _ in try testJIT() }, complete: { _ in },
        authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}, currentTime: { now }),
        wait: { _ in }, stateChanged: { events.append($0) }, currentTime: { now })
    b1.onStatus = { now = ConnectedExecutionAuthorization.preStartOfflineGrace }
    try r1.run(connectedOffer, memory: .full)
    let id = RunnerID(value: connectedOffer.runner)
    try #expect(!events.contains(.jobStarted(id)) && events.contains(.executionStopped(id, reason: describeError(ConnectedExecutionError.expired))) && b1.destroyed && (f.store.load() == nil))

    // Permanent 401 renewal error is not contained after job start
    let f2 = try ConnectedFixture(), b2 = ConnectedBackend()
    b2.statuses.insert(#"{"phase":"listening","jobStarted":true}"#, at: 0)
    var now2: TimeInterval = 0
    let r2 = f2.runner(backend: b2, accept: { _ in try testJIT() }, complete: { _ in }, wait: { #expect($0 == 2) },
        renew: { _, _ in if now2 >= 30 { throw ConnectedRunnerError.http(401, request: "POST /v1/renew (linux ARM64 slot 0)") }; return true }, currentTime: { now2 })
    let auth2 = r2.authorization
    b2.onStatus = { [unowned b2] in if b2.statusPolls == 2 { now2 = 31; try auth2.check() } }
    #expect(throws: ConnectedRunnerError.http(401, request: "POST /v1/renew (linux ARM64 slot 0)")) { try r2.run(connectedOffer, memory: .full) }
    try #expect(b2.destroyed && (f2.store.load() == nil))

    // Authorization failure takes precedence over cancelled guest command
    for expected in [ConnectedExecutionError.expired, .revoked] {
        let f3 = try ConnectedFixture(), b3 = ConnectedBackend()
        b3.statuses.insert(#"{"phase":"listening","jobStarted":true}"#, at: 0)
        var now3: TimeInterval = 0, ev3: [RunnerSessionState] = []
        let r3 = f3.runner(backend: b3, accept: { _ in try testJIT() }, complete: { _ in }, wait: { #expect($0 == 2) }, renew: { _, _ in now3 == 0 }, currentTime: { now3 })
        r3.stateChanged = { ev3.append($0) }
        let auth3 = r3.authorization
        b3.onStatus = { [unowned b3] in
            guard b3.statusPolls == 2 else { return }
            now3 = expected == .expired ? 301 : 31
            do { try auth3.check(); Issue.record("Expected end") } catch {
                throw ProcessExecutionError.cancelled(request: ProcessRequest(executableURL: URL(fileURLWithPath: "/container"), arguments: []), result: processResult(), underlying: error)
            }
        }
        try r3.run(connectedOffer, memory: .full)
        try #expect(ev3.contains(.executionStopped(id, reason: describeError(expected))) && b3.destroyed && (f3.store.load() == nil))
    }
}

@Test
func connectedRecoveryIdentityGuardsAndExpiredOffers() throws {
    // Retain unconfirmed cleanup on destroy/acknowledge failure and never re-execute
    for stage in ["destroy", "acknowledge"] {
        let f = try ConnectedFixture(), backend = ConnectedBackend(failure: stage == "destroy" ? .destroy : nil)
        var acks = 0
        let runner = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in acks += 1; throw TestFailure.githubCleanup })
        #expect(throws: stage == "destroy" ? TestFailure.machineCleanup : .githubCleanup) { try runner.run(connectedOffer, memory: .full) }
        try #expect(acks == (stage == "destroy" ? 0 : 1) && (f.store.load() != nil))
        let recB = ConnectedBackend()
        try f.runner(backend: recB, accept: { _ in Issue.record("Must not accept"); return "" }, complete: { _ in #expect(recB.destroyed) }).recover()
        try #expect(recB.creates == 0 && (f.store.load() == nil))
    }

    // Standalone commands cannot bypass connected recovery (Linux + macOS); wrong coordinator rejected; 409 retains journal
    let f = try ConnectedFixture()
    try f.store.save(ConnectedLease(server: "https://EXAMPLE.com:443/", deviceID: testOwnerUUID, offer: connectedOffer))
    #expect(throws: ConnectedRunnerError.recoveryRequired) { try withRunnerOwnership(in: f.directory) { _ in Issue.record("Bypassed") } }
    let wrong = ConnectedRunner(backend: ConnectedBackend(), store: f.store, server: "https://another.example/", deviceID: testOwnerUUID,
        accept: { _ in "" }, complete: { _ in Issue.record("Wrong") }, authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}), wait: { _ in })
    #expect(throws: ConnectedRunnerError.identityChanged) { try wrong.recover() }
    let b409 = ConnectedBackend()
    let r409 = f.runner(backend: b409, accept: { _ in Issue.record("No accept"); return "" },
        complete: { _ in throw ConnectedRunnerError.http(409, request: "POST /v1/complete (linux ARM64 slot 0)", reason: "coordinator queue identity does not match; retain local recovery state") })
    #expect(throws: ConnectedRunnerError.registrationReconciliationRequired(connectedOffer.runner)) { try r409.recover() }
    try #expect(b409.destroyed && (f.store.load() != nil))

    let fMac = try ConnectedFixture()
    try ConnectedRunnerStore(directory: fMac.directory, platform: .macOS).save(ConnectedLease(server: "https://example.com", deviceID: testOwnerUUID, offer: testOffer(.macOS)))
    #expect(throws: ConnectedRunnerError.recoveryRequired) { try withRunnerOwnership(in: fMac.directory) { _ in Issue.record("Bypassed macOS") } }

    // Expired offer releases journal without creating guest, and recovers after transient ack failure
    let fExp = try ConnectedFixture(), bExp = ConnectedBackend()
    var ackExp = false
    try fExp.runner(backend: bExp, accept: { _ in throw ConnectedRunnerError.http(410, request: "POST /v1/accept (linux ARM64 slot 0)") }, complete: { _ in ackExp = true }).run(connectedOffer, memory: .full)
    try #expect(bExp.creates == 0 && !bExp.destroyed && ackExp && (fExp.store.load() == nil))

    let fExp2 = try ConnectedFixture(), bExp2 = ConnectedBackend()
    var acks2 = 0, polls2 = 0, rels2 = 0
    let rExp2 = fExp2.runner(backend: bExp2, accept: { _ in throw ConnectedRunnerError.http(410, request: "POST /v1/accept (linux ARM64 slot 0)") },
        complete: { _ in acks2 += 1; if acks2 == 1 { throw ConnectedRunnerError.transport } })
    #expect(throws: ConnectedLoopTestStop.finished) {
        try runTestConnectedClient(recover: { try rExp2.recover() }, release: { _ in rels2 += 1 }, poll: {
            polls2 += 1; if polls2 == 2 { try #expect(acks2 == 2 && rels2 == 1 && (fExp2.store.load() == nil)); throw ConnectedLoopTestStop.finished }
            return connectedOffer
        }, run: { try rExp2.run($0, memory: $1, releaseCapacity: $2) }, wait: { _ in Issue.record("Unexpected") }, retrying: { _ in Issue.record("Unexpected") })
    }
    #expect(polls2 == 2 && bExp2.creates == 0)
}

@Test
func connectedClientLoopRetriesContentionCapacityAndEmptyPolls() throws {
    // Retries only through recovery
    for stage in ["recover", "poll", "run"] {
        var events: [String] = [], failed = false, polls = 0
        #expect(throws: TestFailure.runnerJob) {
            try runTestConnectedClient(
                recover: { events.append("recover"); if stage == "recover", !failed { failed = true; throw ConnectedRunnerError.transport } },
                acquire: { events.append("acquire"); return RunnerMemoryReservation(allocation: .full, bytes: 1) },
                release: { _ in events.append("release") },
                poll: {
                    polls += 1; events.append("poll"); if polls > 1 { throw TestFailure.runnerJob }
                    if stage == "poll" { throw ConnectedRunnerError.http(503, request: "POST /v1/poll (linux ARM64 slot 0)") }
                    return connectedOffer
                }, run: { _, _, release in events.append("run"); release(); if stage == "run" { throw ConnectedRunnerError.transport } },
                wait: { _ in events.append("wait") })
        }
        #expect(events.filter { $0 == "acquire" }.count == events.filter { $0 == "release" }.count && events.filter { $0 == "run" }.count == (stage == "poll" ? 0 : 1))
        if stage != "recover" { #expect(events[(try #require(events.firstIndex(of: "poll")) + 1)..<(try #require(events.lastIndex(of: "poll")))].contains("recover")) }
    }

    // Confirmed 409 poll contention retries; identity conflict does not
    for reason in ["one poll per worker slot", "coordinator queue identity does not match; retain local recovery state", ""] {
        let failure = ConnectedRunnerError.http(409, request: "POST /v1/poll (linux ARM64 slot 0)", reason: reason.isEmpty ? nil : reason)
        let shouldRetry = reason == "one poll per worker slot"
        var events: [String] = [], polls = 0
        do {
            try runTestConnectedClient(recover: { events.append("recover") },
                acquire: { Issue.record("No RAM"); return nil }, release: { _ in Issue.record("No RAM") },
                poll: { events.append("poll"); polls += 1; throw polls == 1 ? failure : ConnectedLoopTestStop.finished },
                run: { _, _, _ in Issue.record("No offer") }, wait: { #expect($0 == 5); events.append("wait") },
                retrying: { #expect($0 as? ConnectedRunnerError == failure); events.append("retry") })
            Issue.record("Expected stop")
        } catch { #expect(shouldRetry ? (error is ConnectedLoopTestStop) : (error as? ConnectedRunnerError == failure)) }
        #expect(events == (shouldRetry ? ["recover", "poll", "retry", "wait", "recover", "poll"] : ["recover", "poll"]))
    }

    // Empty polls do not reserve memory; unavailable capacity declines without accepting
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(acquire: { Issue.record("No RAM"); return nil }, release: { _ in Issue.record("No RAM") },
            run: { _, _, _ in Issue.record("No run") }, wait: { #expect($0 == 1); throw CancellationError() }, retrying: { _ in Issue.record("No retry") })
    }
    for available in [false, true] {
        var polls = 0, acq = 0, dec = 0
        #expect(throws: CancellationError.self) {
            try runTestConnectedClient(acquire: { #expect(polls == 1); acq += 1; return nil }, release: { _ in Issue.record("No RAM") },
                poll: { polls += 1; return connectedOffer }, decline: { #expect($0 == connectedOffer); dec += 1 },
                run: { _, _, _ in Issue.record("No run") }, wait: { #expect($0 == 1); throw CancellationError() },
                retrying: { _ in Issue.record("No retry") }, available: { available })
        }
        #expect(polls == (available ? 1 : 0) && acq == polls && dec == polls)
    }

    // Recovers transient cleanup before reporting permanent operation failure; reports startup failure before cleanup retries
    var recCalls = 0, polls3 = 0
    #expect(throws: TestFailure.runnerJob) {
        try runTestConnectedClient(recover: { recCalls += 1; if recCalls == 2 { throw ConnectedRunnerError.http(503, request: "POST /v1/complete (linux ARM64 slot 0)") } },
            poll: { polls3 += 1; return connectedOffer },
            run: { _, _, _ in throw RunnerSessionError.operationAndCleanupFailed(operation: TestFailure.runnerJob, cleanup: [.init(step: .githubRunner, error: ConnectedRunnerError.transport)]) })
    }
    #expect(recCalls == 3 && polls3 == 1)

    let f = try ConnectedFixture(), backend = ConnectedBackend(), failure = ConnectedFailureKind.timeout.error
    backend.statusFailure = failure
    var ev: [String] = [], acks = 0, p4 = 0
    let r = f.runner(backend: backend, accept: { _ in try testJIT() }, complete: { _ in
        ev.append("complete"); acks += 1; if acks < 3 { throw ConnectedRunnerError.http(503, request: "POST /v1/complete (linux ARM64 slot 0)") }
    })
    r.stateChanged = { if case let .executionStopped(_, reason) = $0 { #expect(reason == describeError(failure)); ev.append("failure") } }
    #expect(throws: ProcessExecutionError.self) {
        try runTestConnectedClient(recover: { try r.recover() },
            poll: { p4 += 1; guard p4 == 1 else { throw TestFailure.unexpectedBackendCall }; return connectedOffer },
            run: { try r.run($0, memory: $1, releaseCapacity: $2) }, wait: { #expect($0 == 5); ev.append("wait") }, retrying: { _ in ev.append("retry") })
    }
    try #expect(ev == ["failure", "complete", "complete", "retry", "wait", "complete"] && (f.store.load() == nil))
}

@Test
func connectedMemoryRetentionSharingWorkerPlansAndSetupRetries() throws {
    // Retains capacity on destruction failure & until recovery succeeds
    let f = try ConnectedFixture(), b = ConnectedBackend(failure: .destroy)
    let r = f.runner(backend: b, accept: { _ in try testJIT() }, complete: { _ in Issue.record("No ack") })
    let mem = RunnerMemoryAdmission(physicalMemoryBytes: 24 * .gib, readMemoryPressure: { .normal })
    var held: RunnerMemoryReservation?, rels = 0
    #expect(throws: TestFailure.machineCleanup) {
        try runTestConnectedClient(recover: { try r.recover() }, acquire: { held = try mem.tryAcquire(reserving: 12 * .gib); return held },
            release: { rels += 1; mem.release($0) }, poll: { connectedOffer },
            run: { try r.run($0, memory: $1, releaseCapacity: $2) }, wait: { _ in Issue.record("No wait") })
    }
    try #expect(b.creates == 1 && !b.destroyed && rels == 0 && (f.store.load() != nil) && (mem.tryAcquire(reserving: 8 * .gib) == nil))
    if let held { mem.release(held) }

    var recs = 0, polls = 0, rels2 = 0
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(recover: {
            recs += 1; guard recs > 1 else { return }
            #expect(!mem.isAvailable(reserving: 8 * .gib))
            if recs == 2 { throw ConnectedRunnerError.http(503, request: "POST /v1/complete (linux ARM64 slot 0)") }
        }, acquire: { try mem.tryAcquire(reserving: 12 * .gib) }, release: { rels2 += 1; mem.release($0) },
        poll: { polls += 1; if polls == 2 { #expect(mem.isAvailable(reserving: 8 * .gib)); throw CancellationError() }; return connectedOffer },
        run: { _, _, _ in throw ConnectedRunnerError.transport })
    }
    #expect(recs == 3 && polls == 2 && rels2 == 1)

    // Idle polling does not consume memory; platforms share reservations
    for platform in [RunnerPlatform.linux, .macOS] {
        #expect(throws: CancellationError.self) {
            try runTestConnectedClient(acquire: { try mem.tryAcquire(reserving: platform.memoryReservationBytes) }, release: mem.release,
                poll: { let all = try #require(try mem.tryAcquire(reserving: 18 * .gib)); mem.release(all); return nil },
                run: { _, _, _ in Issue.record("No offer") }, wait: { _ in throw CancellationError() },
                available: { mem.isAvailable(reserving: platform.memoryReservationBytes) })
        }
        let other: RunnerPlatform = platform == .linux ? .macOS : .linux
        #expect(mem.isAvailable(reserving: platform.memoryReservationBytes) && mem.isAvailable(reserving: other.memoryReservationBytes))
        let h = try #require(try mem.tryAcquire(reserving: platform.memoryReservationBytes))
        #expect(try mem.tryAcquire(reserving: other.memoryReservationBytes) == nil)
        mem.release(h)
        mem.release(try #require(try mem.tryAcquire(reserving: other.memoryReservationBytes)))
    }
    let larger = RunnerMemoryAdmission(physicalMemoryBytes: 32 * .gib, readMemoryPressure: { .normal })
    let lRes = try #require(try larger.tryAcquire(reserving: RunnerPlatform.linux.memoryReservationBytes))
    let mRes = try #require(try larger.tryAcquire(reserving: RunnerPlatform.macOS.memoryReservationBytes))
    larger.release(lRes); larger.release(mRes)

    // Worker count plans & mixed-platform contention
    for (physical, linux, mac) in [(16, 1, 1), (24, 1, 2), (48, 3, 2), (1024, 16, 2)] {
        let m = RunnerMemoryAdmission(physicalMemoryBytes: UInt64(physical) * .gib, readMemoryPressure: { .normal })
        #expect(m.connectedWorkerCount(for: .linux) == linux && m.connectedWorkerCount(for: .macOS) == mac)
        var reports: [(RunnerPlatform, Int)] = []
        let workers = connectedWorkers(backends: [.linux(containerURL: URL(fileURLWithPath: "/container")), .macOS(templateURL: URL(fileURLWithPath: "/template"))], memory: m) { reports.append(($0, $1)) }
        #expect(workers.filter { $0.backend.platform == .linux }.map(\.slot) == Array(0..<linux) && workers.filter { $0.backend.platform == .macOS }.map(\.slot) == Array(0..<mac))
        #expect(reports.map(\.0) == [.linux, .macOS] && reports.map(\.1) == [linux, mac])
    }
    let m48 = RunnerMemoryAdmission(physicalMemoryBytes: 48 * .gib, readMemoryPressure: { .normal })
    let contenders: [RunnerPlatform] = [.linux, .linux, .linux, .macOS, .macOS]
    let snap = TestBarrier(expected: contenders.count), acqB = TestBarrier(expected: contenders.count), heldList = Mutex<[RunnerMemoryReservation]>([])
    try RunnerPool(stop: RunnerPoolStop()).run(slots: contenders) { platform, _ in
        #expect(m48.isAvailable(reserving: platform.memoryReservationBytes))
        try snap.arrive()
        let res = try m48.tryAcquire(reserving: platform.memoryReservationBytes)
        if let res { heldList.withLock { $0.append(res) } }
        defer { if let res { m48.release(res) } }
        try acqB.arrive {
            let list = heldList.withLock { $0 }, total = list.reduce(UInt64(0)) { $0 + $1.bytes }
            #expect(list.count == 3); try #require(total <= 36 * .gib)
            #expect(try m48.tryAcquire(reserving: 36 * .gib - total + 1) == nil)
        }
    }
    m48.release(try #require(try m48.tryAcquire(reserving: 36 * .gib)))

    // Transient Linux setup retries and bounded start rejections
    let setup1 = ConnectedLinuxSetup(); var att1 = 0, del1: [TimeInterval] = []
    for _ in 0..<2 {
        try setup1.prepare(wait: { del1.append($0) }, retrying: { _ in }) {
            att1 += 1; if att1 == 1 { throw RunnerStorageError.containerUnavailable(detail: "starting") }
        }
    }
    #expect(att1 == 2 && del1 == [5])
    let setup2 = ConnectedLinuxSetup(); var att2 = 0, del2: [TimeInterval] = []
    let req2 = ProcessRequest(executableURL: URL(fileURLWithPath: "/test/container"), arguments: ["system", "start"])
    for _ in 0..<2 {
        #expect(throws: ProcessExecutionError.self) {
            try setup2.prepare(wait: { del2.append($0) }, retrying: { _ in }) { att2 += 1; throw ProcessExecutionError.nonZeroExit(request: req2, result: processResult(status: 1)) }
        }
    }
    #expect(att2 == 3 && del2 == [5, 10])
}

@Test(arguments: [RunnerPlatform.linux, .macOS], [false, true])
func connectedPlatformsExecuteJITAndRetainIndependentJournals(_ platform: RunnerPlatform, localCache: Bool) throws {
    let f = try ConnectedFixture(), offer = testOffer(platform), backend = ConnectedBackend()
    backend.platform = platform
    let store = ConnectedRunnerStore(directory: f.directory, platform: platform)
    var ack = false
    let runner = ConnectedRunner(backend: backend, store: store, server: "https://example.com/", deviceID: offer.owner,
        accept: { #expect(try store.load()?.offer == $0); return try testJIT() },
        complete: { #expect(backend.destroyed && $0.runnerPlatform == platform); ack = true },
        authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}), wait: { _ in }, localCache: localCache)
    try runner.run(offer, memory: .full)
    try #expect(backend.creates == 1 && ack && backend.configuration == ["yieldd-configure-runner", "--jit"] + (localCache ? ["--local-cache"] : []) && (store.load() == nil))

    if !localCache && platform == .linux {
        var rel = 0
        let wrongRunner = f.runner(backend: ConnectedBackend(), accept: { _ in Issue.record("Wrong"); return "" }, complete: { _ in Issue.record("Wrong") })
        #expect(throws: ConnectedRunnerError.invalidOffer) { try wrongRunner.run(testOffer(.macOS), memory: .full, releaseCapacity: { rel += 1 }) }
        try #expect(rel == 1 && (f.store.load() == nil))
    }
}

@Test(arguments: [false, true], [0, 1, 15])
func connectedMacOSRecoveryNeedsNoTemplateAndDoesNotClearLinuxJournal(badNetworkDirectory: Bool, slot: Int) throws {
    let f = try ConnectedFixture()
    let mac = testOffer(.macOS, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: slot)
    let macStore = ConnectedRunnerStore(directory: f.directory, platform: .macOS, slot: slot)
    try macStore.save(ConnectedLease(server: "https://example.com", deviceID: mac.owner, offer: mac))
    try f.store.save(ConnectedLease(server: "https://example.com", deviceID: mac.owner, offer: connectedOffer))
    let bundle = try testCloneStore(in: f.directory)().bundleURL(for: RunnerID(value: mac.runner))
    let networks = try RunnerNetworkDirectories(stateDirectory: f.directory)
    defer { try? FileManager.default.removeItem(at: networks.rootURL) }
    let sockDir = try networks.create(for: RunnerID(value: mac.runner))
    try Data("stale socket".utf8).write(to: sockDir.appendingPathComponent("n"))
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    func recover(_ confirm: String) throws {
        try recoverConnectedPlatforms(directory: f.directory, server: URL(string: "https://example.com/")!, deviceID: mac.owner,
            loadToken: { "" }, confirmation: confirm, stop: RunnerPoolStop(), makeCloneStore: testCloneStore(in: f.directory))
    }
    #expect(throws: ConnectedRunnerError.confirmationMismatch) { try recover("wrong") }
    #expect(FileManager.default.fileExists(atPath: bundle.path))
    if badNetworkDirectory {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sockDir.path)
        #expect(throws: RunnerSessionError.self) { try recover(mac.runner) }
        try #expect(!FileManager.default.fileExists(atPath: bundle.path) && (macStore.load()?.offer == mac))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sockDir.path)
    }
    try recover(mac.runner)
    #expect(!FileManager.default.fileExists(atPath: bundle.path) && !FileManager.default.fileExists(atPath: sockDir.path))
    try #expect((macStore.load() == nil) && (f.store.load()?.offer == connectedOffer))
}

@Test(arguments: [RunnerPlatform.linux, .macOS])
func connectedWorkersOverlapAndJournalsRejectCrossSlotWrites(_ platform: RunnerPlatform) throws {
    let f = try ConnectedFixture()
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: (platform == .linux ? 48 : 24) * .gib, readMemoryPressure: { .normal })
    let count = memory.connectedWorkerCount(for: platform)
    #expect(count == (platform == .linux ? 3 : 2))
    let overlap = TestBarrier(expected: count)
    let offers = (0..<count).map { testOffer(platform, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: $0) }
    try RunnerPool(stop: RunnerPoolStop()).run(slots: offers) { offer, _ in
        let store = ConnectedRunnerStore(directory: f.directory, platform: platform, slot: offer.slot)
        let backend = ConnectedBackend(); backend.platform = platform
        var reached = false
        backend.onOperation = { [unowned backend] in
            guard backend.creates == 1 && !reached else { return }
            reached = true
            try overlap.arrive {
                #expect(!memory.isAvailable(reserving: platform.memoryReservationBytes))
                for o in offers { let loaded = try ConnectedRunnerStore(directory: f.directory, platform: platform, slot: o.slot).load(); #expect(loaded?.offer == o) }
            }
        }
        let runner = ConnectedRunner(backend: backend, store: store, server: "https://example.com/", deviceID: offer.owner,
            accept: { try testJIT(runner: $0.runner) }, complete: { #expect(backend.destroyed && $0 == offer) },
            authorization: .init(renewWithMetadata: { _, _ in .init(shouldContinue: true) }, checkCancellation: {}), wait: { _ in })
        var polled = false
        do {
            try runTestConnectedClient(recover: { try runner.recover() }, acquire: { try memory.tryAcquire(reserving: platform.memoryReservationBytes) },
                release: memory.release, poll: { if polled { throw CancellationError() }; polled = true; return offer },
                run: { try runner.run($0, memory: $1, releaseCapacity: $2) },
                wait: { _ in throw TestFailure.runnerJob }, retrying: { _ in Issue.record("No retry") })
        } catch is CancellationError {}
        try #expect(backend.creates == 1 && backend.destroyed && reached && (store.load() == nil))
    }
    memory.release(try #require(try memory.tryAcquire(reserving: UInt64(count) * platform.memoryReservationBytes)))
    #expect(!ConnectedRunnerStore.hasRecovery(in: f.directory))

    // Cross-slot write rejection
    let offer15 = testOffer(platform, slot: 15)
    let lease15 = ConnectedLease(server: "https://example.com/", deviceID: testOwnerUUID, offer: offer15)
    let wrong = ConnectedRunnerStore(directory: f.directory, platform: platform), store15 = ConnectedRunnerStore(directory: f.directory, platform: platform, slot: 15)
    #expect(throws: ConnectedRunnerError.invalidState) { try wrong.save(lease15) }
    try store15.save(lease15)
    #expect(ConnectedRunnerStore.hasRecovery(in: f.directory))
    #expect(throws: ConnectedRunnerError.recoveryRequired) { try withRunnerOwnership(in: f.directory) { _ in Issue.record("Bypassed") } }
    try FileManager.default.copyItem(at: store15.file, to: wrong.file)
    #expect(throws: ConnectedRunnerError.invalidState) { try wrong.load() }
    #expect(try store15.load() == lease15)
}

private struct ConnectedFixture {
    let temp: TempDirectory
    var directory: URL { temp.url }
    var store: ConnectedRunnerStore { ConnectedRunnerStore(directory: directory) }
    init() throws { temp = try TempDirectory(prefix: "conn") }
    func runner(backend: ConnectedBackend, accept: @escaping (ConnectedOffer) throws -> String,
                complete: @escaping (ConnectedOffer) throws -> Void, check: @escaping () throws -> Void = {},
                wait: @escaping (TimeInterval) throws -> Void = { _ in },
                renew: @escaping (ConnectedOffer, () throws -> Void) throws -> Bool = { _, _ in true },
                currentTime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> ConnectedRunner {
        ConnectedRunner(backend: backend, store: store, server: "https://example.com/", deviceID: testOwnerUUID,
                        accept: accept, complete: complete,
                        authorization: .init(renewWithMetadata: { .init(shouldContinue: try renew($0, $1)) }, checkCancellation: check, currentTime: currentTime),
                        wait: wait, currentTime: currentTime)
    }
}

private final class ConnectedBackend: RunnerBackend {
    enum Failure { case configure, run, destroy }
    var platform = RunnerPlatform.linux
    let failure: Failure?
    var creates = 0, destroys = 0, statusPolls = 0, statusFailureOnPoll = 1
    var destroyed: Bool { destroys > 0 }
    var configuration: [String] = []
    var payload: Data?
    var onOperation: () throws -> Void = {}, onStatus: () throws -> Void = {}
    var statusFailure: (any Error)?, startFailure: (any Error)?, configurationFailure: (any Error)?
    var statuses = [#"{"phase":"exited","jobStarted":true,"exitStatus":0}"#]
    init(failure: Failure? = nil) { self.failure = failure }
    func failAfterJobStart(_ error: any Error) { statuses = [#"{"phase":"listening","jobStarted":true}"#]; statusFailure = error; statusFailureOnPoll = 2 }
    func create(id: RunnerID, memory: RunnerMemoryAllocation) throws { try onOperation(); creates += 1 }
    func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?, outputCapture: ProcessOutputCapture,
              as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
        try onOperation()
        if arguments.contains("--protocol-version") { return processResult(stdout: arguments.contains("--local-cache") ? "3\n" : "2\n") }
        if arguments.first == "yieldd-configure-runner" {
            configuration = arguments; payload = standardInput
            if let configurationFailure { throw configurationFailure }
            if failure == .configure { throw TestFailure.runnerJob }
        }
        if failure == .run, arguments.last == "start" { throw TestFailure.runnerJob }
        if arguments.last == "start", let startFailure { throw startFailure }
        if arguments.last == "status" {
            statusPolls += 1; try onStatus()
            if let statusFailure, statusPolls >= statusFailureOnPoll { throw statusFailure }
            guard !statuses.isEmpty else { throw TestFailure.unexpectedBackendCall }
            return processResult(stdout: statuses.removeFirst())
        }
        return processResult()
    }
    func destroy(_ id: RunnerID) throws { try onOperation(); if failure == .destroy { throw TestFailure.machineCleanup }; destroys += 1 }
}
