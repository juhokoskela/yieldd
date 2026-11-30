import Foundation
import ServiceManagement

struct RunnerMemoryStatus: Codable, Equatable, Sendable {
    let budgetBytes: UInt64
    let reservedBytes: UInt64
    let pressure: HostMemoryPressure
}

enum AgentServicePhase: String, Codable, Sendable {
    case starting, recovering, ready, stopping
}

enum AgentConnectionState: String, Codable, Sendable {
    case connecting, connected, retrying, failed
}

enum AgentWorkerPhase: String, Codable, Sendable {
    case idle, waitingForMemory, provisioning, waitingForJob, running, cleaningUp, recovering
}

enum AgentAdmissionReason: String, Codable, Equatable, Hashable, Sendable {
    case manual
    case timedPause
    case battery
    case unknownPower
    case drainingCharger
    case lowPowerMode
    case meetingMode
    case thermal
    case darkWake
    case wakeHoldDown
    case reclaiming
}

struct AgentReportedError: Codable, Equatable, Sendable {
    let message: String
    let occurredAt: Date

    init(message: String, occurredAt: Date = Date()) {
        self.message = String(message.prefix(2_048))
        self.occurredAt = occurredAt
    }
}

struct AgentRunnerInterruption: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case reclaim, sleep, operatorAbort

        init?(_ error: ConnectedExecutionError) {
            switch error {
            case .reclaimed: self = .reclaim
            case .sleepInterrupted: self = .sleep
            case .operatorAborted: self = .operatorAbort
            case .expired, .revoked: return nil
            }
        }
    }
    let runner: String
    let reason: Reason
    let occurredAt: Date
    let runURL: URL?

    var summary: String {
        let cause = switch reason {
        case .sleep: "system sleep"
        case .reclaim: "local reclaim"
        case .operatorAbort: "an operator request"
        }
        return "Stopped \(runner) for \(cause) at \(occurredAt.ISO8601Format())."
    }
}

struct AgentWorkerStatus: Codable, Equatable, Sendable {
    let id: String
    let platform: RunnerPlatform
    let slot: Int
    var phase: AgentWorkerPhase = .idle
    var connection: AgentConnectionState = .connecting
    var lastContactAt: Date?
    var runner: String?
    var repository: String?
    var jobStartedAt: Date?
    var workflowRunID: Int64?
    var reclaiming: Bool?
    var slotFault: String?
    var quotaWarning: String?
    var lastInterruption: AgentRunnerInterruption?
    var finishingForMeeting: Bool?

    var canStop: Bool {
        runner != nil && reclaiming != true && [.provisioning, .waitingForJob, .running].contains(phase)
    }

    var githubRunURL: URL? {
        guard let repository, let workflowRunID, workflowRunID > 0 else { return nil }
        return URL(string: "https://github.com/\(repository)/actions/runs/\(workflowRunID)")
    }
}

enum AgentRegistrationState: String, Codable {
    case notRegistered, enabled, requiresApproval, notFound, unknown

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .unknown
        }
    }
}

struct AgentStatusReport: Encodable {
    let version = 1
    let registration: AgentRegistrationState
    let configuration: ConnectedAgentConfiguration?
    let live: AgentControlSnapshot?
    let unavailableReason: String?
    let lastFailure: AgentReportedError?
}

struct AgentFailureStore {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("connected-agent-error.json") }

    func load() throws -> AgentReportedError? {
        guard let data = try readPrivateRunnerFile(file, maximumBytes: 32_768) else { return nil }
        return try JSONDecoder().decode(AgentReportedError.self, from: data)
    }

    func remove() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }

    func save(_ failure: AgentReportedError) throws {
        try writePrivateRunnerFile(JSONEncoder().encode(failure), to: file)
    }
}

func connectedAgentStatus(registration: AgentRegistrationState, directory: URL,
                          request: () throws -> AgentControlSnapshot = { try requestAgentControl("status", timeout: 2) }) -> AgentStatusReport {
    let store = ConnectedAgentStore(directory: directory)
    let configuration = try? store.load()
    if registration == .notRegistered, configuration == nil,
       !FileManager.default.fileExists(atPath: store.file.path) {
        return AgentStatusReport(registration: registration, configuration: nil, live: nil, unavailableReason: nil, lastFailure: nil)
    }
    do {
        return AgentStatusReport(registration: registration, configuration: configuration, live: try request(), unavailableReason: nil,
            lastFailure: try? AgentFailureStore(directory: directory).load())
    } catch {
        return AgentStatusReport(registration: registration, configuration: configuration, live: nil, unavailableReason: describeError(error),
            lastFailure: try? AgentFailureStore(directory: directory).load())
    }
}

