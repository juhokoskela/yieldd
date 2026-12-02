import Foundation
import Network
import Synchronization
import Testing
@testable import Yieldd

private func httpResponse(_ status: Int, _ reason: String = "OK", body: String = "", headers: String = "") -> String {
    "HTTP/1.1 \(status) \(reason)\r\n\(headers)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
}

private func offerJSON(slot: Int = 0, platform: String = "linux") -> String {
    #"{"slot":\#(slot),"owner":"\#(testOwnerUUID)","runner":"\#(testRunnerName)","repository":"owner/repo","platform":"\#(platform)","architecture":"arm64"}"#
}

@Test(arguments: [0, 2, 15])
func connectedHTTPUsesBearerAuthenticationAndWireIdentity(slot: Int) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: offerJSON(slot: slot)))
    let offer = try #require(try server.makeClient(slot: slot).poll(stop: RunnerPoolStop()))
    #expect(offer.repository == "owner/repo" && offer.slot == slot)
    let req = server.request
    #expect(req.lowercased().contains("authorization: bearer " + server.token))
    #expect(req.contains("POST /v1/poll HTTP/1.1") && req.contains(#""device_id":"\#(testOwnerUUID)""#) && req.contains("\"slot\":\(slot)"))
}

@Test
func connectedHTTPRejectsAnotherWorkersOfferBeforeSendingCredentialsOrCleanup() throws {
    let body = offerJSON(slot: 1)
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: body))
    let client = server.makeClient()
    #expect(throws: ConnectedRunnerError.invalidOffer) { try client.poll(stop: RunnerPoolStop()) }
    let offer = try JSONDecoder().decode(ConnectedOffer.self, from: Data(body.utf8))
    for action in ["accept", "renew", "complete"] {
        #expect(throws: ConnectedRunnerError.invalidOffer) {
            switch action {
            case "accept": _ = try client.accept(offer)
            case "renew": _ = try client.renew(offer, checkDeadline: {})
            default: try client.complete(offer)
            }
        }
        #expect(server.request.contains("POST /v1/poll HTTP/1.1"))
    }
}

@Test(arguments: [false, true])
func connectedHTTPRoutesMacOSAndRejectsLinuxOffers(wrongPlatform: Bool) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: offerJSON(platform: wrongPlatform ? "linux" : "macos")))
    let client = server.makeClient(platform: .macOS)
    if wrongPlatform { #expect(throws: ConnectedRunnerError.invalidOffer) { try client.poll(stop: RunnerPoolStop()) } }
    else { #expect(try client.poll(stop: RunnerPoolStop())?.runnerPlatform == .macOS) }
    #expect(server.request.contains("POST /v1/macos/poll HTTP/1.1"))
}

@Test(arguments: [302, 401, 503])
func connectedHTTPRejectsRedirectsAndErrorsWithoutLeakingBodies(_ status: Int) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(status, "Error", body: "private-jit secret-token",
                                                                 headers: "Location: http://127.0.0.1:1/stolen\r\n"))
    let err = try #require(#expect(throws: ConnectedRunnerError.self) { _ = try server.makeClient().poll(stop: RunnerPoolStop()) })
    #expect(err == .http(status, request: "POST /v1/poll (linux ARM64 slot 0)"))
    #expect(isTransientConnectedFailure(err) == (status == 503))
    #expect(!describeError(err).contains("private-jit") && !describeError(err).contains("secret-token"))
}

@Test(arguments: [
    "", #"{"jit":"private-jit","token":"secret-token"}"#, "<html>proxy error: private-jit secret-token</html>",
    "one poll per worker slot\nprivate-jit secret-token", "one poll per worker slot\u{1b}[2J",
    String(repeating: " ", count: 512) + "one poll per worker slot",
])
func connectedHTTPOmitsUnexpectedResponseBodies(_ body: String) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(409, "Conflict", body: body, headers: "Content-Type: text/plain; charset=utf-8\r\n"))
    #expect(throws: ConnectedRunnerError.http(409, request: "POST /v1/poll (linux ARM64 slot 0)")) {
        try server.makeClient().poll(stop: RunnerPoolStop())
    }
}

