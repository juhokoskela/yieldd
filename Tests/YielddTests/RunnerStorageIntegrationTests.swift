import Darwin
import Foundation
import Testing
@testable import Yieldd

@Test(.enabled(if: ProcessInfo.processInfo.environment["YIELDD_STORAGE_INTEGRATION"] == "1"))
func storageQuotaStopsWritesButNotRecoveryJournal() throws {
    let fx = try StorageFixture(), suffix = UUID().uuidString
    let baseName = "yieldd-base-\(suffix)", quotaName = "yieldd-quota-\(suffix)"
    let base = URL(fileURLWithPath: "/Volumes/\(baseName)"), volume = URL(fileURLWithPath: "/Volumes/\(quotaName)")
    let image = fx.directory.appendingPathComponent("guest-storage.sparsebundle"), executor = ProcessExecutor()
    func run(_ exe: String, _ args: [String]) throws -> ProcessResult {
        let req = ProcessRequest(executableURL: URL(fileURLWithPath: exe), arguments: args, timeout: 60, outputCapture: .tail(maxBytes: 1_024 * 1_024))
        let res = try executor.execute(req)
        if res.terminationStatus != 0 { print(res.stdoutText + res.stderrText) }
        return try res.requireSuccess(for: req)
    }
    _ = try run("/usr/bin/hdiutil", ["create", "-size", "2g", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-volname", baseName, image.path])
    _ = try run("/usr/bin/hdiutil", ["attach", "-nobrowse", image.path])
    var mounted = true
    defer {
        if mounted {
            do { _ = try run("/usr/bin/hdiutil", ["detach", base.path]); mounted = false }
            catch { Issue.record("Could not detach test image at \(image.path): \(error)") }
        }
        if !mounted { fx.remove() }
    }
    struct Info: Decodable { let APFSContainerReference: String; let VolumeUUID: String }
    let info = try PropertyListDecoder().decode(Info.self, from: run("/usr/sbin/diskutil", ["info", "-plist", base.path]).stdout)
    _ = try run("/usr/sbin/diskutil", ["apfs", "addVolume", info.APFSContainerReference, "APFS", quotaName, "-quota", "67108864"])
    let quotaInfo = try PropertyListDecoder().decode(Info.self, from: run("/usr/sbin/diskutil", ["info", "-plist", volume.path]).stdout)
    #expect(try APFSQuotaVolume.read(at: base) == APFSQuotaVolume(uuid: info.VolumeUUID, quotaBytes: 0))
    let leases = try RunnerLeaseStore(directory: fx.directory.appendingPathComponent("journal"))
    let legacy = leases.directory.appendingPathComponent("macos-runners")
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
    try Data().write(to: legacy.appendingPathComponent(".DS_Store"))
    let storage = try configureRunnerStorage(volume: volume, leaseStore: leases)
    #expect(storage.volumeUUID == quotaInfo.VolumeUUID)
    try #expect(configureRunnerStorage(volume: volume, leaseStore: leases) == storage && storage.validate(stateDirectory: leases.directory).quotaBytes == 64 * 1_024 * 1_024)
    let template = volume.appendingPathComponent("Template.bundle"), tmplFx = try ProbeBundleFixture()
    try FileManager.default.copyItem(at: tmplFx.templateURL, to: template)
    try storage.validateMacOS(template: template, clones: storage.clonesURL)
    #expect(throws: RunnerStorageError.outsideVolume(path: fx.directory.path)) { try storage.validateMacOS(template: fx.directory, clones: storage.clonesURL) }
    let cURL = URL(fileURLWithPath: "/test/container")
    try storage.validateContainer(containerExecutable: cURL, executor: RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "{\"status\":\"running\",\"paths\":{\"appRoot\":\"\(storage.containerURL.path)\"}}"))]))
    #expect(throws: RunnerStorageError.containerRootMismatch(path: storage.containerURL.path)) {
        try storage.validateContainer(containerExecutable: cURL, executor: RecordingProcessExecutor(outcomes: [.success(processResult(stdout: "{\"status\":\"running\",\"paths\":{\"appRoot\":\"\(fx.directory.path)\"}}"))]))
    }

    let linuxID = RunnerID(value: "yieldd-linux-quota"), linuxBundle = storage.containerURL.appendingPathComponent("plugin-state/machine-apiserver/machines/\(linuxID.value)")
    try FileManager.default.createDirectory(at: linuxBundle, withIntermediateDirectories: true)
    let container = StorageContainerExecutor(storage: storage, id: linuxID)
    let linux = try AppleContainerBackend(containerURL: cURL, executor: container, stateDirectory: leases.directory)
    try AppleContainerSystem(containerURL: cURL, executor: container, stateDirectory: leases.directory).start()
    #expect(container.startArguments?.contains(storage.containerURL.path) == true)
    #expect(throws: RunnerStorageError.machineStorageRemains(runner: linuxID.value, path: linuxBundle.path)) { try linux.destroy(linuxID) }
    #expect(container.deleteCount == 1)
    container.listed = false
    #expect(throws: RunnerStorageError.machineStorageRemains(runner: linuxID.value, path: linuxBundle.path)) { try linux.destroy(linuxID) }
    container.listed = true; container.removeBundle = true
    try linux.destroy(linuxID)
    #expect(container.deleteCount == 2 && !FileManager.default.fileExists(atPath: linuxBundle.path))

    let offer = testOffer(.macOS, runner: "yieldd-bootstrap-" + UUID().uuidString.lowercased(), owner: UUID().uuidString.lowercased())
    let id = RunnerID(value: offer.runner), clones = try MacOSRunnerCloneStore(stateDirectory: leases.directory), clone = try clones.bundleURL(for: id)
    try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: false)
    let fd = Darwin.open(clone.appendingPathComponent("Disk.img").path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
    try #require(fd >= 0)
    var written = 0, writeError: Int32 = 0
    let block = Data(repeating: 0xA5, count: 1_024 * 1_024)
    while written < 128 * 1_024 * 1_024 {
        let count = block.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if count < 0 { writeError = errno; break }; guard count > 0 else { break }; written += count
    }
    _ = Darwin.close(fd)
    #expect((writeError == ENOSPC || writeError == EDQUOT) && written < 64 * 1_024 * 1_024)

    let journal = ConnectedRunnerStore(directory: leases.directory, platform: .macOS)
    let lease = ConnectedLease(server: "https://example.test", deviceID: UUID().uuidString.lowercased(), offer: offer)
    try journal.save(lease); #expect(try journal.load() == lease)
    try clones.remove(id); #expect(!FileManager.default.fileExists(atPath: clone.path))
    try journal.clear(); #expect(try journal.load() == nil)

    // Upgrade recovery sweeps abandoned legacy macos-probes bundles without touching unrelated files.
    let legacyProbes = storage.volumeURL.appendingPathComponent("macos-probes", isDirectory: true)
    let abandonedProbe = legacyProbes.appendingPathComponent("yieldd-net-\(UUID().uuidString.lowercased()).bundle", isDirectory: true)
    let sentinel = legacyProbes.appendingPathComponent("unrelated.txt")
    try FileManager.default.createDirectory(at: abandonedProbe, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: sentinel)
    try removeUnleasedRunnerFiles(in: leases.directory)
    #expect(!FileManager.default.fileExists(atPath: abandonedProbe.path) && FileManager.default.fileExists(atPath: sentinel.path))

    _ = try run("/usr/bin/hdiutil", ["detach", base.path]); mounted = false
    #expect(throws: (any Error).self) { try MacOSRunnerCloneStore(stateDirectory: leases.directory).remove(id) }
    #expect(!FileManager.default.fileExists(atPath: volume.path))
}

private final class StorageContainerExecutor: ProcessExecuting {
    let storage: RunnerStorage, id: RunnerID
    var listed = true, removeBundle = false, deleteCount = 0, startArguments: [String]?
    init(storage: RunnerStorage, id: RunnerID) { self.storage = storage; self.id = id }
    func execute(_ req: ProcessRequest) throws -> ProcessResult {
        switch Array(req.arguments.prefix(2)) {
        case ["system", "start"]: startArguments = req.arguments; return processResult()
        case ["system", "status"]: return processResult(stdout: "{\"status\":\"running\",\"paths\":{\"appRoot\":\"\(storage.containerURL.path)\"}}")
        case ["machine", "list"]: return processResult(stdout: listed ? id.value : "")
        case ["machine", "delete"]:
            deleteCount += 1
            if removeBundle { try FileManager.default.removeItem(at: storage.containerURL.appendingPathComponent("plugin-state/machine-apiserver/machines/\(id.value)")) }
            return processResult()
        default: throw TestFailure.unexpectedProcessRequest
        }
    }
}
