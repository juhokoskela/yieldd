import Darwin
import Foundation
import Testing
@testable import Yieldd

private let containerURL = URL(fileURLWithPath: "/usr/local/bin/container")
private let runnerID = RunnerID(value: "yieldd-test-123")

private func bootPrefix(_ extra: [Result<ProcessResult, any Error>] = []) -> [Result<ProcessResult, any Error>] {
    [.success(processResult()), .success(linuxInspection(id: runnerID)), .success(processResult())] + extra
}

@Test
func createBuildsMachineWaitsForDockerAndConfiguresMemory() throws {
    let executor = RecordingProcessExecutor(outcomes: bootPrefix([.success(processResult()), .success(processResult())]))
    try makeLinuxBackend(containerURL: containerURL, executor: executor).create(id: runnerID, memory: .full)
    #expect(executor.requests == [
        ProcessRequest(executableURL: containerURL, arguments: [
            "machine", "create", "--name", runnerID.value, "--no-boot", "--network-socket", "/unused/network.sock",
            "--home-mount", "none", "--cpus", "4", "--memory", "12G", "local/yieldd-guest:dev",
        ], timeout: AppleContainerBackend.creationTimeout),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "inspect", runnerID.value],
                       timeout: 10, outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "boot", runnerID.value],
                       timeout: AppleContainerBackend.creationTimeout),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "runner", "--", "docker", "info"],
                       timeout: DockerReadiness.probeTimeout, outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "root", "--", "yieldd-runner-control", "memory", "full"],
                       timeout: AppleContainerBackend.memoryConfigurationTimeout, outputCapture: .tail(maxBytes: 64 * 1_024)),
    ])

    let execConstrained = RecordingProcessExecutor(outcomes: bootPrefix([.success(processResult()), .success(processResult())]))
    try makeLinuxBackend(containerURL: containerURL, executor: execConstrained).create(id: runnerID, memory: .constrained)
    #expect(execConstrained.requests.last?.arguments.suffix(3) == ["yieldd-runner-control", "memory", "constrained"])
}

@Test
func createDockerReadinessRetryFailureLaunchErrorAndCancellation() throws {
    let unavailable = processResult(stderr: "Docker is starting", status: 1)
    let exec1 = RecordingProcessExecutor(outcomes: bootPrefix([.success(unavailable), .success(processResult()), .success(processResult())]))
    var waits: [TimeInterval] = []
    try makeLinuxBackend(containerURL: containerURL, executor: exec1,
        dockerReadiness: DockerReadiness(attempts: 2, retryDelay: 0.25, wait: { waits.append($0) })).create(id: runnerID, memory: .full)
    #expect(waits == [0.25] && exec1.requests.filter { $0.arguments.suffix(2) == ["docker", "info"] }.count == 2)
    #expect(exec1.requests.last?.arguments.suffix(3) == ["yieldd-runner-control", "memory", "full"])

    let probe = ProcessRequest(executableURL: containerURL, arguments: ["machine", "run"], timeout: DockerReadiness.probeTimeout)
    let exec2 = RecordingProcessExecutor(outcomes: bootPrefix([
        .failure(ProcessExecutionError.timedOut(request: probe, result: processResult())), .success(unavailable),
    ]))
    let b2 = try makeLinuxBackend(containerURL: containerURL, executor: exec2, dockerReadiness: DockerReadiness(attempts: 2, retryDelay: 0, wait: { _ in }))
    let exhausted = try #require(#expect(throws: ProcessExecutionError.self) { try b2.create(id: runnerID, memory: .full) })
    guard case .nonZeroExit(exec2.requests.last, unavailable) = exhausted else { Issue.record("Expected the last probe failure"); return }
    #expect(exec2.requests.filter { $0.arguments.suffix(2) == ["docker", "info"] }.count == 2 && !exec2.requests.contains { $0.arguments.contains("memory") })

    let launchReq = ProcessRequest(executableURL: containerURL, arguments: ["machine", "run"])
    let exec3 = RecordingProcessExecutor(outcomes: bootPrefix([.failure(ProcessExecutionError.launchFailed(request: launchReq, underlying: TestFailure.dockerInfo))]))
    waits.removeAll()
    let b3 = try makeLinuxBackend(containerURL: containerURL, executor: exec3, dockerReadiness: DockerReadiness(wait: { waits.append($0) }))
    let err = try #require(#expect(throws: ProcessExecutionError.self) { try b3.create(id: runnerID, memory: .full) })
    guard case .launchFailed(launchReq, _) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(waits.isEmpty && exec3.requests.count == 4)

    let exec4 = RecordingProcessExecutor(outcomes: bootPrefix([.success(unavailable)]))
    var checks = 0
    let b4 = try makeLinuxBackend(containerURL: containerURL, executor: exec4, dockerReadiness: DockerReadiness(
        wait: { _ in Issue.record("Cancelled readiness must not wait") },
        checkCancellation: { checks += 1; if checks == 2 { throw SignalInterruption(signal: SIGINT) } }))
    #expect(throws: SignalInterruption(signal: SIGINT)) { try b4.create(id: runnerID, memory: .full) }
    #expect(exec4.requests.count == 4)
}

@Test
func dockerStartupStopsRetryingWhenTheRelayExits() throws {
    let relay = BackendRelay()
    let executor = RecordingProcessExecutor(outcomes: bootPrefix([.success(processResult(status: 1))]))
    var waits: [TimeInterval] = []
    let readiness = DockerReadiness(wait: { delay in
        waits.append(delay)
        relay.failure = RunnerNetworkRelayError.exited(status: 7)
    })
    let backend = try makeLinuxBackend(containerURL: containerURL, executor: executor,
        network: BackendNetwork(relay: relay), dockerReadiness: readiness)
    let error = try #require(#expect(throws: RunnerNetworkRelayError.self) { try backend.create(id: runnerID, memory: .full) })
    guard case .exited(7) = error else { Issue.record("Expected the relay exit status"); return }
    #expect(waits == [1])
    #expect(executor.requests.last?.arguments.suffix(2) == ["docker", "info"])
}

