import Dispatch
import Foundation
import Synchronization

struct RunnerPool: Sendable {
    static let maximumSlots = 16
    private let stop: RunnerPoolStop

    init(stop: RunnerPoolStop) { self.stop = stop }

    func run<Slot: Sendable>(slots: [Slot], runSlot: @escaping @Sendable (Slot, RunnerPoolStop) throws -> Void) throws {
        precondition(!slots.isEmpty)
        let group = DispatchGroup()
        let failure = Mutex<(any Error)?>(nil)
        for (index, slot) in slots.enumerated() {
            group.enter()
            DispatchQueue(label: "dev.yieldd.runner-slot.\(index)").async {
                defer { group.leave() }
                do { try runSlot(slot, stop) }
                catch {
                    failure.withLock { first in
                        if first == nil || (first.map(isCancellation) == true && !isCancellation(error)) {
                            first = error
                        }
                    }
                    stop.request()
                }
            }
        }
        group.wait()
        if let error = failure.withLock({ $0 }) { throw error }
    }
}

// A single waiter needs one pending notification even when several producers signal it.
final class RunnerWakeSignal: @unchecked Sendable {
    private let pending = Mutex(false)
    private let semaphore = DispatchSemaphore(value: 0)

    func signal() {
        pending.withLock {
            guard !$0 else { return }
            $0 = true
            semaphore.signal()
        }
    }

    @discardableResult
    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        let result = semaphore.wait(timeout: timeout)
        if result == .success { pending.withLock { $0 = false } }
        return result
    }
}

final class RunnerPoolStop: @unchecked Sendable {
    private var waiters: [ObjectIdentifier: RunnerWakeSignal] = [:]
    private let condition = NSCondition()
    private let shutdownTimeout: TimeInterval?
    private let onStop: @Sendable () -> Void
    private var requested = false
    private var stopDeadline: DispatchTime?
    private var signalMonitor: SignalMonitor?

    init(shutdownTimeout: TimeInterval? = nil, onStop: @escaping @Sendable () -> Void = {}) {
        if let shutdownTimeout { precondition(shutdownTimeout.isFinite && shutdownTimeout > 0) }
        self.shutdownTimeout = shutdownTimeout
        self.onStop = onStop
    }

    static func monitoringSignals(shutdownTimeout: TimeInterval? = nil, onStop: @escaping @Sendable () -> Void = {}) throws -> RunnerPoolStop {
        let stop = RunnerPoolStop(shutdownTimeout: shutdownTimeout, onStop: onStop)
        stop.signalMonitor = try SignalMonitor(signalReceived: { [weak stop] _ in stop?.request() })
        return stop
    }

    func request() {
        let first = condition.withLock {
            guard !requested else { condition.broadcast(); return false }
            if let shutdownTimeout {
                stopDeadline = .now() + .milliseconds(Int((shutdownTimeout * 1_000).rounded(.up)))
            }
            requested = true
            for signal in waiters.values { signal.signal() }
            condition.broadcast()
            return true
        }
        if first { onStop() }
    }

    func check() throws { if condition.withLock({ requested }) { throw CancellationError() } }
    func executionDeadline() -> DispatchTime? { condition.withLock { stopDeadline } }
    func waitUntilRequested() { condition.withLock { while !requested { condition.wait() } } }

    func withWakeSignal<T>(_ signal: RunnerWakeSignal, perform: () throws -> T) rethrows -> T {
        let key = ObjectIdentifier(signal)
        condition.withLock { waiters[key] = signal }
        defer { _ = condition.withLock { waiters.removeValue(forKey: key) } }
        return try perform()
    }

    func wake() {
        condition.withLock { for signal in waiters.values { signal.signal() } }
    }

    func wait(for interval: TimeInterval) throws { try wait(for: interval, while: { true }) }

    func wait(for interval: TimeInterval, while shouldWait: () throws -> Bool) throws {
        precondition(interval.isFinite && interval >= 0)
        let deadline = continuousMonotonicSeconds() + interval
        let signal = RunnerWakeSignal()
        // Register before checking eligibility so a concurrent transition wakes this wait.
        try withWakeSignal(signal) {
            while true {
                try check()
                guard try shouldWait() else { return }
                let remaining = deadline - continuousMonotonicSeconds()
                guard remaining > 0 else { return }
                signal.wait(timeout: .now() + remaining)
            }
        }
    }
}
