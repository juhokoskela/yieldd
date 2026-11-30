import ArgumentParser
import Foundation
import os
import Virtualization

enum ConnectedPlatform: String, ExpressibleByArgument, Sendable {
    case linux, macos

    var runnerPlatform: RunnerPlatform { self == .linux ? .linux : .macOS }
}

struct ConnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "connect", abstract: "Offer on-demand Linux containers or macOS VMs to a coordinator.")

    @Option(name: .long, help: "Coordinator HTTPS origin. Loopback HTTP is allowed for local tests.")
    var server: String

    @Option(name: .long, help: "Lowercase device UUID configured on the coordinator.")
    var deviceID: String

    @Option(name: .long, help: "Platform to offer: linux or macos. Repeat for both. Defaults to linux.")
    var platform: [ConnectedPlatform] = []

    @Option(name: .long, help: "Absolute macOS template bundle path. Required when offering macos.")
    var macosTemplate: String?

    @Option(name: .long, help: "After manually removing this exact GitHub runner registration, destroy its local guest, clear the matching journal, and exit. Use only when original coordinator recovery is impossible.")
    var confirmRegistrationRemoved: String?

    var platforms: [RunnerPlatform] { (platform.isEmpty ? [.linux] : platform).map(\.runnerPlatform) }

    mutating func validate() throws {
        do { _ = try ConnectedHTTPClient.serverURL(server) } catch { throw ValidationError(describeError(error)) }
        guard UUID(uuidString: deviceID)?.uuidString.lowercased() == deviceID else {
            throw ValidationError("--device-id must be a lowercase UUID.")
        }
        guard Set(platform.map(\.rawValue)).count == platform.count else { throw ValidationError("Specify each platform only once.") }
        if let macosTemplate, !macosTemplate.hasPrefix("/") { throw ValidationError("--macos-template must be an absolute path.") }
        if confirmRegistrationRemoved == nil, platforms.contains(.macOS) != (macosTemplate != nil) {
            throw ValidationError("--platform macos and --macos-template must be supplied together.")
        }
    }

    mutating func run() throws {
        let serverURL = try ConnectedHTTPClient.serverURL(server)
        let token = ProcessInfo.processInfo.environment["YIELDD_CLIENT_TOKEN"] ?? ""
        if confirmRegistrationRemoved == nil { try ConnectedHTTPClient.validateToken(token) }
        let stop = try RunnerPoolStop.monitoringSignals()
        do {
            try runConnectedService(server: serverURL, deviceID: deviceID, token: token,
                platforms: platforms, template: macosTemplate.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() },
                confirmation: confirmRegistrationRemoved, stop: stop)
        } catch where isCancellation(error) {
            print("Stopped. Any unfinished connected assignment remains recorded for recovery.")
        }
    }
}

func runConnectedService(
    server serverURL: URL, deviceID: String, token: String, platforms: [RunnerPlatform], template: URL?,
    confirmation: String? = nil, stop: RunnerPoolStop, stateDirectory: URL? = nil,
    resolveContainer: () throws -> URL = { try ExecutableLocator().locate("container") },
    output: RunnerServiceOutput = .terminal, control: ConnectedAgentControl? = nil
) throws {
    try runConnectedService(
        server: serverURL, deviceID: deviceID, loadToken: { token }, platforms: platforms, template: template,
        confirmation: confirmation, stop: stop, stateDirectory: stateDirectory,
        resolveContainer: resolveContainer, output: output, control: control
    )
}

