import Foundation
import Testing
@testable import Yieldd

private let protoContainer = URL(fileURLWithPath: "/test/container")
private let protoID = RunnerID(value: "yieldd-test")

@Test(arguments: ["configure-runner", "runner-control", "macOS/configure-runner", "macOS/runner-control"])
func guestScriptsReportProtocolWithoutGuestSetup(_ script: String) throws {
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/bash"),
        arguments: [repositoryRoot().appendingPathComponent("Guest/\(script)").path, "--protocol-version"],
        timeout: 5, outputCapture: .tail(maxBytes: 1024))
    let res = try ProcessExecutor().execute(req).requireSuccess(for: req)
    #expect(res.stdoutText == "2\n" && res.stderrText.isEmpty)
}

@Test(arguments: ["2\n", "1\n", "", "usage", "old-script"])
func guestProtocolRejectsOutdatedScriptsWithoutSendingCredentials(_ response: String) throws {
    let req = ProcessRequest(executableURL: protoContainer, arguments: [])
    let outcome: Result<ProcessResult, any Error> = response == "old-script"
        ? .failure(ProcessExecutionError.nonZeroExit(request: req, result: processResult(stderr: "usage: yieldd-configure-runner OWNER/REPO NAME", status: 2)))
        : .success(processResult(stdout: response))
    let (backend, exec) = try readyLinuxBackend(outcomes: [outcome, outcome], containerURL: protoContainer, id: protoID)
    if response == "2\n" { try RunnerGuestProtocol.validate(backend: backend, id: protoID); #expect(exec.requests.count == 2) }
    else {
        #expect(throws: RunnerGuestProtocolError.incompatible("yieldd-configure-runner")) { try RunnerGuestProtocol.validate(backend: backend, id: protoID) }
        #expect(exec.requests.count == 1)
    }
    #expect(exec.requests.allSatisfy { $0.standardInput == nil && $0.timeout == 5 && $0.outputCapture == .tail(maxBytes: 1024) })
}

@Test(arguments: [0, 1])
func localCacheAndProtocolTimeoutsIdentifyEachHelper(completedChecks: Int) throws {
    let helper = ["yieldd-configure-runner", "yieldd-runner-control"][completedChecks]
    let (b1, e1) = try readyLinuxBackend(outcomes: Array(repeating: .success(processResult(stdout: "3\n")), count: completedChecks)
        + [.success(processResult(stderr: "usage: \(helper)", status: 2))], containerURL: protoContainer, id: protoID)
    let err1 = try #require(#expect(throws: RunnerGuestProtocolError.self) { try RunnerGuestProtocol.validate(backend: b1, id: protoID, localCache: true) })
    #expect(err1 == .incompatibleCache(helper, .linux) && err1.localizedDescription.contains("Rebuild the Linux guest image")
        && e1.requests.count == completedChecks + 1 && e1.requests.allSatisfy { $0.arguments.suffix(2) == ["--protocol-version", "--local-cache"] && $0.standardInput == nil })

    let sshReq = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: [], timeout: 5)
    let (b2, e2) = try readyLinuxBackend(outcomes: Array(repeating: .success(processResult(stdout: "2\n")), count: completedChecks)
        + [.failure(ProcessExecutionError.timedOut(request: sshReq, result: processResult(stderr: "SSH diagnostic tail")))], containerURL: protoContainer, id: protoID)
    let err2 = try #require(#expect(throws: RunnerGuestProtocolError.self) { try RunnerGuestProtocol.validate(backend: b2, id: protoID) })
    guard case let .timedOut(actualHelper, _) = err2 else { Issue.record("Unexpected: \(err2)"); return }
    #expect(actualHelper == helper && e2.requests.count == completedChecks + 1
        && err2.localizedDescription.contains("\(helper) --protocol-version")
        && err2.localizedDescription.contains("timed out after 5.0 seconds")
        && err2.localizedDescription.contains("SSH diagnostic tail"))
}

@Test
func guestProtocolPreservesCancellationAndTransportDiagnostics() throws {
    let req = ProcessRequest(executableURL: protoContainer, arguments: [])
    let (b1, e1) = try readyLinuxBackend(outcomes: [.failure(ProcessExecutionError.cancelled(request: req, result: processResult(), underlying: CancellationError()))],
        containerURL: protoContainer, id: protoID)
    let cancelErr = try #require(#expect(throws: ProcessExecutionError.self) { try RunnerGuestProtocol.validate(backend: b1, id: protoID) })
    guard case let .cancelled(actualReq, _, underlying) = cancelErr else { Issue.record("Unexpected: \(cancelErr)"); return }
    #expect(actualReq == req && underlying is CancellationError && isCancellation(cancelErr) && e1.requests.count == 1)

    for status: Int32 in [1, 2, 255] {
        let res = processResult(stderr: "transport connection unavailable", status: status)
        let (b2, _) = try readyLinuxBackend(outcomes: [.success(res)], containerURL: protoContainer, id: protoID)
        let err = try #require(#expect(throws: ProcessExecutionError.self) { try RunnerGuestProtocol.validate(backend: b2, id: protoID) })
        #expect(describeError(err).contains(res.stderrText) && !describeError(err).contains("outdated"))
    }
}
