import Darwin
import Foundation
import Synchronization
import Testing
@testable import Yieldd

@Test
func monitoredProcessPropagatesRelayFailureInsteadOfCancellation() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("yieldd-monitor-\(UUID().uuidString)", isDirectory: true)
    let processGroupURL = directory.appendingPathComponent("group.pid")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        terminateProcessGroupRecorded(at: processGroupURL)
        try? FileManager.default.removeItem(at: directory)
    }
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "echo $$ > \"$1\"; exec /bin/sleep 30", "yieldd-monitor-test", processGroupURL.path], timeout: 2)
    let error = try #require(#expect(throws: RunnerNetworkRelayError.self) {
        try ProcessExecutor(terminationGracePeriod: 0, cancellationPollInterval: 0.01).execute(request, checking: {
            if processIdentifierRecorded(at: processGroupURL) != nil {
                throw RunnerNetworkRelayError.exited(status: 9)
            }
        })
    })
    #expect(!isCancellation(error))
    let processGroup = try #require(processIdentifierRecorded(at: processGroupURL))
    #expect(processGroupWasCleanedUp(processGroup))
}

@Test
func monitoredExecutionDoesNotRecheckAfterReturningSuccess() throws {
    var checks = 0
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    let result = processResult()
    let executor = RecordingProcessExecutor(outcomes: [.success(result)])
    #expect(try executor.execute(request, checking: {
        checks += 1
        if checks > 1 { throw RunnerNetworkRelayError.exited(status: 9) }
    }) == result)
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
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 2)
    let error = try #require(#expect(throws: CancellationError.self) {
        try ProcessExecutor(terminationGracePeriod: 0, cancellationPollInterval: 0.01).execute(request, checking: {
            checks += 1
            if checks >= 2 { throw CancellationError() }
        })
    })
    #expect(isCancellation(error))
}

@Test
func capturesStandardOutput() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/printf"),
        arguments: ["%s", "hello world"]
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationReason == .exit)
    #expect(result.terminationStatus == 0)
    #expect(result.stdoutText == "hello world")
    #expect(result.stderr.isEmpty)
}

@Test
func returnsFailureOutputWithoutThrowing() throws {
    let missingPath = "/tmp/yieldd-missing-\(UUID().uuidString)"
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/ls"),
        arguments: [missingPath]
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationReason == .exit)
    #expect(result.terminationStatus != 0)
    #expect(!result.stderr.isEmpty)
}

@Test
func requireSuccessAcceptsZeroExitStatus() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/true"),
        arguments: []
    )
    let result = ProcessResult(
        stdout: Data(),
        stderr: Data(),
        terminationReason: .exit,
        terminationStatus: 0
    )

    #expect(try result.requireSuccess(for: request) == result)
}

@Test
func requireSuccessPreservesNonzeroResult() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        arguments: []
    )
    let result = ProcessResult(
        stdout: Data("out".utf8),
        stderr: Data("failure".utf8),
        terminationReason: .exit,
        terminationStatus: 9
    )

    #expect(throws: ProcessExecutionError.self) {
        try result.requireSuccess(for: request)
    }

    do {
        try result.requireSuccess(for: request)
        Issue.record("Expected a nonzero exit error")
    } catch let ProcessExecutionError.nonZeroExit(actualRequest, actualResult) {
        #expect(actualRequest == request)
        #expect(actualResult == result)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func requireSuccessPreservesSignalResult() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        arguments: []
    )
    let result = ProcessResult(
        stdout: Data(),
        stderr: Data(),
        terminationReason: .uncaughtSignal,
        terminationStatus: 15
    )

    do {
        try result.requireSuccess(for: request)
        Issue.record("Expected a signal termination error")
    } catch let ProcessExecutionError.terminatedBySignal(actualRequest, actualResult) {
        #expect(actualRequest == request)
        #expect(actualResult == result)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test(arguments: [["machine", "inspect"], ["machine", "run"], ["system", "status"]])
func timeoutReportsTheContainerSubcommandWithoutArgumentsOrInput(_ subcommand: [String]) {
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/local/bin/container"),
        arguments: subcommand + ["--name", "private-runner", "--", "secret-token"],
        standardInput: Data("private-jit".utf8), timeout: 10)
    let error = ProcessExecutionError.timedOut(request: request, result: processResult(stdout: "private-output"))
    #expect(describeError(error) == "Process /usr/local/bin/container timed out after 10.0 seconds (\(subcommand.joined(separator: " "))).")
}

