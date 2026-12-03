import ArgumentParser
import Darwin
import Foundation
import notify
import Synchronization

let agentStateChangedNotification = "dev.yieldd.agent.stateChanged"

struct AgentControlSnapshot: Codable, Equatable, Sendable {
    let version: Int
    let instanceID: UUID
    let resumeGeneration: UInt64
    let paused: Bool
    let ready: Bool
    let activeAssignments: Int
    var recordedAt: Date
    let phase: AgentServicePhase
    let server: String?
    let deviceID: String?
    let memory: RunnerMemoryStatus?
    let workers: [AgentWorkerStatus]
    let lastError: AgentReportedError?
    var pauseOnBattery: Bool? = nil
    var pausedByBattery: Bool? = nil
    var manuallyPaused: Bool? = nil
    var admissionReasons: [AgentAdmissionReason]? = nil
    var pausedUntil: Date? = nil
    var meetingMode: Bool? = nil
    var meetingModeUntil: Date? = nil
    var meetingModeCPUs: Int? = nil
    var meetingModeConfiguredCPUs: Int? = nil
    var hostPower: HostPowerStatus? = nil
    var thermalState: HostThermalState? = nil

    var drained: Bool { ready && paused && activeAssignments == 0 }

    func hasVisibleChanges(from previous: AgentControlSnapshot) -> Bool {
        var sample = self
        sample.recordedAt = previous.recordedAt
        return sample != previous
    }
}

struct AgentControlRequest: Codable, Equatable, Sendable {
    let version: Int
    let action: String
    let durationSeconds: TimeInterval?
    let enabled: Bool?
    let cpus: Int?
    let worker: String?
    let runner: String?

    init(action: String, durationSeconds: TimeInterval? = nil, enabled: Bool? = nil,
         cpus: Int? = nil, worker: String? = nil, runner: String? = nil) {
        self.version = 1
        self.action = action
        self.durationSeconds = durationSeconds
        self.enabled = enabled
        self.cpus = cpus
        self.worker = worker
        self.runner = runner
    }

    func encodedCommand() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

private struct AgentPersistedPolicy: Codable, Equatable {
    var pausedUntil: Date?
    var meetingMode: Bool = false
    var meetingModeUntil: Date?
    var meetingModeCPUs: Int?
}

struct AgentSlotControlHandler: Sendable {
    let abort: @Sendable (ConnectedExecutionError, String?) -> Bool
    let severNetwork: @Sendable (DispatchTime) -> Void
    let applyCPUQuota: @Sendable (String?, @escaping @Sendable () -> Int?) -> Void
}

/// Short-held sleep/wake coordinator shared by the login agent and foreground `connect`.
/// Never holds its lock across disk I/O, IPC, or power queries so `kIOMessageSystemWillSleep` stays <= 1.5s.
final class ConnectedSleepCoordinator: @unchecked Sendable {
    static let wakeHoldDownDuration: TimeInterval = 30
    private let lock = NSLock()
    private let currentMonotonicTime: @Sendable () -> TimeInterval
    private var sleeping = false
    private var wakeHoldDownUntil: TimeInterval?
    private var handlers: [String: AgentSlotControlHandler] = [:]
    private var onWillSleep: (@Sendable () -> Void)?
    private var onDidWake: (@Sendable () -> Void)?

    init(currentMonotonicTime: @escaping @Sendable () -> TimeInterval = continuousMonotonicSeconds) {
        self.currentMonotonicTime = currentMonotonicTime
    }

    func setStateCallbacks(onWillSleep: (@Sendable () -> Void)?, onDidWake: (@Sendable () -> Void)?) {
        lock.withLock { self.onWillSleep = onWillSleep; self.onDidWake = onDidWake }
    }

    func register(worker: String, handler: AgentSlotControlHandler) { lock.withLock { handlers[worker] = handler } }
    func unregister(worker: String) { lock.withLock { _ = handlers.removeValue(forKey: worker) } }
    func handler(for worker: String) -> AgentSlotControlHandler? { lock.withLock { handlers[worker] } }

    var wakeDeadline: TimeInterval? { lock.withLock { wakeHoldDownUntil } }

    func sleepState() -> (sleeping: Bool, wakeHoldDownUntil: TimeInterval?, clearedWakeHoldDown: Bool) {
        lock.withLock {
            if sleeping { return (true, nil, false) }
            guard let until = wakeHoldDownUntil else { return (false, nil, false) }
            if currentMonotonicTime() >= until { wakeHoldDownUntil = nil; return (false, nil, true) }
            return (false, until, false)
        }
    }

    func isPausedForWake() -> Bool {
        let s = sleepState()
        return s.sleeping || s.wakeHoldDownUntil != nil
    }

    func beginAssignment() -> Bool { !isPausedForWake() }

    func handleSystemWillSleep() {
        let (active, callback) = lock.withLock { () -> ([AgentSlotControlHandler], (@Sendable () -> Void)?) in
            sleeping = true; wakeHoldDownUntil = nil
            return (Array(handlers.values), onWillSleep)
        }
        Self.abortAndSever(active)
        callback?()
    }

