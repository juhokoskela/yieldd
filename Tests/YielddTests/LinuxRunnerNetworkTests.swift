import Foundation
import Testing
@testable import Yieldd

private let linuxNetworkID = RunnerID(value: "yieldd-network-test")
private let linuxContainer = URL(fileURLWithPath: "/test/container")

private func linuxReadyOutcomes(_ extra: [Result<ProcessResult, any Error>] = []) -> [Result<ProcessResult, any Error>] {
    [.success(processResult()), .success(linuxInspection(id: linuxNetworkID)), .success(processResult()), .success(processResult()), .success(processResult())] + extra
}

@Suite struct LinuxRunnerNetworkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"] != nil))
    func linuxBackendUsesAndStopsTheRealRelayWithoutBootingAVM() throws {
        let exe = try #require(ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"]), temp = try TempDirectory(prefix: "linux-net")
        let executor = RelayLinuxExecutor()
        let backend = try AppleContainerBackend(containerURL: linuxContainer, executor: executor, stateDirectory: temp.url,
            loadStorage: { nil }, network: try RunnerNetwork(stateDirectory: temp.url, platform: .linux, executableURL: URL(fileURLWithPath: exe)))
        defer { try? backend.destroy(linuxNetworkID) }
        try backend.create(id: linuxNetworkID, memory: .full)
        let socket = try #require(executor.socket)
        #expect(FileManager.default.fileExists(atPath: socket) && executor.commands.first?.contains("--no-boot") == true)
        try backend.exec(["true"], on: linuxNetworkID)
        try backend.destroy(linuxNetworkID)
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: socket).deletingLastPathComponent().path))
    }

    private final class RelayLinuxExecutor: ProcessExecuting {
        var commands: [[String]] = [], socket: String?
        func execute(_ req: ProcessRequest) throws -> ProcessResult {
            commands.append(req.arguments)
            if req.arguments.starts(with: ["machine", "create"]), let i = req.arguments.firstIndex(of: "--network-socket") { socket = req.arguments[i + 1] }
            if req.arguments.starts(with: ["machine", "inspect"]) {
                return ProcessResult(stdout: try JSONSerialization.data(withJSONObject: [["id": linuxNetworkID.value, "homeMount": "none", "networkSocket": try #require(socket)]]),
                                     stderr: Data(), terminationReason: .exit, terminationStatus: 0)
            }
            return processResult(stdout: req.arguments.starts(with: ["machine", "list"]) ? linuxNetworkID.value : "")
        }
    }

    @Test(arguments: ["", "machine create --home-mount <homeMount>"])
    func linuxPreflightRejectsStockContainerCLI(_ help: String) {
        #expect(throws: AppleContainerBackendError.self) {
            try AppleContainerBackend.requireNetworkSupport(containerURL: linuxContainer, executor: RecordingProcessExecutor(outcomes: [.success(processResult(stdout: help))]))
        }
    }

    @Test(arguments: ["[]", "{}", "[{\"id\":\"yieldd-network-test\",\"homeMount\":\"none\"}]",
                      "[{\"id\":\"yieldd-network-test\",\"homeMount\":\"rw\",\"networkSocket\":\"/unused/network.sock\"}]",
                      "[{\"id\":\"yieldd-network-test\",\"homeMount\":\"none\",\"networkSocket\":\"/private/other/n\"}]",
                      "[{\"id\":\"another-machine\",\"homeMount\":\"none\",\"networkSocket\":\"/unused/network.sock\"}]"])
    func linuxRejectsUnverifiedNetworkBeforeBoot(_ inspection: String) throws {
        let relay = BackendRelay()
        let exec = RecordingProcessExecutor(outcomes: [.success(processResult()), .success(processResult(stdout: inspection)),
            .success(processResult(stdout: linuxNetworkID.value)), .success(processResult())])
        let backend = try makeLinuxBackend(containerURL: linuxContainer, executor: exec, network: BackendNetwork(relay: relay))
        var recorded = false
        #expect(throws: AppleContainerBackendError.self) { try backend.create(id: linuxNetworkID, memory: .full, recordIntent: { recorded = true }) }
        #expect(recorded && exec.requests.first?.arguments.contains("--no-boot") == true && !exec.requests.contains { $0.arguments.starts(with: ["machine", "run"]) })
        try backend.destroy(linuxNetworkID)
        #expect(!relay.isRunning && exec.requests.last?.arguments == ["machine", "delete", linuxNetworkID.value])
    }

    @Test
    func linuxRelayStorageAndCleanupFailureSemantics() throws {
        let r1 = BackendRelay(), e1 = RecordingProcessExecutor(outcomes: linuxReadyOutcomes())
        let b1 = try makeLinuxBackend(containerURL: linuxContainer, executor: e1, network: BackendNetwork(relay: r1))
        try b1.create(id: linuxNetworkID, memory: .full)
        r1.failure = RunnerNetworkRelayError.exited(status: 9); e1.clearRequests()
        let err1 = try #require(#expect(throws: RunnerNetworkRelayError.self) { try b1.exec(["true"], on: linuxNetworkID) })
        #expect(!isCancellation(err1) && e1.requests.isEmpty)

        let r2 = BackendRelay(), e2 = RecordingProcessExecutor(outcomes: linuxReadyOutcomes()); var missing = false
        let b2 = try AppleContainerBackend(containerURL: linuxContainer, executor: e2, stateDirectory: unconfiguredContainerStateDirectory,
            loadStorage: { if missing { throw RunnerStorageError.notConfigured }; return nil }, network: BackendNetwork(relay: r2))
        try b2.create(id: linuxNetworkID, memory: .full)
        missing = true; e2.clearRequests()
        #expect(throws: RunnerStorageError.notConfigured) { try b2.destroy(linuxNetworkID) }
        #expect(!r2.isRunning && e2.requests.isEmpty)

        let r3 = BackendRelay(), deadline = DispatchTime.now() + 1
        let e3 = RecordingProcessExecutor(outcomes: linuxReadyOutcomes([.success(processResult(stdout: linuxNetworkID.value)), .success(processResult()), .success(processResult())]))
        let b3 = try AppleContainerBackend(containerURL: linuxContainer, executor: e3, stateDirectory: unconfiguredContainerStateDirectory,
            loadStorage: { nil }, network: BackendNetwork(relay: r3), maximumExecutionDeadline: { deadline })
        try b3.create(id: linuxNetworkID, memory: .full)
        r3.stopFailure = TestFailure.cleanup
        let err3 = try #require(#expect(throws: RunnerSessionError.self) { try b3.destroy(linuxNetworkID) })
        guard case let .cleanupFailed(entries) = err3 else { Issue.record("Expected network cleanup failure"); return }
        #expect(entries.map(\.step) == [.network] && e3.requests.last?.arguments == ["machine", "delete", linuxNetworkID.value] && r3.stopDeadline == deadline)
        r3.stopFailure = nil; try b3.destroy(linuxNetworkID)
        #expect(!r3.isRunning)
    }

    @Test
    func linuxRecoveryHeadlessBootFailureAndForkPreflight() throws {
        let temp = try TempDirectory(prefix: "linux-rec"), dirs = try RunnerNetworkDirectories(stateDirectory: temp.url)
        let sockDir = try dirs.create(for: linuxNetworkID); defer { try? dirs.remove(linuxNetworkID) }
        try AppleContainerBackend(containerURL: linuxContainer, executor: RecordingProcessExecutor.succeeding(1), stateDirectory: temp.url, loadStorage: { nil }).destroy(linuxNetworkID)
        #expect(!FileManager.default.fileExists(atPath: sockDir.path))

        let e1 = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: linuxNetworkID.value)), .success(processResult())])
        let b1 = try makeLinuxBackend(containerURL: linuxContainer, executor: e1)
        #expect(e1.requests.isEmpty)
        try b1.destroy(linuxNetworkID)
        #expect(e1.requests.map(\.arguments) == [["machine", "list", "--quiet"], ["machine", "delete", linuxNetworkID.value]])

        let e2 = RecordingProcessExecutor(outcomes: [.success(processResult()), .success(linuxInspection(id: linuxNetworkID)),
            .failure(TestFailure.create), .success(processResult(stdout: linuxNetworkID.value)), .success(processResult())])
        let b2 = try makeLinuxBackend(containerURL: linuxContainer, executor: e2)
        #expect(throws: TestFailure.create) { try b2.create(id: linuxNetworkID, memory: .full) }
        #expect(e2.requests.last?.arguments == ["machine", "boot", linuxNetworkID.value] && e2.requests.last?.timeout == AppleContainerBackend.creationTimeout)
        try b2.destroy(linuxNetworkID)
        #expect(!e2.requests.contains { $0.arguments.starts(with: ["machine", "run"]) })

        let e3 = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "--network-socket")), .success(processResult())])
        try AppleContainerBackend.requireNetworkSupport(containerURL: linuxContainer, executor: e3)
        #expect(e3.requests.map(\.arguments) == [["machine", "create", "--help"], ["machine", "boot", "--help"]]
            && e3.requests.allSatisfy { $0.timeout == AppleContainerBackend.preflightTimeout })
    }
}
