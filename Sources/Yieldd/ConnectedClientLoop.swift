import Foundation

final class ConnectedSlotReservation {
    var reservation: RunnerMemoryReservation?
    func release(using release: (RunnerMemoryReservation) -> Void) {
        guard let held = reservation else { return }
        reservation = nil; release(held)
    }
}

struct PollEligibilityChanged: Error {}

func runConnectedClient(
    checkCancellation: () throws -> Void, recover: () throws -> Void,
    acquire: () throws -> RunnerMemoryReservation?, release: @escaping (RunnerMemoryReservation) -> Void,
    prepareToPoll: () throws -> Void = {}, poll: () throws -> ConnectedOffer?,
    decline: (ConnectedOffer) throws -> Void, run: (ConnectedOffer, RunnerMemoryAllocation, () -> Void) throws -> Void,
    wait: (TimeInterval) throws -> Void, retrying: (any Error) -> Void,
    available: () -> Bool = { true }, blocked: () -> Void = {},
    waitForAdmission: ((() -> Bool) throws -> Void)? = nil, paused: () -> Bool = { false },
    beginAssignment: (ConnectedOffer) -> Bool = { _ in true }, finishAssignment: () -> Void = {},
    slotReservation: ConnectedSlotReservation = ConnectedSlotReservation()
) throws {
    func waitForEligibility(while cond: () -> Bool) throws {
        if let waitForAdmission { try waitForAdmission(cond) } else { try wait(1) }
    }
    func releaseCapacity() { slotReservation.release(using: release) }
    func recoverWithRetry() throws {
        while true {
            try checkCancellation()
            do { try recover(); releaseCapacity(); finishAssignment(); return }
            catch where isTransientConnectedFailure(error) { retrying(error); try wait(5) }
        }
    }
    try recoverWithRetry()
    var reportedBlocked = false, cancelledPoll = false
    while true {
        try checkCancellation()
        do {
            if paused() { try waitForEligibility(while: paused); continue }
            guard available() else {
                if !reportedBlocked { blocked(); reportedBlocked = true }
                try waitForEligibility { !paused() && !available() }
                continue
            }
            reportedBlocked = false
            do { try prepareToPoll() }
            catch where !isCancellation(error) { retrying(error); try wait(5); continue }
            let nextOffer: ConnectedOffer?
            do { nextOffer = try poll() }
            catch let err as ConnectedRunnerError where cancelledPoll && err.isOverlappingPoll {
                cancelledPoll = false; try wait(0.2); continue
            }
            cancelledPoll = false
            guard let offer = nextOffer else { try wait(1); continue }
            guard let reservation = try acquire() else { try decline(offer); try wait(1); continue }
            slotReservation.reservation = reservation
            guard beginAssignment(offer) else { releaseCapacity(); try decline(offer); try wait(1); continue }
            try run(offer, reservation.allocation, releaseCapacity)
            finishAssignment()
        } catch is PollEligibilityChanged {
            cancelledPoll = true
        } catch {
            if case let RunnerSessionError.operationAndCleanupFailed(op, cleanup) = error,
               !isCancellation(op), cleanup.allSatisfy({ isTransientConnectedFailure($0.error) }) {
                try recoverWithRetry()
                if !isTransientConnectedFailure(op), !isContainedConnectedFailure(op) { throw op }
                continue
            }
            guard isTransientConnectedFailure(error) else { throw error }
            retrying(error); try wait(5); try recoverWithRetry()
        }
    }
}

extension ConnectedRunnerError {
    var isOverlappingPoll: Bool { if case .http(409, _, "one poll per worker slot") = self { true } else { false } }
}

func isTransientConnectedFailure(_ error: any Error) -> Bool {
    if let error = error as? ConnectedRunnerError {
        switch error {
        case .transport, .http(429, _, _), .http(500, _, _), .http(502, _, _), .http(503, _, _), .http(504, _, _),
             .http(409, _, "one poll per worker slot"): return true
        default: return false
        }
    }
    if case let RunnerSessionError.operationAndCleanupFailed(op, cleanup) = error {
        return isTransientConnectedFailure(op) && cleanup.allSatisfy { isTransientConnectedFailure($0.error) }
    }
    return false
}
