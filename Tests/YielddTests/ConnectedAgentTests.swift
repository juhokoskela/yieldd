import Foundation
import ServiceManagement
import Synchronization
import Testing
@testable import Yieldd

private let agentCfg = ConnectedAgentConfiguration(
    server: URL(string: "https://coordinator.example")!, deviceID: testOwnerUUID,
    platforms: [.linux], template: nil, container: URL(fileURLWithPath: "/usr/local/bin/container"))
private let agentToken = String(repeating: "a", count: 32)

@Test
func connectedAgentPersistencePermissionsSymlinksAndIdentity() throws {
    let temp = try TempDirectory(prefix: "conn-agent"); _ = try RunnerLeaseStore(directory: temp.url)
    let store = ConnectedAgentStore(directory: temp.url)
    try store.save(agentCfg)
    try #expect(store.load() == agentCfg && permissions(of: store.file) == 0o600
        && !String(contentsOf: store.file, encoding: .utf8).contains(agentToken))
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.file.path)
    #expect(throws: RunnerStateFileError.self) { try store.load() }

    let t2 = try TempDirectory(prefix: "conn-sym"); _ = try RunnerLeaseStore(directory: t2.url)
    let s2 = ConnectedAgentStore(directory: t2.url), target = t2.child("target")
    try Data("{}".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: s2.file, withDestinationURL: target)
    #expect(throws: (any Error).self) { try s2.load() }
    let invalid = ConnectedAgentConfiguration(server: agentCfg.server, deviceID: agentCfg.deviceID, platforms: [.macOS], template: nil, container: nil)
    #expect(throws: ConnectedAgentError.self) { try invalid.validate() }

    try agentCfg.requireIdentity(server: URL(string: "https://COORDINATOR.example:443/")!, deviceID: agentCfg.deviceID)
    #expect(throws: ConnectedRunnerError.identityChanged) { try agentCfg.requireIdentity(server: URL(string: "https://other.example")!, deviceID: agentCfg.deviceID) }
}

@Test
func connectedAgentInstallIdempotencyApprovalAndConflictGuards() throws {
    let t1 = try TempDirectory(prefix: "inst-1"); _ = try RunnerLeaseStore(directory: t1.url)
    let s1 = ConnectedAgentStore(directory: t1.url), kc1 = FakeAgentKeychain(), reg = Mutex(false); var refreshes = 0
    let svc1 = LocalAgentService(status: { #expect(refreshes > 0); return reg.withLock { $0 } ? .enabled : .notRegistered },
                                 register: { reg.withLock { $0 = true } }, unregister: {}, refreshBundleRegistration: { refreshes += 1 })
    try installConnectedAgent(configuration: agentCfg, token: agentToken, store: s1, credentials: kc1.credentials, service: svc1)
    try installConnectedAgent(configuration: agentCfg, token: agentToken, store: s1, credentials: kc1.credentials, service: svc1)
    #expect(kc1.values.withLock { $0[agentCfg.credentialAccount] } == agentToken)
    #expect(throws: AgentError.configurationChanged) {
        try installConnectedAgent(configuration: agentCfg, token: String(repeating: "b", count: 32), store: s1, credentials: kc1.credentials, service: svc1)
    }
    #expect(kc1.values.withLock { $0[agentCfg.credentialAccount] } == agentToken && refreshes == 2)

    let t2 = try TempDirectory(prefix: "inst-2"); _ = try RunnerLeaseStore(directory: t2.url)
    let s2 = ConnectedAgentStore(directory: t2.url), requested = Mutex(false)
    let svc2 = LocalAgentService(status: { requested.withLock { $0 } ? .requiresApproval : .notRegistered },
                                 register: { requested.withLock { $0 = true }; throw CocoaError(.userCancelled) }, unregister: {})
    try installConnectedAgent(configuration: agentCfg, token: agentToken, store: s2, credentials: FakeAgentKeychain().credentials, service: svc2)
    #expect(try s2.load() == agentCfg)

    let t3 = try TempDirectory(prefix: "inst-3"); _ = try RunnerLeaseStore(directory: t3.url)
    let s3 = ConnectedAgentStore(directory: t3.url), kc3 = FakeAgentKeychain(), standalone = t3.child("agent.json")
    try Data("original".utf8).write(to: standalone)
    let svc3 = LocalAgentService(status: { .notRegistered }, register: { Issue.record("Must not register") },
                                 unregister: {}, refreshBundleRegistration: { Issue.record("Must not refresh") })
    #expect(throws: RunnerOwnershipError.previousLease) { try installConnectedAgent(configuration: agentCfg, token: agentToken, store: s3, credentials: kc3.credentials, service: svc3) }
    try FileManager.default.removeItem(at: standalone)
    try ConnectedRunnerStore(directory: t3.url).save(ConnectedLease(server: "https://other.example", deviceID: agentCfg.deviceID, offer: testOffer()))
    #expect(throws: ConnectedRunnerError.identityChanged) { try installConnectedAgent(configuration: agentCfg, token: agentToken, store: s3, credentials: kc3.credentials, service: svc3) }
    try #expect(kc3.values.withLock { $0.isEmpty } && s3.load() == nil)
}

