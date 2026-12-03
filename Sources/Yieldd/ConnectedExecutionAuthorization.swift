import Foundation

final class ConnectedExecutionAuthorization: @unchecked Sendable {
    static let preStartOfflineGrace: TimeInterval = 60
    static let offlineGrace: TimeInterval = 5 * 60
    private let lock = NSLock(), renewalLock = NSLock()
    private let renew: (ConnectedOffer, () throws -> Void) throws -> Bool
    private let checkCancellation: () throws -> Void, currentTime: () -> TimeInterval
    private var generation: UInt64 = 0, admittedRunner: String?, offer: ConnectedOffer?, jobStarted = false
    private var lastAuthorizedAt: TimeInterval = 0, deadline: TimeInterval = 0, nextRenewal: TimeInterval = 0
    private var storedFailure: ConnectedExecutionError?

    var failure: ConnectedExecutionError? { lock.withLock { storedFailure } }

    init(renew: @escaping (ConnectedOffer, () throws -> Void) throws -> Bool,
         checkCancellation: @escaping () throws -> Void,
         currentTime: @escaping () -> TimeInterval = continuousMonotonicSeconds) {
        self.renew = renew; self.checkCancellation = checkCancellation
        self.currentTime = currentTime
    }

    private func resetUnlocked(admittedRunner: String? = nil) {
        generation &+= 1; self.admittedRunner = admittedRunner; offer = nil; jobStarted = false; storedFailure = nil
    }

    private func latchExpiryUnlocked() {
        if offer != nil, storedFailure == nil, currentTime() >= deadline { storedFailure = .expired }
    }

    func prepare(runner: String) {
        lock.withLock { if admittedRunner != runner || offer != nil { resetUnlocked(admittedRunner: runner) } }
    }

    func start(_ offer: ConnectedOffer) {
        let now = currentTime()
        lock.withLock {
            if admittedRunner != offer.runner { generation &+= 1; storedFailure = nil }
            admittedRunner = offer.runner; self.offer = offer; jobStarted = false
            lastAuthorizedAt = now; nextRenewal = now; deadline = now + Self.preStartOfflineGrace
        }
    }

    func markJobStarted() throws {
        try lock.withLock {
            guard offer != nil, !jobStarted else { return }
            latchExpiryUnlocked()
            if let storedFailure { throw storedFailure }
            jobStarted = true
            // Anchor post-start grace strictly to the last coordinator grant so guest state cannot extend past 5m.
            deadline = max(deadline, lastAuthorizedAt + Self.offlineGrace)
        }
    }

    func stop() { lock.withLock { resetUnlocked() } }

    @discardableResult
    func abort(reason: ConnectedExecutionError, expectedRunner: String? = nil) -> Bool {
        lock.withLock {
            guard let current = offer?.runner ?? admittedRunner, expectedRunner == nil || current == expectedRunner else { return false }
            if storedFailure == nil { storedFailure = reason }
            return true
        }
    }

    func check() throws {
        try checkDeadline()
        guard let pending: (offer: ConnectedOffer, generation: UInt64) = lock.withLock({
            guard let offer, currentTime() >= nextRenewal else { return nil }; return (offer, generation)
        }) else { return }
        try renewalLock.withLock {
            try checkDeadline()
            guard lock.withLock({ self.generation == pending.generation && self.offer == pending.offer && currentTime() >= nextRenewal }) else { return }
            let requestedAt = currentTime()
            do {
                let authorized = try renew(pending.offer) { [self] in try checkDeadline(for: pending.generation) }
                try lock.withLock {
                    guard self.generation == pending.generation, self.offer == pending.offer else { return }
                    guard authorized else {
                        if storedFailure == nil { storedFailure = .revoked }
                        throw storedFailure ?? ConnectedExecutionError.revoked
                    }
                    latchExpiryUnlocked()
                    if let currentFailure = storedFailure { throw currentFailure }
                    lastAuthorizedAt = requestedAt
                    deadline = requestedAt + (jobStarted ? Self.offlineGrace : Self.preStartOfflineGrace)
                    nextRenewal = requestedAt + 30
                }
            } catch where isTransientConnectedFailure(error) {
                lock.withLock {
                    if self.generation == pending.generation, self.offer == pending.offer { nextRenewal = currentTime() + 5 }
                }
                try checkDeadline(for: pending.generation)
            }
        }
    }

    private func checkDeadline(for expectedGeneration: UInt64? = nil) throws {
        try checkCancellation()
        let currentFailure: ConnectedExecutionError? = lock.withLock {
            if let expectedGeneration, self.generation != expectedGeneration { return nil }
            guard offer != nil || admittedRunner != nil else { return nil }
            latchExpiryUnlocked()
            return storedFailure
        }
        if let currentFailure { throw currentFailure }
    }
}

enum ConnectedExecutionError: Error, Equatable, LocalizedError {
    case expired, revoked, reclaimed, operatorAborted, sleepInterrupted
    var isOwnerInterruption: Bool { self == .operatorAborted || self == .reclaimed || self == .sleepInterrupted }

    var errorDescription: String? {
        switch self {
        case .expired: "No execution authorization was renewed before the offline grace expired."
        case .revoked: "The coordinator ended execution authorization."
        case .operatorAborted: "The operator stopped this runner."
        case .reclaimed: "Stopped locally because the Mac owner reclaimed compute."
        case .sleepInterrupted: "Stopped locally because the Mac entered system sleep."
        }
    }
}
