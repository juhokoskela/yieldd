import ArgumentParser
import Foundation

struct RunnerID: Hashable, Sendable {
    let value: String

    var isValid: Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return value.hasPrefix("yieldd-") && value.count <= 128 && value.unicodeScalars.allSatisfy(allowed.contains)
    }
}

enum RunnerGuestUser: String, Equatable, Sendable { case root, runner }
enum RunnerMemoryAllocation: String, Equatable, Sendable { case constrained, full }

enum RunnerPlatform: String, Codable, Sendable {
    case linux, macOS

    var memoryReservationBytes: UInt64 { self == .linux ? AppleContainerBackend.memoryBytes : MacOSVirtualMachineLifecycle.memoryBytes }
    var maximumSlots: Int { self == .linux ? RunnerPool.maximumSlots : 2 }
    var runnerLabel: String { self == .linux ? "yieldd" : "yieldd-macos" }
    func makeTestRunnerID() -> RunnerID { RunnerID(value: "\(runnerLabel)-test-\(UUID().uuidString.lowercased())") }
}

protocol RunnerBackend {
    var platform: RunnerPlatform { get }
    func prepare() throws
    func create(id: RunnerID, memory: RunnerMemoryAllocation) throws
    func create(id: RunnerID, memory: RunnerMemoryAllocation, recordIntent: () throws -> Void) throws
    @discardableResult func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                                 outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult
    func destroy(_ id: RunnerID) throws
    func destroy(_ id: RunnerID, guestRemoved: () -> Void) throws
    func severNetwork(_ id: RunnerID, deadline: DispatchTime)
    func applyResolvedCPUQuota(_ resolveCPUs: () -> Int?, on id: RunnerID) throws
    func gracefulStopRunner(_ id: RunnerID)
}

extension RunnerBackend {
    func prepare() throws {}
    func severNetwork(_ id: RunnerID, deadline: DispatchTime) {}
    func applyResolvedCPUQuota(_ resolveCPUs: () -> Int?, on id: RunnerID) throws {}
    func gracefulStopRunner(_ id: RunnerID) {}

    func create(id: RunnerID, memory: RunnerMemoryAllocation, recordIntent: () throws -> Void) throws {
        try prepare()
        try recordIntent()
        try create(id: id, memory: memory)
    }

    func destroy(_ id: RunnerID, guestRemoved: () -> Void) throws {
        try destroy(id)
        guestRemoved()
    }

    // Distinct signatures from the protocol requirement so omitting `exec` stays a compile error.
    @discardableResult func exec(
        _ arguments: [String], standardInput: Data? = nil, timeout: TimeInterval? = nil, on id: RunnerID
    ) throws -> ProcessResult {
        try exec(arguments, standardInput: standardInput, timeout: timeout, outputCapture: .tail(maxBytes: 64 * 1_024), as: .runner, on: id)
    }

    @discardableResult func exec(
        _ arguments: [String], timeout: TimeInterval?, outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID
    ) throws -> ProcessResult {
        try exec(arguments, standardInput: nil, timeout: timeout, outputCapture: outputCapture, as: user, on: id)
    }
}

func throwBackendCleanupFailures(_ failures: [RunnerSessionCleanupFailure]) throws {
    if failures.count == 1 && failures[0].step == .machine { throw failures[0].error }
    if !failures.isEmpty { throw RunnerSessionError.cleanupFailed(failures) }
}

enum RunnerBackendError: Error, Equatable, LocalizedError {
    case emptyCommand
    var errorDescription: String? { "Runner command must not be empty." }
}

enum RunnerSessionState: Equatable {
    case listenerStarted(RunnerID), jobStarted(RunnerID, workflowRunID: Int64? = nil), listenerExited(RunnerID, status: Int32)
    case interrupted(RunnerID, reason: ConnectedExecutionError), executionStopped(RunnerID, reason: String)
    case capacityReleased(RunnerID), cleanupCompleted(RunnerID)
}

struct RunnerSessionCleanupFailure { let step: RunnerSessionCleanupStep; let error: any Error }

enum RunnerSessionCleanupStep: String, Equatable {
    case githubRunner = "GitHub runner", machine, archiveCache = "archive cache volume", network = "network relay", leaseRecord = "lease record"
}

