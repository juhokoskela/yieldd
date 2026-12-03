import Foundation

struct ReservedRunnerJob {
    let backend: any RunnerBackend
    let checkCancellation: () throws -> Void
    let wait: (TimeInterval) throws -> Void
    let stateChanged: (RunnerSessionState) throws -> Void
    var currentTime: () -> TimeInterval = continuousMonotonicSeconds

    func run(id: RunnerID, pickupTimeout: TimeInterval) throws {
        try checkCancellation()
        try backend.exec(["yieldd-runner-control", "start"], timeout: 30, outputCapture: .tail(maxBytes: 4096), as: .root, on: id)
        try stateChanged(.listenerStarted(id))
        var deadline = currentTime() + pickupTimeout, jobStarted = false
        while true {
            try checkCancellation()
            let remaining = deadline - currentTime()
            guard remaining > 0 else { throw RunnerAssignmentError.pickupTimedOut }
            let result = try backend.exec(["yieldd-runner-control", "status"], timeout: min(10, remaining),
                                          outputCapture: .tail(maxBytes: 4096), as: .root, on: id)
            let status = try RunnerListenerStatus.decode(result.stdout)
            if status.jobStarted && !jobStarted {
                jobStarted = true; deadline = .infinity
                try stateChanged(.jobStarted(id, workflowRunID: status.workflowRunID))
            }
            if let exitStatus = status.exitStatus {
                try stateChanged(.listenerExited(id, status: exitStatus))
                if exitStatus == 0 {
                    guard jobStarted else { throw RunnerAssignmentError.exitedWithoutJob }
                    return
                }
                let replay = try backend.exec(["yieldd-runner-control", "output"], timeout: 30,
                                              outputCapture: .tail(maxBytes: 1_024 * 1_024), as: .root, on: id)
                let output = [replay.stdoutText, replay.stderrText].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                throw RunnerAssignmentError.listenerFailed(exitStatus, output: output)
            }
            if !status.jobStarted && jobStarted { throw RunnerAssignmentError.invalidStatus }
            try wait(min(jobStarted ? 2 : 0.5, max(0, deadline - currentTime())))
        }
    }
}

private struct RunnerListenerStatus: Decodable {
    enum Phase: String, Decodable { case listening, exited }
    let phase: Phase, jobStarted: Bool, exitStatus: Int32?
    let workflowRunID: Int64?

    private enum CodingKeys: CodingKey { case phase, jobStarted, exitStatus, workflowRunID }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        phase = try fields.decode(Phase.self, forKey: .phase)
        jobStarted = try fields.decode(Bool.self, forKey: .jobStarted)
        exitStatus = try fields.decodeIfPresent(Int32.self, forKey: .exitStatus)
        // Navigation is optional. A guest report must never change the job outcome.
        let id = try? fields.decode(Int64.self, forKey: .workflowRunID)
        workflowRunID = id.flatMap { $0 > 0 ? $0 : nil }
    }

    static func decode(_ data: Data) throws -> Self {
        guard let status = try? JSONDecoder().decode(Self.self, from: data) else { throw RunnerAssignmentError.invalidStatus }
        switch status.phase {
        case .listening where status.exitStatus == nil: return status
        case .exited where status.exitStatus.map({ (0...255).contains($0) }) == true: return status
        default: throw RunnerAssignmentError.invalidStatus
        }
    }
}

enum RunnerAssignmentError: Error, Equatable, LocalizedError {
    case pickupTimedOut, invalidStatus, exitedWithoutJob, listenerFailed(Int32, output: String)

    var errorDescription: String? {
        switch self {
        case .pickupTimedOut: "Timed out waiting for the reserved job. This does not prove that the job never started."
        case .invalidStatus: "The guest returned invalid runner lifecycle status. Update the guest scripts before retrying."
        case .exitedWithoutJob: "The runner exited without reporting a job start."
        case let .listenerFailed(status, output):
            output.isEmpty ? "The runner listener exited with status \(status)."
                           : "The runner listener exited with status \(status): \(terminalSafeOutput(output))"
        }
    }
}
