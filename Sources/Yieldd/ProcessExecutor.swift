import Dispatch
import Darwin
import Foundation
import Synchronization

enum ProcessOutputCapture: Equatable, Sendable {
    case all
    case tail(maxBytes: Int)
}

struct ProcessRequest: Equatable, Sendable {
    let executableURL: URL
    let arguments: [String]
    // The executor writes this complete payload once. Keep it bounded; this is not a streaming API.
    let standardInput: Data?
    let timeout: TimeInterval?
    let outputCapture: ProcessOutputCapture
    let cancellable: Bool
    let ownershipDescriptor: Int32?

    init(
        executableURL: URL, arguments: [String], standardInput: Data? = nil,
        timeout: TimeInterval? = nil, outputCapture: ProcessOutputCapture = .all,
        cancellable: Bool = true, ownershipDescriptor: Int32? = nil
    ) {
        if let timeout { precondition(timeout.isFinite && timeout > 0) }
        if case let .tail(maxBytes) = outputCapture { precondition(maxBytes > 0) }
        self.executableURL = executableURL
        self.arguments = arguments
        self.standardInput = standardInput
        self.timeout = timeout
        self.outputCapture = outputCapture
        self.ownershipDescriptor = ownershipDescriptor
        self.cancellable = cancellable
    }
}

struct ProcessResult: Equatable, Sendable {
    let stdout: Data
    let stderr: Data
    let terminationReason: Process.TerminationReason
    let terminationStatus: Int32

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }

    @discardableResult
    func requireSuccess(for request: ProcessRequest) throws -> ProcessResult {
        switch terminationReason {
        case .exit where terminationStatus == 0: return self
        case .exit: throw ProcessExecutionError.nonZeroExit(request: request, result: self)
        default: throw ProcessExecutionError.terminatedBySignal(request: request, result: self)
        }
    }
}

enum CapturedStream: String, Hashable, Sendable { case stdout, stderr }

enum ProcessExecutionError: Error, LocalizedError {
    case launchFailed(request: ProcessRequest, underlying: any Error)
    case inputWriteFailed(request: ProcessRequest, underlying: any Error)
    case outputReadFailed(request: ProcessRequest, stream: CapturedStream, underlying: any Error)
    case waitFailed(request: ProcessRequest, underlying: any Error)
    case cancelled(request: ProcessRequest, result: ProcessResult, underlying: any Error)
    case executionDeadlineExceeded(request: ProcessRequest, result: ProcessResult?)
    case timedOut(request: ProcessRequest, result: ProcessResult)
    case nonZeroExit(request: ProcessRequest, result: ProcessResult)
    case terminatedBySignal(request: ProcessRequest, result: ProcessResult)

    var errorDescription: String? {
        switch self {
        case let .launchFailed(r, e): "Failed to launch \(r.executableURL.path): \(e.localizedDescription)"
        case let .inputWriteFailed(r, e): "Failed to write stdin to \(r.executableURL.path): \(e.localizedDescription)"
        case let .outputReadFailed(r, s, e): "Failed to read \(s.rawValue) from \(r.executableURL.path): \(e.localizedDescription)"
        case let .waitFailed(r, e): "Failed to wait for \(r.executableURL.path): \(e.localizedDescription)"
        case let .cancelled(r, res, e): failure(r.executableURL, "was cancelled: \(e.localizedDescription)", res.stderrText)
        case let .executionDeadlineExceeded(r, res):
            res.map { failure(r.executableURL, "exceeded its execution deadline", $0.stderrText) }
                ?? "Process \(r.executableURL.path) was not launched because its execution deadline had expired."
        case let .timedOut(r, res): failure(r.executableURL, "timed out after \(r.timeout ?? 0) seconds\(timeoutSubcommand(r))", res.stderrText)
        case let .nonZeroExit(r, res): failure(r.executableURL, "exited with status \(res.terminationStatus)", res.stderrText)
        case let .terminatedBySignal(r, res): failure(r.executableURL, "was terminated by signal \(res.terminationStatus)", res.stderrText)
        }
    }

    private func timeoutSubcommand(_ request: ProcessRequest) -> String {
        guard request.executableURL.lastPathComponent == "container" else { return "" }
        // Only fixed subcommands are safe to report; later arguments can contain credentials.
        let sub = request.arguments.prefix(2).joined(separator: " ")
        let safe = ["machine create", "machine inspect", "machine boot", "machine run",
                    "machine list", "machine delete", "system start", "system status"]
        return safe.contains(sub) ? " (\(sub))" : ""
    }