@Test(arguments: [RunnerPlatform.linux, .macOS], ["poll", "accept", "decline", "complete", "renew"])
func connectedHTTPErrorsIdentifyTheRequestAndCoordinatorReason(_ platform: RunnerPlatform, action: String) throws {
    let reason = action == "poll" ? "one poll per worker slot" : "coordinator queue identity does not match; retain local recovery state"
    let server = try ConnectedHTTPFixture(response: httpResponse(409, "Conflict", body: "\(reason)\n", headers: "Content-Type: text/plain; charset=utf-8\r\n"))
    var reported: [String] = []
    let client = server.makeClient(platform: platform, slot: 2, connectionChanged: { _, msg in if let msg { reported.append(msg) } })
    let offer = testOffer(platform, slot: 2)
    let err = try #require(#expect(throws: ConnectedRunnerError.self) {
        switch action {
        case "poll": _ = try client.poll(stop: RunnerPoolStop())
        case "accept": _ = try client.accept(offer)
        case "decline": try client.decline(offer)
        case "complete": try client.complete(offer)
        default: _ = try client.renew(offer, checkDeadline: {})
        }
    })
    let prefix = platform == .linux ? "/v1/" : "/v1/macos/"
    #expect(describeError(err) == "The coordinator returned HTTP 409 for POST \(prefix)\(action) (\(platform.rawValue) ARM64 slot 2): \(reason). Any unacknowledged cleanup remains in the local journal.")
    #expect(isTransientConnectedFailure(err) == (action == "poll") && reported.isEmpty == (action == "poll") && !describeError(err).contains(server.token))
}

@Test
func connectedHTTPReuseAndResponseSizeBound() throws {
    let empty = try ConnectedHTTPFixture(response: "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
    let client = empty.makeClient()
    #expect(try client.poll(stop: RunnerPoolStop()) == nil && client.poll(stop: RunnerPoolStop()) == nil)

    let huge = try ConnectedHTTPFixture(response: "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + String(repeating: "x", count: 2 * 1_024 * 1_024 + 1))
    #expect(throws: ConnectedRunnerError.responseTooLarge) { try huge.makeClient().poll(stop: RunnerPoolStop()) }
}

@Test(arguments: [RunnerPlatform.linux, .macOS], [0, 2, 15])
func connectedHTTPPreservesEachRepositoryQueueIdentity(_ platform: RunnerPlatform, slot: Int) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: #"{"jit":"fixture","continue":true}"#))
    let client = server.makeClient(platform: platform, slot: slot)
    for repository in ["owner/first", "owner/second"] {
        let offer = testOffer(platform, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: slot,
                              owner: UUID().uuidString.lowercased(), repository: repository)
        for action in ["accept", "renew", "complete", "decline"] {
            switch action {
            case "accept": #expect(try client.accept(offer) == "fixture")
            case "renew": #expect(try client.renew(offer, checkDeadline: {}))
            case "decline": try client.decline(offer)
            default: try client.complete(offer)
            }
            let req = server.request, sep = try #require(req.range(of: "\r\n\r\n"))
            let id = try #require(JSONSerialization.jsonObject(with: Data(req[sep.upperBound...].utf8)) as? [String: Any])
            #expect(Set(id.keys) == ["device_id", "slot", "owner", "runner"])
            #expect(id["device_id"] as? String == client.deviceID && id["owner"] as? String == offer.owner
                && id["runner"] as? String == offer.runner && id["slot"] as? Int == client.slot)
            #expect(req.contains("POST \(platform == .linux ? "/v1/" : "/v1/macos/")\(action) HTTP/1.1"))
        }
    }
}

