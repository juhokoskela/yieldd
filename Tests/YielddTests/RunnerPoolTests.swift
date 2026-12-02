import Dispatch
import Foundation
import Synchronization
import Testing
@testable import Yieldd

private let firstPoolRepo = "owner/first", secondPoolRepo = "owner/second"

@Test
func poolRunsConcurrentMixedAndRepeatedSlots() throws {
    let b1 = TestBarrier(expected: 2), seen1 = Mutex<[String]>([])
    try RunnerPool(stop: RunnerPoolStop()).run(slots: [RunnerPlatform.linux, .macOS]) { platform, _ in
        seen1.withLock { $0.append(platform == .linux ? firstPoolRepo : secondPoolRepo) }
        try b1.arrive()
    }
    #expect(Set(seen1.withLock { $0 }) == [firstPoolRepo, secondPoolRepo])

    let b2 = TestBarrier(expected: 2), seen2 = Mutex<[String]>([])
    try RunnerPool(stop: RunnerPoolStop()).run(slots: [firstPoolRepo, firstPoolRepo]) { repo, _ in
        seen2.withLock { $0.append(repo) }
        try b2.arrive()
    }
    #expect(seen2.withLock { $0 } == [firstPoolRepo, firstPoolRepo])
}

@Test
func poolFailureCancelsOtherSlotsAndPreservesFirstError() {
    let barrier = TestBarrier(expected: 2), peerCancelled = Mutex(false)
    #expect(throws: TestFailure.runnerJob) {
        try RunnerPool(stop: RunnerPoolStop()).run(slots: [firstPoolRepo, secondPoolRepo]) { repo, stop in
            try barrier.arrive()
            if repo == firstPoolRepo { throw TestFailure.runnerJob }
            do { try stop.wait(for: 5); throw TestFailure.unexpectedBackendCall }
            catch is CancellationError { peerCancelled.withLock { $0 = true } }
        }
    }
    #expect(peerCancelled.withLock { $0 })
}

@Test
func poolReportsCleanupFailureAfterAnotherSlotHasCancelled() {
    let conflict = ConnectedRunnerError.registrationReconciliationRequired(testRunnerName)
    let pool = RunnerPool(stop: RunnerPoolStop())
    #expect(throws: conflict) {
        try pool.run(slots: [0, 1]) { slot, stop in
            if slot == 0 { throw CancellationError() }
            stop.waitUntilRequested()
            throw conflict
        }
    }
}

@Test
func poolStopDeadlineCapacityWaitAndWakeupSemantics() throws {
    let stop = RunnerPoolStop(shutdownTimeout: 1)
    #expect(stop.executionDeadline() == nil)
    stop.request()
    let deadline = try #require(stop.executionDeadline())
    stop.request()
    #expect(stop.executionDeadline() == deadline)
    #expect(throws: CancellationError.self) { try stop.check() }

    let blocked = DispatchSemaphore(value: 0), cancelled = DispatchSemaphore(value: 0)
    let admission = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { .normal })
    let reservation = try admission.acquire(reserving: RunnerPlatform.linux.memoryReservationBytes)
    let stop2 = RunnerPoolStop()
    DispatchQueue.global().async {
        do {
            _ = try admission.acquire(reserving: RunnerPlatform.linux.memoryReservationBytes, checkCancellation: stop2.check, onBlocked: { blocked.signal() })
            Issue.record("Stopped admission must not succeed")
        } catch is CancellationError { cancelled.signal() } catch { Issue.record("Unexpected: \(error)") }
    }
    #expect(blocked.wait(timeout: .now() + 1) == .success)
    stop2.request()
    #expect(cancelled.wait(timeout: .now() + 1) == .success)
    admission.release(reservation)

    let stop3 = RunnerPoolStop(); var calls = 0; let start = ContinuousClock.now
    try stop3.wait(for: 5) { calls += 1; if calls == 1 { stop3.wake(); return true }; return false }
    #expect(calls == 2 && start.duration(to: .now) < .seconds(2))

    let sig = RunnerWakeSignal()
    for _ in 0..<5 { sig.signal() }
    #expect(sig.wait(timeout: .now()) == .success && sig.wait(timeout: .now()) == .timedOut)
}
