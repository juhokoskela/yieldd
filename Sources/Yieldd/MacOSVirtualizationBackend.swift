import Dispatch
import Foundation

final class MacOSVirtualizationBackend: RunnerBackend, @unchecked Sendable {
    let platform = RunnerPlatform.macOS
    private final class Guest {
        enum Phase { case relayOnly, booting(any MacOSVirtualMachineControlling), ready(any MacOSVirtualMachineControlling) }
        let relay: any RunnerNetworkRelaying, ssh: MacOSGuestSSH
        var phase: Phase = .relayOnly
        init(relay: any RunnerNetworkRelaying, ssh: MacOSGuestSSH) { self.relay = relay; self.ssh = ssh }
        var machine: (any MacOSVirtualMachineControlling)? {
            switch phase { case .relayOnly: nil; case let .booting(m), let .ready(m): m }
        }
    }

    private let templateURL: URL, clones: MacOSRunnerCloneStore, executor: any ProcessExecuting, network: any RunnerNetworking
    private let requireEntitlement: () throws -> Void, loadStorage: () throws -> RunnerStorage?
    private let makeMachine: (URL, UInt64, URL) throws -> any MacOSVirtualMachineControlling
    private let checkCancellation: () throws -> Void, wait: (TimeInterval) throws -> Void
    private let maximumExecutionDeadline: () -> DispatchTime?, bootTimeout: TimeInterval, stopTimeout: TimeInterval
    private let lock = NSLock(), stateLock = NSLock()
    private var guests: [RunnerID: Guest] = [:]

    init(
        stateDirectory: URL, templateURL: URL, cloneRootURL: URL, executor: any ProcessExecuting,
        network: (any RunnerNetworking)? = nil, checkCancellation: @escaping () throws -> Void = {},
        wait: @escaping (TimeInterval) throws -> Void = Thread.sleep(forTimeInterval:),
        maximumExecutionDeadline: @escaping () -> DispatchTime? = { nil },
        bootTimeout: TimeInterval = MacOSVirtualMachineLifecycle.bootTimeout,
        stopTimeout: TimeInterval = MacOSVirtualMachineLifecycle.stopTimeout,
        requireEntitlement: @escaping () throws -> Void = VirtualizationEntitlement.requireCurrentProcess,
        loadStorage: (() throws -> RunnerStorage?)? = nil,
        makeMachine: @escaping (URL, UInt64, URL) throws -> any MacOSVirtualMachineControlling =
            { try MacOSVirtualMachineLifecycle.makeMachine(bundleURL: $0, memoryBytes: $1, networkSocketURL: $2) }
    ) throws {
        self.templateURL = templateURL.resolvingSymlinksInPath()
        clones = MacOSRunnerCloneStore(rootURL: cloneRootURL.resolvingSymlinksInPath())
        try Self.validateTemplateLocation(self.templateURL, cloneRootURL: clones.rootURL)
        self.executor = executor
        self.network = try network ?? RunnerNetwork(stateDirectory: stateDirectory, platform: .macOS)
        self.checkCancellation = checkCancellation; self.wait = wait
        self.maximumExecutionDeadline = maximumExecutionDeadline
        self.bootTimeout = bootTimeout; self.stopTimeout = stopTimeout
        self.requireEntitlement = requireEntitlement
        self.loadStorage = loadStorage ?? { try RunnerStorage.validated(in: stateDirectory, executor: executor) }
        self.makeMachine = makeMachine
    }

    static func validateTemplateLocation(_ templateURL: URL, cloneRootURL: URL) throws {
        if templateURL.resolvingSymlinksInPath().pathComponents.starts(with: cloneRootURL.resolvingSymlinksInPath().pathComponents) {
            throw MacOSVirtualizationBackendError.templateInsideCloneRoot
        }
    }

    static func validateTemplate(at templateURL: URL) throws {
        try MacOSVirtualizationProbeClone.validateTemplate(at: templateURL)
        try MacOSGuestSSH.validateTemplate(at: templateURL)
    }

    func prepare() throws { try loadStorage()?.validateMacOS(template: templateURL, clones: clones.rootURL) }
    func create(id: RunnerID, memory: RunnerMemoryAllocation) throws { try create(id: id, memory: memory, recordIntent: {}) }

