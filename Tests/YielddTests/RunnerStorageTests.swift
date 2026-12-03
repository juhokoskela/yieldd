import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import Yieldd

private func plist(_ object: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
}

@Test
func storageConfigurationPrivacyImmutabilityAndMalformedHandling() throws {
    let temp = try TempDirectory(prefix: "storage-cfg")
    #expect(try RunnerStorage.load(in: temp.url) == nil)
    #expect(throws: RunnerStorageError.notConfigured) { try RunnerStorage.required(in: temp.url) }
    let storage = RunnerStorage(volumePath: "/Volumes/Runners", volumeUUID: UUID().uuidString)
    try storage.save(in: temp.url); try storage.save(in: temp.url)
    try #expect(RunnerStorage.load(in: temp.url) == storage && permissions(of: temp.child("storage.json")) == 0o600)
    #expect(throws: RunnerStorageError.alreadyConfigured) {
        try RunnerStorage(volumePath: "/Volumes/Other", volumeUUID: UUID().uuidString).save(in: temp.url)
    }
    #expect(try RunnerStorage.load(in: temp.url) == storage)

    let t2 = try TempDirectory(prefix: "storage-bad"), file = t2.child("storage.json")
    try Data("{}".utf8).write(to: file)
    let err = try #require(#expect(throws: RunnerStorageError.self) { try RunnerStorage.load(in: t2.url) })
    guard case let .invalidConfiguration(path, reason) = err else { Issue.record("Expected decoding diagnostic"); return }
    #expect(path == file.path && !reason.isEmpty)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: t2.child("absent"))
    #expect(throws: POSIXError.self) { try RunnerStorage.load(in: t2.url) }
}

@Test(arguments: [false, true])
func storageConfigurationRefusesUnresolvedLeases(connected: Bool) throws {
    let temp = try TempDirectory(prefix: "storage-lease"), leases = try RunnerLeaseStore(directory: temp.url)
    if connected {
        try ConnectedRunnerStore(directory: temp.url).save(ConnectedLease(server: "https://example.com", deviceID: "device", offer: testOffer()))
    } else {
        try leases.recordMachineTest(RunnerPlatform.linux.makeTestRunnerID())
    }
    let executor = RecordingProcessExecutor(outcomes: [])
    #expect(throws: RunnerStorageError.outstandingRecovery) { try configureRunnerStorage(volume: temp.url, leaseStore: leases, executor: executor) }
    try #expect(executor.requests.isEmpty && RunnerStorage.load(in: temp.url) == nil)
}

@Test(arguments: [false, true])
func storageConfigurationValidatesTheVolumeWithoutReadingItAgain(hasQuota: Bool) throws {
    let uuid = UUID().uuidString
    #expect(try APFSQuotaVolume.decode(plist(["Containers": [["ContainerReference": "disk1"], ["Volumes": [["APFSVolumeUUID": uuid, "CapacityQuota": 12345]]]]]))
        == [APFSQuotaVolume(uuid: uuid, quotaBytes: 12345)])

    let temp = try TempDirectory(prefix: "storage-vol"), volume = temp.url.resolvingSymlinksInPath()
    let leases = try RunnerLeaseStore(directory: temp.url)
    let info = try plist(["VolumeUUID": uuid, "MountPoint": volume.path, "FilesystemType": "apfs"])
    let listing = try plist(["Containers": [["Volumes": [["APFSVolumeUUID": uuid, "CapacityQuota": hasQuota ? 12345 : 0]]]]])
    let executor = RecordingProcessExecutor(outcomes: [
        .success(ProcessResult(stdout: info, stderr: Data(), terminationReason: .exit, terminationStatus: 0)),
        .success(ProcessResult(stdout: listing, stderr: Data(), terminationReason: .exit, terminationStatus: 0)),
    ])
    #expect(throws: hasQuota ? RunnerStorageError.journalOnGuestVolume : .noQuota(path: volume.path)) {
        try configureRunnerStorage(volume: volume, leaseStore: leases, executor: executor)
    }
    try #expect(executor.requests.map(\.arguments) == [["info", "-plist", volume.path], ["apfs", "list", "-plist"]] && RunnerStorage.load(in: leases.directory) == nil)
}

@Test(arguments: ["missing", "identity", "unlimited", "journal"])
func storageValidationFailsClosed(failure: String) throws {
    let temp = try TempDirectory(prefix: "storage-fc"), path = temp.url.resolvingSymlinksInPath().path, uuid = UUID().uuidString
    let storage = RunnerStorage(volumePath: path, volumeUUID: uuid)
    let info = try plist(["VolumeUUID": failure == "identity" ? UUID().uuidString : uuid,
                          "MountPoint": failure == "missing" ? "/Volumes/Elsewhere" : path, "FilesystemType": "apfs"])
    let listing = try plist(["Containers": [["Volumes": [["APFSVolumeUUID": uuid, "CapacityQuota": failure == "unlimited" ? 0 : 12345]]]]])
    let executor = RecordingProcessExecutor(outcomes: [
        .success(ProcessResult(stdout: info, stderr: Data(), terminationReason: .exit, terminationStatus: 0)),
        .success(ProcessResult(stdout: listing, stderr: Data(), terminationReason: .exit, terminationStatus: 0)),
    ])
    let expected: RunnerStorageError = switch failure { case "unlimited": .noQuota(path: path); case "journal": .journalOnGuestVolume; default: .volumeUnavailable(path: path) }
    #expect(throws: expected) { try storage.validate(stateDirectory: temp.url, executor: executor) }
}