@Test(arguments: [[], ["machine", "secret-token"], ["machine", "run\nsecret-token"], ["--token", "secret-token"]])
func timeoutOmitsUnrecognizedContainerArguments(_ arguments: [String]) {
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/local/bin/container"),
        arguments: arguments, timeout: 10)
    let error = ProcessExecutionError.timedOut(request: request, result: processResult())
    #expect(describeError(error) == "Process /usr/local/bin/container timed out after 10.0 seconds.")
}

@Test
func reportsLaunchFailure() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/tmp/yieldd-does-not-exist-\(UUID().uuidString)"),
        arguments: []
    )

    do {
        _ = try ProcessExecutor().execute(request)
        Issue.record("Expected launch to fail")
    } catch let ProcessExecutionError.launchFailed(actualRequest, _) {
        #expect(actualRequest == request)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func drainsOutputLargerThanAPipeBuffer() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/seq"),
        arguments: ["1", "200000"]
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationStatus == 0)
    #expect(result.stdout.count > 1_000_000)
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
func cancellationWakesAllPipesHeldByDescendantOutsideProcessGroup() throws {
    let pidURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        if let pid = processIdentifierRecorded(at: pidURL) { Darwin.kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: pidURL)
    }
    let script = #"""
        defined(my $pid = fork) or die $!;
        exit 0 if $pid;
        setpgrp(0, 0) or die $!;
        open(my $file, '>', $ARGV[0]) or die $!;
        print $file $$;
        close $file;
        sleep 6;
        """#
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/perl"),
        arguments: ["-e", script, pidURL.path], standardInput: Data(repeating: 0, count: 1_000_000), timeout: 3)
    var cancelledAt: ContinuousClock.Instant?
    let executor = ProcessExecutor(cancellationPollInterval: 0.01, checkCancellation: {
        if processIdentifierRecorded(at: pidURL) != nil {
            cancelledAt = .now
            throw TestFailure.cancelled
        }
    })
    do {
        _ = try executor.execute(request)
        Issue.record("Expected cancellation with all pipe peers still open")
    } catch let ProcessExecutionError.cancelled(_, _, cause) {
        #expect(cause as? TestFailure == .cancelled)
        #expect(cancelledAt.map { $0.duration(to: .now) < .seconds(1.5) } == true)
        let pid = try #require(processIdentifierRecorded(at: pidURL))
        #expect(Darwin.kill(pid, 0) == 0)
    }
}

@Test
func retainsOnlyConfiguredOutputTails() throws {
    let stdout = String(repeating: "stdout-", count: 1_000) + "stdout tail"
    let stderr = String(repeating: "stderr-", count: 1_000) + "stderr tail"
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf '%s' \"$1\"; printf '%s' \"$2\" >&2", "yieldd-tail", stdout, stderr],
        outputCapture: .tail(maxBytes: 128)
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.stdout.count == 128)
    #expect(result.stderr.count == 128)
    #expect(stdout.hasSuffix(result.stdoutText))
    #expect(stderr.hasSuffix(result.stderrText))
    #expect(result.stdoutText.hasSuffix("stdout tail"))
    #expect(result.stderrText.hasSuffix("stderr tail"))
}

@Test
func retainsOutputTailAcrossMultipleReadChunks() throws {
    let expected = (1...200_000).map(String.init).joined(separator: "\n") + "\n"
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/seq"),
        arguments: ["1", "200000"],
        outputCapture: .tail(maxBytes: 1_024)
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.stdout == Data(expected.utf8.suffix(1_024)))
}

@Test
func hugeTimeoutDoesNotTrapDeadlineConversion() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/true"),
        arguments: [],
        timeout: .greatestFiniteMagnitude
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationStatus == 0)
}

@Test
func preservesArgumentsWithoutShellInterpretation() throws {
    let argument = "value with spaces; $(whoami) && `uname`"
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/printf"),
        arguments: ["%s", argument]
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.stdoutText == argument)
}

@Test
func writesStandardInputWithoutAddingItToArguments() throws {
    let standardInput = Data("secret value\nwith another line".utf8)
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/cat"),
        arguments: [],
        standardInput: standardInput
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationStatus == 0)
    #expect(result.stdout == standardInput)
    #expect(request.arguments.isEmpty)
}

@Test
func childWithoutStandardInputReceivesEndOfFile() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/cat"),
        arguments: [],
        timeout: 1
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationReason == .exit)
    #expect(result.terminationStatus == 0)
    #expect(result.stdout.isEmpty)
}

@Test
func childCanExitSuccessfullyWithoutReadingLargeInput() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 0<&-; sleep 0.05"],
        standardInput: Data(repeating: 0, count: 1_000_000)
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationReason == .exit)
    #expect(result.terminationStatus == 0)
}

@Test
func childFailureOutranksBrokenPipeError() throws {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "exec 0<&-; echo 'machine not found' >&2; exit 7"],
        standardInput: Data(repeating: 0, count: 1_000_000)
    )

    let result = try ProcessExecutor().execute(request)

    #expect(result.terminationStatus == 7)
    #expect(result.stderrText.contains("machine not found"))
    #expect(throws: ProcessExecutionError.self) {
        try result.requireSuccess(for: request)
    }
}

@Test
func cancellationTerminatesProcessAndPreservesOutput() {
    let ready = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: ready) }
    var cancellationTime: ContinuousClock.Instant?
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "echo started >&2; echo ready > \"$1\"; exec /bin/sleep 30", "cancel", ready.path],
        timeout: 3
    )
    let executor = ProcessExecutor(
        cancellationPollInterval: 0.01,
        checkCancellation: {
            if FileManager.default.fileExists(atPath: ready.path) {
                cancellationTime = .now
                throw TestFailure.cancelled
            }
        }
    )

    do {
        _ = try executor.execute(request)
        Issue.record("Expected the process to be cancelled")
    } catch let ProcessExecutionError.cancelled(actualRequest, result?, underlying) {
        #expect(actualRequest == request)
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGTERM)
        #expect(result.stderrText.contains("started"))
        #expect(cancellationTime.map { $0.duration(to: .now) < .seconds(1.5) } == true)
        #expect(underlying as? TestFailure == .cancelled)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func stoppedChildWithClosedPipesStillTimesOutAndIsReaped() throws {
    let pidURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        terminateProcessGroupRecorded(at: pidURL)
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
    let pid = try #require(processIdentifierRecorded(at: pidURL))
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
func cancellationTerminatesTheOwnedProcessGroup() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("yieldd-cancel-tree-\(UUID().uuidString)", isDirectory: true)
    let processGroupURL = directory.appendingPathComponent("group.pid")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        terminateProcessGroupRecorded(at: processGroupURL)
        try? FileManager.default.removeItem(at: directory)
    }

    let script = """
        /bin/sh -c 'trap "" HUP TERM; while :; do :; done' &
        echo $$ > "$1"
        trap '' TERM
        while :; do :; done
        """
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "yieldd-cancel-test", processGroupURL.path]
    )
    let executor = ProcessExecutor(
        terminationGracePeriod: 0.05,
        cancellationPollInterval: 0.01,
        checkCancellation: {
            if FileManager.default.fileExists(atPath: processGroupURL.path) {
                throw TestFailure.cancelled
            }
        }
    )

    do {
        _ = try executor.execute(request)
        Issue.record("Expected the process to be cancelled")
    } catch let ProcessExecutionError.cancelled(_, result?, underlying) {
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGKILL)
        #expect(underlying as? TestFailure == .cancelled)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }

    let processGroup = try #require(processIdentifierRecorded(at: processGroupURL))
    #expect(processGroupWasCleanedUp(processGroup))
}

@Test
func noncancellableRequestIgnoresCancellationChecker() throws {
    var checked = false
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/usr/bin/true"),
        arguments: [],
        cancellable: false
    )
    let executor = ProcessExecutor(checkCancellation: {
        checked = true
        throw TestFailure.cancelled
    })

    let result = try executor.execute(request)

    #expect(result.terminationStatus == 0)
    #expect(!checked)
}

@Test
func executionDeadlineBoundsAnAlreadyRunningNoncancellableProcess() {
    let deadline = DeferredExecutionDeadline(delay: 0.05)
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "while :; do :; done"],
        timeout: 10,
        cancellable: false
    )
    let executor = ProcessExecutor(
        terminationGracePeriod: 0.05,
        cancellationPollInterval: 0.01,
        maximumExecutionDeadline: deadline.value
    )

    do {
        _ = try executor.execute(request)
        Issue.record("Expected the execution deadline to stop the process")
    } catch let ProcessExecutionError.executionDeadlineExceeded(actualRequest, result?) {
        #expect(actualRequest == request)
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGTERM)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func expiredExecutionDeadlinePreventsProcessLaunch() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/missing/executable"),
        arguments: []
    )

    do {
        _ = try ProcessExecutor(
            maximumExecutionDeadline: { .now() }
        ).execute(request)
        Issue.record("Expected the expired deadline to prevent launch")
    } catch let ProcessExecutionError.executionDeadlineExceeded(actualRequest, nil) {
        #expect(actualRequest == request)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func terminatesProcessAfterTimeout() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "while :; do :; done"],
        timeout: 0.1
    )

    do {
        _ = try ProcessExecutor().execute(request)
        Issue.record("Expected the process to time out")
    } catch let ProcessExecutionError.timedOut(actualRequest, result) {
        #expect(actualRequest == request)
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGTERM)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func killsProcessThatIgnoresTerminationAfterTimeoutGracePeriod() {
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "trap '' TERM; while :; do :; done"],
        timeout: 0.1
    )

    do {
        _ = try ProcessExecutor(terminationGracePeriod: 0.05).execute(request)
        Issue.record("Expected the process to time out")
    } catch let ProcessExecutionError.timedOut(actualRequest, result) {
        #expect(actualRequest == request)
        #expect(result.terminationReason == .uncaughtSignal)
        #expect(result.terminationStatus == SIGKILL)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test
func timeoutClosesDescriptorsHeldByDescendantAfterTerminatingParent() throws {
    let execution = try executeWithDescendantHoldingOutput(parentAction: .wait)

    try expectTimeout(
        execution,
        terminationReason: .uncaughtSignal,
        terminationStatus: SIGKILL
    )
}

@Test
func exitedLeaderRemainsWaitableWhileDescendantHoldsOutput() throws {
    let pidURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: pidURL) }
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "/bin/sleep 5 & echo $$ > \"$1\"; exit 7", "leader", pidURL.path], timeout: 2)
    let executor = ProcessExecutor(cancellationPollInterval: 0.01, checkCancellation: {
        guard let pid = processIdentifierRecorded(at: pidURL) else { return }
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
    let pid = try #require(processIdentifierRecorded(at: pidURL))
    #expect(processGroupWasCleanedUp(pid))
}

@Test
func timeoutRemainsActiveWhileDrainingPipesAfterParentExits() throws {
    let execution = try executeWithDescendantHoldingOutput(parentAction: .exit)

    try expectTimeout(
        execution,
        terminationReason: .exit,
        terminationStatus: 0
    )
}

private func executeWithDescendantHoldingOutput(
    parentAction: RetainedDescriptorParentAction
) throws -> RetainedDescriptorExecution {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("yieldd-process-tree-\(UUID().uuidString)", isDirectory: true)
    let processGroupURL = directory.appendingPathComponent("group.pid")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        terminateProcessGroupRecorded(at: processGroupURL)
        try? FileManager.default.removeItem(at: directory)
    }

    let script = """
        /bin/sh -c 'trap "" HUP TERM; exec /bin/sleep 30' &
        echo $$ > "$1"
        echo 'waiting forever' >&2
        if [ "$2" = exit ]; then
            exit 0
        fi
        trap '' TERM
        while :; do :; done
        """
    let request = ProcessRequest(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
            "-c", script, "yieldd-timeout-test",
            processGroupURL.path, parentAction.rawValue,
        ],
        timeout: 0.2
    )
    let outcome = ProcessExecutionOutcome()
    let completion = DispatchSemaphore(value: 0)

    DispatchQueue.global().async {
        outcome.store(Result {
            try ProcessExecutor(terminationGracePeriod: 0.05).execute(request)
        })
        completion.signal()
    }

    let completedWithoutClosingDescendant = completion.wait(timeout: .now() + 2)
    if completedWithoutClosingDescendant == .timedOut {
        terminateProcessGroupRecorded(at: processGroupURL)
        _ = completion.wait(timeout: .now() + 2)
    }

    guard let result = outcome.result() else {
        throw RetainedDescriptorTestError.didNotComplete
    }

    return RetainedDescriptorExecution(
        request: request,
        completedWithoutClosingDescendant: completedWithoutClosingDescendant,
        processGroupCleanedUp: processIdentifierRecorded(at: processGroupURL)
            .map(processGroupWasCleanedUp) ?? false,
        result: result
    )
}

private func expectTimeout(
    _ execution: RetainedDescriptorExecution,
    terminationReason: Process.TerminationReason,
    terminationStatus: Int32
) throws {
    #expect(execution.completedWithoutClosingDescendant == .success)
    #expect(execution.processGroupCleanedUp)
    do {
        _ = try execution.result.get()
        Issue.record("Expected the process to time out")
    } catch let ProcessExecutionError.timedOut(actualRequest, result) {
        #expect(actualRequest == execution.request)
        #expect(result.terminationReason == terminationReason)
        #expect(result.terminationStatus == terminationStatus)
        #expect(result.stderrText.contains("waiting forever"))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private struct RetainedDescriptorExecution {
    let request: ProcessRequest
    let completedWithoutClosingDescendant: DispatchTimeoutResult
    let processGroupCleanedUp: Bool
    let result: Result<ProcessResult, any Error>
}

private enum RetainedDescriptorTestError: Error {
    case didNotComplete
}

private enum RetainedDescriptorParentAction: String {
    case wait
    case exit
}

private func terminateProcessGroupRecorded(at url: URL) {
    guard let processGroup = processIdentifierRecorded(at: url) else {
        return
    }
    Darwin.kill(-processGroup, SIGKILL)
}

private func processIdentifierRecorded(at url: URL) -> Int32? {
    guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
        return nil
    }
    return Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines))
}

private func processGroupWasCleanedUp(_ pid: pid_t) -> Bool {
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

private final class ProcessExecutionOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storedResult: Result<ProcessResult, any Error>?

    func store(_ result: Result<ProcessResult, any Error>) {
        lock.withLock {
            storedResult = result
        }
    }

    func result() -> Result<ProcessResult, any Error>? {
        lock.withLock { storedResult }
    }
}

private final class DeferredExecutionDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private var calls = 0
    private var deadline: DispatchTime?

    init(delay: TimeInterval) {
        self.delay = delay
    }

    func value() -> DispatchTime? {
        lock.withLock {
            calls += 1
            guard calls > 1 else {
                return nil
            }
            if deadline == nil {
                deadline = .now() + delay
            }
            return deadline
        }
    }
}
