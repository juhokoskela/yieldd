import Darwin
import Foundation
import Testing
@testable import Yieldd

private let sshURL = URL(fileURLWithPath: "/usr/bin/ssh")
private let testSSHSocket = URL(fileURLWithPath: "/private/relay/n.ssh")
private let probeStarted = "\0"

private func makeSSH(templateURL: URL = URL(fileURLWithPath: "/unused"), socketURL: URL = testSSHSocket,
                     executor: any ProcessExecuting) -> MacOSGuestSSH {
    MacOSGuestSSH(templateURL: templateURL, executableURL: sshURL, socketURL: socketURL, executor: executor)
}

@Test
func guestSSHChecksReadinessInOnePinnedConnection() throws {
    let template = try GuestSSHTemplateFixture()
    let executor = RecordingProcessExecutor.succeeding(1)
    let ssh = makeSSH(templateURL: template.temp.url, executor: executor)
    try ssh.waitUntilReady(timeout: 4.25, currentTime: { 0 })
    let knownHosts = template.knownHostsURL.path.replacingOccurrences(of: "%", with: "%%")
    let args = [
        "-o", "ProxyCommand=/usr/bin/nc -U '/private/relay/n.ssh'", "-F", "/dev/null",
        "-i", template.privateKeyURL.path, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
        "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", "HostKeyAlias=yieldd-macos-template", "-o", "IdentitiesOnly=yes", "-o", "KbdInteractiveAuthentication=no",
        "-o", "PasswordAuthentication=no", "-o", "StrictHostKeyChecking=yes",
        "-o", "UserKnownHostsFile=\"\(knownHosts)\"", "runner@yieldd-macos-template",
        #"printf '\000'; /Users/runner/bin/yieldd-runner-control ready"#,
    ]
    #expect(executor.requests == [ProcessRequest(executableURL: sshURL, arguments: args, timeout: 4.25,
                                                outputCapture: .tail(maxBytes: MacOSGuestSSH.outputTailBytes))])
}

@Test
func guestSSHExecPreservesArgumentsKeepsSecretsOnStdinAndQuotesProxySocket() throws {
    let executor = RecordingProcessExecutor.succeeding(1)
    let args = ["", "a b", "a'b", "$(touch /never-run)", "`exit 1`", "line\nbreak", "\\", "--flag"]
    try makeSSH(executor: executor).execute(["/usr/bin/printf", "%s\\000"] + args, standardInput: Data("secret-token\n".utf8),
        timeout: nil, outputCapture: .tail(maxBytes: 1024), cancellable: false)
    let req = try #require(executor.requests.first)
    #expect(req.standardInput == Data("secret-token\n".utf8) && !req.arguments.joined().contains("secret-token"))
    #expect(req.timeout == nil && !req.cancellable && req.outputCapture == .tail(maxBytes: 1024))
    let res = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", try #require(req.arguments.last)], timeout: 5))
    #expect(res.terminationStatus == 0 && res.stdout == Data((args.joined(separator: "\0") + "\0").utf8))

    let sockPath = "/private/socket ' \" %h $(printf injected) `printf injected` \\ end"
    let sockExec = RecordingProcessExecutor.succeeding(1)
    try makeSSH(socketURL: URL(fileURLWithPath: sockPath), executor: sockExec).execute(["true"], timeout: 5, outputCapture: .tail(maxBytes: 1024))
    let sockReq = try #require(sockExec.requests.first)
    let proxy = try #require(sockReq.arguments.first { $0.hasPrefix("ProxyCommand=") })
    #expect(proxy.contains("%%h"))
    let proxyArg = String(proxy.dropFirst("ProxyCommand=/usr/bin/nc -U ".count)).replacingOccurrences(of: "%%", with: "%")
    let sockRes = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf '%s' " + proxyArg], timeout: 5))
    #expect(sockRes.terminationStatus == 0 && sockRes.stdoutText == sockPath)
    #expect(sockReq.arguments.contains("StrictHostKeyChecking=yes") && sockReq.arguments.contains("HostKeyAlias=yieldd-macos-template"))
}

@Test
func guestSSHRejectsInvalidAndEmptyCommandsBeforeLaunching() throws {
    let executor = RecordingProcessExecutor(outcomes: [])
    let ssh = makeSSH(executor: executor)
    #expect(throws: MacOSGuestSSHError.invalidCommandArgument) { try ssh.execute(["printf", "a\0b"], timeout: 5, outputCapture: .all) }
    for empty in [[], [""]] {
        #expect(throws: RunnerBackendError.emptyCommand) { try ssh.execute(empty, timeout: 5, outputCapture: .all) }
    }
    #expect(executor.requests.isEmpty)
}

