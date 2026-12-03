import Darwin
import Foundation
import Synchronization
import Testing
@testable import Yieldd

private func cmd(_ path: String, _ args: [String] = [], input: Data? = nil, timeout: TimeInterval? = nil,
                 outputCapture: ProcessOutputCapture = .all, cancellable: Bool = true) -> ProcessRequest {
    ProcessRequest(executableURL: URL(fileURLWithPath: path), arguments: args, standardInput: input,
                   timeout: timeout, outputCapture: outputCapture, cancellable: cancellable)
}

@Test
func monitoredProcessPropagatesRelayFailureInsteadOfCancellation() throws {
    let temp = try TempDirectory(prefix: "yieldd-monitor")
    let pidURL = temp.child("group.pid")
    defer { killRecordedGroup(at: pidURL) }
    let req = cmd("/bin/sh", ["-c", "echo $$ > \"$1\"; exec /bin/sleep 30", "yieldd-monitor-test", pidURL.path], timeout: 2)
    let error = try #require(#expect(throws: RunnerNetworkRelayError.self) {
        try ProcessExecutor(terminationGracePeriod: 0, cancellationPollInterval: 0.01).execute(req) {
            if recordedPID(at: pidURL) != nil { throw RunnerNetworkRelayError.exited(status: 9) }
        }
    })
    #expect(!isCancellation(error))
    #expect(waitForProcessGroupExit(try #require(recordedPID(at: pidURL))))
}

@Test
func monitoredExecutionDoesNotRecheckAfterReturningSuccess() throws {
    var checks = 0
    let result = processResult()
    let executor = RecordingProcessExecutor(outcomes: [.success(result)])
    #expect(try executor.execute(cmd("/usr/bin/true")) {
        checks += 1
        if checks > 1 { throw RunnerNetworkRelayError.exited(status: 9) }
    } == result)
    #expect(checks == 1)
}

@Test
func preSpawnCancellationPreservesCauseWithoutLaunching() throws {
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/nonexistent/yieldd-must-not-spawn"),
                                 arguments: [])
    let executor = ProcessExecutor(checkCancellation: { throw CancellationError() })
    let error = try #require(#expect(throws: ProcessExecutionError.self) { try executor.execute(request) })
    guard case let .cancelled(actualRequest, nil, underlying) = error else {
        Issue.record("Expected cancellation before spawn")
        return
    }
    #expect(actualRequest == request)
    #expect(underlying is CancellationError)
    #expect(isCancellation(error))

    #expect(throws: TestFailure.runnerJob) {
        try ProcessExecutor().execute(request, checking: { throw TestFailure.runnerJob })
    }
}

@Test
func monitoredProcessPreservesActualCancellation() throws {
    var checks = 0
    let error = try #require(#expect(throws: CancellationError.self) {
        try ProcessExecutor(terminationGracePeriod: 0, cancellationPollInterval: 0.01).execute(cmd("/bin/sleep", ["30"], timeout: 2)) {
            checks += 1
            if checks >= 2 { throw CancellationError() }
        }
    })
    #expect(isCancellation(error))
}

@Test
func capturesStandardOutputAndReturnsFailureWithoutThrowing() throws {
    let ok = try ProcessExecutor().execute(cmd("/usr/bin/printf", ["%s", "hello world"]))
    #expect(ok.terminationReason == .exit && ok.terminationStatus == 0 && ok.stdoutText == "hello world" && ok.stderr.isEmpty)

    let missing = try ProcessExecutor().execute(cmd("/bin/ls", ["/tmp/yieldd-missing-\(UUID().uuidString)"]))
    #expect(missing.terminationReason == .exit && missing.terminationStatus != 0 && !missing.stderr.isEmpty)
}