@Test(arguments: [false, true])
func storageRejectsSymlinkEscapesAndRetainedMachines(dangling: Bool) throws {
    let temp = try TempDirectory(prefix: "storage-esc"), root = temp.url.resolvingSymlinksInPath().appendingPathComponent("volume")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let storage = RunnerStorage(volumePath: root.path, volumeUUID: UUID().uuidString)
    try FileManager.default.createSymbolicLink(at: storage.clonesURL, withDestinationURL: temp.url)
    #expect(throws: RunnerStorageError.outsideVolume(path: storage.clonesURL.path)) { try storage.validatePath(storage.clonesURL) }
    let link = root.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dangling ? temp.child("absent") : temp.url)
    let absentChild = link.appendingPathComponent("not-created/guest.bundle")
    #expect(throws: RunnerStorageError.outsideVolume(path: absentChild.path)) { try storage.validatePath(absentChild) }
    try storage.validatePath(root.appendingPathComponent("safe/not-created/guest.bundle"))
    let id = RunnerID(value: "yieldd-retained"), machine = storage.containerURL.appendingPathComponent("plugin-state/machine-apiserver/machines/\(id.value)")
    try FileManager.default.createDirectory(at: machine, withIntermediateDirectories: true)
    #expect(throws: RunnerStorageError.machineStorageRemains(runner: id.value, path: machine.path)) { try storage.requireMachineRemoved(id) }
    try FileManager.default.removeItem(at: machine)
    try storage.requireMachineRemoved(id)
}

@Test
func storageRejectsDotComponentsBeforeWalkingCreationPaths() throws {
    let temp = try TempDirectory(prefix: "storage-path")
    let root = temp.url.resolvingSymlinksInPath().appendingPathComponent("volume")
    let parent = root.appendingPathComponent("a")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: parent.appendingPathComponent("link"), withDestinationURL: temp.url)
    let storage = RunnerStorage(volumePath: root.path, volumeUUID: UUID().uuidString)
    for relative in ["a/link/../nonexistent.txt", "a/./missing", "a/../missing", "missing/../target"] {
        let url = URL(fileURLWithPath: root.path + "/" + relative)
        #expect(throws: RunnerStorageError.outsideVolume(path: url.path)) { try storage.validatePaths([url]) }
    }
    for path in [root.path + "/.", parent.path + "/.."] {
        let invalid = RunnerStorage(volumePath: path, volumeUUID: storage.volumeUUID)
        #expect(throws: RunnerStorageError.volumeUnavailable(path: path)) { try invalid.validatePaths([parent]) }
    }
}

@Test
func startupRejectsTemplateInsideCleanupRootsWithoutDeletingIt() throws {
    let temp = try TempDirectory(prefix: "storage-template-guard")
    let root = temp.url.resolvingSymlinksInPath().appendingPathComponent("volume", isDirectory: true)
    let state = temp.url.appendingPathComponent("state", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
    let storage = RunnerStorage(volumePath: root.path, volumeUUID: UUID().uuidString)
    try storage.save(in: state)
    let legacyTemplate = storage.legacyProbesURL.appendingPathComponent("yieldd-template.bundle", isDirectory: true)
    let sentinel = legacyTemplate.appendingPathComponent("Disk.img")
    try FileManager.default.createDirectory(at: legacyTemplate, withIntermediateDirectories: true)
    try Data("template-disk".utf8).write(to: sentinel)
    let isTemplateInsideCloneRoot: (any Error) -> Bool = {
        if case MacOSVirtualizationBackendError.templateInsideCloneRoot = $0 { return true }
        return false
    }
    #expect {
        try runConnectedService(
            server: URL(string: "https://example.test")!, deviceID: UUID().uuidString.lowercased(),
            loadToken: { Issue.record("token loaded before template check"); return "unused" },
            platforms: [.macOS], template: legacyTemplate, stop: RunnerPoolStop(),
            stateDirectory: state, requireSupportedHost: {}
        )
    } throws: { isTemplateInsideCloneRoot($0) }
    #expect(try Data(contentsOf: sentinel) == Data("template-disk".utf8))
    let machineOptions = try RunnerMachineOptions.parse(["--template", legacyTemplate.path])
    let leaseStore = try RunnerLeaseStore(directory: state)
    #expect {
        _ = try machineOptions.makeBackend(leaseStore: leaseStore, executor: RecordingProcessExecutor(outcomes: []),
                                           checkCancellation: {}, wait: { _ in }, requireEntitlement: {})
    } throws: { isTemplateInsideCloneRoot($0) }
    #expect(try Data(contentsOf: sentinel) == Data("template-disk".utf8))
    #expect {
        try storage.validateTemplateLocation(storage.clonesURL.appendingPathComponent("yieldd-template.bundle", isDirectory: true))
    } throws: { isTemplateInsideCloneRoot($0) }
    try storage.validateTemplateLocation(root.appendingPathComponent("VM.bundle", isDirectory: true))
}