@Test
func guestSSHValidatesTemplateCredentialsAndRejectsSymlinks() throws {
    let template = try GuestSSHTemplateFixture()
    try MacOSGuestSSH.validateTemplate(at: template.temp.url)

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: template.privateKeyURL.path)
    #expect(throws: MacOSGuestSSHError.insecurePrivateKey(path: template.privateKeyURL.path, permissions: 0o644)) {
        try MacOSGuestSSH.validateTemplate(at: template.temp.url)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: template.privateKeyURL.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: template.knownHostsURL.path)
    #expect(throws: MacOSGuestSSHError.insecureKnownHosts(path: template.knownHostsURL.path, permissions: 0o666)) {
        try MacOSGuestSSH.validateTemplate(at: template.temp.url)
    }

    try FileManager.default.removeItem(at: template.privateKeyURL)
    try FileManager.default.createSymbolicLink(at: template.privateKeyURL, withDestinationURL: template.knownHostsURL)
    let err = try #require(#expect(throws: MacOSGuestSSHError.self) { try MacOSGuestSSH.validateTemplate(at: template.temp.url) })
    guard case let .fileOperationFailed(_, path, code) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(path == template.privateKeyURL.path && code == .ELOOP)
}

@Test
func guestConnectionRetriesTransportGUISessionAndReadinessTransportFailures() throws {
    let clock = GuestConnectionClock()
    let req = ProcessRequest(executableURL: sshURL, arguments: [], timeout: 5)
    let executor = RecordingProcessExecutor(outcomes: [
        .success(processResult(stderr: "connection refused", status: 255)),
        .success(processResult(stdout: probeStarted, stderr: "the runner account is not logged in", status: 1)),
        .failure(ProcessExecutionError.timedOut(request: req, result: processResult())),
        .success(processResult(stdout: probeStarted, stderr: "connection lost", status: 255)),
        .success(processResult(stdout: probeStarted)),
    ])
    try makeSSH(executor: executor).waitUntilReady(currentTime: clock.read, wait: clock.wait)
    #expect(executor.requests.count == 5 && clock.waits == [0.5, 0.5, 0.5, 0.5])
    #expect(executor.requests.allSatisfy { $0.timeout == 5 && $0.arguments.last == executor.requests.first?.arguments.last })
}

@Test
func guestConnectionTransportTimeoutAndNonRetryableTransportErrors() throws {
    let clock = GuestConnectionClock()
    let offline = RecordingProcessExecutor(outcomes: Array(repeating: .success(processResult(status: 255)), count: 2))
    let timeoutConn = makeSSH(executor: offline)
    let timeoutErr = try #require(#expect(throws: MacOSGuestConnectionError.self) { try timeoutConn.waitUntilReady(timeout: 1, currentTime: clock.read, wait: clock.wait) })
    guard case let .transportTimedOut(lastError) = timeoutErr else { Issue.record("Unexpected: \(timeoutErr)"); return }
    #expect(lastError != nil && offline.requests.count == 2 && clock.waits == [0.5, 0.5])

    let clock2 = GuestConnectionClock()
    let shellFailure = RecordingProcessExecutor(outcomes: [.success(processResult(stderr: "transport failed", status: 1))])
    let exit1Conn = makeSSH(executor: shellFailure)
    let exit1Err = try #require(#expect(throws: ProcessExecutionError.self) { try exit1Conn.waitUntilReady(currentTime: clock2.read, wait: clock2.wait) })
    guard case let .nonZeroExit(_, res) = exit1Err else { Issue.record("Unexpected: \(exit1Err)"); return }
    #expect(res.terminationStatus == 1 && res.stderrText == "transport failed" && shellFailure.requests.count == 1 && clock2.waits.isEmpty)

    let clock3 = GuestConnectionClock()
    let req = ProcessRequest(executableURL: sshURL, arguments: [])
    let local = RecordingProcessExecutor(outcomes: [.failure(ProcessExecutionError.waitFailed(request: req, underlying: TestFailure.create))])
    let localConn = makeSSH(executor: local)
    let waitErr = try #require(#expect(throws: ProcessExecutionError.self) { try localConn.waitUntilReady(currentTime: clock3.read, wait: clock3.wait) })
    guard case .waitFailed(req, _) = waitErr else { Issue.record("Unexpected: \(waitErr)"); return }
    #expect(clock3.waits.isEmpty)
}

@Test
func guestConnectionReportsTransportFailureWhenSSHDisconnectsBeforeTheExitStatus() throws {
    let clock = GuestConnectionClock()
    let dropped = processResult(stdout: probeStarted, stderr: "connection lost", status: 255)
    let executor = RecordingProcessExecutor(outcomes: Array(repeating: .success(dropped), count: 2))
    let conn = makeSSH(executor: executor)
    let err = try #require(#expect(throws: MacOSGuestConnectionError.self) {
        try conn.waitUntilReady(timeout: 1, currentTime: clock.read, wait: clock.wait)
    })
    guard case let .transportTimedOut(cause) = err,
          case let .nonZeroExit(_, result) = cause else { Issue.record("Unexpected: \(err)"); return }
    #expect(result == dropped && executor.requests.count == 2 && clock.waits == [0.5, 0.5])
}

