import Foundation
import Testing
@testable import Yieldd

private let authOffer = testOffer()

extension ConnectedExecutionAuthorization {
    func start(_ offer: ConnectedOffer) { start(offer, authorizedAt: captureTimestamp()) }
}

@Test
func executionAuthorizationRenewsDeadlinesGraceRevocationAndCancellation() throws {
    var now: TimeInterval = 0, renewals = 0
    let longAuth = ConnectedExecutionAuthorization(renewWithMetadata: { offer, check in
        #expect(offer == authOffer); try check(); renewals += 1; return .init(shouldContinue: true)
    }, checkCancellation: {}, currentTime: { now })
    longAuth.start(authOffer)
    for _ in 0..<2_880 { try longAuth.check(); now += 30 }
    #expect(renewals == 2_880 && now == 24 * 60 * 60)

    now = 0; var reqs = 0
    let midAuth = ConnectedExecutionAuthorization(renewWithMetadata: { _, check in
        reqs += 1; now = 60; try check(); Issue.record("Expired request must be cancelled"); return .init(shouldContinue: true)
    }, checkCancellation: {}, currentTime: { now })
    midAuth.start(authOffer)
    #expect(throws: ConnectedExecutionError.expired) { try midAuth.check() }
    #expect(throws: ConnectedExecutionError.expired) { try midAuth.check() }
    #expect(reqs == 1)

    now = 0; reqs = 0
    let graceAuth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in
        reqs += 1; if reqs == 1 { now = 50; return .init(shouldContinue: true) }; throw ConnectedRunnerError.transport
    }, checkCancellation: {}, currentTime: { now })
    graceAuth.start(authOffer)
    try graceAuth.check(); now = 59; try graceAuth.check(); now = 60
    #expect(throws: ConnectedExecutionError.expired) { try graceAuth.check() }

    var permitted = false
    let revAuth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in .init(shouldContinue: permitted) }, checkCancellation: {})
    revAuth.start(authOffer)
    #expect(throws: ConnectedExecutionError.revoked) { try revAuth.check() }
    permitted = true
    #expect(throws: ConnectedExecutionError.revoked) { try revAuth.check() }
    revAuth.stop(); try revAuth.check(); revAuth.start(authOffer); try revAuth.check()

    let cancelled = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw CancellationError() }, checkCancellation: {})
    cancelled.start(authOffer)
    #expect(throws: CancellationError.self) { try cancelled.check() }
    #expect(cancelled.failure == nil)

    let http401 = ConnectedRunnerError.http(401, request: "POST /v1/renew (linux ARM64 slot 0)")
    let rejected = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw http401 }, checkCancellation: {})
    rejected.start(authOffer)
    #expect(throws: http401) { try rejected.check() }
    #expect(rejected.failure == nil)
}

@Test(arguments: [ConnectedRunnerError.transport, .http(503, request: "POST /v1/renew (linux ARM64 slot 0)")])
func executionAuthorizationExpiresOfflineWithoutGuestInput(_ failure: ConnectedRunnerError) throws {
    var now: TimeInterval = 0
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in throw failure }, checkCancellation: {}, currentTime: { now })
    auth.start(authOffer)
    for _ in 0..<12 { try auth.check(); now += 5 }
    #expect(throws: ConnectedExecutionError.expired) { try auth.check() }
    auth.stop(); try auth.check()
}

@Test
func executionAuthorizationInterruptsAHostOwnedProcessWhileGuestCommandIsStuck() throws {
    let temp = try TempDirectory(prefix: "yieldd-lease")
    let ready = temp.child("ready")
    var now: TimeInterval = 0
    let auth = ConnectedExecutionAuthorization(renewWithMetadata: { _, _ in now = 60; throw ConnectedRunnerError.transport },
                                               checkCancellation: {}, currentTime: { now })
    auth.start(authOffer)
    let err = try #require(#expect(throws: ProcessExecutionError.self) {
        _ = try ProcessExecutor(checkCancellation: {
            if FileManager.default.fileExists(atPath: ready.path) { try auth.check() }
        }).execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #": > "$1"; exec /bin/sleep 10"#, "sh", ready.path], timeout: 3))
    })
    guard case let .cancelled(_, _?, underlying) = err else { Issue.record("Unexpected: \(err)"); return }
    #expect(underlying as? ConnectedExecutionError == .expired && auth.failure == .expired)
}
