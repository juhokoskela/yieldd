import Darwin
import Foundation
import Testing
@testable import Yieldd

private let sshURL = URL(fileURLWithPath: "/usr/bin/ssh")
private let testSSHSocket = URL(fileURLWithPath: "/private/relay/n.ssh")

private func makeSSH(templateURL: URL = URL(fileURLWithPath: "/unused"), socketURL: URL = testSSHSocket,
                     executor: any ProcessExecuting) -> MacOSGuestSSH {
    MacOSGuestSSH(templateURL: templateURL, executableURL: sshURL, socketURL: socketURL, executor: executor)
}

@Test
func guestSSHBuildsCompleteTransportAndValidationCommands() throws {
    let template = try GuestSSHTemplateFixture()
    let executor = RecordingProcessExecutor.succeeding(2)
    let ssh = makeSSH(templateURL: template.temp.url, executor: executor)
    try ssh.checkTransport(timeout: 4.25)
    try ssh.validateGuest(timeout: 4.25)
    let knownHosts = template.knownHostsURL.path.replacingOccurrences(of: "%", with: "%%")
    let args = [
        "-o", "ProxyCommand=/usr/bin/nc -U '/private/relay/n.ssh'", "-F", "/dev/null",
        "-i", template.privateKeyURL.path, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
        "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", "HostKeyAlias=yieldd-macos-template", "-o", "IdentitiesOnly=yes", "-o", "KbdInteractiveAuthentication=no",
        "-o", "PasswordAuthentication=no", "-o", "StrictHostKeyChecking=yes",
        "-o", "UserKnownHostsFile=\"\(knownHosts)\"", "runner@yieldd-macos-template",
    ]
    let req: (String) -> ProcessRequest = {
        ProcessRequest(executableURL: sshURL, arguments: args + [$0], timeout: 4.25, outputCapture: .tail(maxBytes: MacOSGuestSSH.outputTailBytes))
    }
    #expect(executor.requests == [req("/usr/bin/true"), req("/Users/runner/bin/yieldd-runner-control ready")])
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
    let clock1 = GuestConnectionClock()
    let exec1 = RecordingProcessExecutor(outcomes: [.success(processResult(status: 255)), .success(processResult()), .success(processResult())])
    try MacOSGuestConnection(ssh: makeSSH(executor: exec1), currentTime: clock1.read).waitUntilReady(wait: clock1.wait)
    #expect(clock1.waits == [0.5] && exec1.requests.count == 3)
    #expect(exec1.requests.allSatisfy {
        $0.arguments.contains("runner@yieldd-macos-template") && $0.arguments.contains("ProxyCommand=/usr/bin/nc -U '/private/relay/n.ssh'")
    })

    let clock2 = GuestConnectionClock()
    let exec2 = RecordingProcessExecutor(outcomes: [
        .success(processResult()),
        .success(processResult(stderr: "the runner account is not logged in", status: 1)),
        .success(processResult(stderr: "the runner GUI launchd domain is unavailable", status: 1)),
        .success(processResult()),
    ])
    try MacOSGuestConnection(ssh: makeSSH(executor: exec2), currentTime: clock2.read).waitUntilReady(wait: clock2.wait)
    #expect(clock2.waits == [0.5, 0.5])
    #expect(exec2.requests.map(\.arguments.last) == [
        "/usr/bin/true", "/Users/runner/bin/yieldd-runner-control ready",
        "/Users/runner/bin/yieldd-runner-control ready", "/Users/runner/bin/yieldd-runner-control ready",
    ])

    let clock3 = GuestConnectionClock()
    let req = ProcessRequest(executableURL: sshURL, arguments: [], timeout: 5)
    let exec3 = RecordingProcessExecutor(outcomes: [
        .success(processResult()), .failure(ProcessExecutionError.timedOut(request: req, result: processResult())),
        .success(processResult(stderr: "connection refused", status: 255)), .success(processResult()),
    ])
    try MacOSGuestConnection(ssh: makeSSH(executor: exec3), currentTime: clock3.read).waitUntilReady(wait: clock3.wait)
    #expect(exec3.requests.count == 4 && clock3.waits == [0.5, 0.5])
}