    func handleSystemDidWake() {
        SystemPowerMonitor.invalidateDarkWakeCache()
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            sleeping = false
            wakeHoldDownUntil = currentMonotonicTime() + Self.wakeHoldDownDuration
            return onDidWake
        }
        callback?()
    }

    static func abortAndSever(_ handlers: [AgentSlotControlHandler]) {
        for handler in handlers { _ = handler.abort(.sleepInterrupted, nil) }
        guard !handlers.isEmpty else { return }
        let deadline = DispatchTime.now() + .milliseconds(800)
        let group = DispatchGroup()
        for handler in handlers {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { handler.severNetwork(deadline); group.leave() }
        }
        _ = group.wait(timeout: deadline)
    }
}

final class ConnectedAgentControl: @unchecked Sendable {
    static let thermalHoldDownDuration: TimeInterval = 10 * 60
    let sleepCoordinator: ConnectedSleepCoordinator

    private let lock = NSLock()
    private weak var admissionStop: RunnerPoolStop?
    private let quotaQueue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 4; q.qualityOfService = .userInitiated; return q
    }()
    private enum QuotaWrite { case scheduled, writing, repeatWrite }
    private var quotaWrites: [String: QuotaWrite] = [:]
    private let pauseFile: URL, batteryPolicyFile: URL, policyFile: URL
    private let powerStatus: @Sendable () -> HostPowerStatus
    private let thermalStateProvider: @Sendable () -> HostThermalState
    private let isDarkWakeProvider: @Sendable () -> Bool
    private let currentDate: @Sendable () -> Date
    private let currentMonotonicTime: @Sendable () -> TimeInterval
    private let synchronizePauseDirectory: @Sendable (URL) throws -> Void
    private let stateChangedNotificationName: String?

    private var pauseOnBattery: Bool, paused: Bool
    private var pauseExpiryRetryAt: TimeInterval?, pausedUntil: Date?
    private var meetingMode: Bool, meetingModeUntil: Date?, meetingModeCPUs: Int
    private var thermalHoldDownUntil: TimeInterval?, thermalCappedToTwo = false
    private let wallTimer: DispatchSourceTimer, monotonicTimer: DispatchSourceTimer
    private var scheduledWallDeadline: Date?, scheduledMonotonicDeadline: TimeInterval?

    private let instanceID = UUID(), server: String?, deviceID: String?
    private var resumeGeneration: UInt64 = 0, assignments: Set<String> = []
    private var phase: AgentServicePhase = .starting, memory: RunnerMemoryAdmission?
    private var workers: [String: AgentWorkerStatus] = [:], lastError: AgentReportedError?
    private var policyObservers: [any NSObjectProtocol] = []

    init(directory: URL, configuration: ConnectedAgentConfiguration? = nil,
         powerStatus: @escaping @Sendable () -> HostPowerStatus = AgentPowerSource.system.status,
         thermalState: @escaping @Sendable () -> HostThermalState = { HostThermalState(ProcessInfo.processInfo.thermalState) },
         isDarkWake: @escaping @Sendable () -> Bool = SystemPowerMonitor.isDarkWake,
         currentDate: @escaping @Sendable () -> Date = Date.init,
         currentMonotonicTime: @escaping @Sendable () -> TimeInterval = continuousMonotonicSeconds,
         synchronizePauseDirectory: @escaping @Sendable (URL) throws -> Void = synchronizeRunnerState,
         hardwareProfile: HostHardwareProfile = .current,
         notificationName: String? = agentStateChangedNotification) {
        let timerQueue = DispatchQueue(label: "dev.yieldd.agent.timer")
        wallTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        monotonicTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        self.currentMonotonicTime = currentMonotonicTime
        self.synchronizePauseDirectory = synchronizePauseDirectory
        sleepCoordinator = ConnectedSleepCoordinator(currentMonotonicTime: currentMonotonicTime)
        server = configuration?.server.absoluteString
        deviceID = configuration?.deviceID
        pauseFile = directory.appendingPathComponent("connected-agent.paused")
        batteryPolicyFile = directory.appendingPathComponent("connected-agent.pause-on-battery")
        policyFile = directory.appendingPathComponent("connected-agent-policy.json")
        self.powerStatus = powerStatus
        self.thermalStateProvider = thermalState
        self.isDarkWakeProvider = isDarkWake
        self.currentDate = currentDate
        self.stateChangedNotificationName = notificationName
        pauseOnBattery = Self.markerExists(batteryPolicyFile)
        paused = Self.markerExists(pauseFile)
        let persisted = try? readPrivateJSON(AgentPersistedPolicy.self, from: policyFile, maximumBytes: 8_192)
        pausedUntil = paused ? persisted?.pausedUntil : nil
        meetingMode = persisted?.meetingMode ?? false
        meetingModeUntil = persisted?.meetingModeUntil
        meetingModeCPUs = (persisted?.meetingModeCPUs ?? hardwareProfile.defaultMeetingModeCPUs) == 4 ? 4 : 2
        for timer in [wallTimer, monotonicTimer] {
            timer.setEventHandler { [weak self] in self?.reconcilePolicies(forceTimerReschedule: true) }
        }
        sleepCoordinator.setStateCallbacks(
            onWillSleep: { [weak self] in self?.notifyStateChanged() },
            onDidWake: { [weak self] in self?.reconcilePolicies(forceTimerReschedule: true, notifyAlways: true) }
        )
        if notificationName != nil {
            let names: [Notification.Name] = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange, AgentPowerSource.statusDidChange]
            policyObservers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.reconcilePolicies(notifyAlways: true)
                }
            }
        }
        lock.withLock { reschedulePolicyTimerUnlocked(force: true) }
        wallTimer.activate()
        monotonicTimer.activate()
    }

    deinit {
        wallTimer.cancel()
        monotonicTimer.cancel()
        for observer in policyObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private struct HostEnv { let power: HostPowerStatus; let thermal: HostThermalState; let darkWake: Bool }
    private func readHostEnv() -> HostEnv { HostEnv(power: powerStatus(), thermal: thermalStateProvider(), darkWake: isDarkWakeProvider()) }

    private var meetingTargetUnlocked: Int {
        meetingMode && thermalCappedToTwo ? min(meetingModeCPUs, 2) : meetingModeCPUs
    }

    var snapshot: AgentControlSnapshot {
        withHostPolicyLock { env, sync, changed in snapshotUnlocked(env: env, syncQuotas: &sync, stateChanged: &changed) }
    }

    var isPaused: Bool {
        withHostPolicyLock { env, sync, changed in
            isPausedUnlocked(now: currentDate(), env: env, syncQuotas: &sync, stateChanged: &changed)
        }
    }

    var effectiveLinuxCPUs: Int {
        let thermal = thermalStateProvider()
        return withPolicyLock { sync, changed in
            let now = currentDate()
            if expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &sync) { changed = true }
            guard meetingMode else { return AppleContainerBackend.virtualCPUs }
            if updateThermalGuardUnlocked(thermal: thermal, syncQuotas: &sync) { changed = true }
            return meetingTargetUnlocked
        }
    }

    func resolveLinuxCPUs(worker: String, expectedRunner: String?) -> Int? {
        lock.withLock {
            guard assignments.contains(worker) else { return nil }
            if let expectedRunner, workers[worker]?.runner != expectedRunner { return nil }
            return meetingMode ? meetingTargetUnlocked : AppleContainerBackend.virtualCPUs
        }
    }

    func reconcilePolicies(forceTimerReschedule: Bool = false, notifyAlways: Bool = false) {
        let thermal = thermalStateProvider()
        withPolicyLock { sync, changed in
            let expired = expireTimersUnlocked(now: currentDate(), thermal: thermal, syncQuotas: &sync)
            let thermalChanged = updateThermalGuardUnlocked(thermal: thermal, syncQuotas: &sync)
            reschedulePolicyTimerUnlocked(force: forceTimerReschedule)
            changed = notifyAlways || expired || thermalChanged
        }
    }

    func starting() { lock.withLock { if phase != .stopping { phase = .starting } }; notifyStateChanged() }
    func markReady() { lock.withLock { if phase != .stopping { phase = .ready } }; notifyStateChanged() }
    func stopping() { lock.withLock { phase = .stopping }; notifyStateChanged() }

    func configure(workers slots: [ConnectedWorker], memory: RunnerMemoryAdmission, stop: RunnerPoolStop? = nil) {
        lock.withLock {
            admissionStop = stop
            self.memory = memory
            precondition(assignments.isEmpty)
            workers = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, AgentWorkerStatus(id: $0.id, platform: $0.backend.platform, slot: $0.slot)) })
        }
        notifyStateChanged()
    }

    func recovering(_ leases: [ConnectedLease]) {
        lock.withLock {
            if phase != .stopping { phase = .recovering }
            for lease in leases {
                let offer = lease.offer, id = offer.runnerPlatform.connectedWorkerID(slot: offer.slot)
                workers[id] = AgentWorkerStatus(id: id, platform: offer.runnerPlatform, slot: offer.slot,
                    phase: .recovering, runner: offer.runner, repository: offer.repository)
                assignments.insert(id)
            }
        }
        notifyStateChanged()
    }

    func update(worker: String, phase: AgentWorkerPhase) {
        let changed = lock.withLock {
            guard workers[worker] != nil, workers[worker]?.phase != phase else { return false }
            workers[worker]?.phase = phase
            return true
        }
        if changed { notifyStateChanged() }
    }

    func recordSlotFault(_ message: String, worker: String) {
        lock.withLock { workers[worker]?.slotFault = String(message.prefix(2_048)) }
        notifyStateChanged()
    }

    func recordQuotaWarning(_ message: String?, worker: String, runner: String) {
        let changed = lock.withLock {
            guard workers[worker]?.runner == runner else { return false }
            let warning = message.map { String($0.prefix(2_048)) }
            guard workers[worker]?.quotaWarning != warning else { return false }
            workers[worker]?.quotaWarning = warning
            return true
        }
        if changed { notifyStateChanged() }
    }

    func recordWorkflowRun(worker: String, runID: Int64) {
        guard runID > 0 else { return }
        let changed = lock.withLock {
            guard workers[worker]?.workflowRunID != runID else { return false }
            workers[worker]?.workflowRunID = runID
            return true
        }
        if changed { notifyStateChanged() }
    }

    func connection(worker: String, state: AgentConnectionState, error: String?) {
        let changed = lock.withLock { () -> Bool in
            let stateChanged = workers[worker]?.connection != state
            workers[worker]?.connection = state
            if state == .connected { workers[worker]?.lastContactAt = currentDate() }
            guard let error else { return stateChanged }
            let reported = AgentReportedError(message: error, occurredAt: currentDate())
            let errorChanged = lastError?.message != reported.message
            lastError = reported
            return stateChanged || errorChanged
        }
        if changed { notifyStateChanged() }
    }

    func recordError(_ message: String) {
        lock.withLock { lastError = AgentReportedError(message: message, occurredAt: currentDate()) }
        notifyStateChanged()
    }

    func session(worker: String, state: RunnerSessionState) {
        switch state {
        case .listenerStarted: update(worker: worker, phase: .waitingForJob)
        case .jobStarted:
            lock.withLock { workers[worker]?.phase = .running; workers[worker]?.jobStartedAt = currentDate() }
            notifyStateChanged()
        case let .interrupted(id, reason):
            lock.withLock {
                guard workers[worker]?.runner == id.value, let interruption = AgentRunnerInterruption.Reason(reason) else { return }
                let runURL = workers[worker]?.githubRunURL
                workers[worker]?.lastInterruption = AgentRunnerInterruption(
                    runner: id.value, reason: interruption, occurredAt: currentDate(), runURL: runURL)
                workers[worker]?.phase = .cleaningUp
            }
            notifyStateChanged()
        case .listenerExited, .capacityReleased: update(worker: worker, phase: .cleaningUp)
        case let .executionStopped(_, reason):
            lock.withLock { lastError = AgentReportedError(message: reason, occurredAt: currentDate()); workers[worker]?.phase = .cleaningUp }
            notifyStateChanged()
        case .cleanupCompleted: break
        }
    }

    func canPoll(platform: RunnerPlatform) -> Bool {
        withHostPolicyLock { env, sync, changed in
            !isPausedUnlocked(now: currentDate(), env: env, syncQuotas: &sync, stateChanged: &changed) && admitsUnlocked(platform)
        }
    }

    private func admitsUnlocked(_ platform: RunnerPlatform) -> Bool {
        !meetingMode || (platform == .linux && assignments.isEmpty)
    }

    func beginAssignment(worker: String, offer: ConnectedOffer) -> Bool {
        withHostPolicyLock { env, sync, changed in
            guard phase == .ready,
                  !isPausedUnlocked(now: currentDate(), env: env, syncQuotas: &sync, stateChanged: &changed),
                  admitsUnlocked(offer.runnerPlatform) else { return false }
            precondition(!assignments.contains(worker))
            assignments.insert(worker)
            workers[worker]?.phase = .provisioning
            workers[worker]?.runner = offer.runner
            workers[worker]?.repository = offer.repository
            changed = true
            return true
        }
    }

    func finishAssignment(worker: String) {
        lock.withLock {
            assignments.remove(worker)
            workers[worker]?.clearAssignment()
        }
        notifyAdmissionChanged()
    }

    func request(_ command: String) throws -> AgentControlSnapshot {
        let parsed: AgentControlRequest
        if command.first == "{" {
            guard let data = command.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(AgentControlRequest.self, from: data),
                  decoded.version == 1 else { throw AgentControlError.invalidRequest }
            parsed = decoded
        } else {
            parsed = AgentControlRequest(action: command)
        }
        var abortActions: [@Sendable () -> Void] = []
        return try withHostPolicyLock(afterUnlock: { for action in abortActions { action() } }) { env, syncQuotas, stateChanged in
            let now = currentDate()
            if expireTimersUnlocked(now: now, thermal: env.thermal, syncQuotas: &syncQuotas) { stateChanged = true }
            let origPaused = paused, origUntil = pausedUntil, origGeneration = resumeGeneration, origBattery = pauseOnBattery
            defer {
                reschedulePolicyTimerUnlocked()
                if paused != origPaused || pausedUntil != origUntil || resumeGeneration != origGeneration || pauseOnBattery != origBattery {
                    stateChanged = true
                }
            }

            switch parsed.action {
            case "pause":
                try setManualPauseUnlocked(enabled: true, until: parsed.durationSeconds.map { now.addingTimeInterval(max(0.05, $0)) })
            case "resume":
                try setManualPauseUnlocked(enabled: false, until: nil)
            case "pause-on-battery", "allow-on-battery":
                let enabled = parsed.action == "pause-on-battery"
                if enabled != pauseOnBattery {
                    if enabled { try Self.createMarker(batteryPolicyFile) }
                    else if Darwin.unlink(batteryPolicyFile.path) != 0, errno != ENOENT { throw lastPOSIXError() }
                    pauseOnBattery = enabled
                }
                try synchronizeRunnerState(batteryPolicyFile.deletingLastPathComponent())
            case "reclaim":
                let until = parsed.durationSeconds.map { now.addingTimeInterval(max(0.05, $0)) } ?? (paused ? pausedUntil : nil)
                try setManualPauseUnlocked(enabled: true, until: until) {
                    if !assignments.isEmpty { stateChanged = true }
                    for id in assignments {
                        workers[id]?.reclaiming = true
                        let runner = workers[id]?.runner
                        if let handler = sleepCoordinator.handler(for: id) { abortActions.append { _ = handler.abort(.reclaimed, runner) } }
                    }
                }
            case "abort-job":
                guard let worker = parsed.worker, let runner = parsed.runner, !runner.isEmpty else { throw AgentControlError.invalidRequest }
                guard assignments.contains(worker), workers[worker]?.runner == runner, workers[worker]?.canStop == true else {
                    throw AgentControlError.rejected("That job is no longer running on \(worker).")
                }
                workers[worker]?.reclaiming = true
                if let handler = sleepCoordinator.handler(for: worker) { abortActions.append { _ = handler.abort(.operatorAborted, runner) } }
            case "meeting-mode":
                try applyMeetingModeUnlocked(parsed, now: now, thermal: env.thermal, syncQuotas: &syncQuotas, stateChanged: &stateChanged)
            case "status": break
            default: throw AgentControlError.invalidRequest
            }
            if parsed.action != "status" { stateChanged = true }
            return snapshotUnlocked(env: env, syncQuotas: &syncQuotas, stateChanged: &stateChanged)
        }
    }

    private func applyMeetingModeUnlocked(_ parsed: AgentControlRequest, now: Date, thermal: HostThermalState,
                                          syncQuotas: inout Bool, stateChanged: inout Bool) throws {
        guard parsed.enabled != nil || parsed.cpus != nil else { throw AgentControlError.invalidRequest }
        let nextCPUs = parsed.cpus ?? meetingModeCPUs
        guard nextCPUs == 2 || nextCPUs == 4 else { throw AgentControlError.invalidRequest }
        let wasMeeting = meetingMode
        let nextEnabled = parsed.enabled ?? meetingMode
        let nextUntil: Date? = if let req = parsed.enabled {
            req ? (parsed.durationSeconds.map { now.addingTimeInterval(max(0.05, $0)) } ?? (meetingMode ? meetingModeUntil : nil)) : nil
        } else { meetingModeUntil }
        var nextThermalCap = (wasMeeting && nextEnabled) ? thermalCappedToTwo : false
        var nextThermalHold = (wasMeeting && nextEnabled) ? thermalHoldDownUntil : nil
        if nextEnabled && (thermal.isSevere || thermal == .fair) {
            nextThermalCap = true
            nextThermalHold = currentMonotonicTime() + Self.thermalHoldDownDuration
        }
        let nextPolicy = AgentPersistedPolicy(pausedUntil: pausedUntil, meetingMode: nextEnabled, meetingModeUntil: nextUntil, meetingModeCPUs: nextCPUs)
        try savePolicyUnlocked(nextPolicy) {
            if nextEnabled != wasMeeting {
                for id in assignments { workers[id]?.finishingForMeeting = nextEnabled ? true : nil }
            }
            meetingMode = nextEnabled
            meetingModeUntil = nextUntil
            meetingModeCPUs = nextCPUs
            thermalCappedToTwo = nextThermalCap
            thermalHoldDownUntil = nextThermalHold
            if wasMeeting || nextEnabled { syncQuotas = true }
            stateChanged = true
        }
    }

    private func withHostPolicyLock<T>(afterUnlock: () -> Void = {}, _ body: (HostEnv, inout Bool, inout Bool) throws -> T) rethrows -> T {
        let env = readHostEnv()
        return try withPolicyLock(afterUnlock: afterUnlock) { try body(env, &$0, &$1) }
    }

    private func withPolicyLock<T>(afterUnlock: () -> Void = {}, _ body: (inout Bool, inout Bool) throws -> T) rethrows -> T {
        var syncQuotas = false, stateChanged = false
        defer {
            // Latch pending aborts immediately after unlock, before waking workers or syncing quotas.
            afterUnlock()
            if syncQuotas { syncLinuxQuotas() }
            if stateChanged { notifyAdmissionChanged() }
        }
        return try lock.withLock { try body(&syncQuotas, &stateChanged) }
    }

    private func syncLinuxQuotas() {
        let targets = lock.withLock {
            workers.compactMap { id, status -> (String, String, AgentSlotControlHandler)? in
                guard status.platform == .linux, let runner = status.runner, assignments.contains(id),
                      let handler = sleepCoordinator.handler(for: id) else { return nil }
                if let write = quotaWrites[runner] {
                    if write == .writing { quotaWrites[runner] = .repeatWrite }
                    return nil
                }
                quotaWrites[runner] = .scheduled
                return (id, runner, handler)
            }
        }
        for (worker, runner, handler) in targets {
            quotaQueue.addOperation { [weak self] in
                guard let self else { return }
                repeat {
                    self.lock.withLock { self.quotaWrites[runner] = .writing }
                    handler.applyCPUQuota(runner) { self.resolveLinuxCPUs(worker: worker, expectedRunner: runner) }
                } while self.lock.withLock({
                    if self.quotaWrites[runner] == .repeatWrite { return true }
                    self.quotaWrites.removeValue(forKey: runner)
                    return false
                })
            }
        }
    }

    private func reschedulePolicyTimerUnlocked(force: Bool = false) {
        let wallDeadline = [pauseExpiryRetryAt == nil ? pausedUntil : nil, meetingModeUntil].compactMap { $0 }.min()
        if force || wallDeadline != scheduledWallDeadline {
            scheduledWallDeadline = wallDeadline
            let target = wallDeadline.map { DispatchWallTime.now() + max(0.01, $0.timeIntervalSince(currentDate())) }
            wallTimer.schedule(wallDeadline: target ?? .distantFuture, leeway: .milliseconds(50))
        }

        let deadline = [pauseExpiryRetryAt, sleepCoordinator.wakeDeadline, thermalHoldDownUntil].compactMap { $0 }.min()
        if !force, deadline == scheduledMonotonicDeadline { return }
        // An earlier timer can recheck frequent, small extensions of the thermal hold-down.
        if !force, let deadline, let scheduledMonotonicDeadline, deadline > scheduledMonotonicDeadline,
           deadline - scheduledMonotonicDeadline < 15 { return }
        scheduledMonotonicDeadline = deadline
        let target = deadline.map { DispatchTime.now() + max(0.01, $0 - currentMonotonicTime()) }
        monotonicTimer.schedule(deadline: target ?? .distantFuture, leeway: .milliseconds(50))
    }

    private func setManualPauseUnlocked(enabled: Bool, until: Date?, onCommit: () -> Void = {}) throws {
        if enabled {
            var committed = false
            func commit() {
                guard !committed else { return }
                if paused && pausedUntil == nil && until != nil { resumeGeneration += 1 }
                paused = true
                pausedUntil = until
                pauseExpiryRetryAt = nil
                committed = true
                onCommit()
            }
            if until != nil || FileManager.default.fileExists(atPath: policyFile.path) {
                let nextPolicy = AgentPersistedPolicy(pausedUntil: until, meetingMode: meetingMode, meetingModeUntil: meetingModeUntil, meetingModeCPUs: meetingModeCPUs)
                try savePolicyUnlocked(nextPolicy) {
                    // A published policy changes an existing pause even when the directory sync fails.
                    var info = stat()
                    if paused, Darwin.lstat(pauseFile.path, &info) == 0 { commit() }
                }
            }
            // A failed resume sync can leave the marker absent while admission is still paused.
            let createdMarker = try Self.createMarker(pauseFile)
            if createdMarker || !committed {
                commit()
                try synchronizePauseDirectory(pauseFile.deletingLastPathComponent())
            }
        } else {
            if paused {
                guard Darwin.unlink(pauseFile.path) == 0 || errno == ENOENT else { throw lastPOSIXError() }
                try synchronizePauseDirectory(pauseFile.deletingLastPathComponent())
                resumeGeneration += 1
            }
            let hadDeadline = pausedUntil != nil
            paused = false
            pausedUntil = nil
            pauseExpiryRetryAt = nil
            if hadDeadline {
                do { try savePolicyUnlocked() }
                catch { lastError = AgentReportedError(message: describeError(error), occurredAt: currentDate()) }
            }
        }
    }

    @discardableResult
    private func expireTimersUnlocked(now: Date, thermal: HostThermalState, syncQuotas: inout Bool) -> Bool {
        var changed = false
        let monotonicNow = currentMonotonicTime()
        let pauseExpired = pauseExpiryRetryAt.map { monotonicNow >= $0 } ?? pausedUntil.map { now >= $0 } ?? false
        if pauseExpired {
            do { try setManualPauseUnlocked(enabled: false, until: nil) }
            catch {
                pauseExpiryRetryAt = currentMonotonicTime() + 5
                lastError = AgentReportedError(message: "Could not finish timed pause: " + describeError(error), occurredAt: now)
            }
            changed = true
        }
        if let until = meetingModeUntil, now >= until {
            meetingMode = false; meetingModeUntil = nil; thermalCappedToTwo = false; thermalHoldDownUntil = nil
            for id in assignments { workers[id]?.finishingForMeeting = nil }
            try? savePolicyUnlocked()
            syncQuotas = true; changed = true
        }
        if sleepCoordinator.sleepState().clearedWakeHoldDown { changed = true }
        if let until = thermalHoldDownUntil, monotonicNow >= until { thermalHoldDownUntil = nil; changed = true }
        if thermalHoldDownUntil == nil && thermalCappedToTwo && (!meetingMode || thermal == .nominal) {
            thermalCappedToTwo = false
            if meetingMode && meetingModeCPUs > 2 { syncQuotas = true }
            changed = true
        }
        if changed { reschedulePolicyTimerUnlocked() }
        return changed
    }

    @discardableResult
    private func updateThermalGuardUnlocked(thermal: HostThermalState, syncQuotas: inout Bool) -> Bool {
        let wasCapped = thermalCappedToTwo
        if meetingMode && (thermal.isSevere || thermal == .fair) {
            thermalHoldDownUntil = currentMonotonicTime() + Self.thermalHoldDownDuration
            thermalCappedToTwo = true
            reschedulePolicyTimerUnlocked()
        }
        guard !wasCapped && thermalCappedToTwo else { return false }
        syncQuotas = true
        return true
    }

    private func admissionReasonsUnlocked(now: Date, env: HostEnv, syncQuotas: inout Bool, stateChanged: inout Bool) -> [AgentAdmissionReason] {
        if expireTimersUnlocked(now: now, thermal: env.thermal, syncQuotas: &syncQuotas) { stateChanged = true }
        if updateThermalGuardUnlocked(thermal: env.thermal, syncQuotas: &syncQuotas) { stateChanged = true }
        let sleepState = sleepCoordinator.sleepState()
        var reasons: [AgentAdmissionReason] = []
        if paused { reasons.append(pausedUntil != nil ? .timedPause : .manual) }
        if (pauseOnBattery || meetingMode) && env.power.source == .battery { reasons.append(.battery) }
        if meetingMode && env.power.source == .unknown { reasons.append(.unknownPower) }
        if (pauseOnBattery || meetingMode) && env.power.drainingOnAC { reasons.append(.drainingCharger) }
        if env.power.lowPowerMode { reasons.append(.lowPowerMode) }
        if env.darkWake { reasons.append(.darkWake) }
        if sleepState.sleeping || sleepState.wakeHoldDownUntil != nil { reasons.append(.wakeHoldDown) }
        if env.thermal.isSevere { reasons.append(.thermal) }
        if workers.values.contains(where: { $0.reclaiming == true }) { reasons.append(.reclaiming) }
        return reasons
    }

    private func isPausedUnlocked(now: Date, env: HostEnv, syncQuotas: inout Bool, stateChanged: inout Bool) -> Bool {
        admissionReasonsUnlocked(now: now, env: env, syncQuotas: &syncQuotas, stateChanged: &stateChanged).contains { $0 != .reclaiming }
    }

    private func savePolicyUnlocked(_ policy: AgentPersistedPolicy? = nil, onRenamed: () -> Void = {}) throws {
        let value = policy ?? AgentPersistedPolicy(pausedUntil: pausedUntil, meetingMode: meetingMode, meetingModeUntil: meetingModeUntil, meetingModeCPUs: meetingModeCPUs)
        try writePrivateJSON(value, to: policyFile, synchronizeDirectory: { directory in
            onRenamed()
            try synchronizePauseDirectory(directory)
        })
    }

    private static func markerExists(_ file: URL) -> Bool {
        var info = stat(); return Darwin.lstat(file.path, &info) == 0 || errno != ENOENT
    }

    @discardableResult
    private static func createMarker(_ file: URL) throws -> Bool {
        let fd = Darwin.open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 || errno == EEXIST else { throw lastPOSIXError() }
        if fd >= 0 { _ = Darwin.close(fd) }
        return fd >= 0
    }

    private func notifyAdmissionChanged() { lock.withLock { admissionStop }?.wake(); notifyStateChanged() }
    private func notifyStateChanged() { if let name = stateChangedNotificationName { _ = notify_post(name) } }

    private func snapshotUnlocked(env: HostEnv, syncQuotas: inout Bool, stateChanged: inout Bool) -> AgentControlSnapshot {
        let now = currentDate()
        let reasons = admissionReasonsUnlocked(now: now, env: env, syncQuotas: &syncQuotas, stateChanged: &stateChanged)
        return AgentControlSnapshot(
            version: 1, instanceID: instanceID, resumeGeneration: resumeGeneration,
            paused: reasons.contains { $0 != .reclaiming }, ready: phase == .ready, activeAssignments: assignments.count,
            recordedAt: now, phase: phase, server: server, deviceID: deviceID, memory: memory?.status,
            workers: workers.values.sorted { $0.id < $1.id }, lastError: lastError,
            pauseOnBattery: pauseOnBattery, pausedByBattery: (pauseOnBattery || meetingMode) && env.power.source == .battery,
            manuallyPaused: paused, admissionReasons: meetingMode ? reasons + [.meetingMode] : reasons,
            pausedUntil: pausedUntil, meetingMode: meetingMode, meetingModeUntil: meetingModeUntil,
            meetingModeCPUs: meetingTargetUnlocked, meetingModeConfiguredCPUs: meetingModeCPUs,
            hostPower: env.power, thermalState: env.thermal
        )
    }
}

