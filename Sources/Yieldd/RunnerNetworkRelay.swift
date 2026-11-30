import Darwin
import Foundation

private final class RelayStopSignal: @unchecked Sendable {
    private let condition = NSCondition()
    private var exited = false, stopDeadlines: [DispatchTime] = []

    func signalExited() { condition.withLock { exited = true; condition.broadcast() } }
    func enterStop(deadline: DispatchTime?) {
        guard let deadline else { return }
        condition.withLock { stopDeadlines.append(deadline); condition.broadcast() }
    }
    func leaveStop(deadline: DispatchTime?) {
        guard let deadline else { return }
        condition.withLock { if let idx = stopDeadlines.firstIndex(of: deadline) { stopDeadlines.remove(at: idx); condition.broadcast() } }
    }

    func waitForExit(defaultSeconds: TimeInterval, stageFraction: Double?, callerDeadline: DispatchTime? = nil) {
        let start = DispatchTime.now()
        condition.withLock {
            while !exited {
                let limit: DispatchTime
                if let deadline = (stageFraction == nil ? callerDeadline : stopDeadlines.min()) {
                    if let fraction = stageFraction {
                        limit = min(start + min(defaultSeconds, max(0, Self.seconds(from: start, to: deadline)) * fraction), deadline)
                    } else {
                        limit = min(start + defaultSeconds, deadline)
                    }
                } else { limit = start + defaultSeconds }
                let remaining = Self.seconds(from: .now(), to: limit)
                if remaining <= 0 { return }
                condition.wait(until: Date(timeIntervalSinceNow: remaining))
            }
        }
    }

    private static func seconds(from start: DispatchTime, to end: DispatchTime) -> TimeInterval {
        end > start ? Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000 : 0
    }
}

final class RunnerNetworkRelay: @unchecked Sendable {
    let socketURL: URL, sshSocketURL: URL
    private let directoryURL: URL, process = Process(), lifetime = Pipe(), readiness = Pipe()
    private let lock = NSLock(), stopSignal = RelayStopSignal()
    private var launched = false, removed = false

    static func start(executableURL: URL, directory: URL, identity: (runner: String, platform: String)? = nil,
                      cacheSocket: URL? = nil, startupTimeout: TimeInterval = 5,
                      checkCancellation: () throws -> Void = {}) throws -> RunnerNetworkRelay {
        precondition(startupTimeout.isFinite && startupTimeout > 0)
        try checkCancellation()
        let relay = try RunnerNetworkRelay(executableURL: executableURL, directory: directory, identity: identity, cacheSocket: cacheSocket)
        do {
            try relay.lock.withLock { try relay.launch(timeout: startupTimeout, checkCancellation: checkCancellation) }
            return relay
        } catch {
            do { try relay.stop() } catch let cleanup { throw RunnerNetworkRelayError.startAndCleanupFailed(start: error, cleanup: cleanup) }
            throw error
        }
    }

    private init(executableURL: URL, directory: URL, identity: (runner: String, platform: String)?, cacheSocket: URL?) throws {
        guard directory.path.utf8.count + "/n.ssh".utf8.count < 104 else { throw RunnerNetworkRelayError.socketPathTooLong }
        try Self.requirePrivateDirectory(directory)
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else { throw POSIXError(.ENOTEMPTY) }
        directoryURL = directory
        socketURL = directoryURL.appendingPathComponent("n")
        sshSocketURL = socketURL.appendingPathExtension("ssh")
        process.executableURL = executableURL
        var args = ["--socket", socketURL.path]
        if let identity { args += ["--runner", identity.runner, "--platform", identity.platform.lowercased()] }
        if let cacheSocket { args += ["--cache-socket", cacheSocket.path] }
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = lifetime; process.standardOutput = readiness; process.standardError = FileHandle.standardError
        process.terminationHandler = { [stopSignal] _ in stopSignal.signalExited() }
    }