    func create(id: RunnerID, memory: RunnerMemoryAllocation, recordIntent: () throws -> Void) throws {
        try lock.withLock {
            try requireEntitlement(); try checkCancellation(); try prepare()
            _ = try clones.bundleURL(for: id); try Self.validateTemplate(at: templateURL)
            if let guest = stateLock.withLock({ guests[id] }), case let .ready(m) = guest.phase, case .running = m.state, guest.relay.isRunning { return }
            try recordIntent()
            try destroyLocked(id)
            do {
                let clone = try MacOSVirtualizationProbeClone.create(templateURL: templateURL, cloneRootURL: clones.rootURL, id: id)
                try checkCancellation()
                let relay = try network.start(for: id, checkCancellation: checkCancellation)
                let ssh = MacOSGuestSSH(templateURL: templateURL, socketURL: relay.sshSocketURL, executor: executor)
                let guest = Guest(relay: relay, ssh: ssh)
                stateLock.withLock { guests[id] = guest }
                let checkGuest = { try self.checkCancellation(); try relay.check() }
                try checkGuest()
                let machine = try makeMachine(clone.url, MacOSVirtualMachineLifecycle.memoryBytes(for: memory), relay.socketURL)
                stateLock.withLock { guest.phase = .booting(machine) }
                try checkGuest()
                let completion = VirtualMachineCompletion<Void>()
                machine.start(completion: completion.complete)
                try completion.wait(operation: "starting the macOS virtual machine", deadline: continuousMonotonicSeconds() + bootTimeout, checkCancellation: checkGuest)
                let checkRunning = { try checkGuest(); try MacOSVirtualMachineLifecycle.requireRunning(machine) }
                try MacOSGuestConnection(ssh: ssh).waitUntilReady(checkCancellation: checkRunning, wait: wait)
                try checkRunning()
                stateLock.withLock { guest.phase = .ready(machine) }
            } catch {
                do { try destroyLocked(id) }
                catch let cleanup { throw MacOSVirtualizationProbeError.operationAndCleanupFailed(operation: error, cleanup: cleanup) }
                throw error
            }
        }
    }

    @discardableResult func exec(_ arguments: [String], standardInput: Data?, timeout: TimeInterval?,
                                 outputCapture: ProcessOutputCapture, as user: RunnerGuestUser, on id: RunnerID) throws -> ProcessResult {
        try checkCancellation()
        let (ssh, relay, machine) = try stateLock.withLock {
            guard let guest = guests[id], case let .ready(m) = guest.phase else { throw MacOSVirtualizationBackendError.notReady(id) }
            return (guest.ssh, guest.relay, m)
        }
        try relay.check(); try MacOSVirtualMachineLifecycle.requireRunning(machine)
        let command = if let exe = arguments.first, exe == "yieldd-configure-runner" || exe == "yieldd-runner-control" {
            ["/Users/runner/bin/\(exe)"] + arguments.dropFirst()
        } else { arguments }
        return try ssh.execute(command, standardInput: standardInput, timeout: timeout, outputCapture: outputCapture)
    }

    func severNetwork(_ id: RunnerID, deadline: DispatchTime) {
        try? stateLock.withLock { guests[id]?.relay }?.stop(deadline: deadline)
    }

    func gracefulStopRunner(_ id: RunnerID) {
        let target: (MacOSGuestSSH, any RunnerNetworkRelaying, any MacOSVirtualMachineControlling)? = stateLock.withLock {
            guard let g = guests[id], case let .ready(m) = g.phase else { return nil }; return (g.ssh, g.relay, m)
        }
        guard let (ssh, relay, m) = target, relay.isRunning, case .running = m.state else { return }
        _ = try? ssh.execute(["/Users/runner/bin/yieldd-runner-control", "stop"], timeout: 4, outputCapture: .tail(maxBytes: 4096), cancellable: false)
    }

    func destroy(_ id: RunnerID) throws { try destroy(id, guestRemoved: {}) }

    func destroy(_ id: RunnerID, guestRemoved: () -> Void) throws {
        try lock.withLock { _ = try clones.bundleURL(for: id); try destroyLocked(id, guestRemoved: guestRemoved) }
    }

    private func destroyLocked(_ id: RunnerID, guestRemoved: () -> Void = {}) throws {
        var failures: [RunnerSessionCleanupFailure] = []
        if let guest = stateLock.withLock({ guests[id] }) {
            // Revoke networking even when the VM cannot stop; retain the journal until all cleanup succeeds.
            var stopped = true
            do { try guest.relay.stop(deadline: maximumExecutionDeadline()) }
            catch { failures.append(.init(step: .network, error: error)) }
            if let machine = guest.machine {
                do {
                    try MacOSVirtualMachineLifecycle.forceStop(machine, timeout: stopTimeout) {
                        if let deadline = self.maximumExecutionDeadline(), DispatchTime.now() >= deadline {
                            throw MacOSVirtualizationProbeError.timedOut(operation: "cleaning up the macOS runner")
                        }
                    }
                } catch {
                    stopped = false
                    failures.append(.init(step: .machine, error: error))
                }
            }
            if stopped {
                stateLock.withLock { guest.phase = .relayOnly }
                guestRemoved()
            }
            if !stopped || guest.relay.isRunning {
                if failures.isEmpty { failures.append(.init(step: .network, error: RunnerNetworkRelayError.stopTimedOut)) }
                try throwBackendCleanupFailures(failures)
            }
            if failures.isEmpty { stateLock.withLock { _ = guests.removeValue(forKey: id) } }
        } else {
            guestRemoved()
        }
        do {
            try loadStorage()?.validatePath(clones.rootURL)
            try clones.remove(id)
        } catch { failures.append(.init(step: .machine, error: error)) }
        try throwBackendCleanupFailures(failures)
    }
}

enum MacOSVirtualizationBackendError: Error, LocalizedError {
    case notReady(RunnerID), templateInsideCloneRoot

    var errorDescription: String? {
        switch self {
        case let .notReady(id): "macOS runner \(id.value) is not ready."
        case .templateInsideCloneRoot: "Move the macOS template outside the managed runner clone directory before retrying. Subsequent recovery commands may delete templates stored there."
        }
    }
}