    private func failure(_ url: URL, _ reason: String, _ stderr: String) -> String {
        let detail = terminalSafeOutput(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        return detail.isEmpty ? "Process \(url.path) \(reason)." : "Process \(url.path) \(reason): \(detail)"
    }
}

protocol ProcessExecuting {
    func execute(_ request: ProcessRequest) throws -> ProcessResult
    func execute(_ request: ProcessRequest, checking: @escaping () throws -> Void) throws -> ProcessResult
}

extension ProcessExecuting {
    func execute(_ request: ProcessRequest, checking: @escaping () throws -> Void) throws -> ProcessResult {
        try checking()
        return try execute(request)
    }

    @discardableResult
    func run(
        _ executableURL: URL, _ arguments: [String], standardInput: Data? = nil,
        timeout: TimeInterval? = nil, outputCapture: ProcessOutputCapture = .all,
        cancellable: Bool = true, ownershipDescriptor: Int32? = nil
    ) throws -> ProcessResult {
        let request = ProcessRequest(
            executableURL: executableURL, arguments: arguments, standardInput: standardInput,
            timeout: timeout, outputCapture: outputCapture, cancellable: cancellable,
            ownershipDescriptor: ownershipDescriptor
        )
        return try execute(request).requireSuccess(for: request)
    }
}

struct ProcessExecutor: ProcessExecuting {
    private let terminationGracePeriod: TimeInterval
    private let cancellationPollInterval: TimeInterval
    private var checkCancellation: (() throws -> Void)?
    private let maximumExecutionDeadline: (@Sendable () -> DispatchTime?)?

    init(
        terminationGracePeriod: TimeInterval = 2, cancellationPollInterval: TimeInterval = 0.1,
        checkCancellation: (() throws -> Void)? = nil,
        maximumExecutionDeadline: (@Sendable () -> DispatchTime?)? = nil
    ) {
        precondition(terminationGracePeriod.isFinite && terminationGracePeriod >= 0)
        precondition(cancellationPollInterval.isFinite && cancellationPollInterval > 0)
        self.terminationGracePeriod = terminationGracePeriod
        self.cancellationPollInterval = cancellationPollInterval
        self.checkCancellation = checkCancellation
        self.maximumExecutionDeadline = maximumExecutionDeadline
    }

    func execute(_ request: ProcessRequest, checking: @escaping () throws -> Void) throws -> ProcessResult {
        try checking()
        var monitored = self
        monitored.checkCancellation = {
            try self.checkCancellation?()
            do { try checking() } catch { throw ProcessMonitorFailure(cause: error) }
        }
        do { return try monitored.execute(request) }
        catch let ProcessExecutionError.cancelled(_, _, failure as ProcessMonitorFailure) {
            throw failure.cause
        }
    }

