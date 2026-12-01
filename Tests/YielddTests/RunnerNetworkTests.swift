import Darwin
import Foundation
import Testing
import Virtualization
@testable import Yieldd

@Suite struct RunnerNetworkTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"] != nil), arguments: [false, true])
    func realRelayAttachmentAndCleanupWithFakeVM(blockDirectoryRemoval: Bool) throws {
        let exe = try #require(ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"])
        let fx = try ProbeBundleFixture(), dirs = try RunnerNetworkDirectories(stateDirectory: fx.rootURL)
        defer { try? FileManager.default.removeItem(at: dirs.rootURL) }
        let machine = ProbeVirtualMachine(), exec = RecordingProcessExecutor.succeeding(4)
        var socket: PacketSocket?
        let backend = try MacOSVirtualizationBackend(stateDirectory: fx.rootURL, templateURL: fx.templateURL, cloneRootURL: fx.cloneRootURL,
            executor: exec, network: RunnerNetwork(stateDirectory: fx.rootURL, platform: .macOS, executableURL: URL(fileURLWithPath: exe)),
            requireEntitlement: {}, loadStorage: { nil }, makeMachine: { _, _, path in socket = try PacketSocket(path: path.path); return machine })
        let id = RunnerID(value: "yieldd-network-integration")
        defer { try? backend.destroy(id) }
        try backend.create(id: id, memory: .full)
        let device = try #require(socket).device()
        #expect(device.attachment is VZFileHandleNetworkDeviceAttachment && device.macAddress.string == "02:00:00:00:00:02")
        let req = try #require(exec.requests.first)
        #expect(req.arguments.contains { $0.hasPrefix("ProxyCommand=/usr/bin/nc -U '") } && req.arguments.contains("runner@yieldd-macos-template"))
        var prev = socket
        machine.setState(.stopped)
        try backend.create(id: id, memory: .full)
        #expect(machine.startCount == 2 && prev !== socket)
        prev = nil
        #expect(FileManager.default.fileExists(atPath: try dirs.create(for: id).appendingPathComponent("n.vm").path))
        if blockDirectoryRemoval {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dirs.rootURL.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirs.rootURL.path) }
            let err = try #require(#expect(throws: RunnerSessionError.self) { try backend.destroy(id) })
            guard case let .cleanupFailed(failures) = err else { Issue.record("Unexpected: \(err)"); return }
            try #expect(failures.map(\.step) == [.network] && machine.isStopped && fx.cloneRootContents().isEmpty)
        }
        try backend.destroy(id); socket = nil
        try #expect(machine.isStopped && fx.cloneRootContents().isEmpty && FileManager.default.contentsOfDirectory(atPath: dirs.rootURL.path).isEmpty)
    }
}

@Test
func runnerNetworkDirectoriesPrivacyRecoverySymlinksAndSweeps() throws {
    let fx = try ProbeBundleFixture(), store = try RunnerNetworkDirectories(stateDirectory: fx.rootURL)
    defer { try? FileManager.default.removeItem(at: store.rootURL) }
    #expect(try store.rootURL.deletingLastPathComponent() == RunnerNetworkRelay.userTemporaryDirectory())
    try RunnerNetworkRelay.requirePrivateDirectory(store.rootURL.deletingLastPathComponent())
    let first = RunnerID(value: "yieldd-network-first"), second = RunnerID(value: "yieldd-network-second")
    let kept = try store.create(for: first), orphan = try store.create(for: second)
    try Data("socket placeholder".utf8).write(to: orphan.appendingPathComponent("stale"))
    for dir in [store.rootURL, kept, orphan] {
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700 && (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid())
    }
    #expect(kept.appendingPathComponent("n.ssh").path.utf8.count < 104)
    let recovered = try RunnerNetworkDirectories(stateDirectory: fx.rootURL)
    #expect(recovered.rootURL == store.rootURL)
    try recovered.removeUnleased()
    #expect(!FileManager.default.fileExists(atPath: kept.path) && !FileManager.default.fileExists(atPath: orphan.path))
    try recovered.remove(first); try recovered.remove(first)
    try #expect(FileManager.default.contentsOfDirectory(atPath: store.rootURL.path).isEmpty
        && RunnerNetworkDirectories(stateDirectory: fx.rootURL.appendingPathComponent("other")).rootURL != store.rootURL)

    let symDir = try store.create(for: first)
    try FileManager.default.removeItem(at: symDir)
    try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: fx.templateURL)
    #expect(throws: POSIXError(.EACCES)) { try store.create(for: first) }
    #expect(throws: POSIXError(.EACCES)) { try store.remove(first) }
    #expect(throws: RunnerSessionError.self) { try store.removeUnleased() }
    #expect(FileManager.default.fileExists(atPath: fx.templateURL.path))
    try FileManager.default.removeItem(at: symDir)

    let bad1 = try store.create(for: RunnerID(value: "yieldd-network-bad-first"))
    let bad2 = try store.create(for: RunnerID(value: "yieldd-network-bad-last"))
    let valid = try store.create(for: RunnerID(value: "yieldd-network-valid"))
    for e in [bad1, bad2] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: e.path) }
    let sweepErr = try #require(#expect(throws: RunnerSessionError.self) { try store.removeUnleased() })
    guard case let .cleanupFailed(failures) = sweepErr else { Issue.record("Unexpected: \(sweepErr)"); return }
    #expect(failures.count == 2 && !FileManager.default.fileExists(atPath: valid.path)
        && FileManager.default.fileExists(atPath: bad1.path) && FileManager.default.fileExists(atPath: bad2.path))
}

@Test(arguments: [false, true])
func runnerNetworkFailedStartRemovesItsDirectory(cancelAfterCreation: Bool) throws {
    let fx = try ProbeBundleFixture(), store = try RunnerNetworkDirectories(stateDirectory: fx.rootURL)
    defer { try? FileManager.default.removeItem(at: store.rootURL) }
    #expect(throws: RunnerNetworkError.self) { try RunnerNetwork.requireRelay(at: fx.rootURL.appendingPathComponent("missing-relay")) }
    let network = try RunnerNetwork(stateDirectory: fx.rootURL, platform: .macOS, executableURL: fx.rootURL.appendingPathComponent("missing-relay"))
    var checks = 0
    #expect(throws: (any Error).self) {
        _ = try network.start(for: RunnerID(value: "yieldd-network-failed-start")) {
            checks += 1; if cancelAfterCreation && checks == 2 { throw CancellationError() }
        }
    }
    #expect(try FileManager.default.contentsOfDirectory(at: store.rootURL, includingPropertiesForKeys: nil).isEmpty)
}

@Test
func runnerNetworkPreservesExistingFilesOnRejectionAndSweepsOrphansWithoutCloneStorage() throws {
    let fx = try ProbeBundleFixture(), store = try RunnerNetworkDirectories(stateDirectory: fx.rootURL)
    defer { try? FileManager.default.removeItem(at: store.rootURL) }
    let id = RunnerID(value: "yieldd-network-existing"), file = try store.create(for: id).appendingPathComponent("existing")
    try Data("previous owner".utf8).write(to: file)
    let network = try RunnerNetwork(stateDirectory: fx.rootURL, platform: .macOS)
    #expect(throws: POSIXError(.ENOTEMPTY)) { _ = try network.start(for: id, checkCancellation: {}) }
    #expect(try Data(contentsOf: file) == Data("previous owner".utf8))
    try store.remove(id)

    let orphan = try store.create(for: RunnerID(value: "yieldd-network-orphan"))
    #expect(throws: RunnerSessionError.self) { try removeUnleasedRunnerFiles(in: fx.rootURL) }
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
}