@Test(arguments: [RunnerPlatform.linux, .macOS], [true, false])
func connectedHTTPAuthorizationUsesIdentityAndDeadline(_ platform: RunnerPlatform, authorized: Bool) throws {
    let body = #"{"continue":\#(authorized),"workflow_run_id":424242}"#
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: body))
    let offer = testOffer(platform)
    var reported: [Int64] = []
    let client = server.makeClient(platform: platform, onWorkflowRun: { runner, id in
        #expect(runner == offer.runner); reported.append(id)
    })
    #expect(try client.renew(offer, checkDeadline: {}) == authorized)
    #expect(server.request.contains(platform == .linux ? "POST /v1/renew " : "POST /v1/macos/renew "))
    #expect(server.request.contains(offer.runner) && server.request.contains(offer.owner))
    #expect(throws: ConnectedExecutionError.expired) { try client.renew(offer, checkDeadline: { throw ConnectedExecutionError.expired }) }
    #expect(reported == [424242])
}

@Test(arguments: ["", "{}", #"{"workflow_run_id":null}"#, #"{"workflow_run_id":"invalid"}"#, #"{"workflow_run_id":-1}"#, #"{"workflow_run_id":513}"#])
func completionAcceptsOlderRepliesAndReportsOnlyAKnownRun(_ body: String) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: body))
    let offer = testOffer()
    var reported: [Int64] = []
    let client = server.makeClient(onWorkflowRun: { runner, id in
        #expect(runner == offer.runner); reported.append(id)
    })
    try client.complete(offer)
    #expect(reported == (body.contains("513") ? [513] : []))
}

@Test(arguments: [false, true])
func connectedCleanupHonorsShutdownDeadlineWithoutCancellingEarlyCleanup(expired: Bool) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200))
    let client = server.makeClient(checkCancellation: { throw CancellationError() },
                                   maximumExecutionDeadline: { expired ? .now() - .seconds(1) : nil })
    if expired { #expect(throws: CancellationError.self) { try client.complete(testOffer()) } }
    else { try client.complete(testOffer()); #expect(server.request.contains("POST /v1/complete HTTP/1.1")) }
}

@Test(arguments: [204, 503, 401, 410])
func connectedHTTPReportsLastContactAndFailureWithoutResponseBodies(status: Int) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(status, "Response", body: status == 204 ? "" : "private-token private-jit"))
    var states: [AgentConnectionState] = [], failures: [String] = []
    let client = server.makeClient(connectionChanged: { states.append($0); if let e = $1 { failures.append(e) } })
    if status == 204 { _ = try client.poll(stop: RunnerPoolStop()) }
    else { #expect(throws: ConnectedRunnerError.self) { try client.poll(stop: RunnerPoolStop()) } }
    #expect(states == [status == 204 || status == 410 ? .connected : status == 503 ? .retrying : .failed])
    #expect(!failures.joined().contains("private-token") && !failures.joined().contains("private-jit"))
}

@Test(arguments: [0, 1])
func startupRecoveryReportsCompletedWorkersAndTheRemainingRetry(failedSlot: Int) throws {
    let fx = try AgentControlFixture(ready: false)
    let stop = RunnerPoolStop()
    let server = try ConnectedHTTPFixture { req in httpResponse(req.contains("\"slot\":\(failedSlot)") ? 503 : 200, "Response") }
    let client = server.makeClient(), clones = testCloneStore(in: fx.temp.url)()
    var bundles: [URL] = []
    for slot in 0..<2 {
        let offer = testOffer(.macOS, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: slot)
        let bundle = try clones.bundleURL(for: RunnerID(value: offer.runner))
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        bundles.append(bundle)
        try ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: slot)
            .save(ConnectedLease(server: client.server.absoluteString, deviceID: client.deviceID, offer: offer))
    }
    let recorded = bundles
    let output = RunnerServiceOutput(info: { _ in
        #expect(recorded.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let snap = fx.control.snapshot
        #expect(snap.phase == .recovering && !snap.ready && snap.activeAssignments == 2 - failedSlot)
        if failedSlot == 1 {
            #expect(snap.workers.first { $0.slot == 0 }?.runner == nil && snap.workers.first { $0.slot == 0 }?.lastContactAt != nil)
        }
        #expect(snap.workers.first { $0.slot == failedSlot }?.connection == .retrying && snap.lastError?.message.contains("503") == true)
        stop.request()
    }, warning: { _ in }, error: { _ in })
    #expect(throws: CancellationError.self) {
        try recoverConnectedPlatforms(directory: fx.temp.url, server: client.server, deviceID: client.deviceID, loadToken: { client.token },
            confirmation: nil, stop: stop, makeCloneStore: testCloneStore(in: fx.temp.url), output: output, control: fx.control)
    }
    #expect(try (ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: 0).load() == nil) == (failedSlot == 1))
    #expect(try ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: 1).load() != nil)
}