    func execute(_ request: ProcessRequest) throws -> ProcessResult {
        if let limit = maximumExecutionDeadline?(), DispatchTime.now() >= limit {
            throw ProcessExecutionError.executionDeadlineExceeded(request: request, result: nil)
        }
        let stdinPipe = request.standardInput.map { _ in Pipe() }
        let stdoutPipe = Pipe(), stderrPipe = Pipe()
        let process: SpawnedProcess
        do {
            if let stdinPipe, fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 {
                throw ProcessExecutionError.inputWriteFailed(request: request, underlying: lastPOSIXError())
            }
            process = try spawn(request, stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
            try? stdinPipe?.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        } catch {
            for pipe in [stdinPipe, stdoutPipe, stderrPipe].compactMap({ $0 }) {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            throw (error as? ProcessExecutionError) ?? ProcessExecutionError.launchFailed(request: request, underlying: error)
        }

        let timeoutDeadline = request.timeout.map(deadline(after:))
        let continuousDeadline = request.timeout.map { continuousMonotonicSeconds() + $0 }
        let readers = [
            (CapturedStream.stdout, PipeReader(handle: stdoutPipe.fileHandleForReading, capture: request.outputCapture)),
            (.stderr, PipeReader(handle: stderrPipe.fileHandleForReading, capture: request.outputCapture)),
        ]
        let inputHandle = stdinPipe?.fileHandleForWriting
        let inputResult = Mutex<Result<Void, any Error>?>(nil)
        let group = DispatchGroup()

        for (_, reader) in readers {
            group.enter()
            Thread.detachNewThread { reader.readToEnd(); group.leave() }
        }
        if let standardInput = request.standardInput, let inputHandle {
            group.enter()
            Thread.detachNewThread {
                let result = Result<Void, any Error> {
                    try inputHandle.write(contentsOf: standardInput)
                    try inputHandle.close()
                }
                if case .failure = result { try? inputHandle.close() }
                inputResult.withLock { $0 = result }
                group.leave()
            }
        }

        var outcome = waitForCompletion(
            deadline: timeoutDeadline, continuousDeadline: continuousDeadline,
            cancellable: request.cancellable, wait: process.wait, waitIndefinitely: process.waitUntilExit
        )
        if case .exited = outcome {
            outcome = waitForCompletion(
                deadline: timeoutDeadline, continuousDeadline: continuousDeadline,
                cancellable: request.cancellable, wait: { group.wait(timeout: $0) }, waitIndefinitely: group.wait
            )
        }
        if case .exited = outcome {} else {
            terminate(process)
            for (_, reader) in readers { reader.cancel() }
            try? inputHandle?.close()
            group.wait()
        }

        let exit: SpawnedProcessExit
        do { exit = try process.result().get() }
        catch { throw ProcessExecutionError.waitFailed(request: request, underlying: error) }

        var output: [CapturedStream: Data] = [:]
        for (stream, reader) in readers {
            do { output[stream] = try reader.result().get() }
            catch { throw ProcessExecutionError.outputReadFailed(request: request, stream: stream, underlying: error) }
        }
        let result = ProcessResult(
            stdout: output[.stdout] ?? Data(), stderr: output[.stderr] ?? Data(),
            terminationReason: exit.reason, terminationStatus: exit.status
        )
        switch outcome {
        case .executionDeadlineExceeded: throw ProcessExecutionError.executionDeadlineExceeded(request: request, result: result)
        case .timedOut: throw ProcessExecutionError.timedOut(request: request, result: result)
        case let .cancelled(error): throw ProcessExecutionError.cancelled(request: request, result: result, underlying: error)
        case .exited: break
        }
        if case let .failure(error)? = inputResult.withLock({ $0 }),
           result.terminationReason == .exit, result.terminationStatus == 0, !isBrokenPipe(error) {
            throw ProcessExecutionError.inputWriteFailed(request: request, underlying: error)
        }
        return result
    }

    private func spawn(_ request: ProcessRequest, stdin: Pipe?, stdout: Pipe, stderr: Pipe) throws -> SpawnedProcess {
        var actions: posix_spawn_file_actions_t?
        try requirePOSIX(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }

        if let stdin {
            try requirePOSIX(posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, STDIN_FILENO))
        } else {
            try requirePOSIX("/dev/null".withCString { posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0) })
        }
        try requirePOSIX(posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO))
        try requirePOSIX(posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO))
        if let fd = request.ownershipDescriptor {
            // Keep recovery excluded while an orphaned create can still publish its guest.
            try requirePOSIX(posix_spawn_file_actions_addinherit_np(&actions, fd))
        }

