import Darwin
import Foundation
import Testing
@testable import Yieldd

private let machineTestID = RunnerID(value: "yieldd-test-machine")

private func makeAdmission() -> RunnerMemoryAdmission {
    RunnerMemoryAdmission(physicalMemoryBytes: 4 * AppleContainerBackend.memoryBytes, readMemoryPressure: { .normal })
}

private func makeRunner(_ backend: any RunnerBackend, checkCancellation: @escaping () throws -> Void = {}) -> MachineTestRunner {
    MachineTestRunner(backend: backend, memoryAdmission: makeAdmission(), checkCancellation: checkCancellation)
}

@Test
func machineTestRunsChecksAndHandlesFailuresAndInterruptions() throws {
    let ok = RecordingRunnerBackend(execOutcomes: [.success(())])
    try makeRunner(ok).run(id: machineTestID)
    #expect(ok.calls == [
        .create(machineTestID, .full), .exec(machineTestID, ["yieldd-configure-runner", "--protocol-version"]),
        .exec(machineTestID, ["yieldd-runner-control", "--protocol-version"]),
        .exec(machineTestID, ["docker", "run", "--rm", "hello-world"]), .destroy(machineTestID),
    ])

    let failHello = RecordingRunnerBackend(execOutcomes: [.failure(TestFailure.helloWorld)])
    #expect(throws: TestFailure.helloWorld) { try makeRunner(failHello).run(id: machineTestID) }
    #expect(failHello.calls.last == .destroy(machineTestID) && failHello.calls.filter { $0 == .destroy(machineTestID) }.count == 1)

    let failCreate = RecordingRunnerBackend(createError: TestFailure.create)
    #expect(throws: TestFailure.create) { try makeRunner(failCreate).run(id: machineTestID) }
    #expect(failCreate.calls == [.create(machineTestID, .full), .destroy(machineTestID)])

    let failCleanup = RecordingRunnerBackend(execOutcomes: [.success(())], destroyError: TestFailure.cleanup)
    #expect(throws: TestFailure.cleanup) { try makeRunner(failCleanup).run(id: machineTestID) }

    let failBoth = RecordingRunnerBackend(createError: TestFailure.create, destroyError: TestFailure.cleanup)
    let err = try #require(#expect(throws: MachineTestError.self) { try makeRunner(failBoth).run(id: machineTestID) })
    guard case let .operationAndCleanupFailed(op, cleanup) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(op as? TestFailure == .create && cleanup as? TestFailure == .cleanup && failBoth.calls.filter { $0 == .destroy(machineTestID) }.count == 1)

    let cancelled = RecordingRunnerBackend(); var checks = 0
    #expect(throws: SignalInterruption(signal: SIGTERM)) {
        try makeRunner(cancelled) { checks += 1; if checks == 3 { throw SignalInterruption(signal: SIGTERM) } }.run(id: machineTestID)
    }
    #expect(cancelled.calls == [.create(machineTestID, .full), .destroy(machineTestID)])
}

@Test(arguments: [false, true])
func macOSMachineValidationAlwaysDestroysClone(validationFails: Bool) throws {
    let backend = RecordingRunnerBackend(platform: .macOS, execOutcomes: [validationFails ? .failure(TestFailure.helloWorld) : .success(())])
    if validationFails { #expect(throws: TestFailure.helloWorld) { try makeRunner(backend).run(id: machineTestID) } }
    else { try makeRunner(backend).run(id: machineTestID) }
    #expect(backend.calls == [
        .create(machineTestID, .full), .exec(machineTestID, ["yieldd-configure-runner", "--protocol-version"]),
        .exec(machineTestID, ["yieldd-runner-control", "--protocol-version"]),
        .exec(machineTestID, ["/bin/bash", "-s"]), .destroy(machineTestID),
    ])
}

