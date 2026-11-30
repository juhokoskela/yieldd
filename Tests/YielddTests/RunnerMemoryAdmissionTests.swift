import Dispatch
import Foundation
import Synchronization
import Testing
@testable import Yieldd

@Test(arguments: [(HostMemoryPressure.normal, RunnerMemoryAllocation.full), (.warning, .constrained), (.unknown, .constrained)])
func pressureMapsToExpectedMemoryAllocation(pressure: HostMemoryPressure, expected: RunnerMemoryAllocation) throws {
    let admission = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { pressure })
    #expect(try admission.acquire(reserving: 12 * .gib).allocation == expected)
}

@Test
func concurrentAdmissionAndCriticalPressureWaitAndCancel() throws {
    let blocked = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
    let result = Mutex<Result<RunnerMemoryReservation, any Error>?>(nil)
    let a1 = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { .normal })
    let first = try a1.acquire(reserving: 12 * .gib)
    DispatchQueue.global().async {
        let acquired = Result { try a1.acquire(reserving: 12 * .gib, onBlocked: { blocked.signal() }) }
        result.withLock { $0 = acquired }
        finished.signal()
    }
    try #require(blocked.wait(timeout: .now() + 1) == .success)
    a1.release(first)
    try #require(finished.wait(timeout: .now() + 1) == .success)
    a1.release(try #require(result.withLock { $0 }).get())

    let pressure = Mutex(HostMemoryPressure.critical), b2 = DispatchSemaphore(value: 0), f2 = DispatchSemaphore(value: 0)
    let r2 = Mutex<Result<RunnerMemoryReservation, any Error>?>(nil)
    let a2 = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { pressure.withLock { $0 } })
    DispatchQueue.global().async {
        let acquired = Result { try a2.acquire(reserving: 12 * .gib, onBlocked: { b2.signal() }) }
        r2.withLock { $0 = acquired }
        f2.signal()
    }
    try #require(b2.wait(timeout: .now() + 1) == .success)
    pressure.withLock { $0 = .normal }
    try #require(f2.wait(timeout: .now() + 1) == .success)
    let res2 = try #require(r2.withLock { $0 }).get()
    #expect(res2.allocation == .full)
    a2.release(res2)

    pressure.withLock { $0 = .critical }; var notifications = 0
    _ = try a2.acquire(reserving: 12 * .gib, onBlocked: { notifications += 1; pressure.withLock { $0 = .normal } })
    #expect(notifications == 1)

    let cancelled = Mutex(false)
    let a3 = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { .critical })
    #expect(throws: CancellationError.self) {
        try a3.acquire(reserving: 12 * .gib, checkCancellation: { if cancelled.withLock({ $0 }) { throw CancellationError() } },
                       onBlocked: { cancelled.withLock { $0 = true } })
    }
}

@Test
func impossibleReservationAndMixedReservationsShareBudget() throws {
    let small = RunnerMemoryAdmission(physicalMemoryBytes: 12 * .gib, readMemoryPressure: { .normal })
    let expected = RunnerMemoryAdmissionError.insufficientHostMemory(requiredBytes: 10 * .gib, budgetBytes: 9 * .gib)
    #expect(throws: expected) { try small.validateCapacity(reserving: 10 * .gib) }
    #expect(throws: expected) { try small.acquire(reserving: 10 * .gib) }

    let admission = RunnerMemoryAdmission(physicalMemoryBytes: 32 * .gib, readMemoryPressure: { .normal })
    let linux = try admission.acquireWithoutWaiting(reserving: 12 * .gib)
    let mac = try admission.acquireWithoutWaiting(reserving: 8 * .gib)
    #expect(linux.bytes == 12 * .gib && mac.bytes == 8 * .gib)
    admission.release(mac)
    let replacement = try admission.acquireWithoutWaiting(reserving: 8 * .gib)
    var blocked = false
    #expect(throws: CancellationError.self) {
        try admission.acquire(reserving: 8 * .gib, checkCancellation: { if blocked { throw CancellationError() } }, onBlocked: { blocked = true })
    }
    #expect(blocked)
    admission.release(linux)
    let secondMac = try admission.acquireWithoutWaiting(reserving: 8 * .gib)
    admission.release(replacement); admission.release(secondMac)
    admission.release(try admission.acquireWithoutWaiting(reserving: 24 * .gib))
}

@Test
func decodesDispatchMemoryPressureValues() {
    #expect(HostMemoryPressure(dispatchSourceRawValue: UInt32(DispatchSource.MemoryPressureEvent.normal.rawValue)) == .normal)
    #expect(HostMemoryPressure(dispatchSourceRawValue: UInt32(DispatchSource.MemoryPressureEvent.warning.rawValue)) == .warning)
    #expect(HostMemoryPressure(dispatchSourceRawValue: UInt32(DispatchSource.MemoryPressureEvent.critical.rawValue)) == .critical)
    #expect(HostMemoryPressure(dispatchSourceRawValue: 0) == .unknown)
}
