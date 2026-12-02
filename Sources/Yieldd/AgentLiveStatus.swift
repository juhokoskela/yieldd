import Foundation
import ServiceManagement

struct RunnerMemoryStatus: Codable, Equatable, Sendable {
    let budgetBytes: UInt64
    let reservedBytes: UInt64
    let pressure: HostMemoryPressure

    var reservedGiB: Double { Double(reservedBytes) / 1_073_741_824 }
    var budgetGiB: Double { Double(budgetBytes) / 1_073_741_824 }
}

enum AgentServicePhase: String, Codable, Sendable { case starting, recovering, ready, stopping }
enum AgentConnectionState: String, Codable, Sendable { case connecting, connected, retrying, failed }
enum AgentWorkerPhase: String, Codable, Sendable { case idle, waitingForMemory, provisioning, waitingForJob, running, cleaningUp, recovering }
enum AgentAdmissionReason: String, Codable, Equatable, Hashable, Sendable {
    case manual, timedPause, battery, unknownPower, drainingCharger, lowPowerMode, meetingMode, thermal, darkWake, wakeHoldDown, reclaiming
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
    var runURL: URL?

    var summary: String {
        let cause = switch reason { case .sleep: "system sleep"; case .reclaim: "local reclaim"; case .operatorAbort: "an operator request" }
        return "Stopped \(runner) for \(cause) at \(occurredAt.ISO8601Format())."
    }
}

struct AgentRecentRun: Codable, Equatable, Sendable {
    let repository: String
    let workflowRunID: Int64
    let finishedAt: Date
    var interruption: AgentRunnerInterruption.Reason? = nil

    var url: URL? { githubWorkflowRunURL(repository: repository, runID: workflowRunID) }
}

private func githubWorkflowRunURL(repository: String, runID: Int64) -> URL? {
    guard runID > 0 else { return nil }
    return URL(string: "https://github.com/\(repository)/actions/runs/\(runID)")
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
    var guestWorkflowRunID: Int64?
    var reclaiming: Bool?
    var slotFault: String?
    var quotaWarning: String?
    var lastInterruption: AgentRunnerInterruption?
    var finishingForMeeting: Bool?

    var canStop: Bool {
        runner != nil && reclaiming != true && [.provisioning, .waitingForJob, .running].contains(phase)
    }

    var displayedRunID: Int64? { workflowRunID ?? guestWorkflowRunID }

    var githubRunURL: URL? {
        guard let repository, let runID = displayedRunID else { return nil }
        return githubWorkflowRunURL(repository: repository, runID: runID)
    }

    mutating func clearAssignment() {
        phase = .idle; finishingForMeeting = nil; runner = nil; quotaWarning = nil
        repository = nil; jobStartedAt = nil; workflowRunID = nil; guestWorkflowRunID = nil; reclaiming = nil
    }
}

enum AgentRegistrationState: String, Codable {
    case notRegistered, enabled, requiresApproval, notFound, unknown
    init(_ status: SMAppService.Status) {
        self = switch status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .unknown
        }
    }
}

struct AgentStatusReport: Encodable, Equatable {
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

    func load() throws -> AgentReportedError? { try readPrivateJSON(AgentReportedError.self, from: file, maximumBytes: 32_768) }
    func save(_ failure: AgentReportedError) throws { try writePrivateJSON(failure, to: file) }
    func remove() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }
}

func connectedAgentStatus(registration: AgentRegistrationState, directory: URL,
                          request: () throws -> AgentControlSnapshot = { try requestAgentControl("status", timeout: 2) }) -> AgentStatusReport {
    let store = ConnectedAgentStore(directory: directory)
    let config = try? store.load()
    if registration == .notRegistered, config == nil, !FileManager.default.fileExists(atPath: store.file.path) {
        return AgentStatusReport(registration: registration, configuration: nil, live: nil, unavailableReason: nil, lastFailure: nil)
    }
    do {
        let live = try request()
        let lastFailure = try? AgentFailureStore(directory: directory).load()
        return AgentStatusReport(registration: registration, configuration: config, live: live, unavailableReason: nil, lastFailure: lastFailure)
    } catch {
        let lastFailure = try? AgentFailureStore(directory: directory).load()
        return AgentStatusReport(registration: registration, configuration: config, live: nil, unavailableReason: describeError(error), lastFailure: lastFailure)
    }
}

