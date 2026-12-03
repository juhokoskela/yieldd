import Darwin
import Foundation
import os
import Synchronization

private let signalMonitorInstalled = Mutex(false)

final class SignalMonitor: @unchecked Sendable {
    private let interruption = OSAllocatedUnfairLock<SignalInterruption?>(initialState: nil)
    private let received = DispatchSemaphore(value: 0)
    private let sources: [any DispatchSourceSignal]
    private let previousHandlers: [(signal: Int32, handler: sig_t?)]

    init(signals: [Int32] = [SIGINT, SIGTERM, SIGHUP], signalReceived: @escaping @Sendable (Int32) -> Void = { _ in }) throws {
        guard signalMonitorInstalled.withLock({ guard !$0 else { return false }; $0 = true; return true }) else {
            throw SignalMonitorError.alreadyInstalled
        }
        let interruption = self.interruption
        let received = self.received
        let queue = DispatchQueue(label: "dev.yieldd.signal-monitor")
        var sources: [any DispatchSourceSignal] = []
        var handlers: [(signal: Int32, handler: sig_t?)] = []
        do {
            for sig in signals {
                let previous: sig_t? = signal(sig, SIG_IGN)
                guard previous.map({ unsafeBitCast($0, to: UInt.self) != unsafeBitCast(SIG_ERR, to: UInt.self) }) ?? true else {
                    throw lastPOSIXError()
                }
                handlers.append((sig, previous))
                let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                source.setEventHandler { [interruption, received] in
                    interruption.withLock { if $0 == nil { $0 = SignalInterruption(signal: sig) } }
                    received.signal()
                    signalReceived(sig)
                }
                source.resume()
                sources.append(source)
            }
        } catch {
            Self.teardown(sources: sources, handlers: handlers)
            throw error
        }
        self.sources = sources
        self.previousHandlers = handlers
    }

    deinit { Self.teardown(sources: sources, handlers: previousHandlers) }

    func check() throws {
        if let err = interruption.withLock({ $0 }) { throw err }
    }

    func wait(for interval: TimeInterval) throws {
        precondition(interval.isFinite && interval >= 0)
        try check()
        _ = received.wait(timeout: .now() + .milliseconds(Int((interval * 1_000).rounded(.up))))
        try check()
    }

    private static func teardown(sources: [any DispatchSourceSignal], handlers: [(signal: Int32, handler: sig_t?)]) {
        for source in sources { source.cancel() }
        for prev in handlers.reversed() { _ = signal(prev.signal, prev.handler) }
        signalMonitorInstalled.withLock { $0 = false }
    }
}

struct SignalInterruption: Error, Equatable, LocalizedError {
    let signal: Int32
    var errorDescription: String? { "Interrupted by signal \(signal)." }
}

enum SignalMonitorError: Error, Equatable, LocalizedError {
    case alreadyInstalled
    var errorDescription: String? { "A signal monitor is already active." }
}