@Test
func connectedAgentUninstallRecoveryStandaloneAndDamagedGuards() async throws {
    let t1 = try TempDirectory(prefix: "uninst-1"); _ = try RunnerLeaseStore(directory: t1.url)
    let s1 = ConnectedAgentStore(directory: t1.url), kc1 = FakeAgentKeychain(), disabled = Mutex(false)
    try s1.save(agentCfg); try kc1.credentials.save(agentCfg.credentialAccount, agentToken)
    let svc1 = LocalAgentService(status: { .enabled }, register: {}, unregister: { disabled.withLock { $0 = true } })
    await #expect(throws: ConnectedRunnerError.transport) {
        try await uninstallConnectedAgent(store: s1, credentials: kc1.credentials, service: svc1) { _, _ in
            #expect(disabled.withLock { $0 }); throw ConnectedRunnerError.transport
        }
    }
    try #expect(s1.load() == agentCfg && kc1.credentials.load(agentCfg.credentialAccount) == agentToken)
    try await uninstallConnectedAgent(store: s1, credentials: kc1.credentials, service: svc1) { _, _ in }
    try #expect(s1.load() == nil && kc1.values.withLock { $0.isEmpty })

    let t2 = try TempDirectory(prefix: "uninst-2"); _ = try RunnerLeaseStore(directory: t2.url)
    let active = t2.child("active-runner.json"); try Data("previous lease".utf8).write(to: active)
    #expect(throws: RunnerOwnershipError.previousLease) {
        try recoverConnectedAgent(configuration: agentCfg, token: "", directory: t2.url, stop: RunnerPoolStop())
    }
    #expect(try String(contentsOf: active, encoding: .utf8) == "previous lease")

    let t3 = try TempDirectory(prefix: "uninst-3"); _ = try RunnerLeaseStore(directory: t3.url)
    let s3 = ConnectedAgentStore(directory: t3.url), d3 = Mutex(false)
    try writePrivateRunnerFile(Data("damaged".utf8), to: s3.file)
    let svc3 = LocalAgentService(status: { .enabled }, register: {}, unregister: { d3.withLock { $0 = true } })
    await #expect(throws: (any Error).self) {
        try await uninstallConnectedAgent(store: s3, credentials: FakeAgentKeychain().credentials, service: svc3) { _, _ in Issue.record("Cannot recover") }
    }
    #expect(d3.withLock { $0 } && FileManager.default.fileExists(atPath: s3.file.path))
}

@Test
func enableAgentRecognizesApprovalPreservesErrorsAndReportsNotFound() throws {
    var status = SMAppService.Status.notRegistered, calls = 0
    try enableAgent(service: LocalAgentService(status: { status }, register: { calls += 1; status = .requiresApproval; throw TestFailure.create }, unregister: {}))
    #expect(calls == 1)
    #expect(throws: TestFailure.runnerJob) {
        try enableAgent(service: LocalAgentService(status: { .notRegistered }, register: { throw TestFailure.runnerJob }, unregister: {}))
    }
    var notFoundCalls = 0
    #expect(throws: AgentError.serviceNotFound) {
        try enableAgent(service: LocalAgentService(status: { .notFound }, register: { notFoundCalls += 1 }, unregister: {}))
    }
    #expect(notFoundCalls == 0)
}

private final class FakeAgentKeychain: Sendable {
    let values = Mutex<[String: String]>([:])
    var credentials: ConnectedAgentCredentials {
        ConnectedAgentCredentials(
            load: { account in try self.values.withLock { guard let v = $0[account] else { throw ConnectedAgentError.keychain(-25300) }; return v } },
            save: { account, token in self.values.withLock { $0[account] = token } },
            remove: { account in _ = self.values.withLock { $0.removeValue(forKey: account) } })
    }
}