@objc protocol AgentControlProtocol {
    func request(_ command: String, reply: @escaping @Sendable (Data?, String?) -> Void)
}

private let agentControlService = "dev.yieldd.agent.control"

final class AgentControlEndpoint: NSObject, AgentControlProtocol, NSXPCListenerDelegate {
    private let control: ConnectedAgentControl
    private let listener: NSXPCListener

    init(control: ConnectedAgentControl, listener: NSXPCListener = NSXPCListener(machServiceName: agentControlService)) {
        self.control = control; self.listener = listener; super.init(); listener.delegate = self
    }

    func start() { listener.resume() }
    func stop() { listener.invalidate() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: AgentControlProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func request(_ command: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        do { reply(try JSONEncoder().encode(control.request(command)), nil) }
        catch { reply(nil, describeError(error)) }
    }
}

func requestAgentControl(_ command: String, connection: NSXPCConnection = NSXPCConnection(machServiceName: agentControlService), timeout: TimeInterval = 10) throws -> AgentControlSnapshot {
    precondition(timeout.isFinite && timeout > 0)
    connection.remoteObjectInterface = NSXPCInterface(with: AgentControlProtocol.self)
    let result = Mutex<Result<Data, AgentControlError>?>(nil)
    let completed = DispatchSemaphore(value: 0)
    let finish: @Sendable (Result<Data, AgentControlError>) -> Void = { value in
        result.withLock { guard $0 == nil else { return }; $0 = value; completed.signal() }
    }
    connection.interruptionHandler = { finish(.failure(.unavailable)) }
    connection.invalidationHandler = { finish(.failure(.unavailable)) }
    connection.resume()
    defer { connection.invalidate() }
    guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in finish(.failure(.unavailable)) }) as? AgentControlProtocol else {
        throw AgentControlError.unavailable
    }
    proxy.request(command) { data, error in
        if let error { finish(.failure(.rejected(error))) }
        else if let data { finish(.success(data)) }
        else { finish(.failure(.invalidResponse)) }
    }
    guard completed.wait(timeout: .now() + timeout) == .success else { throw AgentControlError.unavailable }
    guard let value = result.withLock({ $0 }) else { throw AgentControlError.invalidResponse }
    let snapshot = try JSONDecoder().decode(AgentControlSnapshot.self, from: value.get())
    guard snapshot.version == 1 else { throw AgentControlError.invalidResponse }
    return snapshot
}