@Test
func requireSuccessHandlesZeroNonzeroAndSignalResults() throws {
    let okReq = cmd("/usr/bin/true"), okRes = processResult()
    #expect(try okRes.requireSuccess(for: okReq) == okRes)

    let failReq = cmd("/usr/bin/false")
    let exitRes = processResult(stdout: "out", stderr: "failure", status: 9)
    let exitErr = try #require(#expect(throws: ProcessExecutionError.self) { try exitRes.requireSuccess(for: failReq) })
    guard case .nonZeroExit(failReq, exitRes) = exitErr else { Issue.record("Unexpected error: \(exitErr)"); return }

    let sigRes = processResult(status: 15, reason: .uncaughtSignal)
    let sigErr = try #require(#expect(throws: ProcessExecutionError.self) { try sigRes.requireSuccess(for: failReq) })
    guard case .terminatedBySignal(failReq, sigRes) = sigErr else { Issue.record("Unexpected error: \(sigErr)"); return }
}

@Test(arguments: [["machine", "inspect"], ["machine", "run"], ["system", "status"]])
func timeoutReportsTheContainerSubcommandWithoutArgumentsOrInput(_ subcommand: [String]) {
    let req = cmd("/usr/local/bin/container", subcommand + ["--name", "private-runner", "--", "secret-token"],
                  input: Data("private-jit".utf8), timeout: 10)
    let err = ProcessExecutionError.timedOut(request: req, result: processResult(stdout: "private-output"))
    #expect(describeError(err) == "Process /usr/local/bin/container timed out after 10.0 seconds (\(subcommand.joined(separator: " "))).")
}

@Test(arguments: [[], ["machine", "secret-token"], ["machine", "run\nsecret-token"], ["--token", "secret-token"]])
func timeoutOmitsUnrecognizedContainerArguments(_ arguments: [String]) {
    let err = ProcessExecutionError.timedOut(request: cmd("/usr/local/bin/container", arguments, timeout: 10), result: processResult())
    #expect(describeError(err) == "Process /usr/local/bin/container timed out after 10.0 seconds.")
}

@Test
func reportsLaunchFailure() throws {
    let req = cmd("/tmp/yieldd-does-not-exist-\(UUID().uuidString)")
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try ProcessExecutor().execute(req) })
    guard case .launchFailed(req, _) = err else { Issue.record("Unexpected error: \(err)"); return }
}

@Test
func drainsLargeOutputAndRetainsConfiguredTails() throws {
    let large = try ProcessExecutor().execute(cmd("/usr/bin/seq", ["1", "200000"]))
    #expect(large.terminationStatus == 0 && large.stdout.count > 1_000_000)

    let stdout = String(repeating: "stdout-", count: 1_000) + "stdout tail"
    let stderr = String(repeating: "stderr-", count: 1_000) + "stderr tail"
    let tailed = try ProcessExecutor().execute(cmd(
        "/bin/sh", ["-c", "printf '%s' \"$1\"; printf '%s' \"$2\" >&2", "yieldd-tail", stdout, stderr],
        outputCapture: .tail(maxBytes: 128)))
    #expect(tailed.stdout.count == 128 && tailed.stderr.count == 128)
    #expect(stdout.hasSuffix(tailed.stdoutText) && stderr.hasSuffix(tailed.stderrText))
    #expect(tailed.stdoutText.hasSuffix("stdout tail") && tailed.stderrText.hasSuffix("stderr tail"))

    let expected = (1...200_000).map(String.init).joined(separator: "\n") + "\n"
    let chunked = try ProcessExecutor().execute(cmd("/usr/bin/seq", ["1", "200000"], outputCapture: .tail(maxBytes: 1_024)))
    #expect(chunked.stdout == Data(expected.utf8.suffix(1_024)))
}

@Test
func drainsBothPipesThroughEOF() throws {
    let script = #"print STDOUT "a" x 262145; print STDERR "b" x 262147;"#
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/perl"), arguments: ["-e", script])
    let result = try ProcessExecutor().execute(request).requireSuccess(for: request)
    #expect(result.stdout == Data(repeating: 97, count: 262145))
    #expect(result.stderr == Data(repeating: 98, count: 262147))
}

