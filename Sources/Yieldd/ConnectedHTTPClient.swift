import Foundation

final class ConnectedHTTPClient {
    let server: URL
    let deviceID: String
    let token: String
    let checkCancellation: () throws -> Void
    let platform: RunnerPlatform
    let slot: Int
    let maximumExecutionDeadline: () -> DispatchTime?
    let connectionChanged: (AgentConnectionState, String?) -> Void
    private let session: URLSession

    init(server: URL, deviceID: String, token: String, platform: RunnerPlatform = .linux, slot: Int = 0, checkCancellation: @escaping () throws -> Void, maximumExecutionDeadline: @escaping () -> DispatchTime? = { nil }, connectionChanged: @escaping (AgentConnectionState, String?) -> Void = { _, _ in }) {
        self.server = server
        self.deviceID = deviceID
        self.token = token
        self.platform = platform
        self.slot = slot
        self.maximumExecutionDeadline = maximumExecutionDeadline
        self.connectionChanged = connectionChanged
        self.checkCancellation = checkCancellation
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 65
        configuration.timeoutIntervalForResource = 70
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    static func serverURL(_ value: String) throws -> URL {
        guard var components = URLComponents(string: value) else { throw ConnectedRunnerError.invalidServer }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.port == (components.scheme == "https" ? 443 : 80) { components.port = nil }
        guard let url = components.url, let host = url.host, !host.isEmpty,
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
        try request("complete", offer: offer, checkCancellation: {}) { _, _ in }
    }

    func decline(_ offer: ConnectedOffer) throws {
        try request("decline", offer: offer, checkCancellation: checkCancellation) { _, _ in }
    }

    func renewWithMetadata(_ offer: ConnectedOffer, checkDeadline: () throws -> Void) throws -> ConnectedAuthorizationRenewal {
        struct Authorization: Decodable {
            let `continue`: Bool
            let workflowRunID: Int64?

            enum CodingKeys: String, CodingKey {
                case `continue`
                case workflowRunID = "workflow_run_id"
            }
        }
        return try request("renew", offer: offer, checkCancellation: {
            try self.checkCancellation()
            try checkDeadline()
        }) { _, data in
            let decoded = try JSONDecoder().decode(Authorization.self, from: data)
            return ConnectedAuthorizationRenewal(shouldContinue: decoded.continue, workflowRunID: decoded.workflowRunID)
        }
    }

    private func request<T>(_ action: String, offer: ConnectedOffer?, checkCancellation check: () throws -> Void,
                            pollStop: RunnerPoolStop? = nil, eligible: () -> Bool = { true },
                            read: (Int, Data) throws -> T) throws -> T {
        do {
            let (status, data) = try performRequest(action, offer: offer, checkCancellation: check, pollStop: pollStop, eligible: eligible)
            let result = try read(status, data)
            connectionChanged(.connected, nil)
            return result
        } catch let overlap as ConnectedRunnerError where action == "poll" && overlap.isOverlappingPoll {
            // The slot loop reports this only if it has to enter ordinary retry.
            throw overlap
        } catch is PollEligibilityChanged {
            throw PollEligibilityChanged()
        } catch is DecodingError {
            let error = ConnectedRunnerError.invalidResponse
            connectionChanged(.retrying, describeError(error))
            throw error
        } catch {
            if (error as? ConnectedRunnerError)?.httpStatus == 410 {
                connectionChanged(.connected, nil)
            } else if !isCancellation(error), (error as? ConnectedExecutionError)?.isOwnerInterruption != true {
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
            let deviceID: String
            let slot: Int
            let owner: String?
            let runner: String?

            enum CodingKeys: String, CodingKey {
                case deviceID = "device_id"
                case slot, owner, runner
            }
        }
        let body = Body(deviceID: deviceID, slot: slot, owner: offer?.owner, runner: offer?.runner)
        let path = platform == .linux ? "v1/\(action)" : "v1/macos/\(action)"
        var request = URLRequest(url: server.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let response = ConnectedHTTPResponse()
        let task = session.dataTask(with: request)
        task.delegate = response
        defer { task.cancel() }
        try pollStop?.check()
        guard eligible() else { throw PollEligibilityChanged() }
        task.resume()
        if let pollStop {
            try pollStop.withWakeSignal(response.completed) {
                while !response.finished {
                    try pollStop.check()
                    try checkRequest()
                    if !eligible() {
                        if response.finished { break }
                        throw PollEligibilityChanged()
                    }
                    let fallback = DispatchTime.now() + 5
                    _ = response.completed.wait(timeout: min(maximumExecutionDeadline() ?? fallback, fallback))
                }
                try pollStop.check()
            }
        } else {
            while response.completed.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
                try checkRequest()
            }
        }
        try checkRequest()
        let (status, data) = try response.result()
        guard status == 200 || (action == "poll" && status == 204) else {
            throw ConnectedRunnerError.http(status,
                request: "POST /\(path) (\(platform.rawValue) ARM64 slot \(slot))",
                reason: Self.rejectionReason(in: data))
        }
        return (status, data)
    }

    private static func rejectionReason(in data: Data) -> String? {
        guard data.count <= 512,
              let message = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // Only echo fixed protocol errors; other response bodies can contain credentials.
        switch message {
        case "unauthorized", "POST required", "invalid request", "invalid worker slot", "not found", "404 page not found",
             "one poll per worker slot", "offer no longer has confirmed demand",
             "device identity does not match",
             "device or coordinator identity does not match",
             "coordinator queue identity does not match; retain local recovery state",
             "only an unaccepted offer for this worker can be declined",
             "offer is no longer available; clean up without starting a runner",
             "assignment belongs to another worker slot",
             "coordinator is stopping; retry with the same recovery state",
             "coordinator operation failed; retain local recovery state",
             "GitHub has not confirmed an active runner; execution authorization was not renewed":
            return message
        default:
            return nil
        }
    }
}

// URLSession callbacks and the synchronous command share only lock-protected response state.
private final class ConnectedHTTPResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let completed = RunnerWakeSignal()
    private let lock = NSLock()
    private var didFinish = false
    var finished: Bool { lock.withLock { didFinish } }

    private var data = Data()
    private var status = 0
    private var failure: ConnectedRunnerError?
    private static let maximumBytes = 2 * 1_024 * 1_024

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let allowed = lock.withLock {
            guard let http = response as? HTTPURLResponse else { failure = .transport; return false }
            status = http.statusCode
            guard response.expectedContentLength <= Self.maximumBytes else { failure = .responseTooLarge; return false }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        let allowed = lock.withLock {
            guard data.count + bytes.count <= Self.maximumBytes else { failure = .responseTooLarge; return false }
            data.append(bytes)
            return true
        }
        if !allowed { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.withLock {
            if error != nil, failure == nil { failure = .transport }
            didFinish = true
        }
        completed.signal()
    }

    func result() throws -> (Int, Data) {
        try lock.withLock {
            if let failure { throw failure }
            return (status, data)
        }
    }
}
