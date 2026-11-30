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
    let recordedAt: Date
    let phase: AgentServicePhase
    let server: String?
    let deviceID: String?
    let memory: RunnerMemoryStatus?
    let workers: [AgentWorkerStatus]
    let lastError: AgentReportedError?

    let pauseOnBattery: Bool?
    let pausedByBattery: Bool?
    let manuallyPaused: Bool?

    let admissionReasons: [AgentAdmissionReason]?
    let pausedUntil: Date?
    let meetingMode: Bool?
    let meetingModeUntil: Date?
    let meetingModeCPUs: Int?
    let meetingModeConfiguredCPUs: Int?
    let hostPower: HostPowerStatus?
    let thermalState: HostThermalState?

    var drained: Bool { ready && paused && activeAssignments == 0 }

    init(
        version: Int,
        instanceID: UUID,
        resumeGeneration: UInt64,
        paused: Bool,
        ready: Bool,
        activeAssignments: Int,
        recordedAt: Date,
        phase: AgentServicePhase,
        server: String?,
        deviceID: String?,
        memory: RunnerMemoryStatus?,
        workers: [AgentWorkerStatus],
        lastError: AgentReportedError?,
        pauseOnBattery: Bool? = nil,
        pausedByBattery: Bool? = nil,
        manuallyPaused: Bool? = nil,
        admissionReasons: [AgentAdmissionReason]? = nil,
        pausedUntil: Date? = nil,
        meetingMode: Bool? = nil,
        meetingModeUntil: Date? = nil,
        meetingModeCPUs: Int? = nil,
        meetingModeConfiguredCPUs: Int? = nil,
        hostPower: HostPowerStatus? = nil,
        thermalState: HostThermalState? = nil
    ) {
        self.version = version
        self.instanceID = instanceID
        self.resumeGeneration = resumeGeneration
        self.paused = paused
        self.ready = ready
        self.activeAssignments = activeAssignments
        self.recordedAt = recordedAt
        self.phase = phase
        self.server = server
        self.deviceID = deviceID
        self.memory = memory
        self.workers = workers
        self.lastError = lastError
        self.pauseOnBattery = pauseOnBattery
        self.pausedByBattery = pausedByBattery
        self.manuallyPaused = manuallyPaused
        self.admissionReasons = admissionReasons
        self.pausedUntil = pausedUntil
        self.meetingMode = meetingMode
        self.meetingModeUntil = meetingModeUntil
        self.meetingModeCPUs = meetingModeCPUs
        self.meetingModeConfiguredCPUs = meetingModeConfiguredCPUs
        self.hostPower = hostPower
        self.thermalState = thermalState
    }

    func hasVisibleChanges(from previous: AgentControlSnapshot) -> Bool {
        version != previous.version
            || instanceID != previous.instanceID
            || resumeGeneration != previous.resumeGeneration
            || paused != previous.paused
            || ready != previous.ready
            || activeAssignments != previous.activeAssignments
            || phase != previous.phase
            || server != previous.server
            || deviceID != previous.deviceID
            || memory != previous.memory
            || workers != previous.workers
            || lastError != previous.lastError
            || pauseOnBattery != previous.pauseOnBattery
            || pausedByBattery != previous.pausedByBattery
            || manuallyPaused != previous.manuallyPaused
            || admissionReasons != previous.admissionReasons
            || pausedUntil != previous.pausedUntil
            || meetingMode != previous.meetingMode
            || meetingModeUntil != previous.meetingModeUntil
            || meetingModeCPUs != previous.meetingModeCPUs
            || meetingModeConfiguredCPUs != previous.meetingModeConfiguredCPUs
            || hostPower != previous.hostPower
            || thermalState != previous.thermalState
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

/// Shared sleep/wake coordination used by both the installed agent control and foreground `yieldd connect`.
/// Owns its own short-held lock (never held across disk I/O, IPC, or power queries) so
/// `kIOMessageSystemWillSleep` can latch aborts and sever relays without waiting on policy/disk locks.
final class ConnectedSleepCoordinator: @unchecked Sendable {
    static let wakeHoldDownDuration: TimeInterval = 30
    private let lock = NSLock()
    private let currentDate: @Sendable () -> Date
    private var sleeping = false
    private var wakeHoldDownUntil: Date?
    private var handlers: [String: AgentSlotControlHandler] = [:]
    private var onWillSleepStateChanged: (@Sendable () -> Void)?
    private var onDidWakeStateChanged: (@Sendable () -> Void)?

    init(currentDate: @escaping @Sendable () -> Date = Date.init) {
        self.currentDate = currentDate
    }

    func setStateCallbacks(onWillSleep: (@Sendable () -> Void)?, onDidWake: (@Sendable () -> Void)?) {
        lock.withLock {
            onWillSleepStateChanged = onWillSleep
            onDidWakeStateChanged = onDidWake
        }
    }

    func register(worker: String, handler: AgentSlotControlHandler) {
        lock.withLock { handlers[worker] = handler }
    }

    func unregister(worker: String) {
        lock.withLock { _ = handlers.removeValue(forKey: worker) }
    }

    func handler(for worker: String) -> AgentSlotControlHandler? {
        lock.withLock { handlers[worker] }
    }

    func sleepState(now: Date) -> (sleeping: Bool, wakeHoldDownUntil: Date?, clearedWakeHoldDown: Bool) {
        lock.withLock {
            if sleeping { return (true, nil, false) }
            guard let until = wakeHoldDownUntil else { return (false, nil, false) }
            if now >= until {
                wakeHoldDownUntil = nil
                return (false, nil, true)
            }
            return (false, until, false)
        }
    }

    func isPausedForWake() -> Bool {
        let state = sleepState(now: currentDate())
        return state.sleeping || state.wakeHoldDownUntil != nil
    }

    func beginAssignment() -> Bool {
        !isPausedForWake()
    }

    /// Invoked inside `kIOMessageSystemWillSleep` (strictly <= 1.5s budget before `IOAllowPowerChange`).
    func handleSystemWillSleep() {
        let (activeHandlers, callback): ([AgentSlotControlHandler], (@Sendable () -> Void)?) = lock.withLock {
            sleeping = true
            wakeHoldDownUntil = nil
            return (Array(handlers.values), onWillSleepStateChanged)
        }
        Self.abortAndSever(activeHandlers)
        callback?()
    }

    /// Invoked on `kIOMessageSystemHasPoweredOn` to enforce flap damping before new admissions.
    func handleSystemDidWake() {
        SystemPowerMonitor.invalidateDarkWakeCache()
        let callback: (@Sendable () -> Void)? = lock.withLock {
            sleeping = false
            wakeHoldDownUntil = currentDate().addingTimeInterval(Self.wakeHoldDownDuration)
            return onDidWakeStateChanged
        }
        callback?()
    }

    static func abortAndSever(_ handlers: [AgentSlotControlHandler]) {
        // Latch sleep interruption on every slot synchronously first so no guest can
        // pass an authorization check after wake.
        for handler in handlers {
            _ = handler.abort(.sleepInterrupted, nil)
        }
        // Sever all active relays concurrently under a single shared deadline so
        // multiple active slots remain bounded within the sleep-callback budget.
        guard !handlers.isEmpty else { return }
        let sharedDeadline = DispatchTime.now() + .milliseconds(800)
        let group = DispatchGroup()
        for handler in handlers {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                handler.severNetwork(sharedDeadline)
                group.leave()
            }
        }
        _ = group.wait(timeout: sharedDeadline)
    }
}