func renderAgentStatus(_ report: AgentStatusReport) -> String {
    var lines = ["Agent registration: \(report.registration.rawValue)"]
    guard let status = report.live else {
        if report.registration == .notRegistered && report.unavailableReason == nil { return "Agent is not enrolled." }
        if let c = report.configuration {
            lines += ["Configured coordinator: \(c.server.absoluteString)", "Configured device: \(c.deviceID)",
                      "Configured platforms: \(c.platforms.map(\.rawValue).joined(separator: ", "))"]
        }
        lines.append("Live status unavailable: \(report.unavailableReason ?? "unknown error")")
        if let f = report.lastFailure { lines.append("Last recorded failure (\(f.occurredAt.formatted(.iso8601))): \(f.message)") }
        return lines.joined(separator: "\n")
    }
    lines.append("Service: \(status.phase.rawValue), \(status.admissionSummary)")
    if status.meetingMode != nil { lines.append(status.meetingModeSummary) }
    if let server = status.server { lines.append("Coordinator: \(server)") }
    if let deviceID = status.deviceID { lines.append("Device: \(deviceID)") }
    lines.append("Active assignments or cleanup: \(status.activeAssignments)")
    if let m = status.memory {
        lines.append(String(format: "Memory reservations: %.1f / %.1f GiB (%llu / %llu bytes); pressure: %@",
                            m.reservedGiB, m.budgetGiB, m.reservedBytes, m.budgetBytes, m.pressure.rawValue))
    }
    if let p = status.hostPower {
        var s = "Power: \(p.source.rawValue)"
        if let pct = p.batteryPercent { s += " (\(pct)%)" }
        if p.drainingOnAC { s += ", draining on AC" }
        if p.lowPowerMode { s += ", low power mode" }
        if let t = status.thermalState { s += "; thermal: \(t.rawValue)" }
        lines.append(s)
    }
    for w in status.workers {
        let parts: [String?] = [
            "\(w.id): \(w.phase.rawValue)", "last coordinator result \(w.connection.rawValue)",
            w.repository, w.runner, w.githubRunURL.map { "run \($0.absoluteString)" },
            w.lastContactAt.map { "last contact \($0.formatted(.iso8601))" }, w.slotFault, w.quotaWarning,
        ]
        lines.append(parts.compactMap { $0 }.joined(separator: ", "))
        if let stop = w.lastInterruption { lines.append(stop.summary + (stop.runURL.map { " " + $0.absoluteString } ?? "")) }
    }
    if let url = status.lastRun?.url { lines.append("Last GitHub run: \(url.absoluteString)") }
    if let f = report.lastFailure { lines.append("Last recorded failure (\(f.occurredAt.formatted(.iso8601))): \(f.message)") }
    if let e = status.lastError { lines.append("Last error (\(e.occurredAt.formatted(.iso8601))): \(e.message)") }
    return lines.joined(separator: "\n")
}

extension AgentControlSnapshot {
    var meetingModeSummary: String {
        guard meetingMode == true else { return "Meeting Mode is off." }
        var msg = "Meeting Mode is on"
        if let cpus = meetingModeCPUs { msg += " (target \(cpus) vCPUs)" }
        if let until = meetingModeUntil { msg += " until " + until.ISO8601Format() }
        return msg + "."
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
            return meetingMode == true ? "Meeting mode · 1 Linux (target \(meetingModeCPUs ?? 2) vCPUs)" : "Accepting new jobs"
        case .starting: return "Agent starting"
        case .recovering: return "Recovering runners"
        case .stopping: return "Agent stopping"
        }
    }
}
