import ArgumentParser
import Foundation

struct MachineTestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "machine-test", abstract: "Validate a temporary Linux machine or macOS template clone.")
    @OptionGroup var machine: RunnerMachineOptions

    mutating func run() throws {
        try withRunnerOwnership(recoveringMachineTest: true) { leaseStore in
            let signals = try SignalMonitor()
            let executor = ProcessExecutor(checkCancellation: signals.check)
            let backend = try machine.makeBackend(leaseStore: leaseStore, executor: executor, checkCancellation: signals.check, wait: signals.wait)
            if backend.platform == .macOS {
                try leaseStore.recoverLinuxMachineTest(executor: executor, checkCancellation: signals.check)
            } else {
                try leaseStore.recoverMachineTest { backend }
            }
            try MachineTestRunner(backend: backend, memoryAdmission: RunnerMemoryAdmission(), checkCancellation: signals.check,
                                  waitingForMemory: { print("Machine test is waiting for available host memory.") })
                .run(id: backend.platform.makeTestRunnerID(), journal: backend.platform == .linux ? leaseStore : nil,
                     localCache: try loadJobCachePolicy(in: leaseStore.directory) != nil)
            print("Machine test passed.")
        }
    }
}

struct MachineTestRunner {
    static let helloWorldTimeout: TimeInterval = 2 * 60
    let backend: any RunnerBackend
    private let memoryAdmission: RunnerMemoryAdmission, checkCancellation: () throws -> Void, waitingForMemory: () -> Void

    init(backend: any RunnerBackend, memoryAdmission: RunnerMemoryAdmission,
         checkCancellation: @escaping () throws -> Void = {}, waitingForMemory: @escaping () -> Void = {}) {
        self.backend = backend; self.memoryAdmission = memoryAdmission
        self.checkCancellation = checkCancellation; self.waitingForMemory = waitingForMemory
    }

    func run(id: RunnerID, journal: RunnerLeaseStore? = nil, localCache: Bool = false) throws {
        let reservation = try memoryAdmission.acquire(reserving: backend.platform.memoryReservationBytes,
                                                      checkCancellation: checkCancellation, onBlocked: waitingForMemory)
        var machineMayExist = false
        let operation = Result<Void, any Error> {
            try checkCancellation()
            try backend.create(id: id, memory: reservation.allocation) { try journal?.recordMachineTest(id); machineMayExist = true }
            try checkCancellation()
            try RunnerGuestProtocol.validate(backend: backend, id: id, localCache: localCache)
            if backend.platform == .linux {
                try backend.exec(["docker", "run", "--rm", "hello-world"], timeout: Self.helloWorldTimeout, on: id)
            } else {
                try MacOSTemplateValidation.run(backend: backend, id: id)
            }
        }
        let cleanup: Result<Void, any Error> = machineMayExist
            ? Result { try backend.destroy(id); try journal?.clearMachineTest() } : .success(())
        if case .success = cleanup { memoryAdmission.release(reservation) }
        switch (operation, cleanup) {
        case (.success, .success): return
        case let (.failure(op), .success): throw op
        case let (.success, .failure(cl)): throw cl
        case let (.failure(op), .failure(cl)): throw MachineTestError.operationAndCleanupFailed(operation: op, cleanup: cl)
        }
    }
}

extension RunnerLeaseStore {
    private var machineTestFile: URL { directory.appendingPathComponent("linux-machine-test") }

    func recordMachineTest(_ id: RunnerID) throws { try writePrivateRunnerFile(Data(id.value.utf8), to: machineTestFile) }

    func pendingMachineTest() throws -> RunnerID? {
        guard let data = try readPrivateRunnerFile(machineTestFile, maximumBytes: 128) else { return nil }
        let name = String(decoding: data, as: UTF8.self), prefix = "yieldd-test-"
        guard name.hasPrefix(prefix), isLowercaseUUID(String(name.dropFirst(prefix.count))) else {
            throw RunnerLeaseError.invalidRunnerID(path: machineTestFile.path)
        }
        return RunnerID(value: name)
    }

    func recoverMachineTest(makeBackend: () throws -> any RunnerBackend) throws {
        guard let id = try pendingMachineTest() else { return }
        try makeBackend().destroy(id)
        try clearMachineTest()
    }

    func recoverLinuxMachineTest(executor: ProcessExecutor, checkCancellation: () throws -> Void) throws {
        try recoverMachineTest {
            try AppleContainerBackend(containerURL: try ExecutableLocator().locate("container"), executor: executor, stateDirectory: directory)
        }
        try removeUnleasedRunnerFiles(in: directory, ownershipDescriptor: ownershipDescriptor, executor: executor, checkCancellation: checkCancellation)
    }

    func clearMachineTest() throws {
        try FileManager.default.removeItem(at: machineTestFile)
        try synchronizeRunnerState(directory)
    }
}

enum MachineTestError: Error, LocalizedError {
    case recoveryRequired
    case operationAndCleanupFailed(operation: any Error, cleanup: any Error)

    var errorDescription: String? {
        switch self {
        case .recoveryRequired: "A Linux machine test needs cleanup. Run yieldd recover before changing storage or starting runners."
        case let .operationAndCleanupFailed(op, cl): "Machine test failed: \(describeError(op)). Cleanup also failed: \(describeError(cl))"
        }
    }
}
