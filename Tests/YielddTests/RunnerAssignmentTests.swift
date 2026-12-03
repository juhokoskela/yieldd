import Foundation
import Testing
@testable import Yieldd

private let assignmentID = RunnerID(value: "yieldd-reserved-test")
private func listening(_ started: Bool) -> String { "{\"phase\":\"listening\",\"jobStarted\":\(started)}" }
private func exited(_ started: Bool, status: Int32 = 0) -> String { "{\"phase\":\"exited\",\"jobStarted\":\(started),\"exitStatus\":\(status)}" }

@Test
func pickupReportsOnlyTheFirstJobRunID() throws {
    let statuses = [#"{"phase":"listening","jobStarted":false,"workflowRunID":1}"#,
                    #"{"phase":"listening","jobStarted":true,"workflowRunID":98765432101}"#,
                    #"{"phase":"exited","jobStarted":true,"workflowRunID":2,"exitStatus":0}"#]
    var events: [RunnerSessionState] = []
    try ReservedRunnerJob(backend: AssignmentBackend(statuses: statuses), checkCancellation: {}, wait: { _ in },
                          stateChanged: { events.append($0) }).run(id: assignmentID, pickupTimeout: 10)
    #expect(events == [.listenerStarted(assignmentID), .jobStarted(assignmentID, workflowRunID: 98765432101),
                       .listenerExited(assignmentID, status: 0)])
}

@Test(arguments: ["null", "0", "-1", "9223372036854775808", "1.5", #""https://example.org""#])
func malformedNavigationMetadataDoesNotFailAJob(_ value: String) throws {
    let status = #"{"phase":"exited","jobStarted":true,"exitStatus":0,"workflowRunID":\#(value)}"#
    var events: [RunnerSessionState] = []
    try ReservedRunnerJob(backend: AssignmentBackend(statuses: [status]), checkCancellation: {}, wait: { _ in },
                          stateChanged: { events.append($0) }).run(id: assignmentID, pickupTimeout: 10)
    #expect(events == [.listenerStarted(assignmentID), .jobStarted(assignmentID), .listenerExited(assignmentID, status: 0)])
}

@Test
func reservedRunnerPickupFinishBetweenPollsTimeoutAndExitWithoutJob() throws {
    var now: TimeInterval = 0, states: [RunnerSessionState] = []
    try ReservedRunnerJob(backend: AssignmentBackend(statuses: [listening(false), listening(true), listening(true), exited(true)]),
        checkCancellation: {}, wait: { now += $0 }, stateChanged: { states.append($0) }, currentTime: { now }).run(id: assignmentID, pickupTimeout: 0.75)
    #expect(now == 4.5 && states == [.listenerStarted(assignmentID), .jobStarted(assignmentID), .listenerExited(assignmentID, status: 0)])

    let b2 = AssignmentBackend(statuses: [exited(true)]); states.removeAll()
    try ReservedRunnerJob(backend: b2, checkCancellation: {}, wait: { _ in Issue.record("Completed listener must not wait") },
        stateChanged: { states.append($0) }).run(id: assignmentID, pickupTimeout: 300)
    #expect(states.contains(.jobStarted(assignmentID)) && b2.commands == [["yieldd-runner-control", "start"], ["yieldd-runner-control", "status"]])

    now = 0
    #expect(throws: RunnerAssignmentError.pickupTimedOut) {
        try ReservedRunnerJob(backend: AssignmentBackend(statuses: Array(repeating: listening(false), count: 4)),
            checkCancellation: {}, wait: { now += $0 }, stateChanged: { _ in }, currentTime: { now }).run(id: assignmentID, pickupTimeout: 1)
    }

    #expect(throws: RunnerAssignmentError.exitedWithoutJob) {
        try ReservedRunnerJob(backend: AssignmentBackend(statuses: [exited(false)]), checkCancellation: {}, wait: { _ in }, stateChanged: { _ in }).run(id: assignmentID, pickupTimeout: 300)
    }
}

@Test(arguments: ["", "{}", "{\"phase\":\"exited\",\"jobStarted\":true}", "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":256}", "{\"phase\":\"listening\",\"jobStarted\":true,\"exitStatus\":0}"])
func reservedRunnerRejectsMalformedStatus(_ status: String) throws {
    #expect(throws: RunnerAssignmentError.invalidStatus) {
        try ReservedRunnerJob(backend: AssignmentBackend(statuses: [status]), checkCancellation: {}, wait: { _ in }, stateChanged: { _ in }).run(id: assignmentID, pickupTimeout: 300)
    }
}

@Test(arguments: [
    processResult(stdout: "fatal: runner crashed\n"), processResult(stderr: "fatal: hook failed\n"),
    processResult(stdout: "listener output\n", stderr: "runner warning\n"), processResult(),
])
func reservedRunnerReportsFailedListenerOutput(_ replay: ProcessResult) throws {
    let (backend, _) = try readyLinuxBackend(outcomes: [.success(processResult()), .success(processResult(stdout: exited(true, status: 7))), .success(replay)],
        containerURL: URL(fileURLWithPath: "/test/container"), id: assignmentID)
    let output = [replay.stdoutText, replay.stderrText].filter { !$0.isEmpty }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(throws: RunnerAssignmentError.listenerFailed(7, output: output)) {
        try ReservedRunnerJob(backend: backend, checkCancellation: {}, wait: { _ in }, stateChanged: { _ in }).run(id: assignmentID, pickupTimeout: 300)
    }
}

@Test(arguments: ["transport", "cancelled", "timeout", "signal"])
func reservedRunnerPreservesReplayTransportAndCancellationErrors(_ failure: String) throws {
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/test/ssh"), arguments: []), res = processResult(stderr: "transport diagnostic", status: 255)
    let expected: ProcessExecutionError = switch failure {
    case "cancelled": .cancelled(request: req, result: res, underlying: CancellationError())
    case "timeout": .timedOut(request: req, result: res)
    case "signal": .terminatedBySignal(request: req, result: res)
    default: .nonZeroExit(request: req, result: res)
    }
    let (backend, _) = try readyLinuxBackend(outcomes: [.success(processResult()), .success(processResult(stdout: exited(true, status: 255))), .failure(expected)],
        containerURL: req.executableURL, id: assignmentID)
    let err = try #require(#expect(throws: ProcessExecutionError.self) {
        try ReservedRunnerJob(backend: backend, checkCancellation: {}, wait: { _ in }, stateChanged: { _ in }).run(id: assignmentID, pickupTimeout: 300)
    })
    #expect(describeError(err) == describeError(expected))
}

private final class AssignmentBackend: RunnerBackend {
    let platform = RunnerPlatform.macOS
    var commands: [[String]] = [], statuses: [String]
    init(statuses: [String]) { self.statuses = statuses }
    func create(id: RunnerID, memory: RunnerMemoryAllocation) throws {}
    func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?, outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
        commands.append(arguments)
        guard arguments == ["yieldd-runner-control", "status"] else { return processResult() }
        guard !statuses.isEmpty else { throw TestFailure.unexpectedBackendCall }
        return processResult(stdout: statuses.removeFirst())
    }
    func destroy(_ id: RunnerID) throws {}
}