@Test
func repeatedExecutionsReleasePipeDescriptors() async {
    await #expect(processExitsWith: .success) {
        let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                     standardInput: Data([1]))
        func openFDCount() throws -> Int {
            try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        }
        _ = try ProcessExecutor().execute(request)
        let before = try openFDCount()
        for _ in 0..<32 {
            _ = try ProcessExecutor().execute(request).requireSuccess(for: request)
        }
        if try openFDCount() != before { exit(1) }
    }
}

@Test
func cancellationWakesAllPipesWhileAnIndependentPeerHoldsThemOpen() throws {
    let temp = try TempDirectory(prefix: "yieldd-pipes", base: URL(fileURLWithPath: "/tmp"))
    let socket = temp.child("socket"), listening = temp.child("listening"), received = temp.child("received")
    // A test-owned peer retains the three descriptors while the command exits normally.
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    holder.arguments = ["-c", """
        import pathlib, socket, sys, time
        server = socket.socket(socket.AF_UNIX)
        server.bind(sys.argv[1])
        server.listen(1)
        pathlib.Path(sys.argv[2]).touch()
        peer, _ = server.accept()
        _, descriptors, _, _ = socket.recv_fds(peer, 1, 3)
        assert len(descriptors) == 3
        pathlib.Path(sys.argv[3]).touch()
        time.sleep(6)
        """, socket.path, listening.path, received.path]
    try holder.run()
    defer { if holder.isRunning { holder.terminate() }; holder.waitUntilExit() }
    let deadline = ContinuousClock.now + .seconds(3)
    while holder.isRunning && !FileManager.default.fileExists(atPath: listening.path) && ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 0.005)
    }
    try #require(FileManager.default.fileExists(atPath: listening.path))
    let sendDescriptors = """
        import socket, sys
        peer = socket.socket(socket.AF_UNIX)
        peer.connect(sys.argv[1])
        socket.send_fds(peer, [b'x'], [0, 1, 2])
        """
    let request = cmd("/usr/bin/python3", ["-c", sendDescriptors, socket.path], input: Data(repeating: 0, count: 1_000_000), timeout: 3)
    var cancelledAt: ContinuousClock.Instant?
    let executor = ProcessExecutor(cancellationPollInterval: 0.01) {
        if FileManager.default.fileExists(atPath: received.path) {
            cancelledAt = .now
            throw TestFailure.cancelled
        }
    }
    let error = try #require(#expect(throws: ProcessExecutionError.self) { try executor.execute(request) })
    guard case let .cancelled(_, _?, cause) = error else { Issue.record("Unexpected: \(error)"); return }
    #expect(cause as? TestFailure == .cancelled)
    #expect(cancelledAt.map { $0.duration(to: .now) < .seconds(1.5) } == true && holder.isRunning)
}

@Test
func handlesHugeTimeoutRawArgumentsAndStandardInputEdges() throws {
    #expect(try ProcessExecutor().execute(cmd("/usr/bin/true", timeout: .greatestFiniteMagnitude)).terminationStatus == 0)

    let arg = "value with spaces; $(whoami) && `uname`"
    #expect(try ProcessExecutor().execute(cmd("/usr/bin/printf", ["%s", arg])).stdoutText == arg)

    let input = Data("secret value\nwith another line".utf8)
    let catReq = cmd("/bin/cat", input: input)
    let catRes = try ProcessExecutor().execute(catReq)
    #expect(catRes.terminationStatus == 0 && catRes.stdout == input && catReq.arguments.isEmpty)

    let eofRes = try ProcessExecutor().execute(cmd("/bin/cat", timeout: 1))
    #expect(eofRes.terminationReason == .exit && eofRes.terminationStatus == 0 && eofRes.stdout.isEmpty)

    let closedOK = try ProcessExecutor().execute(cmd("/bin/sh", ["-c", "exec 0<&-; sleep 0.05"], input: Data(repeating: 0, count: 1_000_000)))
    #expect(closedOK.terminationReason == .exit && closedOK.terminationStatus == 0)

    let failReq = cmd("/bin/sh", ["-c", "exec 0<&-; echo 'machine not found' >&2; exit 7"], input: Data(repeating: 0, count: 1_000_000))
    let failRes = try ProcessExecutor().execute(failReq)
    #expect(failRes.terminationStatus == 7 && failRes.stderrText.contains("machine not found"))
    #expect(throws: ProcessExecutionError.self) { try failRes.requireSuccess(for: failReq) }
}