func runConnectedService(
    server serverURL: URL, deviceID: String, loadToken: () throws -> String, platforms: [RunnerPlatform], template: URL?,
    confirmation: String? = nil, stop: RunnerPoolStop, stateDirectory: URL? = nil,
    resolveContainer: () throws -> URL = { try ExecutableLocator().locate("container") },
    output: RunnerServiceOutput = .terminal, control: ConnectedAgentControl? = nil,
    requireSupportedHost: () throws -> Void = MacOSVirtualMachineLifecycle.requireSupportedHost
) throws {
    try requireSupportedHost()
    try withRunnerOwnership(in: stateDirectory, connected: true) { leaseStore in
        if let installed = try ConnectedAgentStore(directory: leaseStore.directory).load() {
            try installed.requireIdentity(server: serverURL, deviceID: deviceID)
        }
        if let template {
            try RunnerStorage.required(in: leaseStore.directory).validateTemplateLocation(template)
        }
        let directory = leaseStore.directory
        let ownershipDescriptor = leaseStore.ownershipDescriptor
        // Single-pass startup recovery: destroys any orphaned local guests while holding runner
        // ownership BEFORE calling loadToken() so a locked Keychain cannot leave an abandoned
        // guest burning CPU, then loads credentials and finishes remote acknowledgements.
        // Recovers every persisted platform even if it is no longer enabled.
        let token = try recoverConnectedPlatforms(
            directory: directory, server: serverURL, deviceID: deviceID,
            loadToken: loadToken, confirmation: confirmation, stop: stop,
            resolveContainer: resolveContainer, output: output, control: control
        )
        control?.starting()
        if confirmation != nil {
            output.info("Local guest destroyed and connected journal cleared after operator-confirmed registration removal.")
            return
        }
        let startupExecutor = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: stop.executionDeadline)
        try removeUnleasedRunnerFiles(in: directory, ownershipDescriptor: ownershipDescriptor,
                                     executor: startupExecutor, checkCancellation: stop.check)
        let storage = try RunnerStorage.required(in: directory)
        try storage.validate(stateDirectory: directory, executor: startupExecutor)
        try RunnerNetwork.requireRelay()
        let memory = RunnerMemoryAdmission()
        let cachePolicy = try loadJobCachePolicy(in: directory)
        let backends = try platforms.map { platform -> RunnerSlotBackend in
            do {
                try memory.validateCapacity(reserving: platform.memoryReservationBytes)
                switch platform {
                case .linux:
                    let container = try resolveContainer()
                    return .linux(containerURL: container)
                case .macOS:
                    guard let template else { throw ValidationError("A macOS worker requires a template.") }
                    try storage.validateMacOS(template: template, clones: storage.clonesURL)
                    try MacOSVirtualizationBackend.validateTemplate(at: template)
                    try VirtualizationEntitlement.requireCurrentProcess()
                    return .macOS(templateURL: template)
                }
            } catch where !isCancellation(error) {
                return .unavailable(platform, reason: "Repair the platform configuration and restart yieldd. " + describeError(error))
            }
        }
        let slots = connectedWorkers(backends: backends, memory: memory) { platform, count in
            output.info("Offering up to \(count) \(platform.rawValue) workers. All platforms compete for the same memory budget; idle workers reserve no RAM.")
        }
        let archiveService: ArchiveCacheService?
        if let policy = cachePolicy {
            do {
                archiveService = try ArchiveCacheService.start(storage: storage, stateDirectory: directory,
                    policy: policy, ownershipDescriptor: ownershipDescriptor, stop: stop)
            } catch {
                let message = "Local archive cache unavailable; continuing without local cache: \(describeError(error))"
                output.warning(message)
                control?.recordError(message)
                archiveService = nil
            }
        } else {
            archiveService = nil
        }
        defer { archiveService?.stop() }
        let cacheSocket = archiveService?.socketURL
        let sleepCoordinator = control?.sleepCoordinator ?? ConnectedSleepCoordinator()
        let powerMonitor = SystemPowerMonitor(
            onWillSleep: {
                sleepCoordinator.handleSystemWillSleep()
                stop.wake()
            },
            onDidWake: {
                sleepCoordinator.handleSystemDidWake()
                if control == nil {
                    stop.wake()
                    DispatchQueue.global().asyncAfter(deadline: .now() + ConnectedSleepCoordinator.wakeHoldDownDuration) { [weak stop] in stop?.wake() }
                }
            }
        )
        guard powerMonitor.start() else {
            throw SystemPowerMonitorError.registrationFailed
        }
        defer { powerMonitor.stop() }
        control?.configure(workers: slots, memory: memory, stop: stop)
        control?.markReady()
        if control?.isPaused == true { output.info("Connected agent is paused. New jobs will wait until admission resumes.") }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { stop.wake() }
        pressure.activate()
        defer { pressure.cancel() }
        let linuxSetup = ConnectedLinuxSetup()
        try RunnerPool(stop: stop).run(slots: slots) { worker, stop in
            let workerID = worker.id
            let platform = worker.backend.platform
            let client = ConnectedHTTPClient(server: serverURL, deviceID: deviceID, token: token,
                                             platform: platform, slot: worker.slot, checkCancellation: stop.check, maximumExecutionDeadline: stop.executionDeadline,
                connectionChanged: { state, error in control?.connection(worker: workerID, state: state, error: error) })
            let authorization = ConnectedExecutionAuthorization(
                renewWithMetadata: client.renewWithMetadata,
                checkCancellation: stop.check,
                onWorkflowRunID: { control?.recordWorkflowRun(worker: workerID, runID: $0) }
            )
            let waitForAssignment: (TimeInterval) throws -> Void = { seconds in
                try stop.wait(for: seconds) {
                    if let failure = authorization.failure { throw failure }
                    return true
                }
            }
            let executor = ProcessExecutor(checkCancellation: authorization.check, maximumExecutionDeadline: stop.executionDeadline)
            let network = try RunnerNetwork(stateDirectory: directory, platform: platform, cacheSocket: cacheSocket)
            let backend: any RunnerBackend & Sendable
            switch worker.backend {
            case let .unavailable(_, reason):
                control?.recordSlotFault(reason, worker: workerID)
                output.warning("\(workerID) disabled. \(reason)")
                stop.waitUntilRequested()
                return
            case let .linux(containerURL):
                do {
                    try linuxSetup.prepare(wait: stop.wait, retrying: { error in
                        let message = "Waiting for Container: " + describeError(error)
                        output.warning(message)
                        control?.recordError(message)
                    }) {
                        let bootstrap = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: stop.executionDeadline)
                        try AppleContainerBackend.requireNetworkSupport(containerURL: containerURL, executor: bootstrap)
                        try AppleContainerSystem(containerURL: containerURL, executor: bootstrap, stateDirectory: directory).start()
                        try storage.validateContainer(containerExecutable: containerURL, executor: bootstrap)
                    }
                } catch where !isCancellation(error) {
                    let message = "Repair the Linux configuration and restart yieldd. " + describeError(error)
                    control?.recordSlotFault(message, worker: workerID)
                    output.warning(message)
                    stop.waitUntilRequested()
                    return
                }
                backend = try AppleContainerBackend(containerURL: containerURL, executor: executor,
                    stateDirectory: directory, ownershipDescriptor: ownershipDescriptor, network: network,
                    checkCancellation: authorization.check, maximumExecutionDeadline: stop.executionDeadline,
                    dockerReadiness: DockerReadiness(wait: waitForAssignment, checkCancellation: authorization.check))
            case let .macOS(templateURL):
                backend = try MacOSVirtualizationBackend(stateDirectory: directory, templateURL: templateURL,
                    cloneRootURL: RunnerStorage.cloneRoot(in: directory),
                    executor: executor, network: network, checkCancellation: authorization.check, wait: waitForAssignment,
                    maximumExecutionDeadline: stop.executionDeadline)
            }
            let store = ConnectedRunnerStore(directory: directory, platform: platform, slot: worker.slot)
            let activeRunnerID = OSAllocatedUnfairLock<RunnerID?>(initialState: nil)
            var faults = ConnectedSlotFailures()
            let runner = ConnectedRunner(backend: backend, store: store,
                server: serverURL.absoluteString, deviceID: deviceID, accept: client.accept, complete: client.complete,
                authorization: authorization, wait: waitForAssignment, localCache: cacheSocket != nil,
                stateChanged: {
                    if case .jobStarted = $0 { faults = ConnectedSlotFailures() }
                    control?.session(worker: workerID, state: $0)
                    reportRunnerServiceState($0, output: output)
                },
                initialLinuxCPUs: { control?.effectiveLinuxCPUs ?? AppleContainerBackend.virtualCPUs },
                onWarning: { message in
                    output.warning(message)
                    if let id = activeRunnerID.withLock({ $0 }) {
                        control?.recordQuotaWarning(message, worker: workerID, runner: id.value)
                    }
                })
            runner.onQuotaApplied = {
                if let id = activeRunnerID.withLock({ $0 }) {
                    control?.recordQuotaWarning(nil, worker: workerID, runner: id.value)
                }
            }
            let quotaLock = runner.quotaLock
            let slotHandler = AgentSlotControlHandler(
                abort: { reason, expected in
                    let aborted = authorization.abort(reason: reason, expectedRunner: expected)
                    if aborted { stop.wake() }
                    return aborted
                },
                severNetwork: { deadline in
                    if let id = activeRunnerID.withLock({ $0 }) {
                        backend.severNetwork(id, deadline: deadline)
                    }
                },
                applyCPUQuota: { expectedRunner, resolveCPUs in
                    quotaLock.withLock {
                        guard let id = activeRunnerID.withLock({ $0 }) else { return }
                        if let expectedRunner, id.value != expectedRunner { return }
                        do {
                            var requested = false
                            try backend.applyResolvedCPUQuota({
                                let target = resolveCPUs()
                                requested = target != nil
                                return target
                            }, on: id)
                            if requested { control?.recordQuotaWarning(nil, worker: workerID, runner: id.value) }
                        } catch let ProcessExecutionError.nonZeroExit(_, result) where result.terminationStatus == 2 {
                            let message = unsupportedQuotaMessage(id)
                            output.warning(message)
                            control?.recordQuotaWarning(message, worker: workerID, runner: id.value)
                        } catch AppleContainerBackendError.notReady {
                            // Guest has not finished booting yet; startup will apply the latest quota under quotaLock.
                        } catch {
                            let message = "Failed to apply Linux CPU quota for \(id.value): \(describeError(error))"
                            output.warning(message)
                            control?.recordQuotaWarning(message, worker: workerID, runner: id.value)
                        }
                    }
                }
            )
            sleepCoordinator.register(worker: workerID, handler: slotHandler)
            defer { sleepCoordinator.unregister(worker: workerID) }
            let slotReservation = ConnectedSlotReservation()
            var platformBackoff: TimeInterval = 5
            var quarantined = false
            func quarantine(for error: any Error, duringAssignment: Bool) {
                guard !quarantined, !isFatalConnectedServiceError(error),
                      faults.shouldQuarantine(error, attemptingAssignment: duringAssignment) else { return }
                quarantined = true
                let message = "Slot disabled. Repair the reported fault and restart yieldd. " + describeError(error)
                control?.recordSlotFault(message, worker: workerID)
                output.warning("\(workerID): \(message)")
            }
            func paused() -> Bool {
                if let control { return !control.canPoll(platform: platform) }
                return sleepCoordinator.isPausedForWake() || SystemPowerMonitor.isDarkWake()
            }
            func eligible() -> Bool {
                !paused() && memory.isAvailable(reserving: platform.memoryReservationBytes)
            }
            func release(_ reservation: RunnerMemoryReservation) {
                memory.release(reservation)
                stop.wake()
            }
            runner.preStartFailed = { quarantine(for: $0, duringAssignment: true) }
            while true {
                try stop.check()
                do {
                    try runConnectedClient(checkCancellation: stop.check, recover: {
                        control?.update(worker: workerID, phase: .recovering)
                        try runner.recover { slotReservation.release(using: release) }
                        if !quarantined {
                            output.info("Connected \(platform.rawValue) ARM64 slot \(worker.slot) ready. Idle polling reserves no RAM and starts no guest.")
                        }
                    }, acquire: {
                        let reservation = try memory.tryAcquire(reserving: platform.memoryReservationBytes)
                        if reservation != nil { stop.wake() }
                        return reservation
                    }, release: release, prepareToPoll: {
                        try archiveService?.ensureRunning()
                    }, poll: {
                        control?.update(worker: workerID, phase: .idle)
                        do {
                            let offer = try client.poll(stop: stop, eligible: eligible)
                            if offer == nil { platformBackoff = 5 }
                            return offer
                        } catch {
                            quarantine(for: error, duringAssignment: false)
                            throw error
                        }
                    }, decline: client.decline, run: { offer, allocation, release in
                        output.info("Accepting local \(platform.rawValue) runner \(offer.runner) for \(offer.repository).")
                        try runner.run(offer, memory: allocation, releaseCapacity: release)
                        platformBackoff = 5
                    }, wait: stop.wait, retrying: { error in
                        if (error as? ConnectedRunnerError)?.isOverlappingPoll == true {
                            control?.connection(worker: workerID, state: .retrying, error: describeError(error))
                        }
                        output.info("Retrying \(platform.rawValue) slot \(worker.slot) in five seconds: \(describeError(error))")
                    }, available: {
                        memory.isAvailable(reserving: platform.memoryReservationBytes)
                    }, blocked: {
                        control?.update(worker: workerID, phase: .waitingForMemory)
                        output.info("Waiting for host memory for \(platform.rawValue). Local capacity is not being advertised; hosted fallback remains available.")
                    }, waitForAdmission: { blocked in
                        try stop.wait(for: 5, while: blocked)
                    }, paused: paused, beginAssignment: { offer in
                        // Register the runner UUID and authorization target BEFORE exposing the slot
                        // as active so a concurrent sleep or reclaim can never be dropped.
                        let id = RunnerID(value: offer.runner)
                        activeRunnerID.withLock { $0 = id }
                        authorization.prepare(runner: offer.runner)
                        let admitted: Bool
                        if let control {
                            admitted = control.beginAssignment(worker: workerID, offer: offer)
                        } else {
                            admitted = !SystemPowerMonitor.isDarkWake() && sleepCoordinator.beginAssignment()
                        }
                        if !admitted {
                            authorization.stop()
                            activeRunnerID.withLock { $0 = nil }
                        }
                        return admitted
                    }, finishAssignment: {
                        authorization.stop()
                        activeRunnerID.withLock { $0 = nil }
                        control?.finishAssignment(worker: workerID)
                        if quarantined { stop.waitUntilRequested() }
                    }, slotReservation: slotReservation)
                    return
                } catch where isCancellation(error) {
                    throw error
                } catch where isFatalConnectedServiceError(error) {
                    throw error
                } catch {
                    // Contain platform/pre-start errors (e.g., macOS 2-VM limit) to this slot
                    // instead of tearing down healthy sibling slots across the pool.
                    // Release capacity only when store.load() succeeds and confirms no persisted lease.
                    do {
                        if try store.load() == nil {
                            slotReservation.release(using: release)
                            authorization.stop()
                            activeRunnerID.withLock { $0 = nil }
                            control?.finishAssignment(worker: workerID)
                            if quarantined {
                                stop.waitUntilRequested()
                                continue
                            }
                        }
                    } catch {}
                    let action = quarantined ? "Retrying cleanup for disabled" : "Retrying"
                    let message = "\(action) \(platform.rawValue) slot \(worker.slot) in \(Int(platformBackoff))s after error: \(describeError(error))"
                    output.warning(message)
                    control?.recordError(message)
                    try stop.wait(for: platformBackoff)
                    platformBackoff = min(60, platformBackoff * 2)
                }
            }
        }
    }
}

