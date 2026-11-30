import ArgumentParser
import Darwin
import Foundation
import OSLog

private let agentLogger = Logger(subsystem: "dev.yieldd", category: "agent")

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Manage the installed local agent.",
        subcommands: [
            AgentInstallCommand.self,
            AgentStatusCommand.self,
            AgentPauseCommand.self,
            AgentReclaimCommand.self,
            AgentResumeCommand.self,
            AgentMeetingModeCommand.self,
            AgentAbortJobCommand.self,
            AgentBatteryCommand.self,
            AgentDrainCommand.self,
            AgentUninstallCommand.self,
            AgentRunCommand.self,
        ]
    )
}

struct AgentStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show local agent registration, configuration, and active runners."
    )

    @Flag(name: .long, help: "Print a versioned JSON report for the connected agent.")
    var json = false

    mutating func run() throws {
        let report = try connectedAgentStatus(registration: AgentRegistrationState(localAgentService().status()),
                                              directory: yielddApplicationSupportDirectory())
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } else {
            print(renderAgentStatus(report))
        }
    }
}

struct AgentUninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Disable the local agent and remove its configuration."
    )

    mutating func run() async throws {
        let service = try localAgentService()
        if service.status() == .notFound {
            writeToStandardError(
                "Warning: macOS could not resolve the local agent registration; attempting cleanup anyway.\n"
            )
        }

        let store = try ConnectedAgentStore(directory: yielddApplicationSupportDirectory())
        try await uninstallConnectedAgent(store: store, credentials: .keychain, service: service) { configuration, token in
            try recoverConnectedAgent(configuration: configuration, token: token, directory: store.directory,
                stop: RunnerPoolStop.monitoringSignals())
        }
        print("Agent unregistered and configuration removed.")
    }
}

struct AgentRunCommand: ParsableCommand {
    static let shutdownTimeout: TimeInterval = 50

    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the configured local agent.",
        shouldDisplay: false
    )

    mutating func run() throws {
        defer { agentLogger.notice("Stopping yieldd.") }
        var stateDirectory: URL?
        do {
            let store = try ConnectedAgentStore(directory: yielddApplicationSupportDirectory())
            stateDirectory = store.directory
            guard let connected = try store.load() else { throw AgentError.connectedConfigurationRequired }
            let control = ConnectedAgentControl(directory: store.directory, configuration: connected)
            let stop = try RunnerPoolStop.monitoringSignals(shutdownTimeout: Self.shutdownTimeout, onStop: control.stopping)
            let endpoint = AgentControlEndpoint(control: control)
            endpoint.start()
            defer { endpoint.stop() }
            try runConnectedService(server: connected.server, deviceID: connected.deviceID,
                loadToken: {
                    try prepareConnectedAgentKeychain()
                    return try ConnectedAgentCredentials.keychain.load(connected.credentialAccount)
                },
                platforms: connected.platforms, template: connected.template, stop: stop, stateDirectory: store.directory,
                resolveContainer: connected.resolveContainer, output: .agentLog, control: control)
        } catch where isCancellation(error) {
            return
        } catch {
            if let stateDirectory, FileManager.default.fileExists(atPath: ConnectedAgentStore(directory: stateDirectory).file.path) {
                // Diagnostic history is best effort and never changes recovery obligations.
                try? AgentFailureStore(directory: stateDirectory).save(AgentReportedError(message: describeError(error)))
            }
            agentLogger.error("Local agent failed: \(describeError(error), privacy: .public)")
            throw error
        }
    }
}

extension RunnerServiceOutput {
    static let agentLog = RunnerServiceOutput(
        info: { agentLogger.notice("\($0, privacy: .public)") },
        warning: { agentLogger.warning("\($0, privacy: .public)") },
        error: { agentLogger.error("\($0, privacy: .public)") }
    )
}

struct AgentMeetingModeCommand: ParsableCommand {
    enum Mode: String, ExpressibleByArgument { case on, off }
    static let configuration = CommandConfiguration(commandName: "meeting-mode", abstract: "Set Meeting Mode on this Mac.")
    @Argument(help: "Turn Meeting Mode on or off.") var mode: Mode
    @Option(help: "End Meeting Mode after this many minutes.") var minutes: Int?
    @Option(help: "Linux CPU target (2 or 4 vCPUs).") var cpus: Int?

    func validate() throws {
        if let minutes, mode != .on || !(1...10_080).contains(minutes) {
            throw ValidationError("Use --minutes with on and choose 1 to 10080 minutes.")
        }
        if let cpus, cpus != 2 && cpus != 4 { throw ValidationError("Choose 2 or 4 vCPUs.") }
    }

    func run() throws {
        try requireInstalledConnectedAgent()
        let request = AgentControlRequest(action: "meeting-mode", durationSeconds: minutes.map { Double($0) * 60 },
                                         enabled: mode == .on, cpus: cpus)
        print(try requestAgentControl(request.encodedCommand()).meetingModeSummary)
    }
}

struct AgentAbortJobCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "abort-job", abstract: "Stop the named runner on one worker.")
    @Argument(help: "Worker ID from agent status.") var worker: String
    @Argument(help: "Full runner name from the same status row.") var runner: String

    func run() throws {
        try requireInstalledConnectedAgent()
        let request = AgentControlRequest(action: "abort-job", worker: worker, runner: runner)
        _ = try requestAgentControl(request.encodedCommand())
        print("Stop requested for \(runner) on \(worker).")
    }
}

struct AgentBatteryCommand: ParsableCommand {
    enum Policy: String, ExpressibleByArgument { case pause, allow }
    static let configuration = CommandConfiguration(commandName: "battery", abstract: "Set whether new jobs may start on battery power.")
    @Argument(help: "Pause admissions on battery, or allow them subject to other host policies.") var policy: Policy

    func run() throws {
        try requireInstalledConnectedAgent()
        let state = try requestAgentControl(policy == .pause ? "pause-on-battery" : "allow-on-battery")
        print(state.pauseOnBattery == true ? "New jobs pause on battery." : "New jobs are allowed on battery.")
    }
}