@Test
func missingStorageBlocksCreationDestructionDoctorAndRejectsRelativeCLI() throws {
    let cliErr = try #require(#expect(throws: (any Error).self) { try StorageConfigureCommand.parse(["--volume", "relative"]) })
    #expect(StorageConfigureCommand.message(for: cliErr) == "--volume must be an absolute mount point.")

    let fixture = try ProbeBundleFixture(), executor = RecordingProcessExecutor(outcomes: [])
    let linux = try AppleContainerBackend(containerURL: URL(fileURLWithPath: "/missing/container"), executor: executor, stateDirectory: fixture.rootURL)
    let mac = try MacOSVirtualizationBackend(stateDirectory: fixture.rootURL, templateURL: fixture.templateURL, cloneRootURL: fixture.cloneRootURL,
        executor: executor, requireEntitlement: {}, makeMachine: { _, _, _ in Issue.record("No VM may be created without a quota"); throw TestFailure.create })
    for b: any RunnerBackend in [linux, mac] { #expect(throws: RunnerStorageError.notConfigured) { try b.create(id: RunnerID(value: "yieldd-test"), memory: .full) } }
    #expect(executor.requests.isEmpty && !FileManager.default.fileExists(atPath: fixture.cloneRootURL.path))

    let id = RunnerID(value: "yieldd-retained"), bundle = try MacOSRunnerCloneStore(rootURL: fixture.cloneRootURL).bundleURL(for: id)
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    for b: any RunnerBackend in [linux, mac] { #expect(throws: RunnerStorageError.notConfigured) { try b.destroy(id) } }
    #expect(executor.requests.isEmpty && FileManager.default.fileExists(atPath: bundle.path))

    let report = Doctor(stateDirectory: fixture.rootURL, executor: executor, executableLocator: ExecutableLocator(searchPath: fixture.rootURL.path)).run()
    #expect(!report.succeeded && report.checks.last == DoctorCheck(name: "Runner storage", status: .failed(describeError(RunnerStorageError.notConfigured))))
    #expect(executor.requests.isEmpty && !FileManager.default.fileExists(atPath: fixture.rootURL.appendingPathComponent("agent.json").path))
}

@Test
func containerStatusValidationCoversStoppedNestedLegacyAndMissingRoots() throws {
    let temp = try TempDirectory(prefix: "storage-cs"), container = URL(fileURLWithPath: "/test/container")
    let storage = RunnerStorage(volumePath: temp.url.resolvingSymlinksInPath().path, volumeUUID: UUID().uuidString)
    try FileManager.default.createDirectory(at: storage.containerURL, withIntermediateDirectories: true)

    let stoppedErr = try #require(#expect(throws: RunnerStorageError.self) {
        try storage.validateContainer(containerExecutable: container, executor: RecordingProcessExecutor(outcomes: [.success(processResult(stderr: "service stopped", status: 1))]))
    })
    #expect(describeError(stoppedErr).contains("--app-root") && describeError(stoppedErr).contains("service stopped"))

    for nested in [false, true] {
        let match = nested ? #"{"status":"running","paths":{"appRoot":"\#(storage.containerURL.path)"}}"# : #"{"status":"running","appRoot":"\#(storage.containerURL.path)"}"#
        let mismatch = nested ? #"{"status":"running","paths":{"appRoot":"\#(temp.url.path)"}}"# : #"{"status":"running","appRoot":"\#(temp.url.path)"}"#
        let exec = RecordingProcessExecutor(outcomes: [.success(processResult(stdout: match)), .success(processResult(stdout: mismatch))])
        try storage.validateContainer(containerExecutable: container, executor: exec)
        #expect(throws: RunnerStorageError.containerRootMismatch(path: storage.containerURL.path)) { try storage.validateContainer(containerExecutable: container, executor: exec) }
    }

    try storage.validateContainer(containerExecutable: container, executor: RecordingProcessExecutor(outcomes: [
        .success(processResult(stdout: #"{"status":"running","paths":null,"appRoot":"\#(storage.containerURL.path)"}"#)),
    ]))

    for bad in [#"{"status":"running"}"#, #"{"status":"running","paths":null}"#] {
        #expect(throws: RunnerStorageError.containerUnavailable(detail: "system status did not report paths.appRoot")) {
            try storage.validateContainer(containerExecutable: container, executor: RecordingProcessExecutor(outcomes: [.success(processResult(stdout: bad))]))
        }
    }
}

final class StorageFixture {
    let temp: TempDirectory
    var directory: URL { temp.url }
    init() throws { temp = try TempDirectory(prefix: "yieldd-storage") }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