@Test(arguments: [Int32(2), 126, 127])
func guestConnectionPropagatesGuestValidationFailureWithoutRetry(status: Int32) throws {
    let clock = GuestConnectionClock()
    let executor = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: probeStarted, status: status))])
    let conn = makeSSH(executor: executor)
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try conn.waitUntilReady(currentTime: clock.read, wait: clock.wait) })
    guard case let .nonZeroExit(_, result) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(result.terminationStatus == status && executor.requests.count == 1 && clock.waits.isEmpty)
}

@Test(arguments: [false, true])
func guestConnectionReportsWhichSideOfSSHStalled(helperStarted: Bool) throws {
    let clock = GuestConnectionClock()
    let req = ProcessRequest(executableURL: sshURL, arguments: [], timeout: 0.75)
    let result = processResult(stdout: helperStarted ? probeStarted : "")
    let executor = RecordingProcessExecutor(outcomes: [
        .failure(ProcessExecutionError.timedOut(request: req, result: result)),
        .success(processResult(stdout: probeStarted, status: 255)),
    ])
    let conn = makeSSH(executor: executor)
    let err = try #require(#expect(throws: MacOSGuestConnectionError.self) {
        try conn.waitUntilReady(timeout: 0.75, currentTime: clock.read, wait: clock.wait)
    })
    switch err {
    case let .guestReadinessTimedOut(cause):
        guard case .timedOut = cause else { Issue.record("Unexpected: \(err)"); return }
        #expect(helperStarted)
    case .transportTimedOut: #expect(!helperStarted)
    }
}

@Test
func guestConnectionReadinessDeadlineAndCancellation() throws {
    let clock = GuestConnectionClock()
    let diagnostic = "the runner GUI launchd domain is unavailable; enable automatic login for runner"
    let req = ProcessRequest(executableURL: sshURL, arguments: [], timeout: 0.25)
    let executor = RecordingProcessExecutor(outcomes: [
        .success(processResult(status: 255)),
        .success(processResult(stdout: probeStarted, stderr: diagnostic, status: 1)),
        .success(processResult(stdout: probeStarted, status: 255)),
        .failure(ProcessExecutionError.timedOut(request: req, result: processResult())),
    ])
    let conn = makeSSH(executor: executor)
    let err = try #require(#expect(throws: MacOSGuestConnectionError.self) {
        try conn.waitUntilReady(timeout: 1.75, currentTime: clock.read, wait: clock.wait)
    })
    guard case let .guestReadinessTimedOut(lastError) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(lastError != nil && err.localizedDescription.contains(diagnostic))
    #expect(executor.requests.map(\.timeout) == [1.75, 1.25, 0.75, 0.25])
    #expect(clock.waits == [0.5, 0.5, 0.5, 0.25] && clock.value == 1.75)

    let clock2 = GuestConnectionClock()
    let cancel = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: probeStarted, status: 1))])
    let cancelConn = makeSSH(executor: cancel)
    #expect(throws: SignalInterruption(signal: SIGTERM)) {
        try cancelConn.waitUntilReady(currentTime: clock2.read, checkCancellation: { if !cancel.requests.isEmpty { throw SignalInterruption(signal: SIGTERM) } }, wait: clock2.wait)
    }
    #expect(cancel.requests.count == 1 && clock2.waits == [0.5])

    let clock3 = GuestConnectionClock()
    let interrupted = RecordingProcessExecutor(outcomes: [
        .failure(ProcessExecutionError.cancelled(request: req, result: processResult(), underlying: SignalInterruption(signal: SIGTERM))),
    ])
    let procCancel = makeSSH(executor: interrupted)
    let cancelErr = try #require(#expect(throws: ProcessExecutionError.self) { try procCancel.waitUntilReady(currentTime: clock3.read, wait: clock3.wait) })
    guard case let .cancelled(actual, _, underlying) = cancelErr else { Issue.record("Unexpected: \(cancelErr)"); return }
    #expect(actual == req && underlying as? SignalInterruption == SignalInterruption(signal: SIGTERM) && clock3.waits.isEmpty)
}

@Test(arguments: ["configure-runner", "runner-control"])
func macOSGuestScriptsAreExecutableAndParseAsBash(filename: String) throws {
    let url = repositoryRoot().appendingPathComponent("Guest/macOS/\(filename)", isDirectory: false)
    #expect(FileManager.default.isExecutableFile(atPath: url.path))
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/bash"), arguments: ["-n", url.path])
    try ProcessExecutor().execute(req).requireSuccess(for: req)
}

private final class GuestSSHTemplateFixture {
    let temp: TempDirectory
    var privateKeyURL: URL { temp.child(MacOSGuestSSH.privateKeyFilename) }
    var knownHostsURL: URL { temp.child(MacOSGuestSSH.knownHostsFilename) }
    init() throws {
        temp = try TempDirectory(prefix: "yieldd guest ssh %x")
        try Data("private-key".utf8).write(to: privateKeyURL)
        try Data("known-host".utf8).write(to: knownHostsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateKeyURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: knownHostsURL.path)
    }
}

private final class GuestConnectionClock {
    private(set) var value: TimeInterval = 0
    private(set) var waits: [TimeInterval] = []
    func read() -> TimeInterval { value }
    func wait(_ interval: TimeInterval) { waits.append(interval); value += interval }
}
