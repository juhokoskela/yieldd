import ArgumentParser
import Foundation

@main
enum Entrypoint {
    @MainActor static func main() async {
        if CommandLine.arguments.count == 1, let executable = CommandLine.arguments.first,
           URL(fileURLWithPath: executable).lastPathComponent == "yieldd-menu" {
            runCompanion()
        } else {
            await Yieldd.main()
        }
    }
}

struct Yieldd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "yieldd",
        abstract: "Manage ephemeral GitHub Actions runner machines.",
        subcommands: [
            DoctorCommand.self,
            StorageCommand.self,
            RecoverCommand.self,
            MachineTestCommand.self,
            ConnectCommand.self,
            AgentCommand.self,
        ]
    )
}

struct RecoverCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "recover", abstract: "Clean up abandoned runners without starting new machines.")
    mutating func run() throws {
        let stop = try RunnerPoolStop.monitoringSignals()
        let executor = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: stop.executionDeadline)
        try withRunnerOwnership(recoveringMachineTest: true) { try $0.recoverLinuxMachineTest(executor: executor, checkCancellation: stop.check) }
        print("Recovery complete. No new machines were started.")
    }
}

struct RunnerServiceOutput: Sendable {
    let info: @Sendable (String) -> Void, warning: @Sendable (String) -> Void, error: @Sendable (String) -> Void
    static let terminal = RunnerServiceOutput(info: { print($0) }, warning: { writeToStandardError("Warning: \($0)\n") }, error: { writeToStandardError("\($0)\n") })
}

enum RunnerSlotBackend: Sendable {
    case linux(containerURL: URL), macOS(templateURL: URL), unavailable(RunnerPlatform, reason: String)
    var platform: RunnerPlatform { switch self { case .linux: .linux; case .macOS: .macOS; case let .unavailable(p, _): p } }
}

func validateRunnerServiceTemplate(_ templateURL: URL, stateDirectory: URL) throws {
    try RunnerStorage.required(in: stateDirectory).validateTemplateLocation(templateURL)
    try MacOSVirtualizationBackend.validateTemplate(at: templateURL)
}

func reportRunnerServiceState(_ state: RunnerSessionState, output: RunnerServiceOutput) {
    switch state {
    case let .listenerStarted(id): output.info("Runner listener \(id.value) started; waiting for job pickup.")
    case let .jobStarted(id, _): output.info("Runner \(id.value) reported job start.")
    case let .listenerExited(id, status): output.info("Runner listener \(id.value) exited with status \(status).")
    case let .interrupted(id, reason): output.info("Stopping runner \(id.value): \(describeError(reason))")
    case let .executionStopped(id, reason): output.warning("Stopping runner \(id.value): \(reason)")
    case let .capacityReleased(id): output.info("Machine capacity released for \(id.value).")
    case let .cleanupCompleted(id): output.info("Runner cleanup completed for \(id.value).")
    }
}

func isCancellation(_ error: any Error) -> Bool {
    if error is SignalInterruption || error is CancellationError { return true }
    if case ProcessExecutionError.cancelled = error { return true }
    if case ProcessExecutionError.executionDeadlineExceeded = error { return true }
    return false
}

func writeToStandardError(_ text: String) { FileHandle.standardError.write(Data(text.utf8)) }
