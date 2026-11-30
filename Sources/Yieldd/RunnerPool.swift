import Dispatch
import Foundation

struct RunnerPool: Sendable {
    static let maximumSlots = 16

    private let stop: RunnerPoolStop

    init(stop: RunnerPoolStop) {
        self.stop = stop
    }

    func run<Slot: Sendable>(
        slots: [Slot],
        runSlot: @escaping @Sendable (Slot, RunnerPoolStop) throws -> Void
    ) throws {
        precondition(!slots.isEmpty)

        let group = DispatchGroup()
        let failure = RunnerPoolFailure()
        for (index, slot) in slots.enumerated() {
            group.enter()
            DispatchQueue(label: "dev.yieldd.runner-slot.\(index)").async {
                defer { group.leave() }
                do {
                    try runSlot(slot, stop)
                } catch {
                    failure.record(error)
                    stop.request()
                }
            }
        }
        group.wait()

        if let error = failure.value {
            throw error
        }
    }
}

final class RunnerPoolStop: @unchecked Sendable {
    private var generation: UInt64 = 0
    private var pollSignals: [UUID: DispatchSemaphore] = [:]

    private let condition = NSCondition()
    private let shutdownTimeout: TimeInterval?
    private let onStop: @Sendable () -> Void
    private var requested = false
    private var stopDeadline: DispatchTime?
    private var signalMonitor: SignalMonitor?

    init(shutdownTimeout: TimeInterval? = nil, onStop: @escaping @Sendable () -> Void = {}) {
        if let shutdownTimeout {
            precondition(shutdownTimeout.isFinite && shutdownTimeout > 0)
        }
        self.shutdownTimeout = shutdownTimeout
        self.onStop = onStop
    }

    static func monitoringSignals(
        shutdownTimeout: TimeInterval? = nil,
        onStop: @escaping @Sendable () -> Void = {}
    ) throws -> RunnerPoolStop {
        let stop = RunnerPoolStop(shutdownTimeout: shutdownTimeout, onStop: onStop)
        stop.signalMonitor = try SignalMonitor(signalReceived: { [weak stop] _ in
            stop?.request()
        })
        return stop
    }

    func request() {
        let firstRequest = condition.withLock {
            guard !requested else {
                condition.broadcast()
                return false
            }
            if let shutdownTimeout {
                stopDeadline = DispatchTime.now() + .milliseconds(
                    Int((shutdownTimeout * 1_000).rounded(.up))
                )
            }
            requested = true
            for signal in pollSignals.values { signal.signal() }
            condition.broadcast()
            return true
        }
        if firstRequest { onStop() }
    }

    func check() throws {
        let shouldStop = condition.withLock { requested }
        if shouldStop {
            throw CancellationError()
        }
    }

    func executionDeadline() -> DispatchTime? {
        condition.withLock { stopDeadline }
    }

    func waitUntilRequested() {
        condition.withLock {
            while !requested { condition.wait() }
        }
    }

    func withPollSignal<T>(_ signal: DispatchSemaphore, perform: () throws -> T) rethrows -> T {
        let key = UUID()
        condition.withLock { pollSignals[key] = signal }
        defer { _ = condition.withLock { pollSignals.removeValue(forKey: key) } }
        return try perform()
    }

    func wake() {
        condition.withLock {
            for signal in pollSignals.values { signal.signal() }
            generation &+= 1
            condition.broadcast()
        }
    }

    func wait(for interval: TimeInterval) throws {
        try wait(for: interval, while: { true })
    }

    func wait(for interval: TimeInterval, while shouldWait: () throws -> Bool) throws {
        precondition(interval.isFinite && interval >= 0)
        let deadline = continuousMonotonicSeconds() + interval
        while true {
            let observed = try condition.withLock {
                if requested { throw CancellationError() }
                return generation
            }
            guard try shouldWait() else { return }
            let remaining = deadline - continuousMonotonicSeconds()
            guard remaining > 0 else { return }
            // Check the generation again after the predicate, so changes in between cannot be lost.
            condition.withLock {
                if !requested && observed == generation {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
                }
            }
        }
    }
}

private final class RunnerPoolFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?

    var value: (any Error)? {
        lock.withLock { error }
    }

    func record(_ error: any Error) {
        lock.withLock {
            guard self.error == nil else {
                return
            }
            self.error = error
        }
    }
}
