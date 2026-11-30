import Foundation
import Testing
@testable import Yieldd

private let authorizationOffer = try! ConnectedOffer(owner: "01234567-89ab-4def-8123-456789abcdef",
    runner: "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef", repository: "owner/repo", platform: "linux", architecture: "arm64")

@Test
func executionAuthorizationRenewsForLongJobsWithoutATotalDeadline() throws {
    var now: TimeInterval = 0
    var renewals = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { offer, check in
        #expect(offer == authorizationOffer)
        try check()
        renewals += 1
        return .init(shouldContinue: true)
    }, checkCancellation: {}, currentTime: { now })
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    for _ in 0..<2_880 {
        try authorization.check()
        now += 30
    }
    #expect(renewals == 2_880)
    #expect(now == 24 * 60 * 60)
}

@Test(arguments: [ConnectedRunnerError.transport, .http(503, request: "POST /v1/renew (linux ARM64 slot 0)")])
func executionAuthorizationExpiresOfflineWithoutGuestInput(_ failure: ConnectedRunnerError) throws {
    var now: TimeInterval = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw failure },
        checkCancellation: {}, currentTime: { now })
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    for _ in 0..<12 { try authorization.check(); now += 5 }
    #expect(throws: ConnectedExecutionError.expired) { try authorization.check() }
    authorization.stop()
    try authorization.check()
}

@Test
func executionAuthorizationChecksDeadlineDuringRenewalAndDoesNotRevive() throws {
    var now: TimeInterval = 0
    var requests = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, check in
        requests += 1
        now = 60
        try check()
        Issue.record("Expired request must be cancelled")
        return .init(shouldContinue: true)
    }, checkCancellation: {}, currentTime: { now })
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    #expect(throws: ConnectedExecutionError.expired) { try authorization.check() }
    #expect(throws: ConnectedExecutionError.expired) { try authorization.check() }
    #expect(requests == 1)
}

@Test
func executionAuthorizationAnchorsGraceBeforeNetworkDelay() throws {
    var now: TimeInterval = 0
    var requests = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in
        requests += 1
        if requests == 1 { now = 50; return .init(shouldContinue: true) }
        throw ConnectedRunnerError.transport
    }, checkCancellation: {}, currentTime: { now })
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    try authorization.check()
    now = 59
    try authorization.check()
    now = 60
    #expect(throws: ConnectedExecutionError.expired) { try authorization.check() }
}

@Test(arguments: [false, true])
func slowAcceptanceLeavesRemainingGraceForRenewal(online: Bool) throws {
    var now: TimeInterval = 0
    var renewals = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in
        renewals += 1
        guard online else { throw ConnectedRunnerError.transport }
        return .init(shouldContinue: true)
    }, checkCancellation: {}, currentTime: { now })
    let acceptedAt = authorization.captureTimestamp()
    now += 50
    authorization.start(authorizationOffer, authorizedAt: acceptedAt)
    try authorization.check()
    #expect(renewals == 1)
    now += 10
    if online {
        try authorization.check()
    } else {
        #expect(throws: ConnectedExecutionError.expired) { try authorization.check() }
    }
}

@Test
func executionAuthorizationRevocationLatchesUntilCleanupAndNextAssignment() throws {
    var permitted = false
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: permitted) }, checkCancellation: {})
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    #expect(throws: ConnectedExecutionError.revoked) { try authorization.check() }
    permitted = true
    #expect(throws: ConnectedExecutionError.revoked) { try authorization.check() }
    authorization.stop()
    try authorization.check()
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    try authorization.check()
}

@Test
func executionAuthorizationPreservesCancellationAndPermanentErrors() {
    let cancelled = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw CancellationError() }, checkCancellation: {})
    cancelled.start(authorizationOffer, authorizedAt: cancelled.captureTimestamp())
    #expect(throws: CancellationError.self) { try cancelled.check() }
    #expect(cancelled.failure == nil)
    let error = ConnectedRunnerError.http(401, request: "POST /v1/renew (linux ARM64 slot 0)")
    let rejected = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw error }, checkCancellation: {})
    rejected.start(authorizationOffer, authorizedAt: rejected.captureTimestamp())
    #expect(throws: error) { try rejected.check() }
    #expect(rejected.failure == nil)
}

@Test
func executionAuthorizationInterruptsAHostOwnedProcessWhileGuestCommandIsStuck() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: marker) }
    var now: TimeInterval = 0
    var renewals = 0
    let authorization = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in
        renewals += 1
        if renewals == 1 { return .init(shouldContinue: true) }
        now = 60
        throw ConnectedRunnerError.transport
    }, checkCancellation: {}, currentTime: { now })
    authorization.start(authorizationOffer, authorizedAt: authorization.captureTimestamp())
    try authorization.check()
    let request = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", #": > "$1" && exec /bin/sleep 10"#, "sh", marker.path], timeout: 3,
        outputCapture: .tail(maxBytes: 1024))
    do {
        _ = try ProcessExecutor(checkCancellation: {
            if FileManager.default.fileExists(atPath: marker.path) { now = 30 }
            try authorization.check()
        }).execute(request)
        Issue.record("A stuck guest command outlived its authorization")
    } catch let ProcessExecutionError.cancelled(_, result, underlying) {
        #expect(result != nil)
        #expect(underlying as? ConnectedExecutionError == .expired)
    }
    #expect(renewals == 2)
    #expect(authorization.failure == .expired)
}
