import Darwin
import Foundation
import Testing
@testable import Yieldd

private let macOSBackendID = RunnerID(value: "yieldd-macos-test")

private func makeBackend(
    _ fixture: ProbeBundleFixture, templateURL: URL? = nil, executor: any ProcessExecuting,
    network: BackendNetwork = BackendNetwork(), checkCancellation: @escaping () throws -> Void = {},
    wait: @escaping (TimeInterval) throws -> Void = Thread.sleep(forTimeInterval:),
    maximumExecutionDeadline: @escaping () -> DispatchTime? = { nil },
    bootTimeout: TimeInterval = MacOSVirtualMachineLifecycle.bootTimeout,
    stopTimeout: TimeInterval = MacOSVirtualMachineLifecycle.stopTimeout,
    loadStorage: @escaping () throws -> RunnerStorage? = { nil },
    makeMachine: @escaping (URL, UInt64, URL) throws -> any MacOSVirtualMachineControlling
) throws -> MacOSVirtualizationBackend {
    try MacOSVirtualizationBackend(
        stateDirectory: fixture.rootURL, templateURL: templateURL ?? fixture.templateURL, cloneRootURL: fixture.cloneRootURL,
        executor: executor, network: network, checkCancellation: checkCancellation, wait: wait,
        maximumExecutionDeadline: maximumExecutionDeadline, bootTimeout: bootTimeout, stopTimeout: stopTimeout,
        requireEntitlement: {}, loadStorage: loadStorage, makeMachine: makeMachine)
}

@Test
func macOSStorageLossStopsVMButRetainsCleanupObligation() throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let machine = ProbeVirtualMachine(); var unavailable = false, released = false
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor.succeeding(3), loadStorage: {
        if unavailable { throw RunnerStorageError.volumeUnavailable(path: "/Volumes/Guest") }; return nil
    }, makeMachine: { _, _, _ in machine })
    try backend.create(id: macOSBackendID, memory: .full)
    unavailable = true
    #expect(throws: RunnerStorageError.volumeUnavailable(path: "/Volumes/Guest")) {
        try backend.destroy(macOSBackendID) { released = true }
    }
    try #expect(released && machine.stopCount == 1 && !fixture.cloneRootContents().isEmpty)
    unavailable = false
    try backend.destroy(macOSBackendID)
    try #expect(machine.stopCount == 1 && fixture.cloneRootContents().isEmpty)
}

@Test
func macOSBackendPinsSSHToResolvedTemplateAfterSymlinkRetargeting() throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let link = fixture.rootURL.appendingPathComponent("Current.bundle")
    let replacement = fixture.rootURL.appendingPathComponent("Replacement.bundle")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.templateURL)
    let executor = RecordingProcessExecutor.succeeding(4)
    let backend = try makeBackend(fixture, templateURL: link, executor: executor, makeMachine: { url, _, _ in
        let disk = try Data(contentsOf: url.appendingPathComponent("Disk.img"))
        #expect(disk == fixture.disk)
        return ProbeVirtualMachine()
    })
    defer { try? backend.destroy(macOSBackendID) }
    try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: replacement)
    try backend.create(id: macOSBackendID, memory: .full)
    try backend.exec(["/usr/bin/true"], on: macOSBackendID)
    #expect(executor.requests.count == 3)
    let resolved = fixture.templateURL.resolvingSymlinksInPath()
    for req in executor.requests {
        #expect(req.arguments.contains(resolved.appendingPathComponent("SSHPrivateKey").path))
        #expect(req.arguments.contains("UserKnownHostsFile=\"\(resolved.appendingPathComponent("SSHKnownHosts").path)\""))
    }
}

@Test
func macOSBackendCreatesOnceAndDestroysRepeatedly() throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let machine = ProbeVirtualMachine(), executor = RecordingProcessExecutor.succeeding(3)
    let backend = try makeBackend(fixture, executor: executor, makeMachine: { url, memory, socket in
        #expect(socket == BackendRelay.socket && url.lastPathComponent == "yieldd-macos-test.bundle")
        #expect(!FileManager.default.fileExists(atPath: fixture.cloneRootURL.appendingPathComponent("yieldd-macos-test.creating").path))
        #expect(memory == MacOSVirtualMachineLifecycle.constrainedMemoryBytes)
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("MACAddress").path))
        return machine
    })
    try backend.create(id: macOSBackendID, memory: .constrained)
    try backend.create(id: macOSBackendID, memory: .constrained)
    #expect(machine.startCount == 1 && executor.requests.count == 2)
    for req in executor.requests {
        #expect(req.arguments.contains("runner@yieldd-macos-template")
            && req.arguments.contains("ProxyCommand=/usr/bin/nc -U '\(BackendRelay.socket.path).ssh'")
            && req.arguments.contains("StrictHostKeyChecking=yes") && req.arguments.contains("HostKeyAlias=yieldd-macos-template"))
    }
    try backend.destroy(macOSBackendID); try backend.destroy(macOSBackendID)
    try #expect(machine.stopCount == 1 && fixture.cloneRootContents().isEmpty)
}