@Test
func startupRecoveryRetriesHealthySlotDespiteIndependentFailure() throws {
    let fx = try AgentControlFixture(ready: false)
    let completionAttempts = Mutex<[Int]>([])
    let server = try ConnectedHTTPFixture { request in
        let slot = request.contains(#""slot":1"#) ? 1 : 2
        fx.advance(10)
        let first = completionAttempts.withLock { $0.append(slot); return $0.count == 1 }
        if first { return httpResponse(503, "Response") }
        return httpResponse(200, body: #"{"workflow_run_id":\#(slot)}"#)
    }
    let client = server.makeClient(), clones = testCloneStore(in: fx.temp.url)
    for slot in 0..<3 {
        let offer = testOffer(.macOS, runner: "yieldd-bootstrap-\(UUID().uuidString.lowercased())", slot: slot)
        try ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: slot)
            .save(ConnectedLease(server: slot == 0 ? "https://old.example/" : client.server.absoluteString, deviceID: client.deviceID, offer: offer))
    }
    #expect(throws: ConnectedRunnerError.self) {
        try recoverConnectedPlatforms(directory: fx.temp.url, server: client.server, deviceID: client.deviceID, loadToken: { client.token },
            confirmation: nil, stop: RunnerPoolStop(), makeCloneStore: { fx.advance(1); return clones() }, control: fx.control)
    }
    #expect(completionAttempts.withLock { $0 } == [1, 2, 1])
    #expect(fx.control.snapshot.lastRun?.workflowRunID == 2)
    #expect(try ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: 0).load() != nil)
    for slot in 1...2 {
        #expect(try ConnectedRunnerStore(directory: fx.temp.url, platform: .macOS, slot: slot).load() == nil)
    }
}

@Test(arguments: ["poll", "accept", "renew"])
func malformedCoordinatorResponseEndsAttemptWithoutDisablingSlot(action: String) throws {
    let server = try ConnectedHTTPFixture(response: httpResponse(200, body: "{"))
    let changes = Mutex<[AgentConnectionState]>([])
    let client = server.makeClient(connectionChanged: { status, _ in changes.withLock { $0.append(status) } })
    #expect(throws: ConnectedRunnerError.invalidResponse) {
        if action == "poll" { _ = try client.poll(stop: RunnerPoolStop()) }
        else if action == "accept" { _ = try client.accept(testOffer()) }
        else { _ = try client.renew(testOffer(), checkDeadline: {}) }
    }
    #expect(changes.withLock { $0 } == [.retrying])
    var faults = ConnectedSlotFailures()
    for _ in 0..<4 {
        #expect(!faults.shouldQuarantine(ConnectedRunnerError.invalidResponse, attemptingAssignment: true)
            && !faults.shouldQuarantine(ConnectedRunnerError.responseTooLarge, attemptingAssignment: true))
    }
}