enum RunnerSessionError: Error, LocalizedError {
    case cleanupFailed([RunnerSessionCleanupFailure])
    case operationAndCleanupFailed(operation: any Error, cleanup: [RunnerSessionCleanupFailure])

    var errorDescription: String? {
        let describe: ([RunnerSessionCleanupFailure]) -> String = { $0.map { "\($0.step.rawValue): \(describeError($0.error))" }.joined(separator: "; ") }
        return switch self {
        case let .cleanupFailed(cleanup): "Runner cleanup failed: \(describe(cleanup))"
        case let .operationAndCleanupFailed(op, cleanup): "Runner session failed: \(describeError(op)). Cleanup also failed: \(describe(cleanup))"
        }
    }
}

enum RunnerGuestProtocol {
    static func validate(backend: any RunnerBackend, id: RunnerID, localCache: Bool = false) throws {
        let probe = ["--protocol-version"] + (localCache ? ["--local-cache"] : [])
        let version = localCache ? "3\n" : "2\n"
        for helper in ["yieldd-configure-runner", "yieldd-runner-control"] {
            let incompatible: RunnerGuestProtocolError = localCache ? .incompatibleCache(helper, backend.platform) : .incompatible(helper)
            do {
                let res = try backend.exec([helper] + probe, timeout: 5, outputCapture: .tail(maxBytes: 1024), as: .runner, on: id)
                guard res.stdoutText == version else { throw incompatible }
            } catch let error as ProcessExecutionError {
                if case let .nonZeroExit(_, r) = error, [2, 126, 127].contains(r.terminationStatus), r.stderrText.contains(helper) { throw incompatible }
                if case .timedOut = error { throw RunnerGuestProtocolError.timedOut(helper: helper, detail: describeError(error)) }
                throw error
            }
        }
    }
}

enum RunnerGuestProtocolError: Error, Equatable, LocalizedError {
    case incompatible(String), incompatibleCache(String, RunnerPlatform), timedOut(helper: String, detail: String)
    var errorDescription: String? {
        switch self {
        case let .incompatible(h): "Guest helper \(h) is missing or outdated. Update both guest scripts in the macOS template or rebuild the Linux guest image, then retry machine-test."
        case let .incompatibleCache(h, p):
            "Guest helper \(h) does not support local job caches. \(p == .linux ? "Rebuild the Linux guest image." : "Update both yieldd guest helpers and the yieldd Actions worker in the macOS template.") Run machine-test to verify the guest."
        case let .timedOut(h, d): "Checking guest helper \(h) --protocol-version timed out: \(d)"
        }
    }
}

struct RunnerMachineOptions: ParsableArguments {
    @Option(name: .long, help: "Use a prepared macOS template bundle instead of a Linux machine.") var template: String?
    mutating func validate() throws { if let template, template.isEmpty { throw ValidationError("--template must not be empty.") } }
    func makeBackend(leaseStore: RunnerLeaseStore, executor: any ProcessExecuting,
                     checkCancellation: @escaping () throws -> Void, wait: @escaping (TimeInterval) throws -> Void,
                     requireEntitlement: @escaping () throws -> Void = VirtualizationEntitlement.requireCurrentProcess) throws -> any RunnerBackend {
        if let template {
            try requireEntitlement()
            let storage = try RunnerStorage.required(in: leaseStore.directory)
            let templateURL = URL(fileURLWithPath: template)
            try storage.validateTemplateLocation(templateURL)
            return try MacOSVirtualizationBackend(stateDirectory: leaseStore.directory, templateURL: templateURL,
                cloneRootURL: storage.clonesURL, executor: executor, checkCancellation: checkCancellation, wait: wait,
                requireEntitlement: requireEntitlement)
        }
        let container = try ExecutableLocator().locate("container")
        try RunnerNetwork.requireRelay()
        try AppleContainerBackend.requireNetworkSupport(containerURL: container, executor: executor)
        return try AppleContainerBackend(containerURL: container, executor: executor, stateDirectory: leaseStore.directory,
            ownershipDescriptor: leaseStore.ownershipDescriptor, checkCancellation: checkCancellation,
            dockerReadiness: DockerReadiness(wait: wait, checkCancellation: checkCancellation))
    }
}