        var attrs: posix_spawnattr_t?
        try requirePOSIX(posix_spawnattr_init(&attrs))
        defer { posix_spawnattr_destroy(&attrs) }
        var defaultSignals = sigset_t(), signalMask = sigset_t()
        sigemptyset(&defaultSignals); sigemptyset(&signalMask)
        for sig in [SIGINT, SIGTERM, SIGHUP] { sigaddset(&defaultSignals, sig) }
        try requirePOSIX(posix_spawnattr_setsigdefault(&attrs, &defaultSignals))
        try requirePOSIX(posix_spawnattr_setsigmask(&attrs, &signalMask))
        // Place the child in its own process group before exec so terminate() can signal the whole tree.
        try requirePOSIX(posix_spawnattr_setpgroup(&attrs, 0))
        try requirePOSIX(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)))

        var argv: [UnsafeMutablePointer<CChar>?] = []
        defer { for case let arg? in argv { free(arg) } }
        for arg in [request.executableURL.path] + request.arguments {
            guard let copy = arg.withCString({ strdup($0) }) else { throw POSIXError(.ENOMEM) }
            argv.append(copy)
        }
        argv.append(nil)

        var pid: pid_t = 0
        let status = request.executableURL.path.withCString { path in
            argv.withUnsafeMutableBufferPointer { posix_spawn(&pid, path, &actions, &attrs, $0.baseAddress, environ) }
        }
        try requirePOSIX(status)
        return SpawnedProcess(pid: pid)
    }

    private func waitForCompletion(
        deadline: DispatchTime?, continuousDeadline: TimeInterval?, cancellable: Bool,
        wait: (DispatchTime) -> DispatchTimeoutResult, waitIndefinitely: () -> Void
    ) -> ProcessWaitOutcome {
        let polls = cancellable && checkCancellation != nil
        guard polls || maximumExecutionDeadline != nil || continuousDeadline != nil else {
            waitIndefinitely()
            return .exited
        }
        while true {
            if wait(.now()) == .success { return .exited }
            if polls {
                do { try checkCancellation?() } catch { return .cancelled(error) }
            }
            let executionDeadline = maximumExecutionDeadline?()
            var pollLimit = self.deadline(after: cancellationPollInterval)
            if let deadline { pollLimit = min(pollLimit, deadline) }
            if let executionDeadline { pollLimit = min(pollLimit, executionDeadline) }
            if wait(pollLimit) == .success { return .exited }

            let now = DispatchTime.now()
            if let executionDeadline, now >= executionDeadline { return .executionDeadlineExceeded }
            if let continuousDeadline, continuousMonotonicSeconds() >= continuousDeadline { return .timedOut }
            if let deadline, now >= deadline { return .timedOut }
        }
    }

    private func terminate(_ process: SpawnedProcess) {
        // Descendants inherit this group unless they deliberately move themselves elsewhere.
        let pid = process.pid
        _ = Darwin.kill(-pid, SIGTERM)
        let grace = deadline(after: terminationGracePeriod)
        let pause = DispatchSemaphore(value: 0)
        while processGroupExists(pid), DispatchTime.now() < grace {
            let step = min(grace, deadline(after: cancellationPollInterval))
            if process.wait(timeout: step) == .success, processGroupExists(pid) { _ = pause.wait(timeout: step) }
        }
        if processGroupExists(pid) { _ = Darwin.kill(-pid, SIGKILL) }
        process.waitUntilExit()
    }

    private func processGroupExists(_ pgid: pid_t) -> Bool {
        Darwin.kill(-pgid, 0) == 0 || errno == EPERM
    }

    private func deadline(after interval: TimeInterval) -> DispatchTime {
        let ns = (interval * 1_000_000_000).rounded(.up)
        guard ns.isFinite, ns >= 0, ns < Double(UInt64.max) else { return .distantFuture }
        let now = DispatchTime.now().uptimeNanoseconds, delta = UInt64(ns)
        return delta <= UInt64.max - now ? DispatchTime(uptimeNanoseconds: now + delta) : .distantFuture
    }

    private func isBrokenPipe(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        while let err = current {
            if err.domain == NSPOSIXErrorDomain, err.code == Int(EPIPE) { return true }
            current = err.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

private struct ProcessMonitorFailure: Error { let cause: any Error }
private enum ProcessWaitOutcome { case exited, timedOut, executionDeadlineExceeded, cancelled(any Error) }
private struct SpawnedProcessExit: Sendable { let reason: Process.TerminationReason; let status: Int32 }

private final class SpawnedProcess: @unchecked Sendable {
    let pid: pid_t
    private let completion = DispatchGroup()
    private let stored = Mutex<Result<SpawnedProcessExit, any Error>?>(nil)

    init(pid: pid_t) {
        self.pid = pid
        completion.enter()
        Thread.detachNewThread { [self] in
            let res = Result { try Self.waitForExit(pid) }
            stored.withLock { $0 = res }
            completion.leave()
        }
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult { completion.wait(timeout: timeout) }
    func waitUntilExit() { completion.wait() }
    func result() -> Result<SpawnedProcessExit, any Error> { stored.withLock { $0! } }

    private static func waitForExit(_ pid: pid_t) throws -> SpawnedProcessExit {
        var status: Int32 = 0
        while true {
            let r = waitpid(pid, &status, 0)
            if r == pid { break }
            if r == -1, errno == EINTR { continue }
            throw lastPOSIXError()
        }
        let sig = status & 0o177
        return sig == 0 ? SpawnedProcessExit(reason: .exit, status: (status >> 8) & 0xff)
                        : SpawnedProcessExit(reason: .uncaughtSignal, status: sig)
    }
}

private final class PipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let maximumBytes: Int?
    private let state = Mutex<(cancelled: Bool, result: Result<Data, any Error>?)>((false, nil))

    init(handle: FileHandle, capture: ProcessOutputCapture) {
        self.handle = handle
        self.maximumBytes = if case let .tail(maxBytes) = capture { maxBytes } else { nil }
    }

    func readToEnd() {
        var storage = Data()
        let result: Result<Data, any Error>
        do {
            while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 64 * 1_024) }), !chunk.isEmpty {
                storage.append(chunk)
                if let max = maximumBytes, storage.count > max, storage.count - max >= max { storage = Data(storage.suffix(max)) }
            }
            if let max = maximumBytes, storage.count > max { storage = Data(storage.suffix(max)) }
            result = .success(storage)
        } catch {
            if let max = maximumBytes, storage.count > max { storage = Data(storage.suffix(max)) }
            result = state.withLock { $0.cancelled ? .success(storage) : .failure(error) }
        }
        try? handle.close()
        state.withLock { $0.result = result }
    }

    func result() -> Result<Data, any Error> { state.withLock { $0.result! } }
    func cancel() { state.withLock { $0.cancelled = true }; try? handle.close() }
}