func validateMinutesRange(_ minutes: Int?, message: String = "--minutes must be between 1 and 10080 (7 days).") throws {
    if let minutes, !(1...10_080).contains(minutes) { throw ValidationError(message) }
}

struct AgentPauseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pause", abstract: "Stop accepting connected assignments; let active work finish.")
    @Option(name: .long, help: "Automatically resume after this many minutes.") var minutes: Int?

    mutating func validate() throws { try validateMinutesRange(minutes) }
    mutating func run() throws {
        try requireInstalledConnectedAgent()
        let cmd = try minutes.map { try AgentControlRequest(action: "pause", durationSeconds: TimeInterval($0) * 60).encodedCommand() } ?? "pause"
        let snapshot = try requestAgentControl(cmd)
        print("Paused. \(snapshot.activeAssignments) assignment(s) still active or cleaning up.")
    }
}

struct AgentReclaimCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reclaim", abstract: "Pause new jobs and immediately stop all running local runners to reclaim Mac compute.")
    @Option(name: .long, help: "Automatically resume accepting jobs after this many minutes.") var minutes: Int?

    mutating func validate() throws { try validateMinutesRange(minutes) }
    mutating func run() throws {
        try requireInstalledConnectedAgent()
        let snapshot = try requestAgentControl(try AgentControlRequest(action: "reclaim", durationSeconds: minutes.map { TimeInterval($0) * 60 }).encodedCommand())
        if let until = snapshot.pausedUntil { print("Manual pause ends at \(until.formatted()).") }
        print("Reclaiming compute and paused new jobs. \(snapshot.activeAssignments) assignment(s) stopping.")
    }
}

