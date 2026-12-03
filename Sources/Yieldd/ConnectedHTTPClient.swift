import Foundation

final class ConnectedHTTPClient {
    let server: URL, deviceID: String, token: String, platform: RunnerPlatform, slot: Int
    let checkCancellation: () throws -> Void
    let maximumExecutionDeadline: () -> DispatchTime?
    let connectionChanged: (AgentConnectionState, String?) -> Void
    private let onWorkflowRun: (String, Int64) -> Void
    private let session: URLSession

    init(server: URL, deviceID: String, token: String, platform: RunnerPlatform = .linux, slot: Int = 0,
         checkCancellation: @escaping () throws -> Void, maximumExecutionDeadline: @escaping () -> DispatchTime? = { nil },
         onWorkflowRun: @escaping (String, Int64) -> Void = { _, _ in },
         connectionChanged: @escaping (AgentConnectionState, String?) -> Void = { _, _ in }) {
        self.server = server; self.deviceID = deviceID; self.token = token; self.platform = platform; self.slot = slot
        self.checkCancellation = checkCancellation; self.maximumExecutionDeadline = maximumExecutionDeadline
        self.connectionChanged = connectionChanged
        self.onWorkflowRun = onWorkflowRun
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 65; cfg.timeoutIntervalForResource = 70
        cfg.httpCookieStorage = nil; cfg.urlCredentialStorage = nil; cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    deinit { session.invalidateAndCancel() }

    static func serverURL(_ value: String) throws -> URL {
        guard var c = URLComponents(string: value) else { throw ConnectedRunnerError.invalidServer }
        c.scheme = c.scheme?.lowercased(); c.host = c.host?.lowercased()
        if c.port == (c.scheme == "https" ? 443 : 80) { c.port = nil }
        guard let url = c.url, let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "[::1]", "::1"].contains(host)) else {
            throw ConnectedRunnerError.invalidServer
        }
        return url.appendingPathComponent("")
    }

    static func validateToken(_ token: String) throws {
        guard (32...256).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ConnectedRunnerError.invalidToken
        }
    }

    func poll(stop: RunnerPoolStop, eligible: () -> Bool = { true }) throws -> ConnectedOffer? {
        try request("poll", offer: nil, checkCancellation: checkCancellation, pollStop: stop, eligible: eligible) { status, data in
            if status == 204 { return nil }
            let offer = try JSONDecoder().decode(ConnectedOffer.self, from: data)
            guard offer.runnerPlatform == platform, offer.slot == slot else { throw ConnectedRunnerError.invalidOffer }
            return offer
        }
    }

    func accept(_ offer: ConnectedOffer) throws -> String {
        struct Credential: Decodable { let jit: String }
        return try request("accept", offer: offer, checkCancellation: checkCancellation) { _, data in
            try JSONDecoder().decode(Credential.self, from: data).jit
        }
    }

    func complete(_ offer: ConnectedOffer) throws {
        try request("complete", offer: offer, checkCancellation: {}) { _, data in
            reportWorkflowRun(in: data, for: offer)
        }
    }
    func decline(_ offer: ConnectedOffer) throws { try request("decline", offer: offer, checkCancellation: checkCancellation) { _, _ in } }

    func renew(_ offer: ConnectedOffer, checkDeadline: () throws -> Void) throws -> Bool {
        struct Grant: Decodable { let `continue`: Bool }
        return try request("renew", offer: offer, checkCancellation: { try self.checkCancellation(); try checkDeadline() }) { _, data in
            let grant = try JSONDecoder().decode(Grant.self, from: data)
            reportWorkflowRun(in: data, for: offer)
            return grant.continue
        }
    }

    private func reportWorkflowRun(in data: Data, for offer: ConnectedOffer) {
        struct Metadata: Decodable {
            let workflowRunID: Int64
            enum CodingKeys: String, CodingKey { case workflowRunID = "workflow_run_id" }
        }
        if let metadata = try? JSONDecoder().decode(Metadata.self, from: data), metadata.workflowRunID > 0 {
            onWorkflowRun(offer.runner, metadata.workflowRunID)
        }
    }

    private func request<T>(_ action: String, offer: ConnectedOffer?, checkCancellation check: () throws -> Void,
                            pollStop: RunnerPoolStop? = nil, eligible: () -> Bool = { true }, read: (Int, Data) throws -> T) throws -> T {
        do {
            let (status, data) = try performRequest(action, offer: offer, checkCancellation: check, pollStop: pollStop, eligible: eligible)
            let result = try read(status, data)
            connectionChanged(.connected, nil)
            return result
        } catch let overlap as ConnectedRunnerError where action == "poll" && overlap.isOverlappingPoll {
            throw overlap
        } catch is PollEligibilityChanged {
            throw PollEligibilityChanged()
        } catch is DecodingError {
            let error = ConnectedRunnerError.invalidResponse
            connectionChanged(.retrying, describeError(error))
            throw error
        } catch {
            if (error as? ConnectedRunnerError)?.httpStatus == 410 { connectionChanged(.connected, nil) }
            else if !isCancellation(error), (error as? ConnectedExecutionError)?.isOwnerInterruption != true {
                connectionChanged(isTransientConnectedFailure(error) ? .retrying : .failed, describeError(error))
            }
            throw error
        }
    }

    private func performRequest(_ action: String, offer: ConnectedOffer?, checkCancellation check: () throws -> Void,
                                pollStop: RunnerPoolStop?, eligible: () -> Bool) throws -> (Int, Data) {
        func checkRequest() throws {
            try check()
            if let deadline = maximumExecutionDeadline(), DispatchTime.now() >= deadline { throw CancellationError() }
        }
        try checkRequest()
        if let offer, offer.runnerPlatform != platform || offer.slot != slot { throw ConnectedRunnerError.invalidOffer }
        struct Body: Encodable {
            let deviceID: String, slot: Int, owner: String?, runner: String?
            enum CodingKeys: String, CodingKey { case deviceID = "device_id", slot, owner, runner }
        }
        let path = platform == .linux ? "v1/\(action)" : "v1/macos/\(action)"
        var req = URLRequest(url: server.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.httpBody = try JSONEncoder().encode(Body(deviceID: deviceID, slot: slot, owner: offer?.owner, runner: offer?.runner))
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = ConnectedHTTPResponse()
        let task = session.dataTask(with: req)
        task.delegate = response
        defer { task.cancel() }
        try pollStop?.check()
        guard eligible() else { throw PollEligibilityChanged() }
        task.resume()
        if let pollStop {
            try pollStop.withWakeSignal(response.completed) {
                while !response.finished {
                    try pollStop.check(); try checkRequest()
                    if !eligible() { if response.finished { break }; throw PollEligibilityChanged() }
                    let fallback = DispatchTime.now() + 5
                    _ = response.completed.wait(timeout: min(maximumExecutionDeadline() ?? fallback, fallback))
                }
                try pollStop.check()
            }
        } else {
            while response.completed.wait(timeout: .now() + .milliseconds(100)) == .timedOut { try checkRequest() }
        }
        try checkRequest()
        let (status, data) = try response.result()
        guard status == 200 || (action == "poll" && status == 204) else {
            throw ConnectedRunnerError.http(status, request: "POST /\(path) (\(platform.rawValue) ARM64 slot \(slot))",
                                            reason: Self.rejectionReason(in: data))
        }
        return (status, data)
    }

    // Only echo fixed protocol errors; other response bodies can contain credentials.
    private static let allowedReasons: Set<String> = [
        "unauthorized", "POST required", "invalid request", "invalid worker slot", "not found", "404 page not found",
        "one poll per worker slot", "device identity does not match", "device or coordinator identity does not match",
        "coordinator queue identity does not match; retain local recovery state",
        "only an unaccepted offer for this worker can be declined",
        "offer is no longer available; clean up without starting a runner",
        "assignment belongs to another worker slot",
        "coordinator is stopping; retry with the same recovery state",
        "coordinator operation failed; retain local recovery state",
        "GitHub has not confirmed an active runner; execution authorization was not renewed",
    ]

    private static func rejectionReason(in data: Data) -> String? {
        guard data.count <= 512,
              let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              allowedReasons.contains(msg) else { return nil }
        return msg
    }
}

private final class ConnectedHTTPResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let completed = RunnerWakeSignal()
    private let lock = NSLock()
    private var didFinish = false, data = Data(), status = 0, failure: ConnectedRunnerError?
    private static let maximumBytes = 2 * 1_024 * 1_024
    var finished: Bool { lock.withLock { didFinish } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let ok = lock.withLock {
            guard let http = response as? HTTPURLResponse else { failure = .transport; return false }
            status = http.statusCode
            guard response.expectedContentLength <= Self.maximumBytes else { failure = .responseTooLarge; return false }
            return true
        }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        let ok = lock.withLock {
            guard data.count + bytes.count <= Self.maximumBytes else { failure = .responseTooLarge; return false }
            data.append(bytes); return true
        }
        if !ok { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.withLock { if error != nil, failure == nil { failure = .transport }; didFinish = true }
        completed.signal()
    }

    func result() throws -> (Int, Data) {
        try lock.withLock { if let failure { throw failure }; return (status, data) }
    }
}
