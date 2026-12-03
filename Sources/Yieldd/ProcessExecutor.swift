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
    case cancelled(request: ProcessRequest, result: ProcessResult?, underlying: any Error)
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
        case let .cancelled(r, res, e): failure(r.executableURL, "was cancelled: \(e.localizedDescription)", res?.stderrText ?? "")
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
        if !request.cancellable {
            try checking()
            return try execute(request)
        }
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
        if request.cancellable {
            do { try checkCancellation?() }
            catch { throw ProcessExecutionError.cancelled(request: request, result: nil, underlying: error) }
        }
        let stdinPipe = request.standardInput.map { _ in Pipe() }
        let stdoutPipe = Pipe(), stderrPipe = Pipe()
        let wakeup = Pipe()
        let cancellationFD = wakeup.fileHandleForReading.fileDescriptor
        defer { try? wakeup.fileHandleForReading.close(); try? wakeup.fileHandleForWriting.close() }
        let process: SpawnedProcess
        do {
            for handle in [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading,
                           wakeup.fileHandleForReading, wakeup.fileHandleForWriting] {
                try configurePipeDescriptor(handle.fileDescriptor)
            }
            if let stdinPipe {
                let fd = stdinPipe.fileHandleForWriting.fileDescriptor
                try configurePipeDescriptor(fd)
                guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
                    throw ProcessExecutionError.inputWriteFailed(request: request, underlying: lastPOSIXError())
                }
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
        defer { process.reap() }

        let timeoutDeadline = request.timeout.map(deadline(after:))
        let continuousDeadline = request.timeout.map { continuousMonotonicSeconds() + $0 }
        let outputResults = Mutex<[CapturedStream: Result<Data, any Error>]>([:])
        let inputResult = Mutex<Result<Void, any Error>?>(nil)
        let group = DispatchGroup()

        for (stream, handle) in [(CapturedStream.stdout, stdoutPipe.fileHandleForReading), (.stderr, stderrPipe.fileHandleForReading)] {
            group.enter()
            Thread.detachNewThread {
                let output = Result { try readProcessOutput(from: handle, capture: request.outputCapture, cancellationFD: cancellationFD) }
                outputResults.withLock { $0[stream] = output }
                group.leave()
            }
        }
        if let standardInput = request.standardInput, let inputHandle = stdinPipe?.fileHandleForWriting {
            group.enter()
            Thread.detachNewThread {
                let result = Result { try writeProcessInput(standardInput, to: inputHandle, cancellationFD: cancellationFD) }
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
            // EOF wakes every pipe worker, including one that has not entered poll yet.
            try? wakeup.fileHandleForWriting.close()
            group.wait()
        }

        let exit: SpawnedProcessExit
        do { exit = try process.result().get() }
        catch { throw ProcessExecutionError.waitFailed(request: request, underlying: error) }

        func output(_ stream: CapturedStream) throws -> Data {
            do { return try outputResults.withLock { try $0[stream]!.get() } }
            catch { throw ProcessExecutionError.outputReadFailed(request: request, stream: stream, underlying: error) }
        }
        let result = try ProcessResult(
            stdout: output(.stdout), stderr: output(.stderr),
            terminationReason: exit.reason, terminationStatus: exit.status
        )
        switch outcome {
        case .executionDeadlineExceeded: throw ProcessExecutionError.executionDeadlineExceeded(request: request, result: result)
        case .timedOut: throw ProcessExecutionError.timedOut(request: request, result: result)
        case let .cancelled(error): throw ProcessExecutionError.cancelled(request: request, result: result, underlying: error)
        case .exited: break
        }
        if case let .failure(error)? = inputResult.withLock({ $0 }),
           result.terminationReason == .exit, result.terminationStatus == 0 {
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
        while hasLiveMembers(process), DispatchTime.now() < grace {
            let step = min(grace, deadline(after: cancellationPollInterval))
            if process.wait(timeout: step) == .success, hasLiveMembers(process) { _ = pause.wait(timeout: step) }
        }
        if hasLiveMembers(process) { _ = Darwin.kill(-pid, SIGKILL) }
        process.waitUntilExit()
    }

    private func hasLiveMembers(_ process: SpawnedProcess) -> Bool {
        // Darwin returns EPERM for a group containing only its zombie leader.
        process.wait(timeout: .now()) != .success || Darwin.kill(-process.pid, 0) == 0
    }

    private func deadline(after interval: TimeInterval) -> DispatchTime {
        let ns = (interval * 1_000_000_000).rounded(.up)
        guard ns.isFinite, ns >= 0, ns < Double(UInt64.max) else { return .distantFuture }
        let now = DispatchTime.now().uptimeNanoseconds, delta = UInt64(ns)
        return delta <= UInt64.max - now ? DispatchTime(uptimeNanoseconds: now + delta) : .distantFuture
    }
}

private struct ProcessMonitorFailure: Error { let cause: any Error }
private enum ProcessWaitOutcome { case exited, timedOut, executionDeadlineExceeded, cancelled(any Error) }
struct SpawnedProcessExit: Sendable { let reason: Process.TerminationReason; let status: Int32 }

func waitForProcessExit(of pid: pid_t, onWait: () -> Void = {}) throws -> SpawnedProcessExit {
    // Keep the leader waitable until group signalling and pipe cleanup finish.
    var unexpectedDelay: TimeInterval = 0.005
    while true {
        onWait()
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 {
            if errno == EINTR { continue }
            throw lastPOSIXError()
        }
        if info.si_pid == pid {
            switch info.si_code {
            case CLD_EXITED: return SpawnedProcessExit(reason: .exit, status: info.si_status)
            case CLD_KILLED, CLD_DUMPED: return SpawnedProcessExit(reason: .uncaughtSignal, status: info.si_status)
            case CLD_STOPPED:
                // Darwin can return a stop even for WEXITED. Consume only that notification.
                var stopped = siginfo_t()
                var result: Int32
                repeat {
                    result = waitid(P_PID, id_t(pid), &stopped, WSTOPPED | WNOHANG)
                } while result == -1 && errno == EINTR
                if result == 0, stopped.si_pid == pid {
                    unexpectedDelay = 0.005
                    continue
                }
            default: break
            }
        }
        Thread.sleep(forTimeInterval: unexpectedDelay)
        unexpectedDelay = min(unexpectedDelay * 2, 0.1)
    }
}

private final class SpawnedProcess: @unchecked Sendable {
    let pid: pid_t
    private let completion = DispatchGroup()
    private let stored = Mutex<Result<SpawnedProcessExit, any Error>?>(nil)

    init(pid: pid_t) {
        self.pid = pid
        completion.enter()
        Thread.detachNewThread { [self] in
            let res = Result { try waitForProcessExit(of: pid) }
            stored.withLock { $0 = res }
            completion.leave()
        }
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult { completion.wait(timeout: timeout) }
    func waitUntilExit() { completion.wait() }
    func result() -> Result<SpawnedProcessExit, any Error> { stored.withLock { $0! } }

    func reap() {
        completion.wait()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }
}

private func configurePipeDescriptor(_ fd: Int32) throws {
    let flags = fcntl(fd, F_GETFL)
    guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
          fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else { throw lastPOSIXError() }
}

private func waitForPipe(_ fd: Int32, events: Int32, cancellationFD: Int32) throws -> Bool {
    var descriptors = [pollfd(fd: fd, events: Int16(events), revents: 0),
                       pollfd(fd: cancellationFD, events: Int16(POLLIN), revents: 0)]
    while poll(&descriptors, 2, -1) == -1 {
        if errno != EINTR { throw lastPOSIXError() }
    }
    // After every writer closes, only finite buffered output remains. Preserve it on cancellation.
    if events == POLLIN, descriptors[0].revents & Int16(POLLHUP) != 0 { return true }
    return descriptors[1].revents == 0
}

private func readProcessOutput(from handle: FileHandle, capture: ProcessOutputCapture, cancellationFD: Int32) throws -> Data {
    defer { try? handle.close() }
    let fd = handle.fileDescriptor
    let maximumBytes: Int? = if case let .tail(maxBytes) = capture { maxBytes } else { nil }
    var storage = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while try waitForPipe(fd, events: POLLIN, cancellationFD: cancellationFD) {
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            throw lastPOSIXError()
        }
        buffer.withUnsafeBufferPointer {
            let bytes = $0.prefix(count)
            if let maximumBytes, count >= maximumBytes {
                storage = Data(bytes.suffix(maximumBytes))
            } else {
                storage.append(UnsafeBufferPointer(rebasing: bytes))
                if let maximumBytes, storage.count > maximumBytes, storage.count - maximumBytes >= maximumBytes {
                    storage = Data(storage.suffix(maximumBytes))
                }
            }
        }
    }
    if let maximumBytes, storage.count > maximumBytes { return Data(storage.suffix(maximumBytes)) }
    return storage
}

private func writeProcessInput(_ input: Data, to handle: FileHandle, cancellationFD: Int32) throws {
    defer { try? handle.close() }
    let fd = handle.fileDescriptor
    try input.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            guard try waitForPipe(fd, events: POLLOUT, cancellationFD: cancellationFD) else { return }
            let count = Darwin.write(fd, base + offset, bytes.count - offset)
            if count < 0 {
                if errno == EPIPE { return }
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw lastPOSIXError()
            }
            offset += count
        }
    }
}