@Test
func guestConnectionTransportTimeoutAndNonRetryableTransportErrors() throws {
    let clock = GuestConnectionClock()
    var attempts = 0
    let timeoutConn = MacOSGuestConnection(currentTime: clock.read,
        checkTransport: { _ in attempts += 1; throw sshFailure() },
        validateGuest: { _ in Issue.record("Guest validation must not run") })
    let timeoutErr = try #require(#expect(throws: MacOSGuestConnectionError.self) { try timeoutConn.waitUntilReady(timeout: 1, wait: clock.wait) })
    guard case let .transportTimedOut(lastError) = timeoutErr else { Issue.record("Unexpected: \(timeoutErr)"); return }
    #expect(lastError != nil && attempts == 2 && clock.waits == [0.5, 0.5])

    let clock2 = GuestConnectionClock(); attempts = 0
    let exit1Conn = MacOSGuestConnection(currentTime: clock2.read,
        checkTransport: { _ in attempts += 1; throw sshFailure(status: 1, stderr: "transport failed") },
        validateGuest: { _ in Issue.record("Guest validation must not run") })
    let exit1Err = try #require(#expect(throws: ProcessExecutionError.self) { try exit1Conn.waitUntilReady(wait: clock2.wait) })
    guard case let .nonZeroExit(_, res) = exit1Err else { Issue.record("Unexpected: \(exit1Err)"); return }
    #expect(res.terminationStatus == 1 && res.stderrText == "transport failed" && attempts == 1 && clock2.waits.isEmpty)

    let clock3 = GuestConnectionClock()
    let req = ProcessRequest(executableURL: sshURL, arguments: [])
    let localConn = MacOSGuestConnection(currentTime: clock3.read,
        checkTransport: { _ in throw ProcessExecutionError.waitFailed(request: req, underlying: TestFailure.create) },
        validateGuest: { _ in Issue.record("Guest validation must not run") })
    let waitErr = try #require(#expect(throws: ProcessExecutionError.self) { try localConn.waitUntilReady(wait: clock3.wait) })
    guard case .waitFailed(req, _) = waitErr else { Issue.record("Unexpected: \(waitErr)"); return }
    #expect(clock3.waits.isEmpty)
}

@Test(arguments: [Int32(2), 126, 127])
func guestConnectionPropagatesGuestValidationFailureWithoutRetry(status: Int32) throws {
    let clock = GuestConnectionClock()
    var transportAttempts = 0, validationAttempts = 0
    let conn = MacOSGuestConnection(currentTime: clock.read,
        checkTransport: { _ in transportAttempts += 1 },
        validateGuest: { _ in validationAttempts += 1; throw sshFailure(status: status) })
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try conn.waitUntilReady(wait: clock.wait) })
    guard case let .nonZeroExit(_, result) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(result.terminationStatus == status && transportAttempts == 1 && validationAttempts == 1 && clock.waits.isEmpty)
}

@Test
func guestConnectionReadinessDeadlineAndCancellation() throws {
    let clock = GuestConnectionClock()
    var transportAttempts = 0, timeouts: [TimeInterval] = []
    let diagnostic = "the runner GUI launchd domain is unavailable; enable automatic login for runner"
    let conn = MacOSGuestConnection(currentTime: clock.read,
        checkTransport: { _ in transportAttempts += 1; if transportAttempts == 1 { throw sshFailure() } },
        validateGuest: { timeout in
            timeouts.append(timeout)
            if timeout < 0.5 {
                clock.wait(timeout)
                throw ProcessExecutionError.timedOut(request: ProcessRequest(executableURL: sshURL, arguments: [], timeout: timeout), result: processResult())
            }
            throw sshFailure(status: 1, stderr: diagnostic)
        })
    let err = try #require(#expect(throws: MacOSGuestConnectionError.self) { try conn.waitUntilReady(timeout: 1.75, wait: clock.wait) })
    guard case let .guestReadinessTimedOut(lastError) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(lastError != nil && err.localizedDescription.contains(diagnostic))
    #expect(transportAttempts == 2 && timeouts == [1.25, 0.75, 0.25] && clock.waits == [0.5, 0.5, 0.5, 0.25] && clock.value == 1.75)

    let clock2 = GuestConnectionClock(); var validationAttempts = 0
    let cancelConn = MacOSGuestConnection(currentTime: clock2.read, checkTransport: { _ in },
        validateGuest: { _ in validationAttempts += 1; throw sshFailure(status: 1) })
    #expect(throws: SignalInterruption(signal: SIGTERM)) {
        try cancelConn.waitUntilReady(checkCancellation: { if validationAttempts > 0 { throw SignalInterruption(signal: SIGTERM) } }, wait: clock2.wait)
    }
    #expect(validationAttempts == 1 && clock2.waits == [0.5])

    let clock3 = GuestConnectionClock(); let req = ProcessRequest(executableURL: sshURL, arguments: [])
    let procCancel = MacOSGuestConnection(currentTime: clock3.read, checkTransport: { _ in }, validateGuest: { _ in
        throw ProcessExecutionError.cancelled(request: req, result: processResult(), underlying: SignalInterruption(signal: SIGTERM))
    })
    let cancelErr = try #require(#expect(throws: ProcessExecutionError.self) { try procCancel.waitUntilReady(wait: clock3.wait) })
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

private func sshFailure(status: Int32 = 255, stderr: String = "connection refused") -> ProcessExecutionError {
    .nonZeroExit(request: ProcessRequest(executableURL: sshURL, arguments: []), result: processResult(stderr: stderr, status: status))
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