@Test(arguments: [false, true])
func heldPollWakesOnAdmissionChangeOrShutdown(shutdown: Bool) throws {
    let stop = RunnerPoolStop(), eligible = Mutex(true)
    let server = try ConnectedHTTPFixture { _ in
        eligible.withLock { $0 = false }; if shutdown { stop.request() } else { stop.wake() }; return nil
    }
    let client = server.makeClient(connectionChanged: { _, _ in Issue.record("Local wake reported a coordinator result") })
    let start = ContinuousClock.now
    if shutdown { #expect(throws: CancellationError.self) { try client.poll(stop: stop) } }
    else { #expect(throws: PollEligibilityChanged.self) { try client.poll(stop: stop) { eligible.withLock { $0 } } } }
    #expect(start.duration(to: .now) < .seconds(3))
}

@Test
func ineligibleWorkerAndCancelledOverlappingPollBehavior() throws {
    let server = try ConnectedHTTPFixture(response: nil)
    #expect(throws: PollEligibilityChanged.self) { try server.makeClient().poll(stop: RunnerPoolStop()) { false } }
    #expect(server.request.isEmpty)

    var attempts = 0, recoveries = 0, waits: [TimeInterval] = []
    #expect(throws: CancellationError.self) {
        try runTestConnectedClient(recover: { recoveries += 1 }, acquire: { nil }, poll: {
            attempts += 1
            if attempts == 1 { throw PollEligibilityChanged() }
            if attempts < 4 { throw ConnectedRunnerError.http(409, request: "poll", reason: "one poll per worker slot") }
            throw CancellationError()
        }, decline: { _ in }, wait: { waits.append($0) })
    }
    #expect(waits == [0.2, 5] && recoveries == 2)
}

private final class ConnectedHTTPFixture: @unchecked Sendable {
    let token = String(repeating: "x", count: 32)
    private let queue = DispatchQueue(label: "yieldd.connected-http-test")
    private let listener: NWListener
    private let received = Mutex("")
    private var connections: [NWConnection] = []
    var request: String { received.withLock { $0 } }

    func makeClient(platform: RunnerPlatform = .linux, slot: Int = 0,
                    checkCancellation: @escaping () throws -> Void = {},
                    maximumExecutionDeadline: @escaping () -> DispatchTime? = { nil },
                    onWorkflowRun: @escaping (String, Int64) -> Void = { _, _ in },
                    connectionChanged: @escaping (AgentConnectionState, String?) -> Void = { _, _ in }) -> ConnectedHTTPClient {
        ConnectedHTTPClient(server: URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")!, deviceID: testOwnerUUID,
            token: token, platform: platform, slot: slot, checkCancellation: checkCancellation,
            maximumExecutionDeadline: maximumExecutionDeadline, onWorkflowRun: onWorkflowRun, connectionChanged: connectionChanged)
    }

    convenience init(response: String?) throws { try self.init(respond: { _ in response }) }

    init(respond: @escaping @Sendable (String) -> String?) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } else if case .failed = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            self.connections.append(conn); conn.start(queue: self.queue)
            self.receive(conn, accumulated: Data(), respond: respond)
        }
        listener.start(queue: queue)
        queue.setSpecific(key: queueKey, value: ())
        guard ready.wait(timeout: .now() + 5) == .success, listener.port != nil else { listener.cancel(); throw TestFailure.create }
    }

    private let queueKey = DispatchSpecificKey<Void>()

    deinit {
        let close = { self.listener.cancel(); for c in self.connections { c.cancel() } }
        if DispatchQueue.getSpecific(key: queueKey) != nil { close() } else { queue.sync(execute: close) }
    }

    private func receive(_ conn: NWConnection, accumulated: Data, respond: @escaping @Sendable (String) -> String?) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, ended, error in
            guard let self, error == nil else { conn.cancel(); return }
            let combined = accumulated + (data ?? Data())
            guard combined.count <= 16384 else { conn.cancel(); return }
            let text = String(decoding: combined, as: UTF8.self)
            guard let sep = text.range(of: "\r\n\r\n") else {
                if !ended { self.receive(conn, accumulated: combined, respond: respond) }; return
            }
            let length = text[..<sep.lowerBound].components(separatedBy: "\r\n").compactMap { line -> Int? in
                guard line.lowercased().hasPrefix("content-length:") else { return nil }
                return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
            }.first ?? 0
            if text[sep.upperBound...].utf8.count < length, !ended {
                self.receive(conn, accumulated: combined, respond: respond); return
            }
            self.received.withLock { $0 = text }
            if let resp = respond(text) { conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() }) }
        }
    }
}