// Linux workers share the same Container service. One worker starts and validates it
// while the other Linux workers wait. macOS workers can already run assignments.
final class ConnectedLinuxSetup: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, any Error>?

    func prepare(wait: (TimeInterval) throws -> Void, retrying: (any Error) -> Void, start: () throws -> Void) throws {
        try lock.withLock {
            if let result { return try result.get() }
            var delay: TimeInterval = 5
            var startRejections = 0
            while true {
                do {
                    try start()
                    result = .success(())
                    return
                } catch {
                    let retry: Bool
                    switch error {
                    case RunnerStorageError.containerUnavailable, RunnerStorageError.volumeUnavailable, ProcessExecutionError.timedOut:
                        startRejections = 0
                        retry = true
                    case let ProcessExecutionError.nonZeroExit(request, _) where request.arguments.starts(with: ["system", "start"]):
                        startRejections += 1
                        retry = startRejections < 3
                    default:
                        retry = false
                    }
                    guard retry else {
                        result = .failure(error)
                        throw error
                    }
                    retrying(error)
                    try wait(delay)
                    delay = min(60, delay * 2)
                }
            }
        }
    }
}

struct ConnectedWorker: Sendable {
    let backend: RunnerSlotBackend
    let slot: Int
    var id: String { backend.platform.connectedWorkerID(slot: slot) }
}