// The lock serializes admission with pause/meeting/reclaim and owns the assignment set.
final class ConnectedAgentControl: @unchecked Sendable {
    static let wakeHoldDownDuration: TimeInterval = ConnectedSleepCoordinator.wakeHoldDownDuration
    static let thermalHoldDownDuration: TimeInterval = 10 * 60

    let sleepCoordinator: ConnectedSleepCoordinator

    private let lock = NSLock()
    private let quotaQueue = DispatchQueue(label: "dev.yieldd.agent.quota", qos: .userInitiated)
    private let policyTimerQueue = DispatchQueue(label: "dev.yieldd.agent.timer")
    private let pauseFile: URL
    private let batteryPolicyFile: URL
    private let policyFile: URL
    private let powerStatus: @Sendable () -> HostPowerStatus
    private let thermalStateProvider: @Sendable () -> HostThermalState
    private let isDarkWakeProvider: @Sendable () -> Bool
    private let currentDate: @Sendable () -> Date
    private let hardwareProfile: HostHardwareProfile
    private let stateChangedNotificationName: String?

    private var pauseOnBattery: Bool
    private var paused: Bool
    private var pauseExpiryRetryAt: Date?
    private var pausedUntil: Date?
    private var meetingMode: Bool
    private var meetingModeUntil: Date?
    private var meetingModeCPUs: Int
    private var thermalHoldDownUntil: Date?
    private var thermalCappedToTwo = false
    private var policyTimer: DispatchSourceTimer?
    private var scheduledTimerDeadline: Date?

    private let instanceID = UUID()
    private var resumeGeneration: UInt64 = 0
    private var assignments: Set<String> = []
    private var phase: AgentServicePhase = .starting
    private let server: String?
    private let deviceID: String?
    private var memory: RunnerMemoryAdmission?
    private var workers: [String: AgentWorkerStatus] = [:]
    private var lastError: AgentReportedError?
    private var policyObservers: [any NSObjectProtocol] = []

    convenience init(directory: URL, configuration: ConnectedAgentConfiguration? = nil,
                     usingBattery: @escaping @Sendable () -> Bool) {
        self.init(
            directory: directory,
            configuration: configuration,
            powerStatus: {
                HostPowerStatus(source: usingBattery() ? .battery : .ac, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false)
            },
            thermalState: { .nominal },
            isDarkWake: { false },
            notificationName: nil
        )
    }