@Test(arguments: [false, true])
func macOSBackendCleansCloneAfterCreationOrBootFailure(failBoot: Bool) throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let machine = ProbeVirtualMachine(startError: TestFailure.create), network = BackendNetwork()
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor(outcomes: []), network: network,
        makeMachine: { _, _, _ in if !failBoot { throw TestFailure.create }; return machine })
    #expect(throws: TestFailure.create) { try backend.create(id: macOSBackendID, memory: .full) }
    try #expect(machine.stopCount == (failBoot ? 1 : 0) && network.relays.first?.stops == 1 && fixture.cloneRootContents().isEmpty)
}

@Test
func macOSBackendCleansUpAfterReadinessFailureCancellationOrBootTimeout() throws {
    let f1 = try ProbeBundleFixture(); defer { f1.remove() }
    let m1 = ProbeVirtualMachine(), n1 = BackendNetwork()
    let b1 = try makeBackend(f1, executor: RecordingProcessExecutor(outcomes: [.success(processResult()), .failure(TestFailure.runnerConfiguration)]),
        network: n1, makeMachine: { _, _, _ in m1 })
    #expect(throws: TestFailure.runnerConfiguration) { try b1.create(id: macOSBackendID, memory: .full) }
    try #expect(m1.stopCount == 1 && m1.isStopped && n1.relays.first?.stops == 1 && f1.cloneRootContents().isEmpty)

    let f2 = try ProbeBundleFixture(); defer { f2.remove() }
    let m2 = ProbeVirtualMachine(); var cancelled = false
    let b2 = try makeBackend(f2, executor: RecordingProcessExecutor(outcomes: [.success(processResult(status: 255))]),
        checkCancellation: { if cancelled { throw TestFailure.cancelled } }, wait: { _ in cancelled = true }, makeMachine: { _, _, _ in m2 })
    #expect(throws: TestFailure.cancelled) { try b2.create(id: macOSBackendID, memory: .full) }
    try #expect(m2.isStopped && f2.cloneRootContents().isEmpty)

    let f3 = try ProbeBundleFixture(); defer { f3.remove() }
    let m3 = ProbeVirtualMachine(completesStart: false)
    let b3 = try makeBackend(f3, executor: RecordingProcessExecutor(outcomes: []), bootTimeout: 0.001, makeMachine: { _, _, _ in m3 })
    #expect(throws: MacOSVirtualizationProbeError.self) { try b3.create(id: macOSBackendID, memory: .full) }
    try #expect(m3.isStopped && f3.cloneRootContents().isEmpty)
}

@Test
func macOSBackendRetainsMachineWhenStopFailsAndRecoversClonesWithoutTemplate() throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let machine = ProbeVirtualMachine(stopError: TestFailure.cleanup)
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor.succeeding(2), makeMachine: { _, _, _ in machine })
    try backend.create(id: macOSBackendID, memory: .full)
    for _ in 0..<2 { #expect(throws: TestFailure.cleanup) { try backend.destroy(macOSBackendID) } }
    try #expect(machine.stopCount == 2 && fixture.cloneRootContents().count == 1)

    let f2 = try ProbeBundleFixture(); defer { f2.remove() }
    let store = MacOSRunnerCloneStore(rootURL: f2.cloneRootURL)
    for url in try [store.creatingURL(for: macOSBackendID), store.bundleURL(for: macOSBackendID)] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    try FileManager.default.removeItem(at: f2.templateURL)
    try store.remove(macOSBackendID); try store.remove(macOSBackendID)
    try #expect(f2.cloneRootContents().isEmpty)
    #expect(throws: RunnerLeaseError.self) { try store.remove(RunnerID(value: "yieldd-../../Template")) }
}