extension RunnerPlatform {
    func connectedWorkerID(slot: Int) -> String { "\(rawValue)-\(slot)" }
}

func connectedWorkers(backends: [RunnerSlotBackend], memory: RunnerMemoryAdmission,
                      report: (RunnerPlatform, Int) -> Void) -> [ConnectedWorker] {
    backends.flatMap { backend in
        let count = memory.connectedWorkerCount(for: backend.platform)
        if case .unavailable = backend { return [ConnectedWorker(backend: backend, slot: 0)] }
        report(backend.platform, count)
        return (0..<count).map { ConnectedWorker(backend: backend, slot: $0) }
    }
}

private func isFatalConnectedServiceError(_ error: any Error) -> Bool {
    if case let RunnerSessionError.operationAndCleanupFailed(operation, cleanup) = error {
        return isFatalConnectedServiceError(operation) || cleanup.contains { isFatalConnectedServiceError($0.error) }
    }
    if let connected = error as? ConnectedRunnerError {
        switch connected {
        case .previousVersionState, .invalidState, .invalidToken, .identityChanged, .registrationReconciliationRequired,
             .confirmationMismatch, .http(401, _, _), .http(403, _, _):
            return true
        default:
            return false
        }
    }
    return false
}

struct ConnectedSlotFailures {
    private var consecutive = 0