@Test
func cancellationTerminatesProcessAndPreservesOutput() throws {
    let temp = try TempDirectory(prefix: "yieldd-cancel")
    let ready = temp.child("ready")
    let script = #"echo started >&2; : > "$1"; exec /bin/sleep 30"#
    let req = cmd("/bin/sh", ["-c", script, "yieldd-cancel-test", ready.path], timeout: 5)
    let executor = ProcessExecutor(terminationGracePeriod: 0.05, cancellationPollInterval: 0.01) {
        if FileManager.default.fileExists(atPath: ready.path) { throw TestFailure.cancelled }
    }
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try executor.execute(req) })
    guard case let .cancelled(actual, result?, underlying) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(actual == req && result.terminationReason == .uncaughtSignal && result.terminationStatus == SIGTERM)
    #expect(result.stderrText.contains("started") && underlying as? TestFailure == .cancelled)
}

@Test
func cancellationTerminatesTheOwnedProcessGroup() throws {
    let temp = try TempDirectory(prefix: "yieldd-cancel-tree")
    let pidURL = temp.child("group.pid")
    defer { killRecordedGroup(at: pidURL) }
    let script = """
        /bin/sh -c 'trap "" HUP TERM; while :; do :; done' &
        echo $$ > "$1"; trap '' TERM; while :; do :; done
        """
    let req = cmd("/bin/sh", ["-c", script, "yieldd-cancel-test", pidURL.path])
    let executor = ProcessExecutor(terminationGracePeriod: 0.05, cancellationPollInterval: 0.01) {
        if FileManager.default.fileExists(atPath: pidURL.path) { throw TestFailure.cancelled }
    }
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try executor.execute(req) })
    guard case let .cancelled(_, result?, underlying) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(result.terminationReason == .uncaughtSignal && result.terminationStatus == SIGKILL && underlying as? TestFailure == .cancelled)
    #expect(waitForProcessGroupExit(try #require(recordedPID(at: pidURL))))
}

@Test
func noncancellableAndExecutionDeadlineSemantics() throws {
    var checked = false
    let ok = try ProcessExecutor(checkCancellation: { checked = true; throw TestFailure.cancelled })
        .execute(cmd("/usr/bin/true", cancellable: false))
    #expect(ok.terminationStatus == 0 && !checked)

    let state = Mutex<(calls: Int, deadline: DispatchTime?)>((0, nil))
    let runningReq = cmd("/bin/sh", ["-c", "while :; do :; done"], timeout: 10, cancellable: false)
    let runningErr = try #require(#expect(throws: ProcessExecutionError.self) {
        try ProcessExecutor(terminationGracePeriod: 0.05, cancellationPollInterval: 0.01, maximumExecutionDeadline: {
            state.withLock { s in
                s.calls += 1; guard s.calls > 1 else { return nil }
                s.deadline = s.deadline ?? (.now() + 0.05); return s.deadline
            }
        }).execute(runningReq)
    })
    guard case let .executionDeadlineExceeded(actual, result?) = runningErr else { Issue.record("Unexpected: \(runningErr)"); return }
    #expect(actual == runningReq && result.terminationReason == .uncaughtSignal && result.terminationStatus == SIGTERM)

    let expiredReq = cmd("/missing/executable")
    let expiredErr = try #require(#expect(throws: ProcessExecutionError.self) {
        try ProcessExecutor(maximumExecutionDeadline: { .now() }).execute(expiredReq)
    })
    guard case .executionDeadlineExceeded(expiredReq, nil) = expiredErr else { Issue.record("Unexpected: \(expiredErr)"); return }
}

