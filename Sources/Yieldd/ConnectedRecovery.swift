import Foundation

private func destroyConnectedGuest(
    store: ConnectedRunnerStore,
    id: RunnerID,
    directory: URL,
    executor: ProcessExecutor,
    makeCloneStore: ((RunnerCloneKind) throws -> MacOSRunnerCloneStore)?,
    resolveContainer: () throws -> URL,
    maximumExecutionDeadline: @escaping () -> DispatchTime?
) throws {
    try withConnectedRunnerActivity(id.value) {
        switch store.platform {
        case .macOS:
            try removeMacOSRunnerFiles(id, in: directory, executor: executor, makeCloneStore: makeCloneStore)
        case .linux:
            let container = try resolveContainer()
            try AppleContainerSystem(containerURL: container, executor: executor, stateDirectory: directory).start()
            try AppleContainerBackend(containerURL: container, executor: executor, stateDirectory: directory,
                                      maximumExecutionDeadline: maximumExecutionDeadline).destroy(id)
        }
    }
}

/// Single-pass startup recovery: destroys any locally persisted guest machines/clones first
/// (before calling `loadToken`, so a locked Keychain cannot leave an orphaned container running),
/// then loads credentials and finishes remote `/v1/complete` acknowledgements for the staged leases.
@discardableResult
func recoverConnectedPlatforms(
    directory: URL, server: URL, deviceID: String, token: String,
    confirmation: String?, stop: RunnerPoolStop,
    makeCloneStore: ((RunnerCloneKind) throws -> MacOSRunnerCloneStore)? = nil,
    resolveContainer: () throws -> URL = { try ExecutableLocator().locate("container") },
    output: RunnerServiceOutput = .terminal, control: ConnectedAgentControl? = nil
) throws -> String {
    try recoverConnectedPlatforms(
        directory: directory, server: server, deviceID: deviceID, loadToken: { token },
        confirmation: confirmation, stop: stop, makeCloneStore: makeCloneStore,
        resolveContainer: resolveContainer, output: output, control: control
    )
}

@discardableResult
func recoverConnectedPlatforms(
    directory: URL, server: URL, deviceID: String, loadToken: () throws -> String,
    confirmation: String?, stop: RunnerPoolStop,
    makeCloneStore: ((RunnerCloneKind) throws -> MacOSRunnerCloneStore)? = nil,
    resolveContainer: () throws -> URL = { try ExecutableLocator().locate("container") },
    output: RunnerServiceOutput = .terminal, control: ConnectedAgentControl? = nil
) throws -> String {
    let leases = ConnectedRunnerStore.all(in: directory).compactMap { try? $0.load() }
    if !leases.isEmpty {
        control?.recovering(leases)
    }
    typealias Staged = (ConnectedRunnerStore, ConnectedOffer)
    var staged: [Staged] = []
    var firstFailure: (any Error)?
    let executor = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: stop.executionDeadline)
    for store in ConnectedRunnerStore.all(in: directory) {
        try stop.check()
        do {
            guard let lease = try store.load() else { continue }
            if let confirmation, lease.offer.runner != confirmation { continue }
            try lease.requireRecoveryIdentity(server: server.absoluteString, deviceID: deviceID)
            let id = RunnerID(value: lease.offer.runner)
            try destroyConnectedGuest(
                store: store,
                id: id,
                directory: directory,
                executor: executor,
                makeCloneStore: makeCloneStore,
                resolveContainer: resolveContainer,
                maximumExecutionDeadline: stop.executionDeadline
            )
            staged.append((store, lease.offer))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            firstFailure = firstFailure ?? error
            output.error(describeError(error))
        }
    }
    if staged.isEmpty, confirmation != nil, firstFailure == nil { throw ConnectedRunnerError.confirmationMismatch }
    let token = confirmation == nil ? try loadToken() : ""
    typealias Pending = (ConnectedRunnerStore, ConnectedOffer, ConnectedHTTPClient?)
    var pending: [Pending] = staged.map { store, offer in
        let workerID = store.platform.connectedWorkerID(slot: store.slot)
        let client = confirmation == nil ? ConnectedHTTPClient(server: server, deviceID: deviceID, token: token,
            platform: store.platform, slot: store.slot, checkCancellation: stop.check,
            maximumExecutionDeadline: stop.executionDeadline,
            connectionChanged: { state, error in control?.connection(worker: workerID, state: state, error: error) }) : nil
        return (store, offer, client)
    }
    while !pending.isEmpty {
        var retry: [Pending] = []
        for (store, offer, client) in pending {
            try stop.check()
            let workerID = store.platform.connectedWorkerID(slot: store.slot)
            do {
                if let client {
                    try acknowledgeConnectedRunner(offer, complete: client.complete)
                }
                try store.clear()
                control?.finishAssignment(worker: workerID)
            } catch where isTransientConnectedFailure(error) {
                retry.append((store, offer, client))
                output.info("Retrying cleanup acknowledgement for \(offer.runner): \(describeError(error))")
            } catch {
                firstFailure = firstFailure ?? error
                output.error(describeError(error))
            }
        }
        pending = retry
        if !pending.isEmpty { try stop.wait(for: 5) }
    }
    if let firstFailure { throw firstFailure }
    return token
}