@Test(arguments: [false, true], [false, true])
func macOSBackendChecksGuestBeforeConstructingAndStartingMachine(afterConstruction: Bool, relayFailed: Bool) throws {
    let fixture = try ProbeBundleFixture()
    defer { fixture.remove() }
    let network = BackendNetwork()
    if !afterConstruction && relayFailed { network.relayFailure = TestFailure.cancelled }
    let machine = ProbeVirtualMachine()
    var constructed = false
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor(outcomes: []), network: network,
        checkCancellation: {
            if !relayFailed && (afterConstruction ? constructed : !network.relays.isEmpty) { throw TestFailure.cancelled }
        }, makeMachine: { _, _, _ in
            constructed = true
            if relayFailed { network.relays.first?.failure = TestFailure.cancelled }
            return machine
        })
    #expect(throws: TestFailure.cancelled) { try backend.create(id: macOSBackendID, memory: .full) }
    #expect(constructed == afterConstruction && machine.startCount == 0)
    let relay = try #require(network.relays.first)
    #expect(!relay.isRunning)
    backend.severNetwork(macOSBackendID, deadline: .now())
    try #expect(relay.stops == 1 && fixture.cloneRootContents().isEmpty)
}

@Test
func macOSBackendRelayFailureGuardsStartupBootAndExec() throws {
    let f1 = try ProbeBundleFixture(); defer { f1.remove() }
    let n1 = BackendNetwork(); n1.startError = TestFailure.create
    let b1 = try makeBackend(f1, executor: RecordingProcessExecutor(outcomes: []), network: n1,
        makeMachine: { _, _, _ in Issue.record("No NAT fallback may boot"); throw TestFailure.runnerJob })
    #expect(throws: TestFailure.create) { try b1.create(id: macOSBackendID, memory: .full) }
    try #expect(f1.cloneRootContents().isEmpty)

    let f2 = try ProbeBundleFixture(); defer { f2.remove() }
    let n2 = BackendNetwork()
    let m2 = ProbeVirtualMachine(completesStart: false)
    let b2 = try makeBackend(f2, executor: RecordingProcessExecutor(outcomes: []), network: n2,
        checkCancellation: { if m2.startCount > 0 { n2.relays.first?.failure = TestFailure.runnerJob } },
        bootTimeout: 0.1, makeMachine: { _, _, _ in m2 })
    #expect(throws: TestFailure.runnerJob) { try b2.create(id: macOSBackendID, memory: .full) }
    try #expect(m2.isStopped && n2.relays.first?.stops == 1 && f2.cloneRootContents().isEmpty)

    let f3 = try ProbeBundleFixture(); defer { f3.remove() }
    let n3 = BackendNetwork(), m3 = ProbeVirtualMachine(), exec3 = RecordingProcessExecutor.succeeding(2)
    let b3 = try makeBackend(f3, executor: exec3, network: n3, makeMachine: { _, _, _ in m3 })
    try b3.create(id: macOSBackendID, memory: .full)
    let relay = try #require(n3.relays.first)
    relay.failure = TestFailure.runnerJob
    #expect(throws: TestFailure.runnerJob) { try b3.exec(["true"], on: macOSBackendID) }
    #expect(exec3.requests.count == 2)
    try b3.destroy(macOSBackendID)
    try #expect(m3.isStopped && relay.stops == 1 && f3.cloneRootContents().isEmpty)
}

@Test(arguments: [false, true])
func macOSBackendReleasesTerminallyFailedMachine(replaceDirectly: Bool) throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    weak var first: ProbeVirtualMachine?; var creations = 0
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor.succeeding(4), makeMachine: { _, _, _ in
        let m = ProbeVirtualMachine(); if creations == 0 { first = m }; creations += 1; return m
    })
    try backend.create(id: macOSBackendID, memory: .full)
    first?.setState(.failed(TestFailure.runnerJob))
    if !replaceDirectly {
        try backend.destroy(macOSBackendID); try backend.destroy(macOSBackendID)
        try #expect(first == nil && fixture.cloneRootContents().isEmpty)
    }
    try backend.create(id: macOSBackendID, memory: .full)
    #expect(first == nil && creations == 2)
    try backend.destroy(macOSBackendID)
    try #expect(fixture.cloneRootContents().isEmpty)
}

@Test
func macOSBackendReleasesMachineFailingForcedStopAndReplacesIncompleteClone() throws {
    let f1 = try ProbeBundleFixture(); defer { f1.remove() }
    weak var weakM: ProbeVirtualMachine?
    let b1 = try makeBackend(f1, executor: RecordingProcessExecutor.succeeding(2), makeMachine: { _, _, _ in
        let m = ProbeVirtualMachine(onForceStop: { weakM?.setState(.failed(TestFailure.cleanup)) })
        weakM = m; return m
    })
    try b1.create(id: macOSBackendID, memory: .full); try b1.destroy(macOSBackendID)
    try #expect(weakM == nil && f1.cloneRootContents().isEmpty)

    let f2 = try ProbeBundleFixture(); defer { f2.remove() }
    let store = MacOSRunnerCloneStore(rootURL: f2.cloneRootURL)
    for url in try [store.creatingURL(for: macOSBackendID), store.bundleURL(for: macOSBackendID)] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: url.appendingPathComponent("stale"))
    }
    let m2 = ProbeVirtualMachine()
    let b2 = try makeBackend(f2, executor: RecordingProcessExecutor.succeeding(2), makeMachine: { url, _, _ in
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("stale").path)); return m2
    })
    try b2.create(id: macOSBackendID, memory: .full); try b2.destroy(macOSBackendID)
    try #expect(f2.cloneRootContents().isEmpty)
}

