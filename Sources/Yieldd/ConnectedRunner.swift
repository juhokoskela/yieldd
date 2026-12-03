import Foundation

final class ConnectedRunner {
    let backend: any RunnerBackend, store: ConnectedRunnerStore, server: String, deviceID: String
    let accept: (ConnectedOffer) throws -> String, complete: (ConnectedOffer) throws -> Void
    let authorization: ConnectedExecutionAuthorization, localCache: Bool, wait: (TimeInterval) throws -> Void
    var stateChanged: (RunnerSessionState) -> Void, currentTime: () -> TimeInterval
    var preStartFailed: (any Error) -> Void = { _ in }
    var initialLinuxCPUs: () -> Int, onQuotaApplied: () -> Void = {}, onWarning: (String) -> Void
    let quotaLock = NSLock()
    private var absent: RunnerID?

    init(backend: any RunnerBackend, store: ConnectedRunnerStore, server: String, deviceID: String,
         accept: @escaping (ConnectedOffer) throws -> String, complete: @escaping (ConnectedOffer) throws -> Void,
         authorization: ConnectedExecutionAuthorization, wait: @escaping (TimeInterval) throws -> Void,
         localCache: Bool = false, stateChanged: @escaping (RunnerSessionState) -> Void = { _ in },
         currentTime: @escaping () -> TimeInterval = continuousMonotonicSeconds,
         initialLinuxCPUs: @escaping () -> Int = { AppleContainerBackend.virtualCPUs },
         onWarning: @escaping (String) -> Void = { _ in }) {
        self.backend = backend; self.store = store; self.server = server; self.deviceID = deviceID
        self.accept = accept; self.complete = complete; self.authorization = authorization; self.localCache = localCache
        self.wait = wait; self.stateChanged = stateChanged; self.currentTime = currentTime
        self.initialLinuxCPUs = initialLinuxCPUs; self.onWarning = onWarning
    }

    func recover(releaseCapacity: () -> Void = {}) throws {
        guard store.platform == backend.platform else { throw ConnectedRunnerError.invalidState }
        guard let lease = try store.load() else { return }
        try lease.requireRecoveryIdentity(server: server, deviceID: deviceID)
        try withConnectedRunnerActivity(lease.offer.runner) {
            let id = RunnerID(value: lease.offer.runner)
            if absent != id {
                try destroyGuest(id, releaseCapacity: releaseCapacity)
                absent = id
            }
            else { releaseCapacity() }
            try acknowledgeConnectedRunner(lease.offer, complete: complete)
            try store.clear()
            absent = nil
        }
    }

    func run(_ offer: ConnectedOffer, memory: RunnerMemoryAllocation, releaseCapacity: () -> Void = {}) throws {
        var releaseOnExit = true
        defer { if releaseOnExit { releaseCapacity() } }
        guard offer.runnerPlatform == backend.platform, offer.slot == store.slot else { throw ConnectedRunnerError.invalidOffer }
        guard try store.load() == nil else { throw ConnectedRunnerError.recoveryRequired }
        absent = nil
        do { try backend.prepare() } catch { preStartFailed(error); throw error }
        let id = RunnerID(value: offer.runner)
        try withConnectedRunnerActivity(id.value) {
            try store.save(ConnectedLease(server: server, deviceID: deviceID, offer: offer))
            var failure: (any Error)?, machineMayExist = false, jobStarted = false
            do {
                authorization.prepare(runner: offer.runner)
                try authorization.check()
                let jit = try accept(offer)
                authorization.start(offer)
                try validateConnectedJIT(jit, runner: offer.runner)
                try authorization.check()
                try backend.create(id: id, memory: memory) { releaseOnExit = false; machineMayExist = true }
                try authorization.check()
                try RunnerGuestProtocol.validate(backend: backend, id: id, localCache: localCache)
                if backend.platform == .linux {
                    applyLinuxCPUQuota(backend: backend, quotaLock: quotaLock, resolveID: { id }, initial: true,
                        resolveCPUs: { let cpus = self.initialLinuxCPUs(); return cpus < AppleContainerBackend.virtualCPUs ? cpus : nil },
                        onApplied: { _ in onQuotaApplied() }, onWarning: { _, msg in onWarning(msg) })
                }
                let configure = ["yieldd-configure-runner", "--jit"] + (localCache ? ["--local-cache"] : [])
                try backend.exec(configure, standardInput: Data("\(jit)\n".utf8), timeout: 5 * 60, on: id)
                try ReservedRunnerJob(backend: backend, checkCancellation: authorization.check, wait: wait,
                    stateChanged: { state in
                        if case .jobStarted = state { try self.authorization.markJobStarted(); jobStarted = true }
                        self.stateChanged(state)
                    }, currentTime: currentTime).run(id: id, pickupTimeout: 5 * 60)
            } catch {
                let cause: any Error
                if let interruption = authorization.failure { cause = interruption }
                else if case let ProcessExecutionError.cancelled(_, _, coordinator as ConnectedRunnerError) = error { cause = coordinator }
                else { cause = jobStarted ? (ConnectedAssignmentFailure(error) ?? error) : error }
                failure = cause
                if !jobStarted { preStartFailed(cause) }
            }
            let graceful = (failure as? ConnectedExecutionError) == .reclaimed
                || (failure as? ConnectedExecutionError) == .operatorAborted || (failure.map(isCancellation) ?? false)
            authorization.stop()
            if let interruption = failure as? ConnectedExecutionError, interruption.isOwnerInterruption {
                stateChanged(.interrupted(id, reason: interruption))
            } else if let failure, !isCancellation(failure), (failure as? ConnectedRunnerError)?.httpStatus != 410 {
                stateChanged(.executionStopped(id, reason: describeError(failure)))
            }
            if machineMayExist {
                if graceful { backend.gracefulStopRunner(id) }
                try cleanUp(step: .machine, after: failure) { try destroyGuest(id, releaseCapacity: releaseCapacity) }
            } else {
                releaseCapacity()
                stateChanged(.capacityReleased(id))
            }
            absent = id; releaseOnExit = false
            try cleanUp(step: .githubRunner, after: failure) { try acknowledgeConnectedRunner(offer, complete: complete) }
            try cleanUp(step: .leaseRecord, after: failure) { try store.clear() }
            absent = nil
            stateChanged(.cleanupCompleted(id))
            if let failure, !isContainedConnectedFailure(failure) { throw failure }
        }
    }