@Test
func execConstructsArgumentsStdinTimeoutOutputCaptureAndRejectsEmpty() throws {
    let emptyExec = RecordingProcessExecutor(outcomes: [])
    #expect(throws: RunnerBackendError.emptyCommand) { try makeLinuxBackend(containerURL: containerURL, executor: emptyExec).exec([], on: runnerID) }
    #expect(emptyExec.requests.isEmpty)

    let (backend, executor) = try readyLinuxBackend(outcomes: Array(repeating: .success(processResult(stdout: "ok")), count: 5), containerURL: containerURL, id: runnerID)
    let rawArgs = ["printf", "%s", "value with spaces; $(whoami)"]
    try backend.exec(rawArgs, on: runnerID)
    try backend.exec(["yieldd-configure-runner", "--jit"], on: runnerID)
    let token = Data("registration-token".utf8)
    try backend.exec(["yieldd-configure-runner", "owner/repository", runnerID.value], standardInput: token, on: runnerID)
    try backend.exec(["/opt/actions-runner/run.sh"], timeout: 90, on: runnerID)
    try backend.exec(["yieldd-runner-control", "output"], timeout: nil, outputCapture: .tail(maxBytes: 1_024), as: .root, on: runnerID)

    #expect(executor.requests == [
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "runner", "--"] + rawArgs, outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "runner", "--", "yieldd-configure-runner", "--jit"], outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "runner", "--interactive", "--", "yieldd-configure-runner", "owner/repository", runnerID.value], standardInput: token, outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "runner", "--", "/opt/actions-runner/run.sh"], timeout: 90, outputCapture: .tail(maxBytes: 64 * 1_024)),
        ProcessRequest(executableURL: containerURL, arguments: ["machine", "run", "--name", runnerID.value, "--user", "root", "--", "yieldd-runner-control", "output"], outputCapture: .tail(maxBytes: 1_024)),
    ])
    #expect(!executor.requests[2].arguments.contains("registration-token"))
}

@Test
func destroyListDeleteAndReconciliationBehavior() throws {
    let e1 = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "another-machine\n"))])
    try makeLinuxBackend(containerURL: containerURL, executor: e1).destroy(runnerID)
    #expect(e1.requests.map(\.arguments) == [["machine", "list", "--quiet"]])
    #expect(e1.requests.allSatisfy { !$0.cancellable && $0.timeout == 90 })

    let e2 = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "prefix-\(runnerID.value)\n\(runnerID.value)\n")), .success(processResult())])
    try makeLinuxBackend(containerURL: containerURL, executor: e2).destroy(runnerID)
    #expect(e2.requests.map(\.arguments) == [["machine", "list", "--quiet"], ["machine", "delete", runnerID.value]])
    #expect(e2.requests.allSatisfy { !$0.cancellable && $0.timeout == 90 })

    let e3 = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "\(runnerID.value)\n")), .failure(TestFailure.machineCleanup), .success(processResult(stdout: "another-machine\n"))])
    try makeLinuxBackend(containerURL: containerURL, executor: e3).destroy(runnerID)
    #expect(e3.requests.map(\.arguments) == [["machine", "list", "--quiet"], ["machine", "delete", runnerID.value], ["machine", "list", "--quiet"]])

    for reconcile in [Result<ProcessResult, any Error>.success(processResult(stdout: "\(runnerID.value)\n")), .failure(TestFailure.unexpectedProcessRequest)] {
        let ex = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "\(runnerID.value)\n")), .failure(TestFailure.machineCleanup), reconcile])
        #expect(throws: TestFailure.machineCleanup) { try makeLinuxBackend(containerURL: containerURL, executor: ex).destroy(runnerID) }
        #expect(ex.requests.count == 3)
    }
}

@Test
func backendPreservesProcessFailureResult() throws {
    let failure = processResult(stdout: "partial", stderr: "failed", status: 7)
    let executor = RecordingProcessExecutor(outcomes: [.success(failure)])
    let err = try #require(#expect(throws: ProcessExecutionError.self) {
        try makeLinuxBackend(containerURL: containerURL, executor: executor).create(id: runnerID, memory: .full)
    })
    guard case .nonZeroExit(executor.requests[0], failure) = err else { Issue.record("Unexpected: \(err)"); return }
}

@Test
func containerSystemStartPolicyTimeoutsAndFailure() throws {
    let temp = try TempDirectory(prefix: "cs-start")
    let storage = RunnerStorage(volumePath: temp.url.resolvingSymlinksInPath().path, volumeUUID: UUID().uuidString)
    let okExec = RecordingProcessExecutor.succeeding(1)
    try AppleContainerSystem(containerURL: containerURL, executor: okExec, stateDirectory: unconfiguredContainerStateDirectory, loadStorage: { storage }).start()
    #expect(okExec.requests == [ProcessRequest(executableURL: containerURL,
        arguments: ["system", "start", "--disable-kernel-install", "--timeout", "60", "--app-root", storage.containerURL.path],
        timeout: AppleContainerSystem.processTimeout, outputCapture: .tail(maxBytes: 1_024 * 1_024))])

    let failExec = RecordingProcessExecutor(outcomes: [.success(processResult(stderr: "failed", status: 1))])
    #expect(throws: ProcessExecutionError.self) {
        try AppleContainerSystem(containerURL: containerURL, executor: failExec, stateDirectory: unconfiguredContainerStateDirectory, loadStorage: { storage }).start()
    }
}