@Test
func macOSBackendHonorsShutdownDeadlineReplacesDeadRelayAndSerializesCreation() throws {
    let f1 = try ProbeBundleFixture(); defer { f1.remove() }
    let m1 = ProbeVirtualMachine(), n1 = BackendNetwork(); var expired = false
    let b1 = try makeBackend(f1, executor: RecordingProcessExecutor.succeeding(2), network: n1,
        maximumExecutionDeadline: { expired ? .now() : nil }, makeMachine: { _, _, _ in m1 })
    try b1.create(id: macOSBackendID, memory: .full)
    expired = true
    #expect(throws: MacOSVirtualizationProbeError.self) { try b1.destroy(macOSBackendID) }
    try #expect(m1.stopCount == 0 && #require(n1.relays.first?.stopDeadline) <= .now() && f1.cloneRootContents().count == 1)
    expired = false; try b1.destroy(macOSBackendID)
    try #expect(m1.isStopped && f1.cloneRootContents().isEmpty)

    let f2 = try ProbeBundleFixture(); defer { f2.remove() }
    let n2 = BackendNetwork(); var machines: [ProbeVirtualMachine] = []
    let b2 = try makeBackend(f2, executor: RecordingProcessExecutor.succeeding(4), network: n2, makeMachine: { _, _, _ in
        let m = ProbeVirtualMachine(); machines.append(m); return m
    })
    defer { try? b2.destroy(macOSBackendID) }
    try b2.create(id: macOSBackendID, memory: .full)
    let failedRelay = try #require(n2.relays.first); failedRelay.failure = TestFailure.runnerJob
    try b2.create(id: macOSBackendID, memory: .full)
    #expect(machines.count == 2 && machines.first?.isStopped == true && machines.last?.isStopped == false)
    #expect(failedRelay.stops == 1 && n2.relays.count == 2)

    let f3 = try ProbeBundleFixture(); defer { f3.remove() }
    let clone = try MacOSVirtualizationProbeClone.create(templateURL: f3.templateURL, cloneRootURL: f3.cloneRootURL, id: macOSBackendID)
    let identityURL = clone.url.appendingPathComponent("MachineIdentifier"), identity = try Data(contentsOf: identityURL)
    #expect(throws: (any Error).self) { _ = try MacOSVirtualizationProbeClone.create(templateURL: f3.templateURL, cloneRootURL: f3.cloneRootURL, id: macOSBackendID) }
    try #expect(Data(contentsOf: identityURL) == identity && f3.cloneRootContents().map(\.lastPathComponent) == [clone.url.lastPathComponent])

    let f4 = try ProbeBundleFixture(); defer { f4.remove() }
    let m4 = ProbeVirtualMachine(), exec4 = RecordingProcessExecutor.succeeding(2)
    let b4 = try makeBackend(f4, executor: exec4, makeMachine: { _, _, _ in m4 })
    DispatchQueue.concurrentPerform(iterations: 20) { _ in
        do { try b4.create(id: macOSBackendID, memory: .full) } catch { Issue.record(error) }
    }
    try #expect(m4.startCount == 1 && exec4.requests.count == 2 && f4.cloneRootContents().count == 1)
    try b4.destroy(macOSBackendID)
    try #expect(f4.cloneRootContents().isEmpty)
}

@Test
func stoppedMacOSGuestReleasesMemoryWhileRelayCleanupRetries() throws {
    let fixture = try ProbeBundleFixture(); defer { fixture.remove() }
    let relay = BackendRelay(), machine = ProbeVirtualMachine()
    let backend = try makeBackend(fixture, executor: RecordingProcessExecutor.succeeding(2),
        network: BackendNetwork(relay: relay), makeMachine: { _, _, _ in machine })
    try backend.create(id: macOSBackendID, memory: .full)
    relay.stopFailure = RunnerNetworkRelayError.stopTimedOut
    var released = false
    #expect(throws: RunnerSessionError.self) { try backend.destroy(macOSBackendID) { released = true } }
    #expect(released && machine.isStopped)
    relay.stopFailure = nil
    try backend.destroy(macOSBackendID)
    try #expect(machine.stopCount == 1 && fixture.cloneRootContents().isEmpty)
}