    mutating func shouldQuarantine(_ error: any Error, attemptingAssignment: Bool) -> Bool {
        if case let RunnerSessionError.operationAndCleanupFailed(operation, _) = error {
            return shouldQuarantine(operation, attemptingAssignment: attemptingAssignment)
        }
        if !attemptingAssignment {
            if case ConnectedRunnerError.invalidOffer = error { return true }
            // Malformed HTTP responses can originate at a shared proxy. Keep retrying
            // the poll unless validation identifies a specific invalid offer.
            return false
        }
        switch error {
        case RunnerStorageError.containerUnavailable, RunnerStorageError.volumeUnavailable,
             RunnerSessionError.cleanupFailed, ConnectedRunnerError.invalidResponse, ConnectedRunnerError.responseTooLarge, is CancellationError:
            return false
        case let MacOSVirtualizationProbeError.virtualMachineFailed(cause),
             let MacOSVirtualizationProbeError.operationAndCleanupFailed(cause, _):
            return shouldQuarantine(cause, attemptingAssignment: attemptingAssignment)
        case ConnectedRunnerError.invalidOffer, ConnectedRunnerError.invalidJIT,
             is DecodingError, RunnerGuestProtocolError.incompatible, RunnerGuestProtocolError.incompatibleCache,
             is RunnerStorageError, RunnerAssignmentError.invalidStatus,
             AppleContainerBackendError.unsupportedCLI, AppleContainerBackendError.unsupportedConfiguration, AppleContainerBackendError.invalidInspection,
             MacOSVirtualizationProbeError.unsupportedHardwareModel, MacOSVirtualizationProbeError.invalidHardwareModel,
             MacOSVirtualizationProbeError.cloneRequiresSameVolume, MacOSVirtualizationProbeError.cloneUnsupported:
            return true
        case RunnerAssignmentError.pickupTimedOut, RunnerAssignmentError.exitedWithoutJob:
            consecutive = 0
            return false
        case is ConnectedExecutionError:
            return false
        case let error as VZError where error.code == .virtualMachineLimitExceeded:
            return false
        case let error as ConnectedRunnerError:
            return error.httpStatus.map { (400..<500).contains($0) && !isTransientConnectedFailure(error) && $0 != 410 } ?? false
        default:
            guard !isContainedConnectedFailure(error), !isTransientConnectedFailure(error) else { return false }
            consecutive += 1
            return consecutive >= 3
        }
    }
}