struct AgentResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume", abstract: "Resume accepting connected assignments.")
    mutating func run() throws {
        try requireInstalledConnectedAgent()
        print(try requestAgentControl("resume").admissionSummary)
    }
}

struct AgentDrainCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "drain", abstract: "Pause and wait until connected assignments and cleanup finish.")
    mutating func run() throws {
        try requireInstalledConnectedAgent()
        print("Draining. The agent will remain paused until resumed.")
        try waitForAgentDrain(request: { try requestAgentControl($0) }, wait: { Thread.sleep(forTimeInterval: 1) })
        print("Drained. No connected assignments or cleanup remain.")
    }
}

func requireInstalledConnectedAgent(in directory: URL? = nil) throws {
    let dir = try directory ?? yielddApplicationSupportDirectory()
    guard try ConnectedAgentStore(directory: dir).load() != nil else { throw AgentControlError.notInstalled }
}

func waitForAgentDrain(request: (String) throws -> AgentControlSnapshot, wait: () throws -> Void) throws {
    let initial = try request("pause")
    var snapshot = initial
    while true {
        guard snapshot.manuallyPaused ?? snapshot.paused, snapshot.pausedUntil == nil,
              snapshot.instanceID == initial.instanceID, snapshot.resumeGeneration == initial.resumeGeneration else {
            throw AgentControlError.drainInterrupted
        }
        if snapshot.drained { return }
        try wait()
        snapshot = try request("status")
    }
}

enum AgentControlError: Error, LocalizedError {
    case invalidRequest, invalidResponse, unavailable, drainInterrupted, notInstalled
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: "Pause, resume, drain, and reclaim require an installed connected agent."
        case .drainInterrupted: "Drain interrupted because the agent restarted or the indefinite pause changed."
        case .invalidRequest: "Unknown connected agent control request."
        case .invalidResponse: "The connected agent returned an unsupported control response."
        case .unavailable: "The connected agent is unavailable. Check its login-item registration and agent logs."
        case let .rejected(reason): reason
        }
    }
}