    init(directory: URL, configuration: ConnectedAgentConfiguration? = nil,
         powerStatus: @escaping @Sendable () -> HostPowerStatus = AgentPowerSource.system.status,
         thermalState: @escaping @Sendable () -> HostThermalState = { HostThermalState(ProcessInfo.processInfo.thermalState) },
         isDarkWake: @escaping @Sendable () -> Bool = SystemPowerMonitor.isDarkWake,
         currentDate: @escaping @Sendable () -> Date = Date.init,
         hardwareProfile: HostHardwareProfile = .current,
         notificationName: String? = agentStateChangedNotification) {
        sleepCoordinator = ConnectedSleepCoordinator(currentDate: currentDate)
        server = configuration?.server.absoluteString
        deviceID = configuration?.deviceID
        pauseFile = directory.appendingPathComponent("connected-agent.paused")
        batteryPolicyFile = directory.appendingPathComponent("connected-agent.pause-on-battery")
        policyFile = directory.appendingPathComponent("connected-agent-policy.json")
        self.powerStatus = powerStatus
        self.thermalStateProvider = thermalState
        self.isDarkWakeProvider = isDarkWake
        self.currentDate = currentDate
        self.hardwareProfile = hardwareProfile
        self.stateChangedNotificationName = notificationName
        var info = stat()
        pauseOnBattery = Darwin.lstat(batteryPolicyFile.path, &info) == 0 || errno != ENOENT
        paused = Darwin.lstat(pauseFile.path, &info) == 0 || errno != ENOENT
        let persisted = Self.loadPolicy(at: policyFile)
        pausedUntil = paused ? persisted?.pausedUntil : nil
        meetingMode = persisted?.meetingMode ?? false
        meetingModeUntil = persisted?.meetingModeUntil
        let configuredCPUs = persisted?.meetingModeCPUs ?? hardwareProfile.defaultMeetingModeCPUs
        meetingModeCPUs = configuredCPUs == 4 ? 4 : 2
        sleepCoordinator.setStateCallbacks(
            onWillSleep: { [weak self] in
                self?.notifyStateChanged()
            },
            onDidWake: { [weak self] in
                self?.reconcilePolicies(forceTimerReschedule: true, notifyAlways: true)
            }
        )
        if notificationName != nil {
            for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange, AgentPowerSource.statusDidChange] {
                policyObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.reconcilePolicies(notifyAlways: true)
                })
            }
        }
        lock.withLock {
            reschedulePolicyTimerUnlocked(now: currentDate(), force: true)
        }
    }

    deinit {
        policyTimer?.cancel()
        for observer in policyObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var snapshot: AgentControlSnapshot {
        let power = powerStatus()
        let thermal = thermalStateProvider()
        let darkWake = isDarkWakeProvider()
        return withPolicyLock { syncQuotas, stateChanged in
            snapshotUnlocked(power: power, thermal: thermal, darkWake: darkWake,
                             syncQuotas: &syncQuotas, stateChanged: &stateChanged)
        }
    }

    var isPaused: Bool {
        let power = powerStatus()
        let thermal = thermalStateProvider()
        let darkWake = isDarkWakeProvider()
        return withPolicyLock { syncQuotas, stateChanged in
            isPausedUnlocked(
                now: currentDate(),
                power: power,
                thermal: thermal,
                darkWake: darkWake,
                syncQuotas: &syncQuotas,
                stateChanged: &stateChanged
            )
        }
    }

    var effectiveLinuxCPUs: Int {
        let thermal = thermalStateProvider()
        return withPolicyLock { syncQuotas, stateChanged in
            let now = currentDate()
            if expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas) {
                stateChanged = true
            }
            guard meetingMode else { return AppleContainerBackend.virtualCPUs }
            if updateThermalGuardUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas) {
                stateChanged = true
            }
            return thermalCappedToTwo ? min(meetingModeCPUs, 2) : meetingModeCPUs
        }
    }

    /// Resolves the authoritative target vCPU count for an active Linux worker.
    /// Intended to be called from inside the backend's serialized quota lock so
    /// concurrent startup and live policy transitions never write stale values out of order.
    func resolveLinuxCPUs(worker: String, expectedRunner: String?) -> Int? {
        lock.withLock {
            guard assignments.contains(worker) else { return nil }
            if let expectedRunner, workers[worker]?.runner != expectedRunner { return nil }
            if !meetingMode { return AppleContainerBackend.virtualCPUs }
            return thermalCappedToTwo ? min(meetingModeCPUs, 2) : meetingModeCPUs
        }
    }

    /// Re-evaluates timed pauses, Meeting Mode expiry, and thermal state transitions,
    /// pushing any required CPU quota adjustments to active Linux runners.
    func reconcilePolicies(forceTimerReschedule: Bool = false, notifyAlways: Bool = false) {
        let thermal = thermalStateProvider()
        withPolicyLock { syncQuotas, stateChanged in
            let now = currentDate()
            let expired = expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas)
            let thermalChanged = updateThermalGuardUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas)
            reschedulePolicyTimerUnlocked(now: now, force: forceTimerReschedule)
            stateChanged = notifyAlways || expired || thermalChanged
        }
    }

    func starting() {
        lock.withLock { if phase != .stopping { phase = .starting } }
        notifyStateChanged()
    }

    func markReady() {
        lock.withLock {
            guard phase != .stopping else { return }
            phase = .ready
        }
        notifyStateChanged()
    }

    func configure(workers slots: [ConnectedWorker], memory: RunnerMemoryAdmission) {
        lock.withLock {
            self.memory = memory
            precondition(assignments.isEmpty)
            workers = Dictionary(uniqueKeysWithValues: slots.map { worker in
                let id = worker.id
                return (id, AgentWorkerStatus(id: id, platform: worker.backend.platform, slot: worker.slot))
            })
        }
        notifyStateChanged()
    }

    func registerSlotHandler(worker: String, handler: AgentSlotControlHandler) {
        sleepCoordinator.register(worker: worker, handler: handler)
    }

    func unregisterSlotHandler(worker: String) {
        sleepCoordinator.unregister(worker: worker)
    }

    func recovering(_ leases: [ConnectedLease]) {
        lock.withLock {
            if phase != .stopping { phase = .recovering }
            for lease in leases {
                let offer = lease.offer
                let id = offer.runnerPlatform.connectedWorkerID(slot: offer.slot)
                workers[id] = AgentWorkerStatus(id: id, platform: offer.runnerPlatform, slot: offer.slot,
                    phase: .recovering, runner: offer.runner, repository: offer.repository)
                assignments.insert(id)
            }
        }
        notifyStateChanged()
    }

    func update(worker: String, phase: AgentWorkerPhase) {
        let changed = lock.withLock { () -> Bool in
            guard workers[worker] != nil, workers[worker]?.phase != phase else { return false }
            workers[worker]?.phase = phase
            return true
        }
        if changed { notifyStateChanged() }
    }

    func assign(worker: String, offer: ConnectedOffer) {
        lock.withLock {
            workers[worker]?.phase = .provisioning
            workers[worker]?.runner = offer.runner
            workers[worker]?.repository = offer.repository
            workers[worker]?.jobStartedAt = nil
            workers[worker]?.workflowRunID = nil
            workers[worker]?.reclaiming = nil
        }
        notifyStateChanged()
    }

    func recordSlotFault(_ message: String, worker: String) {
        lock.withLock { workers[worker]?.slotFault = String(message.prefix(2048)) }
        notifyStateChanged()
    }

    func recordQuotaWarning(_ message: String?, worker: String, runner: String) {
        let changed = lock.withLock {
            guard workers[worker]?.runner == runner else { return false }
            let warning = message.map { String($0.prefix(2048)) }
            guard workers[worker]?.quotaWarning != warning else { return false }
            workers[worker]?.quotaWarning = warning
            return true
        }
        if changed { notifyStateChanged() }
    }

    func recordWorkflowRun(worker: String, runID: Int64) {
        guard runID > 0 else { return }
        let changed = lock.withLock { () -> Bool in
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
            var errorChanged = false
            if let error {
                let bounded = String(error.prefix(2_048))
                errorChanged = lastError?.message != bounded
                lastError = AgentReportedError(message: bounded, occurredAt: currentDate())
            }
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
            lock.withLock {
                workers[worker]?.phase = .running
                workers[worker]?.jobStartedAt = currentDate()
            }
            notifyStateChanged()
        case let .interrupted(id, reason):
            lock.withLock {
                guard workers[worker]?.runner == id.value else { return }
                let url = workers[worker]?.githubRunURL
                workers[worker]?.lastInterruption = AgentRunnerInterruption(runner: id.value,
                    reason: reason == .operatorAborted ? .operatorAbort : (reason == .sleepInterrupted ? .sleep : .reclaim), occurredAt: currentDate(), runURL: url)
                workers[worker]?.phase = .cleaningUp
            }
            notifyStateChanged()
        case .listenerExited, .capacityReleased: update(worker: worker, phase: .cleaningUp)
        case let .executionStopped(_, reason):
            lock.withLock {
                lastError = AgentReportedError(message: reason, occurredAt: currentDate())
                workers[worker]?.phase = .cleaningUp
            }
            notifyStateChanged()
        case .cleanupCompleted: break
        }
    }

    func stopping() {
        lock.withLock { phase = .stopping }
        notifyStateChanged()
    }

    /// Invoked inside `kIOMessageSystemWillSleep` (strictly <= 1.5s budget before `IOAllowPowerChange`).
    func handleSystemWillSleep() {
        sleepCoordinator.handleSystemWillSleep()
    }

    /// Invoked on `kIOMessageSystemHasPoweredOn` to enforce flap damping before new admissions.
    func handleSystemDidWake() {
        sleepCoordinator.handleSystemDidWake()
    }

    func canPoll(platform: RunnerPlatform) -> Bool {
        let power = powerStatus()
        let thermal = thermalStateProvider()
        let darkWake = isDarkWakeProvider()
        return withPolicyLock { syncQuotas, stateChanged in
            let now = currentDate()
            guard !isPausedUnlocked(now: now, power: power, thermal: thermal, darkWake: darkWake,
                                    syncQuotas: &syncQuotas, stateChanged: &stateChanged) else {
                return false
            }
            if meetingMode {
                if platform == .macOS { return false }
                if assignments.count >= 1 { return false }
            }
            return true
        }
    }

    func beginAssignment(worker: String, platform: RunnerPlatform? = nil, offer: ConnectedOffer? = nil) -> Bool {
        let resolvedPlatform = platform ?? (worker.hasPrefix("macOS-") ? .macOS : .linux)
        let power = powerStatus()
        let thermal = thermalStateProvider()
        let darkWake = isDarkWakeProvider()
        return withPolicyLock { syncQuotas, stateChanged in
            let now = currentDate()
            guard phase == .ready, !isPausedUnlocked(now: now, power: power, thermal: thermal, darkWake: darkWake,
                                                     syncQuotas: &syncQuotas, stateChanged: &stateChanged) else {
                return false
            }
            if meetingMode {
                // Meeting mode atomically caps total active slots across both platforms to 1 Linux guest.
                guard resolvedPlatform == .linux, assignments.isEmpty else { return false }
            }
            precondition(!assignments.contains(worker))
            assignments.insert(worker)
            if let offer {
                workers[worker]?.phase = .provisioning
                workers[worker]?.runner = offer.runner
                workers[worker]?.repository = offer.repository
                workers[worker]?.jobStartedAt = nil
                workers[worker]?.workflowRunID = nil
                workers[worker]?.reclaiming = nil
            }
            stateChanged = true
            return true
        }
    }

    func finishAssignment(worker: String) {
        lock.withLock {
            assignments.remove(worker)
            workers[worker]?.phase = .idle
            workers[worker]?.finishingForMeeting = nil
            workers[worker]?.runner = nil
            workers[worker]?.quotaWarning = nil
            workers[worker]?.repository = nil
            workers[worker]?.jobStartedAt = nil
            workers[worker]?.workflowRunID = nil
            workers[worker]?.reclaiming = nil
        }
        notifyStateChanged()
    }

    func request(_ command: String) throws -> AgentControlSnapshot {
        let parsed: AgentControlRequest
        if command.first == "{" {
            guard let data = command.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(AgentControlRequest.self, from: data),
                  decoded.version == 1 else {
                throw AgentControlError.invalidRequest
            }
            parsed = decoded
        } else {
            parsed = AgentControlRequest(action: command)
        }
        let power = powerStatus()
        let thermal = thermalStateProvider()
        let darkWake = isDarkWakeProvider()
        var abortActions: [@Sendable () -> Void] = []
        var syncQuotas = false
        var stateChanged = false
        defer {
            // Latch fast in-memory aborts synchronously before returning the control reply,
            // and always flush any timer-expiry quota restores/notifications even if the command threw.
            for action in abortActions { action() }
            if syncQuotas { syncLinuxQuotas() }
            if stateChanged { notifyStateChanged() }
        }
        return try lock.withLock { () throws -> AgentControlSnapshot in
            let now = currentDate()
            if expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas) {
                stateChanged = true
            }
            switch parsed.action {
            case "pause":
                try setManualPauseUnlocked(enabled: true, until: parsed.durationSeconds.map { now.addingTimeInterval(max(0.05, $0)) })
            case "resume":
                try setManualPauseUnlocked(enabled: false, until: nil)
            case "pause-on-battery", "allow-on-battery":
                let enabled = parsed.action == "pause-on-battery"
                if enabled != pauseOnBattery {
                    if enabled {
                        try Self.createMarker(batteryPolicyFile)
                    } else if Darwin.unlink(batteryPolicyFile.path) != 0, errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    // A new controller can already see this change even if the following sync fails.
                    pauseOnBattery = enabled
                }
                // Also confirm durability on retries after an agent restart.
                try synchronizeRunnerState(batteryPolicyFile.deletingLastPathComponent())
            case "reclaim":
                let until = parsed.durationSeconds.map { now.addingTimeInterval(max(0.05, $0)) } ?? pausedUntil
                try setManualPauseUnlocked(enabled: true, until: until)
                for id in assignments {
                    workers[id]?.reclaiming = true
                    let runner = workers[id]?.runner
                    if let handler = sleepCoordinator.handler(for: id) {
                        abortActions.append { _ = handler.abort(.reclaimed, runner) }
                    }
                }
            case "abort-job":
                guard let worker = parsed.worker, let runner = parsed.runner, !runner.isEmpty else {
                    throw AgentControlError.invalidRequest
                }
                guard assignments.contains(worker), workers[worker]?.runner == runner, workers[worker]?.canStop == true else {
                    throw AgentControlError.rejected("That job is no longer running on \(worker).")
                }
                workers[worker]?.reclaiming = true
                if let handler = sleepCoordinator.handler(for: worker) {
                    abortActions.append { _ = handler.abort(.operatorAborted, runner) }
                }
            case "meeting-mode":
                guard parsed.enabled != nil || parsed.cpus != nil else {
                    throw AgentControlError.invalidRequest
                }
                let nextCPUs: Int
                if let cpus = parsed.cpus {
                    guard cpus == 2 || cpus == 4 else { throw AgentControlError.invalidRequest }
                    nextCPUs = cpus
                } else {
                    nextCPUs = meetingModeCPUs
                }
                let wasMeetingMode = meetingMode
                let nextEnabled: Bool
                let nextUntil: Date?
                if let requestedEnabled = parsed.enabled {
                    nextEnabled = requestedEnabled
                    if requestedEnabled {
                        if let duration = parsed.durationSeconds {
                            nextUntil = now.addingTimeInterval(max(0.05, duration))
                        } else if meetingMode {
                            nextUntil = meetingModeUntil
                        } else {
                            nextUntil = nil
                        }
                    } else {
                        nextUntil = nil
                    }
                } else {
                    // CPU-only update from Settings preserves current enabled state and timer.
                    nextEnabled = meetingMode
                    nextUntil = meetingModeUntil
                }
                var nextThermalCapped = (wasMeetingMode && nextEnabled) ? thermalCappedToTwo : false
                var nextThermalHoldDown = (wasMeetingMode && nextEnabled) ? thermalHoldDownUntil : nil
                if nextEnabled && (thermal.isSevere || thermal == .fair) {
                    nextThermalCapped = true
                    nextThermalHoldDown = now.addingTimeInterval(Self.thermalHoldDownDuration)
                }
                let nextPolicy = AgentPersistedPolicy(
                    pausedUntil: pausedUntil,
                    meetingMode: nextEnabled,
                    meetingModeUntil: nextUntil,
                    meetingModeCPUs: nextCPUs
                )
                // Persist before mutating in-memory state so a failed write never diverges.
                try savePolicyUnlocked(nextPolicy)
                if nextEnabled != wasMeetingMode {
                    for id in assignments { workers[id]?.finishingForMeeting = nextEnabled ? true : nil }
                }
                meetingMode = nextEnabled
                meetingModeUntil = nextUntil
                meetingModeCPUs = nextCPUs
                thermalCappedToTwo = nextThermalCapped
                thermalHoldDownUntil = nextThermalHoldDown
                if wasMeetingMode || nextEnabled {
                    syncQuotas = true
                }
            case "status": break
            default: throw AgentControlError.invalidRequest
            }
            if parsed.action != "status" {
                stateChanged = true
            }
            reschedulePolicyTimerUnlocked(now: now)
            return snapshotUnlocked(power: power, thermal: thermal, darkWake: darkWake,
                                    syncQuotas: &syncQuotas, stateChanged: &stateChanged)
        }
    }

    private func withPolicyLock<T>(_ body: (inout Bool, inout Bool) throws -> T) rethrows -> T {
        var syncQuotas = false
        var stateChanged = false
        defer {
            if syncQuotas { syncLinuxQuotas() }
            if stateChanged { notifyStateChanged() }
        }
        return try lock.withLock {
            try body(&syncQuotas, &stateChanged)
        }
    }

    private func syncLinuxQuotas() {
        let targets: [(worker: String, runner: String?, handler: AgentSlotControlHandler)] = lock.withLock {
            workers.compactMap { id, status in
                guard status.platform == .linux, assignments.contains(id),
                      let handler = sleepCoordinator.handler(for: id) else { return nil }
                return (id, status.runner, handler)
            }
        }
        guard !targets.isEmpty else { return }
        quotaQueue.async { [weak self] in
            guard let self else { return }
            for target in targets {
                target.handler.applyCPUQuota(target.runner) { [weak self] in
                    self?.resolveLinuxCPUs(worker: target.worker, expectedRunner: target.runner)
                }
            }
        }
    }

    private func reschedulePolicyTimerUnlocked(now: Date, force: Bool = false) {
        let wakeHoldDownUntil = sleepCoordinator.sleepState(now: now).wakeHoldDownUntil
        let nextDeadline = [pauseExpiryRetryAt ?? pausedUntil, meetingModeUntil, wakeHoldDownUntil, thermalHoldDownUntil]
            .compactMap { $0 }
            .min()
        guard let nextDeadline else {
            policyTimer?.cancel()
            policyTimer = nil
            scheduledTimerDeadline = nil
            return
        }
        if !force, let scheduled = scheduledTimerDeadline {
            if nextDeadline == scheduled { return }
            // Avoid churn from frequent thermal hold-down bumps slightly pushing out an already-armed timer.
            if nextDeadline > scheduled && nextDeadline.timeIntervalSince(scheduled) < 15 { return }
        }
        scheduledTimerDeadline = nextDeadline
        let delay = max(0.01, nextDeadline.timeIntervalSince(now))
        if let timer = policyTimer {
            timer.schedule(wallDeadline: .now() + delay, leeway: .milliseconds(50))
        } else {
            let timer = DispatchSource.makeTimerSource(queue: policyTimerQueue)
            timer.schedule(wallDeadline: .now() + delay, leeway: .milliseconds(50))
            timer.setEventHandler { [weak self, weak timer] in
                guard let self, let timer else { return }
                self.handlePolicyTimerFired(timer)
            }
            policyTimer = timer
            timer.resume()
        }
    }

    private func handlePolicyTimerFired(_ timer: DispatchSourceTimer) {
        let thermal = thermalStateProvider()
        withPolicyLock { syncQuotas, stateChanged in
            if policyTimer === timer {
                scheduledTimerDeadline = nil
            }
            let now = currentDate()
            let expired = expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas)
            let thermalChanged = updateThermalGuardUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas)
            reschedulePolicyTimerUnlocked(now: now, force: true)
            stateChanged = expired || thermalChanged
        }
    }

    private func setManualPauseUnlocked(enabled: Bool, until: Date?) throws {
        if enabled {
            // Persist timed-pause policy BEFORE creating the pause marker so a failed write
            // never leaves behind an indefinite pause marker on disk.
            if until != nil || FileManager.default.fileExists(atPath: policyFile.path) {
                let nextPolicy = AgentPersistedPolicy(
                    pausedUntil: until,
                    meetingMode: meetingMode,
                    meetingModeUntil: meetingModeUntil,
                    meetingModeCPUs: meetingModeCPUs
                )
                try savePolicyUnlocked(nextPolicy)
            }
            if paused && pausedUntil == nil && until != nil { resumeGeneration += 1 }
            if !paused {
                try Self.createMarker(pauseFile)
                paused = true
            }
            pausedUntil = until
            pauseExpiryRetryAt = nil
            try synchronizeRunnerState(pauseFile.deletingLastPathComponent())
        } else {
            if paused {
                guard Darwin.unlink(pauseFile.path) == 0 || errno == ENOENT else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try synchronizeRunnerState(pauseFile.deletingLastPathComponent())
                paused = false
                resumeGeneration += 1
            }
            if pausedUntil != nil {
                try savePolicyUnlocked(AgentPersistedPolicy(pausedUntil: nil, meetingMode: meetingMode,
                    meetingModeUntil: meetingModeUntil, meetingModeCPUs: meetingModeCPUs))
                pausedUntil = nil
            }
            pauseExpiryRetryAt = nil
        }
    }

    @discardableResult
    private func expireTimersUnlocked(now: Date, thermal: HostThermalState, syncQuotas: inout Bool) -> Bool {
        var changed = false
        if let until = pauseExpiryRetryAt ?? pausedUntil, now >= until {
            do {
                try setManualPauseUnlocked(enabled: false, until: nil)
            } catch {
                pauseExpiryRetryAt = now.addingTimeInterval(5)
                lastError = AgentReportedError(message: "Could not finish timed pause: " + describeError(error), occurredAt: now)
            }
            changed = true
        }
        if let until = meetingModeUntil, now >= until {
            meetingMode = false
            for id in assignments { workers[id]?.finishingForMeeting = nil }
            meetingModeUntil = nil
            thermalCappedToTwo = false
            thermalHoldDownUntil = nil
            try? savePolicyUnlocked()
            syncQuotas = true
            changed = true
        }
        if sleepCoordinator.sleepState(now: now).clearedWakeHoldDown {
            changed = true
        }
        if let until = thermalHoldDownUntil, now >= until {
            thermalHoldDownUntil = nil
            changed = true
        }
        if thermalHoldDownUntil == nil && thermalCappedToTwo && (!meetingMode || thermal == .nominal) {
            thermalCappedToTwo = false
            if meetingMode && meetingModeCPUs > 2 {
                syncQuotas = true
            }
            changed = true
        }
        if changed {
            reschedulePolicyTimerUnlocked(now: now)
        }
        return changed
    }

    @discardableResult
    private func updateThermalGuardUnlocked(now: Date, thermal: HostThermalState, syncQuotas: inout Bool) -> Bool {
        let wasCapped = thermalCappedToTwo
        if meetingMode && (thermal.isSevere || thermal == .fair) {
            thermalHoldDownUntil = now.addingTimeInterval(Self.thermalHoldDownDuration)
            thermalCappedToTwo = true
            reschedulePolicyTimerUnlocked(now: now)
        }
        if !wasCapped && thermalCappedToTwo && meetingMode {
            syncQuotas = true
            return true
        }
        return !wasCapped && thermalCappedToTwo
    }

    private func admissionReasonsUnlocked(
        now: Date, power: HostPowerStatus, thermal: HostThermalState, darkWake: Bool,
        syncQuotas: inout Bool, stateChanged: inout Bool
    ) -> [AgentAdmissionReason] {
        if expireTimersUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas) { stateChanged = true }
        if updateThermalGuardUnlocked(now: now, thermal: thermal, syncQuotas: &syncQuotas) { stateChanged = true }
        let sleepState = sleepCoordinator.sleepState(now: now)
        var reasons: [AgentAdmissionReason] = []
        if paused {
            reasons.append(pausedUntil != nil ? .timedPause : .manual)
        }
        if (pauseOnBattery || meetingMode) && power.source == .battery {
            reasons.append(.battery)
        }
        if meetingMode && power.source == .unknown {
            reasons.append(.unknownPower)
        }
        if (pauseOnBattery || meetingMode) && power.drainingOnAC {
            reasons.append(.drainingCharger)
        }
        if power.lowPowerMode {
            reasons.append(.lowPowerMode)
        }
        if darkWake {
            reasons.append(.darkWake)
        }
        if sleepState.sleeping || sleepState.wakeHoldDownUntil != nil {
            reasons.append(.wakeHoldDown)
        }
        if thermal.isSevere {
            reasons.append(.thermal)
        }
        if workers.values.contains(where: { $0.reclaiming == true }) {
            reasons.append(.reclaiming)
        }
        return reasons
    }

    private func isPausedUnlocked(
        now: Date, power: HostPowerStatus, thermal: HostThermalState, darkWake: Bool,
        syncQuotas: inout Bool, stateChanged: inout Bool
    ) -> Bool {
        let blocking = admissionReasonsUnlocked(
            now: now, power: power, thermal: thermal, darkWake: darkWake,
            syncQuotas: &syncQuotas, stateChanged: &stateChanged
        )
        return blocking.contains { $0 != .reclaiming }
    }

    private func savePolicyUnlocked(_ policy: AgentPersistedPolicy? = nil) throws {
        let value = policy ?? AgentPersistedPolicy(
            pausedUntil: pausedUntil,
            meetingMode: meetingMode,
            meetingModeUntil: meetingModeUntil,
            meetingModeCPUs: meetingModeCPUs
        )
        try writePrivateRunnerFile(JSONEncoder().encode(value), to: policyFile)
    }

    private static func loadPolicy(at url: URL) -> AgentPersistedPolicy? {
        guard let data = try? readPrivateRunnerFile(url, maximumBytes: 8_192) else { return nil }
        return try? JSONDecoder().decode(AgentPersistedPolicy.self, from: data)
    }

    private static func createMarker(_ file: URL) throws {
        let descriptor = Darwin.open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 || errno == EEXIST else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if descriptor >= 0 { _ = Darwin.close(descriptor) }
    }

    private func notifyStateChanged() {
        guard let stateChangedNotificationName else { return }
        _ = notify_post(stateChangedNotificationName)
    }

    private func snapshotUnlocked(power: HostPowerStatus, thermal: HostThermalState, darkWake: Bool,
                                  syncQuotas: inout Bool, stateChanged: inout Bool) -> AgentControlSnapshot {
        let now = currentDate()
        let reasons = admissionReasonsUnlocked(
            now: now, power: power, thermal: thermal, darkWake: darkWake,
            syncQuotas: &syncQuotas, stateChanged: &stateChanged
        )
        let battery = (pauseOnBattery || meetingMode) && power.source == .battery
        let effectivePaused = reasons.contains { $0 != .reclaiming }
        let displayedReasons = meetingMode ? (reasons + [.meetingMode]) : reasons
        let effectiveCPUs = meetingMode && thermalCappedToTwo ? min(meetingModeCPUs, 2) : meetingModeCPUs
        return AgentControlSnapshot(
            version: 1, instanceID: instanceID, resumeGeneration: resumeGeneration,
            paused: effectivePaused, ready: phase == .ready, activeAssignments: assignments.count,
            recordedAt: now, phase: phase, server: server, deviceID: deviceID, memory: memory?.status,
            workers: workers.values.sorted { $0.id < $1.id }, lastError: lastError,
            pauseOnBattery: pauseOnBattery, pausedByBattery: battery, manuallyPaused: paused,
            admissionReasons: displayedReasons, pausedUntil: pausedUntil,
            meetingMode: meetingMode, meetingModeUntil: meetingModeUntil,
            meetingModeCPUs: effectiveCPUs, meetingModeConfiguredCPUs: meetingModeCPUs,
            hostPower: power, thermalState: thermal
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
        self.control = control
        self.listener = listener
        super.init()
        listener.delegate = self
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
        result.withLock { stored in
            guard stored == nil else { return }
            stored = value
            completed.signal()
        }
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

struct AgentPauseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pause", abstract: "Stop accepting connected assignments; let active work finish.")
    @Option(name: .long, help: "Automatically resume after this many minutes.")
    var minutes: Int?

    mutating func validate() throws {
        if let minutes, minutes <= 0 || minutes > 10_080 {
            throw ValidationError("--minutes must be between 1 and 10080 (7 days).")
        }
    }

    mutating func run() throws {
        try requireInstalledConnectedAgent()
        let command: String
        if let minutes {
            command = try AgentControlRequest(action: "pause", durationSeconds: TimeInterval(minutes) * 60).encodedCommand()
        } else {
            command = "pause"
        }
        let snapshot = try requestAgentControl(command)
        print("Paused. \(snapshot.activeAssignments) assignment(s) still active or cleaning up.")
    }
}

struct AgentReclaimCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reclaim", abstract: "Pause new jobs and immediately stop all running local runners to reclaim Mac compute.")
    @Option(name: .long, help: "Automatically resume accepting jobs after this many minutes.")
    var minutes: Int?

    mutating func validate() throws {
        if let minutes, minutes <= 0 || minutes > 10_080 {
            throw ValidationError("--minutes must be between 1 and 10080 (7 days).")
        }
    }

    mutating func run() throws {
        try requireInstalledConnectedAgent()
        let request = AgentControlRequest(action: "reclaim", durationSeconds: minutes.map { TimeInterval($0) * 60 })
        let snapshot = try requestAgentControl(try request.encodedCommand())
        if let until = snapshot.pausedUntil { print("Manual pause ends at \(until.formatted()).") }
        print("Reclaiming compute and paused new jobs. \(snapshot.activeAssignments) assignment(s) stopping.")
    }
}

struct AgentResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume", abstract: "Resume accepting connected assignments.")
    mutating func run() throws {
        try requireInstalledConnectedAgent()
        let status = try requestAgentControl("resume")
        print(status.admissionSummary)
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
    let directory = try directory ?? yielddApplicationSupportDirectory()
    guard try ConnectedAgentStore(directory: directory).load() != nil else { throw AgentControlError.notInstalled }
}

func waitForAgentDrain(request: (String) throws -> AgentControlSnapshot, wait: () throws -> Void) throws {
    let initial = try request("pause")
    var snapshot = initial
    while true {
        guard snapshot.manuallyPaused ?? snapshot.paused, snapshot.pausedUntil == nil, snapshot.instanceID == initial.instanceID,
              snapshot.resumeGeneration == initial.resumeGeneration else { throw AgentControlError.drainInterrupted }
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