    private func launch(timeout: TimeInterval, checkCancellation: () throws -> Void) throws {
        for handle in [lifetime.fileHandleForReading, lifetime.fileHandleForWriting, readiness.fileHandleForReading, readiness.fileHandleForWriting] {
            guard fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw lastPOSIXError() }
        }
        let fd = readiness.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw lastPOSIXError() }
        try process.run(); launched = true
        try lifetime.fileHandleForReading.close(); try readiness.fileHandleForWriting.close()

        let deadline = continuousMonotonicSeconds() + timeout
        var payload = Data(), buffer = [UInt8](repeating: 0, count: 1_025)
        while true {
            try checkCancellation(); try requireRunningLocked()
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                payload.append(contentsOf: buffer.prefix(count))
                guard payload.count <= 1_024 else { throw RunnerNetworkRelayError.invalidReadiness }
                if payload.contains(10) {
                    struct Ready: Decodable { let version: Int; let ssh: String }
                    guard let ready = try? JSONDecoder().decode(Ready.self, from: payload), ready.version == 2,
                          ready.ssh == sshSocketURL.path else { throw RunnerNetworkRelayError.invalidReadiness }
                    try requireRunningLocked(); return
                }
            } else if count == 0 { throw RunnerNetworkRelayError.invalidReadiness }
            else if errno != EAGAIN && errno != EINTR { throw lastPOSIXError() }
            guard continuousMonotonicSeconds() < deadline else { throw RunnerNetworkRelayError.startupTimedOut }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 20) < 0, errno != EINTR { throw lastPOSIXError() }
        }
    }

    func check() throws { try lock.withLock { try requireRunningLocked() } }
    var isRunning: Bool { lock.withLock { launched && process.isRunning } }

    private func requireRunningLocked() throws {
        guard launched, process.isRunning else { throw RunnerNetworkRelayError.exited(status: launched ? process.terminationStatus : nil) }
    }

    func stop(deadline: DispatchTime? = nil) throws {
        stopSignal.enterStop(deadline: deadline)
        let awaitingExit = try lock.withLock {
            defer { stopSignal.leaveStop(deadline: deadline) }
            guard !removed else { return false }
            try? lifetime.fileHandleForWriting.close()
            if launched, process.isRunning {
                stopSignal.waitForExit(defaultSeconds: 1, stageFraction: 0.25)
                if process.isRunning { process.terminate(); stopSignal.waitForExit(defaultSeconds: 1, stageFraction: 0.35) }
                if process.isRunning {
                    guard kill(process.processIdentifier, SIGKILL) == 0 || errno == ESRCH else { throw lastPOSIXError() }
                    return true
                }
            }
            return false
        }
        if awaitingExit { stopSignal.waitForExit(defaultSeconds: 2, stageFraction: nil, callerDeadline: deadline) }
        try lock.withLock {
            guard !removed else { return }
            guard !launched || !process.isRunning else { throw RunnerNetworkRelayError.stopTimedOut }
            try? lifetime.fileHandleForReading.close()
            try? readiness.fileHandleForReading.close()
            try? readiness.fileHandleForWriting.close()
            do { try FileManager.default.removeItem(at: directoryURL) } catch CocoaError.fileNoSuchFile {}
            removed = true
        }
    }

    deinit { try? stop() }

    // Ignore TMPDIR: this OS-provided parent is private to the current user and short enough for Unix sockets; shared /tmp permits squatting.
    static func userTemporaryDirectory() throws -> URL {
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 0 else { throw lastPOSIXError() }
        var path = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, size) == size else { throw lastPOSIXError() }
        let url = URL(fileURLWithPath: String(decoding: path.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self))
        try requirePrivateDirectory(url)
        return url
    }

    static func requirePrivateDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw lastPOSIXError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700, info.st_uid == getuid() else { throw POSIXError(.EACCES) }
    }
}

enum RunnerNetworkRelayError: Error, LocalizedError {
    case socketPathTooLong, invalidReadiness, startupTimedOut, exited(status: Int32?), stopTimedOut
    case startAndCleanupFailed(start: any Error, cleanup: any Error)

    var errorDescription: String? {
        switch self {
        case .socketPathTooLong: "The relay socket path is too long. Use a shorter temporary directory."
        case .invalidReadiness: "The network relay returned an invalid or unsupported readiness response."
        case .startupTimedOut: "The network relay did not become ready before the startup deadline."
        case let .exited(s): "The network relay is not running\(s.map { " (exit status \($0))" } ?? "")."
        case .stopTimedOut: "Network relay termination was not confirmed before the shutdown deadline. Its socket directory was retained for another cleanup attempt."
        case let .startAndCleanupFailed(s, c): "Network relay startup failed: \(s.localizedDescription). Cleanup also failed: \(c.localizedDescription)"
        }
    }
}