    private func destroyGuest(_ id: RunnerID, releaseCapacity: () -> Void) throws {
        try backend.destroy(id) {
            releaseCapacity()
            stateChanged(.capacityReleased(id))
        }
    }

    private func cleanUp(step: RunnerSessionCleanupStep, after failure: (any Error)?, operation: () throws -> Void) throws {
        do { try operation() } catch {
            guard let failure else { throw error }
            throw RunnerSessionError.operationAndCleanupFailed(operation: failure, cleanup: [.init(step: step, error: error)])
        }
    }
}

struct ConnectedAssignmentFailure: Error, LocalizedError {
    let underlying: any Error
    init?(_ error: any Error) {
        switch error {
        case ProcessExecutionError.timedOut, ProcessExecutionError.nonZeroExit, ProcessExecutionError.terminatedBySignal,
             RunnerAssignmentError.invalidStatus, RunnerAssignmentError.listenerFailed, RunnerNetworkRelayError.exited,
             MacOSVirtualizationProbeError.stoppedUnexpectedly, MacOSVirtualizationProbeError.virtualMachineFailed:
            underlying = error
        default: return nil
        }
    }
    var errorDescription: String? { describeError(underlying) }
}

func isContainedConnectedFailure(_ error: any Error) -> Bool {
    error is ConnectedExecutionError || error is ConnectedAssignmentFailure || (error as? ConnectedRunnerError)?.httpStatus == 410
}

extension ConnectedLease {
    func requireRecoveryIdentity(server: String, deviceID: String) throws {
        guard try ConnectedHTTPClient.serverURL(self.server) == ConnectedHTTPClient.serverURL(server),
              self.deviceID == deviceID else { throw ConnectedRunnerError.identityChanged }
    }
}

func withConnectedRunnerActivity(_ runner: String, operation: () throws -> Void) rethrows {
    let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "yieldd runner \(runner)")
    defer { ProcessInfo.processInfo.endActivity(activity) }
    try operation()
}

func acknowledgeConnectedRunner(_ offer: ConnectedOffer, complete: (ConnectedOffer) throws -> Void) throws {
    do { try complete(offer) } catch ConnectedRunnerError.http(409, _, _) {
        throw ConnectedRunnerError.registrationReconciliationRequired(offer.runner)
    }
}

func applyLinuxCPUQuota(backend: any RunnerBackend, quotaLock: NSLock, resolveID: () -> RunnerID?, initial: Bool,
                        resolveCPUs: () -> Int?, onApplied: (RunnerID) -> Void, onWarning: (RunnerID, String) -> Void) {
    quotaLock.withLock {
        guard let id = resolveID() else { return }
        do {
            var requested = false
            try backend.applyResolvedCPUQuota({ let target = resolveCPUs(); requested = target != nil; return target }, on: id)
            if requested { onApplied(id) }
        } catch let ProcessExecutionError.nonZeroExit(_, res) where res.terminationStatus == 2 {
            onWarning(id, unsupportedQuotaMessage(id))
        } catch AppleContainerBackendError.notReady where !initial {
            // Guest has not finished booting yet; startup applies the latest quota under quotaLock.
        } catch {
            onWarning(id, initial
                ? "Failed to apply initial Linux CPU quota for \(id.value); continuing with default vCPUs: \(describeError(error))"
                : "Failed to apply Linux CPU quota for \(id.value): \(describeError(error))")
        }
    }
}

func unsupportedQuotaMessage(_ id: RunnerID) -> String {
    "Guest image for \(id.value) does not support runtime CPU quotas (yieldd-runner-control cpu exited 2); rebuild the Linux guest image to enable Meeting Mode CPU caps."
}
