import ArgumentParser
import Darwin
import Foundation
import Synchronization
import Testing
@testable import Yieldd

@Test
func signalMonitorHandlesTimeoutFailedInstallAndCaughtSignal() throws {
    let err = try #require(#expect(throws: POSIXError.self) { _ = try SignalMonitor(signals: [SIGUSR2, SIGKILL]) })
    #expect(err.code == .EINVAL)

    let delivered = Mutex<Int32?>(nil)
    let monitor = try SignalMonitor(signalReceived: { sig in delivered.withLock { $0 = sig } })
    try monitor.wait(for: 0)
    let child = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "kill -HUP $$; printf survived"], timeout: 5))
    #expect(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGHUP && child.stdout.isEmpty)
    try monitor.check()
    #expect(Darwin.kill(Darwin.getpid(), SIGHUP) == 0)
    #expect(throws: SignalInterruption(signal: SIGHUP)) { try monitor.wait(for: 1) }
    #expect(delivered.withLock { $0 } == SIGHUP)
    #expect(throws: SignalInterruption(signal: SIGHUP)) { try monitor.check() }
}

@Test
func executableLocatorFindsToolsAndRejectsBadPathsAndNames() throws {
    let temp = try TempDirectory(prefix: "yieldd-locator"), exe = temp.child("tool")
    try writeExecutable(at: exe, contents: "")
    #expect(try ExecutableLocator(searchPath: ".:relative/bin:" + temp.url.path).locate("tool") == exe)
    #expect(throws: ExecutableLocatorError.notFound(name: "missing", searchedDirectories: ["/first", "/\u{0301}tools", "/second"])) {
        try ExecutableLocator(searchPath: ".:/first:relative/bin:./bin:/\u{0301}tools:/second").locate("missing")
    }
    for path in ["", ":/usr/bin", ":\u{0301}relative:/usr/bin", "/usr/bin:", "/usr/bin::/bin"] {
        #expect(throws: ExecutableLocatorError.emptySearchPathComponent) { try ExecutableLocator(searchPath: path).locate("tool") }
    }
    for invalid in ["bin/tool", "bin/\u{0301}tool", "bad\0name"] {
        #expect(throws: ExecutableLocatorError.invalidName(invalid)) { try ExecutableLocator(searchPath: "/usr/bin").locate(invalid) }
    }
}

@Test
func skipsExecutableInWorkingDirectory() async {
    await #expect(processExitsWith: .success) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yieldd-locator-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard FileManager.default.changeCurrentDirectoryPath(directory.path) else { exit(2) }
        let name = "local-tool"
        let file = directory.appendingPathComponent(name)
        try Data().write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        do {
            _ = try ExecutableLocator(searchPath: ".:relative/bin").locate(name)
            exit(3)
        } catch ExecutableLocatorError.notFound(name: name, searchedDirectories: []) {
            // Expected: non-absolute PATH entries are skipped without searching CWD.
        }
    }
}

@Test
func leaseStorePermissionsAndRunnerOwnershipLock() throws {
    let temp = try TempDirectory(prefix: "yieldd-state")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temp.url.path)
    let store = try RunnerLeaseStore(directory: temp.url)
    try #expect(store.directory == temp.url && permissions(of: temp.url) == 0o700)

    try withRunnerOwnership(in: temp.url) { _ in
        #expect(throws: RunnerOwnershipError.alreadyRunning) { try withRunnerOwnership(in: temp.url) { _ in } }
    }
    var reacquired = false
    for _ in 0..<100 where !reacquired {
        do { try withRunnerOwnership(in: temp.url) { _ in reacquired = true } }
        catch RunnerOwnershipError.alreadyRunning { Thread.sleep(forTimeInterval: 0.001) }
    }
    #expect(reacquired)
}

@Test
func guestDiagnosticRenderingEscapesControlsAndPreservesVisibleUnicode() {
    let output = "failure\u{1b}]52;c;YXR0YWNr\u{7}\rhidden\u{8}\u{9b}2J\n\tää🙂"
    let expected = "failure\\u{1b}]52;c;YXR0YWNr\\u{7}\\u{d}hidden\\u{8}\\u{9b}2J\n\tää🙂"
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/test/ssh"), arguments: []), res = processResult(stderr: output, status: 7)
    #expect(describeError(ProcessExecutionError.nonZeroExit(request: req, result: res)).hasSuffix(expected))
    #expect(describeError(RunnerAssignmentError.listenerFailed(7, output: output)).hasSuffix(expected))
    #expect(res.stderrText == output && terminalSafeOutput("ordinary\n\ttext") == "ordinary\n\ttext")
    let visible = "ää e\u{301} 中文 العربية עברית 🙂\n\ttext"
    #expect(terminalSafeOutput(visible) == visible)
}

@Test(arguments: [
    0x00ad, 0x034f, 0x0600, 0x061c, 0x115f, 0x1160, 0x17b4, 0x180e,
    0x200b, 0x200c, 0x200d, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e,
    0x2060, 0x2061, 0x2062, 0x2063, 0x2064, 0x2066, 0x2067, 0x2068, 0x2069,
    0xfeff, 0xfe0f, 0xe0001, 0xe007f, 0xe0100,
] as [UInt32])
func guestDiagnosticRenderingEscapesUnicodeFormatting(_ value: UInt32) throws {
    let output = "before\(try #require(Unicode.Scalar(value)))after", expected = "before\\u{\(String(value, radix: 16))}after"
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/test/ssh"), arguments: []), res = processResult(stderr: output, status: 7)
    #expect(describeError(ProcessExecutionError.nonZeroExit(request: req, result: res)).hasSuffix(expected)
        && describeError(RunnerAssignmentError.listenerFailed(7, output: output)).hasSuffix(expected) && res.stderrText == output)
}

@Test
func machineOptionsPlatformSelectionAndRepositoryValidation() throws {
    let path = "/tmp/template with spaces.bundle"
    try #expect(MachineTestCommand.parse([]).machine.template == nil && MachineTestCommand.parse(["--template", path]).machine.template == path)
    let err = try #require(#expect(throws: (any Error).self) { try MachineTestCommand.parse(["--template", ""]) })
    #expect(MachineTestCommand.message(for: err) == "--template must not be empty.")
    #expect(RunnerPlatform.linux.memoryReservationBytes == AppleContainerBackend.memoryBytes
        && RunnerPlatform.macOS.memoryReservationBytes == MacOSVirtualMachineLifecycle.memoryBytes
        && RunnerPlatform.macOS.memoryReservationBytes == 8 * .gib
        && RunnerPlatform.linux.runnerLabel == "yieldd" && RunnerPlatform.macOS.runnerLabel == "yieldd-macos"
        && RunnerPlatform.macOS.makeTestRunnerID().isValid && RunnerPlatform.macOS.makeTestRunnerID().value.hasPrefix("yieldd-macos-test-")
        && RunnerPlatform.linux.makeTestRunnerID().value.hasPrefix("yieldd-test-"))

    for valid in ["juhokoskela/yieldd", "a/repo", "a-b/-repo-", String(repeating: "a", count: 39) + "/repo", "owner/" + String(repeating: "r", count: 100)] {
        try validateGitHubRepository(valid)
    }
    for bad in ["owner", "owner/", "/repository", "-owner/repository", "owner-/repository", "owner/.", "owner/..", "K/repo",
                String(repeating: "a", count: 40) + "/repo", "owner/" + String(repeating: "r", count: 101), "owner/repository/extra", "owner/repo name"] {
        #expect(throws: GitHubRepositoryError.invalidFormat(bad)) { try validateGitHubRepository(bad) }
    }
}