@Test(arguments: [
    RunnerStorageError.notConfigured, .volumeUnavailable(path: "/Volumes/YielddRunners"),
    .containerRootMismatch(path: "/Volumes/YielddRunners/container"),
])
func machineTestPreflightFailurePreservesErrorAndReleasesMemory(failure: RunnerStorageError) throws {
    let executor = RecordingProcessExecutor(outcomes: []); var checks = 0
    let backend = try AppleContainerBackend(containerURL: URL(fileURLWithPath: "/test/container"), executor: executor,
        stateDirectory: unconfiguredContainerStateDirectory, loadStorage: { checks += 1; throw failure })
    let bytes = backend.platform.memoryReservationBytes
    let admission = RunnerMemoryAdmission(physicalMemoryBytes: bytes * 4 / 3, readMemoryPressure: { .normal })
    #expect(throws: failure) { try MachineTestRunner(backend: backend, memoryAdmission: admission).run(id: machineTestID) }
    #expect(checks == 1 && executor.requests.isEmpty)
    admission.release(try #require(try admission.tryAcquire(reserving: bytes)))
}

@Test(arguments: [false, true])
func interruptedLinuxMachineTestRetainsExactGuestUntilDeletion(createFailed: Bool) throws {
    let temp = try TempDirectory(prefix: "machine-test")
    let store = try RunnerLeaseStore(directory: temp.url)
    let id = RunnerPlatform.linux.makeTestRunnerID()
    let backend = RecordingRunnerBackend(createError: createFailed ? TestFailure.helloWorld : nil,
        execOutcomes: [.success(())], destroyError: TestFailure.machineCleanup)
    #expect(throws: (any Error).self) { try makeRunner(backend).run(id: id, journal: store) }
    #expect(try store.pendingMachineTest() == id)
    #expect(throws: MachineTestError.self) { try withRunnerOwnership(in: temp.url, connected: true) { _ in Issue.record("Outstanding guest bypassed") } }
    let recovery = RecordingRunnerBackend()
    try withRunnerOwnership(in: temp.url, recoveringMachineTest: true) { reopened in
        try reopened.recoverMachineTest { recovery }
        try reopened.recoverMachineTest { throw TestFailure.unexpectedBackendCall }
    }
    try #expect(recovery.calls == [.destroy(id)] && store.pendingMachineTest() == nil)
}

@Test
func machineTestRecoveryRejectsOtherMachineNames() throws {
    let temp = try TempDirectory(prefix: "machine-test-name")
    let store = try RunnerLeaseStore(directory: temp.url)
    try writePrivateRunnerFile(Data("someone-elses-machine".utf8), to: temp.child("linux-machine-test"))
    #expect(throws: RunnerLeaseError.self) { try store.recoverMachineTest { throw TestFailure.unexpectedBackendCall } }
}

@Test
func machineTestJournalAndOwnershipSurviveKilledCreator() async throws {
    let result = try await #require(processExitsWith: .signal(SIGKILL), observing: [\.standardOutputContent]) {
        let uuid = UUID()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("machine-crash-\(uuid)")
        try withRunnerOwnership(in: dir, recoveringMachineTest: true) { store in
            let backend = RecordingRunnerBackend()
            backend.onCreate = {
                try FileHandle.standardOutput.write(contentsOf: Data(uuid.uuidString.utf8))
                let script = "kill -KILL \"$PPID\"; for i in {1..200}; do if [[ -e \"$1/release\" ]]; then touch \"$1/published\"; exit 0; fi; sleep 0.05; done; exit 1"
                _ = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/bash"),
                    arguments: ["-c", script, "create", dir.path], ownershipDescriptor: store.ownershipDescriptor))
            }
            try makeRunner(backend).run(id: RunnerID(value: "yieldd-test-\(uuid.uuidString.lowercased())"), journal: store)
        }
    }
    let uuid = try #require(UUID(uuidString: String(decoding: result.standardOutputContent, as: UTF8.self)))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("machine-crash-\(uuid)")
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(throws: RunnerOwnershipError.alreadyRunning) { try withRunnerOwnership(in: dir, recoveringMachineTest: true) { _ in } }
    try Data().write(to: dir.appendingPathComponent("release"))
    let deadline = ContinuousClock.now + .seconds(5)
    while true {
        do { try withRunnerOwnership(in: dir, recoveringMachineTest: true) { _ in }; break }
        catch RunnerOwnershipError.alreadyRunning where ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
    }
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("published").path))
    let recovered = RecordingRunnerBackend()
    try withRunnerOwnership(in: dir, recoveringMachineTest: true) { store in
        try store.recoverMachineTest { recovered }
        #expect(try store.pendingMachineTest() == nil)
    }
    #expect(recovered.calls == [.destroy(RunnerID(value: "yieldd-test-\(uuid.uuidString.lowercased())"))])
}

private enum RunnerBackendCall: Equatable { case create(RunnerID, RunnerMemoryAllocation), exec(RunnerID, [String]), destroy(RunnerID) }

private final class RecordingRunnerBackend: RunnerBackend {
    let platform: RunnerPlatform
    private(set) var calls: [RunnerBackendCall] = []
    var onCreate: () throws -> Void = {}
    private let createError: (any Error)?, destroyError: (any Error)?
    private var execOutcomes: [Result<Void, any Error>]

    init(platform: RunnerPlatform = .linux, createError: (any Error)? = nil,
         execOutcomes: [Result<Void, any Error>] = [], destroyError: (any Error)? = nil) {
        self.platform = platform; self.createError = createError
        self.execOutcomes = execOutcomes; self.destroyError = destroyError
    }

    func create(id: RunnerID, memory: RunnerMemoryAllocation) throws {
        calls.append(.create(id, memory)); try onCreate(); if let createError { throw createError }
    }

    @discardableResult func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                                 outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
        calls.append(.exec(id, arguments))
        if arguments.last == "--protocol-version" { return processResult(stdout: "2\n") }
        if platform == .macOS {
            #expect(standardInput == Data(MacOSTemplateValidation.script.utf8)
                && outputCapture == .tail(maxBytes: MacOSGuestSSH.outputTailBytes) && timeout == MacOSTemplateValidation.timeout)
        } else {
            #expect(standardInput == nil && outputCapture == .tail(maxBytes: 64 * 1_024) && timeout == MachineTestRunner.helloWorldTimeout)
        }
        #expect(user == .runner)
        guard !execOutcomes.isEmpty else { throw TestFailure.unexpectedBackendCall }
        try execOutcomes.removeFirst().get()
        return processResult()
    }

    func destroy(_ id: RunnerID) throws { calls.append(.destroy(id)); if let destroyError { throw destroyError } }
}
