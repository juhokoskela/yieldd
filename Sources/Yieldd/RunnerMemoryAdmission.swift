import Foundation

struct RunnerMemoryReservation: Equatable, Sendable { let allocation: RunnerMemoryAllocation; let bytes: UInt64 }

final class RunnerMemoryAdmission: @unchecked Sendable {
    private let condition = NSCondition(), budgetBytes: UInt64, readMemoryPressure: @Sendable () -> HostMemoryPressure
    private var reservedBytes: UInt64 = 0

    init(physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
         readMemoryPressure: @escaping @Sendable () -> HostMemoryPressure = HostMemoryPressure.current) {
        budgetBytes = physicalMemoryBytes - physicalMemoryBytes / 4
        self.readMemoryPressure = readMemoryPressure
    }

    var status: RunnerMemoryStatus {
        condition.withLock { RunnerMemoryStatus(budgetBytes: budgetBytes, reservedBytes: reservedBytes, pressure: readMemoryPressure()) }
    }

    func connectedWorkerCount(for platform: RunnerPlatform) -> Int {
        Int(min(UInt64(platform.maximumSlots), budgetBytes / platform.memoryReservationBytes))
    }

    func validateCapacity(reserving bytes: UInt64) throws {
        precondition(bytes > 0)
        guard bytes <= budgetBytes else {
            throw RunnerMemoryAdmissionError.insufficientHostMemory(requiredBytes: bytes, budgetBytes: budgetBytes)
        }
    }

    func acquire(reserving bytes: UInt64, checkCancellation: () throws -> Void = {}, onBlocked: () -> Void = {}) throws -> RunnerMemoryReservation {
        var reported = false
        while true {
            try checkCancellation()
            if let reservation = try tryAcquire(reserving: bytes) { return reservation }
            if !reported { onBlocked(); reported = true }
            condition.withLock { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1)) }
        }
    }

    func release(_ reservation: RunnerMemoryReservation) {
        condition.withLock { precondition(reservation.bytes <= reservedBytes); reservedBytes -= reservation.bytes; condition.broadcast() }
    }

    func isAvailable(reserving bytes: UInt64) -> Bool { condition.withLock { availableAllocation(reserving: bytes) != nil } }

    func tryAcquire(reserving bytes: UInt64) throws -> RunnerMemoryReservation? {
        try validateCapacity(reserving: bytes)
        return condition.withLock {
            guard let allocation = availableAllocation(reserving: bytes) else { return nil }
            reservedBytes += bytes
            return RunnerMemoryReservation(allocation: allocation, bytes: bytes)
        }
    }

    private func availableAllocation(reserving bytes: UInt64) -> RunnerMemoryAllocation? {
        guard bytes <= budgetBytes - reservedBytes else { return nil }
        return switch readMemoryPressure() { case .normal: .full; case .warning, .unknown: .constrained; case .critical: nil }
    }
}

enum RunnerMemoryAdmissionError: Error, Equatable, LocalizedError {
    case insufficientHostMemory(requiredBytes: UInt64, budgetBytes: UInt64)

    var errorDescription: String? {
        switch self {
        case let .insufficientHostMemory(req, budget):
            let fmt: (UInt64) -> String = { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) }
            return "Runner provisioning requires a \(fmt(req)) memory reservation, but this host permits \(fmt(budget)). Configure fewer runner slots or use a host with more memory."
        }
    }
}