func renderAgentStatus(_ report: AgentStatusReport) -> String {
    var lines = ["Agent registration: \(report.registration.rawValue)"]
    guard let status = report.live else {
        if report.registration == .notRegistered && report.unavailableReason == nil { return "Agent is not enrolled." }
        if let configuration = report.configuration {
            lines.append("Configured coordinator: \(configuration.server.absoluteString)")
            lines.append("Configured device: \(configuration.deviceID)")
            lines.append("Configured platforms: \(configuration.platforms.map(\.rawValue).joined(separator: ", "))")
        }
        lines.append("Live status unavailable: \(report.unavailableReason ?? "unknown error")")
        if let failure = report.lastFailure {
            lines.append("Last recorded failure (\(failure.occurredAt.formatted(.iso8601))): \(failure.message)")
        }
        return lines.joined(separator: "\n")
    }
    lines.append("Service: \(status.phase.rawValue), \(status.admissionSummary)")
    if status.meetingMode != nil { lines.append(status.meetingModeSummary) }
    if let server = status.server { lines.append("Coordinator: \(server)") }
    if let deviceID = status.deviceID { lines.append("Device: \(deviceID)") }
    lines.append("Active assignments or cleanup: \(status.activeAssignments)")
    if let memory = status.memory {
        let reservedGiB = Double(memory.reservedBytes) / 1_073_741_824
        let budgetGiB = Double(memory.budgetBytes) / 1_073_741_824
        lines.append(String(format: "Memory reservations: %.1f / %.1f GiB (%llu / %llu bytes); pressure: %@",
                            reservedGiB, budgetGiB, memory.reservedBytes, memory.budgetBytes, memory.pressure.rawValue))
    }
    if let power = status.hostPower {
        var powerSummary = "Power: \(power.source.rawValue)"
        if let percent = power.batteryPercent { powerSummary += " (\(percent)%)" }
        if power.drainingOnAC { powerSummary += ", draining on AC" }
        if power.lowPowerMode { powerSummary += ", low power mode" }
        if let thermal = status.thermalState { powerSummary += "; thermal: \(thermal.rawValue)" }
        lines.append(powerSummary)
    }
    for worker in status.workers {
        var line = "\(worker.id): \(worker.phase.rawValue), last coordinator result \(worker.connection.rawValue)"
        if let repository = worker.repository { line += ", \(repository)" }
        if let runner = worker.runner { line += ", \(runner)" }
        if let runURL = worker.githubRunURL { line += ", run \(runURL.absoluteString)" }
        if let contact = worker.lastContactAt { line += ", last contact \(contact.formatted(.iso8601))" }
        if let fault = worker.slotFault { line += ", \(fault)" }
        if let warning = worker.quotaWarning { line += ", \(warning)" }
        lines.append(line)
        if let stop = worker.lastInterruption { lines.append(stop.summary + (stop.runURL.map { " " + $0.absoluteString } ?? "")) }
    }
    if let failure = report.lastFailure {
        lines.append("Last recorded failure (\(failure.occurredAt.formatted(.iso8601))): \(failure.message)")
    }
    if let error = status.lastError { lines.append("Last error (\(error.occurredAt.formatted(.iso8601))): \(error.message)") }
    return lines.joined(separator: "\n")
}

extension AgentControlSnapshot {
    var meetingModeSummary: String {
        guard meetingMode == true else { return "Meeting Mode is off." }
        var message = "Meeting Mode is on"
        if let meetingModeCPUs { message += " (target \(meetingModeCPUs) vCPUs)" }
        if let meetingModeUntil { message += " until " + meetingModeUntil.ISO8601Format() }
        return message + "."
    }

    var admissionSummary: String {
        var reasons = (admissionReasons ?? []).compactMap { reason -> String? in
            switch reason {
            case .battery: meetingMode == true ? "Meeting Mode requires AC power" : "on battery"
            case .unknownPower: "power source unknown"
            case .darkWake: "dark wake"
            case .thermal: "thermal pressure"
            case .lowPowerMode: "Low Power Mode"
            case .wakeHoldDown: "stabilizing after wake"
            case .drainingCharger: "battery draining on AC"
            case .timedPause: pausedUntil.map { "until " + $0.formatted(date: .omitted, time: .shortened) }
            case .manual, .meetingMode, .reclaiming: nil
            }
        }
        if paused {
            if manuallyPaused == true && pausedUntil == nil && !reasons.isEmpty { reasons.insert("manual pause", at: 0) }
            if !reasons.isEmpty { return "New jobs paused (\(reasons.joined(separator: ", ")))" }
            return pausedByBattery == true ? "New jobs paused on battery" : "New jobs paused"
        }
        switch phase {
        case .ready:
            let eligible = workers.filter { meetingMode != true || $0.platform == .linux }
            if !workers.isEmpty && !eligible.contains(where: { $0.slotFault == nil }) { return "No eligible workers available" }
            if meetingMode == true { return "Meeting mode · 1 Linux (target \(meetingModeCPUs ?? 2) vCPUs)" }
            return "Accepting new jobs"
        case .starting: return "Agent starting"
        case .recovering: return "Recovering runners"
        case .stopping: return "Agent stopping"
        }
    }
}