@Test(arguments: [(false, SIGTERM), (true, SIGKILL)])
func timeoutTerminatesOrKillsProcessAfterGracePeriod(ignoreTerm: Bool, expectedSignal: Int32) throws {
    let script = ignoreTerm ? "trap '' TERM; while :; do :; done" : "while :; do :; done"
    let req = cmd("/bin/sh", ["-c", script], timeout: 0.1)
    let err = try #require(#expect(throws: ProcessExecutionError.self) {
        try ProcessExecutor(terminationGracePeriod: 0.05).execute(req)
    })
    guard case let .timedOut(actual, result) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(actual == req && result.terminationReason == .uncaughtSignal && result.terminationStatus == expectedSignal)
}

@Test(arguments: [("wait", Process.TerminationReason.uncaughtSignal, SIGKILL), ("exit", .exit, Int32(0))])
func timeoutHandlesDescendantHoldingOutput(action: String, reason: Process.TerminationReason, status: Int32) throws {
    let temp = try TempDirectory(prefix: "yieldd-process-tree")
    let pidURL = temp.child("group.pid")
    defer { killRecordedGroup(at: pidURL) }
    let script = """
        /bin/sh -c 'trap "" HUP TERM; exec /bin/sleep 30' &
        echo $$ > "$1"; echo 'waiting forever' >&2
        if [ "$2" = exit ]; then exit 0; fi
        trap '' TERM; while :; do :; done
        """
    let req = cmd("/bin/sh", ["-c", script, "yieldd-timeout-test", pidURL.path, action], timeout: 0.2)
    let outcome = Mutex<Result<ProcessResult, any Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let result = Result { try ProcessExecutor(terminationGracePeriod: 0.05).execute(req) }
        outcome.withLock { $0 = result }
        done.signal()
    }
    let waitResult = done.wait(timeout: .now() + 2)
    if waitResult == .timedOut { killRecordedGroup(at: pidURL); _ = done.wait(timeout: .now() + 2) }
    try #require(waitResult == .success)
    #expect(waitForProcessGroupExit(try #require(recordedPID(at: pidURL))))
    let result = try #require(outcome.withLock { $0 })
    let err = try #require(#expect(throws: ProcessExecutionError.self) { _ = try result.get() })
    guard case let .timedOut(actual, proc) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(actual == req && proc.terminationReason == reason && proc.terminationStatus == status)
    #expect(proc.stderrText.contains("waiting forever"))
}

@Test
func tailCaptureWithMaxIntDoesNotOverflow() throws {
    let result = try ProcessExecutor().execute(cmd("/bin/sh", ["-c", "printf hello"], outputCapture: .tail(maxBytes: .max)))
    #expect(result.stdoutText == "hello")
}

@Test
func stoppedChildWithClosedPipesStillTimesOutAndIsReaped() throws {
    let pidURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        killRecordedGroup(at: pidURL)
        try? FileManager.default.removeItem(at: pidURL)
    }
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' TERM; exec 1>&- 2>&-; echo $$ > \"$1\"; kill -STOP $$; exit 99", "stop", pidURL.path],
        timeout: 0.3)
    do {
        _ = try ProcessExecutor(terminationGracePeriod: 0.05).execute(request)
        Issue.record("Stopped child reported as exited")
    } catch let ProcessExecutionError.timedOut(_, result) {
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGKILL)
    }
    let pid = try #require(recordedPID(at: pidURL))
    var status: Int32 = 0
    let waited = waitpid(pid, &status, WNOHANG)
    let error = errno
    #expect(waited == -1 && error == ECHILD)
}

