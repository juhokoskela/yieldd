import ArgumentParser
import Darwin
import Foundation

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doctor", abstract: "Check whether this Mac can run yieldd machines.")
    @OptionGroup var machine: RunnerMachineOptions

    mutating func run() throws {
        let report = Doctor(stateDirectory: try yielddApplicationSupportDirectory()).run(templateURL: machine.template.map { URL(fileURLWithPath: $0) })
        for check in report.checks { print(check.formatted) }
        try report.requireSuccess()
    }
}

struct Doctor {
    let executor: any ProcessExecuting, executableLocator: ExecutableLocator
    let supportsAppleSilicon: () -> Bool, stateDirectory: URL, loadStorage: () throws -> RunnerStorage?, relayURL: URL

    init(stateDirectory: URL, executor: any ProcessExecuting = ProcessExecutor(),
         executableLocator: ExecutableLocator = ExecutableLocator(), loadStorage: (() throws -> RunnerStorage?)? = nil,
         relayURL: URL = RunnerNetwork.bundledRelayURL, supportsAppleSilicon: @escaping () -> Bool = HostCapabilities.supportsAppleSilicon) {
        self.executor = executor; self.executableLocator = executableLocator; self.supportsAppleSilicon = supportsAppleSilicon
        self.stateDirectory = stateDirectory; self.relayURL = relayURL
        self.loadStorage = loadStorage ?? { try RunnerStorage.validated(in: stateDirectory, executor: executor) }
    }

    private func probe(_ name: String, passed: String = "available", _ body: () throws -> Void) -> DoctorCheck {
        do { try body(); return DoctorCheck(name: name, status: .passed(passed)) }
        catch { return DoctorCheck(name: name, status: .failed(describeError(error))) }
    }

    func run(templateURL: URL? = nil) -> DoctorReport {
        var checks = [DoctorCheck(name: "Apple Silicon", status: supportsAppleSilicon() ? .passed("supported") : .failed("this host does not report Apple Silicon support"))]
        checks += templateURL.map(macOSChecks) ?? containerChecks()
        checks.append(probe("network relay") { try RunnerNetwork.requireRelay(at: relayURL) })
        checks.append(probe("Runner storage", passed: "quota-backed") {
            if let storage = try loadStorage() {
                if let templateURL { try storage.validateMacOS(template: templateURL, clones: storage.clonesURL) }
                else { try storage.validateContainer(containerExecutable: executableLocator.locate("container"), executor: executor) }
            }
        })
        return DoctorReport(checks: checks)
    }

    private func macOSChecks(templateURL: URL) -> [DoctorCheck] {
        [
            probe("macOS virtualization") { try MacOSVirtualMachineLifecycle.requireSupportedHost() },
            probe("Virtualization entitlement") { try VirtualizationEntitlement.requireCurrentProcess() },
            probe("macOS template") { try validateRunnerServiceTemplate(templateURL, stateDirectory: stateDirectory) },
            probe("macOS memory capacity") { try RunnerMemoryAdmission().validateCapacity(reserving: RunnerPlatform.macOS.memoryReservationBytes) },
        ]
    }

    private func containerChecks() -> [DoctorCheck] {
        let containerURL: URL
        do { containerURL = try executableLocator.locate("container") }
        catch {
            return [
                DoctorCheck(name: "container executable", status: .failed(describeError(error))),
                DoctorCheck(name: "container system", status: .skipped("container executable is unavailable")),
                DoctorCheck(name: "container machine", status: .skipped("container executable is unavailable")),
            ]
        }
        var checks = [DoctorCheck(name: "container executable", status: .passed(containerURL.path))]
        let systemCheck = probe("container system", passed: "reachable") { try executor.run(containerURL, ["system", "status", "--format", "json"]) }
        checks.append(systemCheck)
        if case .failed = systemCheck.status {
            checks.append(DoctorCheck(name: "container machine", status: .skipped("container system is unreachable")))
            return checks
        }
        checks.append(probe("container machine") {
            try AppleContainerBackend.requireNetworkSupport(containerURL: containerURL, executor: executor)
            try executor.run(containerURL, ["machine", "list", "--quiet"])
        })
        return checks
    }
}

struct DoctorReport: Equatable {
    let checks: [DoctorCheck]
    var succeeded: Bool { !checks.contains { if case .failed = $0.status { true } else { false } } }
    func requireSuccess() throws { guard succeeded else { throw DoctorReportError.checksFailed } }
}

struct DoctorCheck: Equatable {
    let name: String, status: DoctorCheckStatus
    var formatted: String {
        switch status {
        case let .passed(d): "[pass] \(name): \(d)"
        case let .failed(d): "[fail] \(name): \(d)"
        case let .skipped(d): "[skip] \(name): \(d)"
        }
    }
}

enum DoctorCheckStatus: Equatable { case passed(String), failed(String), skipped(String) }

enum DoctorReportError: Error, Equatable, LocalizedError {
    case checksFailed
    var errorDescription: String? { "One or more doctor checks failed." }
}

private enum HostCapabilities {
    static func supportsAppleSilicon() -> Bool {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
}