@Test
func stoppedChildConsumesStopNotificationWithBoundedWaitCalls() throws {
    let executable = "/bin/sh"
    let arguments = [executable, "-c", "kill -STOP $$; exit 0"]
    var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    defer { for arg in argv { free(arg) } }
    var pid: pid_t = 0
    let spawnResult = posix_spawn(&pid, executable, nil, nil, &argv, nil)
    try #require(spawnResult == 0)
    defer {
        _ = Darwin.kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }

    let childPID = pid
    let iterations = Mutex(0)
    let done = DispatchSemaphore(value: 0)
    let exitResult = Mutex<Result<SpawnedProcessExit, any Error>?>(nil)
    Thread.detachNewThread {
        let result = Result {
            try waitForProcessExit(of: childPID) {
                iterations.withLock { $0 += 1 }
            }
        }
        exitResult.withLock { $0 = result }
        done.signal()
    }

    // Wait until the child has stopped and CLD_STOPPED has been observed once.
    let stopObservedDeadline = ContinuousClock.now + .seconds(2)
    while iterations.withLock({ $0 }) < 2 && ContinuousClock.now < stopObservedDeadline {
        Thread.sleep(forTimeInterval: 0.005)
    }
    #expect(iterations.withLock { $0 } >= 2)

    // Let the child remain stopped for 250 ms; a 5 ms polling loop would wake ~50 times.
    Thread.sleep(forTimeInterval: 0.25)
    let callsWhileStopped = iterations.withLock { $0 }
    #expect(callsWhileStopped <= 5)

    #expect(Darwin.kill(pid, SIGKILL) == 0)
    #expect(done.wait(timeout: .now() + 2) == .success)
    let exit = try #require(try exitResult.withLock { $0 }?.get())
    #expect(exit.reason == .uncaughtSignal)
    #expect(exit.status == SIGKILL)
}

@Test
func smallTailCaptureAcrossLargeMultiChunkOutputRetainsExactSuffix() throws {
    let totalBytes = 160 * 1024
    let tailBytes = 64
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
        arguments: [
            "-c",
            "import sys; data = (b'0123456789abcdef' * (\(totalBytes) // 16)); sys.stdout.buffer.write(data[:-64] + b'TAIL_' + bytes(range(65, 65 + 59)))",
        ],
        outputCapture: .tail(maxBytes: tailBytes)
    )
    let result = try ProcessExecutor().execute(request)
    let expected = Data("TAIL_".utf8) + Data(65 ..< (65 + 59))
    #expect(result.terminationReason == .exit)
    #expect(result.terminationStatus == 0)
    #expect(result.stdout == expected)
}

@Test
func exitedLeaderRemainsWaitableWhileDescendantHoldsOutput() throws {
    let pidURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: pidURL) }
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "/bin/sleep 5 & echo $$ > \"$1\"; exit 7", "leader", pidURL.path], timeout: 2)
    let executor = ProcessExecutor(cancellationPollInterval: 0.01, checkCancellation: {
        guard let pid = recordedPID(at: pidURL) else { return }
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
           info.si_pid == pid, info.si_code == CLD_EXITED {
            throw TestFailure.cancelled
        }
    })
    do {
        _ = try executor.execute(request)
        Issue.record("Expected cancellation during pipe drain")
    } catch let ProcessExecutionError.cancelled(_, result?, _) {
        #expect(result.terminationStatus == 7)
    }
    let pid = try #require(recordedPID(at: pidURL))
    #expect(waitForProcessGroupExit(pid))
}

private func killRecordedGroup(at url: URL) {
    if let pgid = recordedPID(at: url) { Darwin.kill(-pgid, SIGKILL) }
}

private func recordedPID(at url: URL) -> Int32? {
    (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}

private func waitForProcessGroupExit(_ pid: pid_t) -> Bool {
    var info = siginfo_t()
    guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1, errno == ECHILD else {
        return false
    }
    // The executor reaps the leader itself. launchd reaps orphaned descendants asynchronously.
    let deadline = ContinuousClock.now + .seconds(1)
    repeat {
        if Darwin.kill(-pid, 0) == -1 && errno == ESRCH { return true }
        Thread.sleep(forTimeInterval: 0.005)
    } while ContinuousClock.now < deadline
    return false
}
