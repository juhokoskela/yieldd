import Darwin
import Foundation
import Testing
@testable import Yieldd

@Test func archiveVolumeBoundsConcurrentUnfinishedWritesAcrossRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try RunnerNetworkDirectories.createPrivateDirectory(root)
    let volume = ArchiveCacheVolume(directory: root, mount: ArchiveCacheVolume.mountPoint(in: root), maximumMiB: 128, ownershipDescriptor: nil)
    defer { if (try? volume.detach()) != nil { try? FileManager.default.removeItem(at: root) } }
    let store = try volume.open()
    let reducedErr = try #require(#expect(throws: (any Error).self) {
        _ = try ArchiveCacheVolume(directory: root, mount: volume.mount, maximumMiB: 32, ownershipDescriptor: nil).open()
    })
    #expect(reducedErr.localizedDescription.contains("32 MiB allowance"))
    let published = store.directory.appendingPathComponent("published")
    try Data("keep".utf8).write(to: published)
    var stats = statfs(); #expect(statfs(store.directory.path, &stats) == 0)
    let cap = UInt64(stats.f_bsize) * stats.f_blocks, avail = UInt64(stats.f_bsize) * stats.f_bavail
    #expect(store.evictionBytes > 0 && 2 * store.evictionBytes + min(cap / 8, 64 << 20) < avail)

    let paths = ["upload.pending", "merge.pending"].map { store.directory.appendingPathComponent($0) }
    let bytes = try await withThrowingTaskGroup(of: Int.self) { group in
        for p in paths { group.addTask { try fillArchiveVolume(p, bytes: 96 << 20) } }
        var total = 0; for try await n in group { total += n }; return total
    }
    #expect(bytes > 96 << 20 && bytes <= 128 << 20)
    let recovered = try ArchiveCacheVolume(directory: root, mount: ArchiveCacheVolume.mountPoint(in: root), maximumMiB: 128, ownershipDescriptor: nil).open()
    try #expect(recovered.directory == store.directory && recovered.evictionBytes == store.evictionBytes && String(contentsOf: published, encoding: .utf8) == "keep")
    try volume.detach()
    #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    let reopened = try volume.open()
    try #expect(reopened.evictionBytes == store.evictionBytes && paths.allSatisfy { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize != nil })
    for p in paths { try FileManager.default.removeItem(at: p) }
    #expect(try fillArchiveVolume(reopened.directory.appendingPathComponent("next"), bytes: 1 << 20) == 1 << 20)
}

@Test func archiveVolumeMountPreservationShutdownDeadlineAndRecovery() throws {
    let r1 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), mount = ArchiveCacheVolume.mountPoint(in: r1)
    try RunnerNetworkDirectories.createPrivateDirectory(r1)
    let v1 = ArchiveCacheVolume(directory: r1, mount: mount, maximumMiB: 128, ownershipDescriptor: nil)
    defer { if (try? v1.detach()) != nil { try? FileManager.default.removeItem(at: r1) } }
    try RunnerNetworkDirectories.createPrivateDirectory(mount)
    let marker = mount.appendingPathComponent("existing"); try Data("keep".utf8).write(to: marker)
    #expect(throws: (any Error).self) { try v1.open() }
    try v1.detach()
    try #expect(String(contentsOf: marker, encoding: .utf8) == "keep" && !FileManager.default.fileExists(atPath: mount.appendingPathComponent("store").path))
    try FileManager.default.removeItem(at: marker)
    _ = try v1.open()

    let r2 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try RunnerNetworkDirectories.createPrivateDirectory(r2)
    let v2 = ArchiveCacheVolume(directory: r2, mount: ArchiveCacheVolume.mountPoint(in: r2), maximumMiB: 128, ownershipDescriptor: nil)
    defer { if (try? v2.detach()) != nil { try? FileManager.default.removeItem(at: r2) } }
    let store2 = try v2.open(), stop = RunnerPoolStop(); stop.request()
    try checkArchiveMountOwnership(v1, otherMount: v2.mount)
    var stopping = v2; stopping.executor = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: { .now() })
    let deadlineErr = try #require(#expect(throws: ProcessExecutionError.self) { try stopping.detach() })
    guard case let .executionDeadlineExceeded(req, nil) = deadlineErr else { Issue.record("Unexpected: \(deadlineErr)"); return }
    #expect(req.arguments == ["info", "-plist"] && !req.cancellable && FileManager.default.fileExists(atPath: store2.directory.path))
    _ = try v2.open()
    stopping.executor = ProcessExecutor(checkCancellation: stop.check, maximumExecutionDeadline: { .now() + 5 })
    try stopping.detach()
    #expect(!FileManager.default.fileExists(atPath: store2.directory.path))

    let state = try TempDirectory(prefix: "arch-rec")
    try writePrivateRunnerFile(Data("invalid".utf8), to: state.child("storage.json"))
    let recErr = try #require(#expect(throws: RunnerSessionError.self) {
        try removeUnleasedRunnerFiles(in: state.url, makeCloneStore: testCloneStore(in: state.url))
    })
    guard case let .cleanupFailed(failures) = recErr else { Issue.record("Unexpected: \(recErr)"); return }
    #expect(failures.map(\.step) == [.archiveCache])
}

@Test func archiveServiceRecoversWithoutAWorkerPoll() throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString), storage = root.appendingPathComponent("storage")
    try RunnerNetworkDirectories.createPrivateDirectory(root); try RunnerNetworkDirectories.createPrivateDirectory(storage)
    let volume = ArchiveCacheVolume(directory: storage, mount: ArchiveCacheVolume.mountPoint(in: root), maximumMiB: 128, ownershipDescriptor: nil)
    let exe = root.appendingPathComponent("helper")
    try writeExecutable(at: exe, contents: "#!/bin/sh\nif [ -f \"$YIELDD_CACHE_SOCKET.fail-once\" ]; then /bin/rm \"$YIELDD_CACHE_SOCKET.fail-once\"; exit 1; fi\necho \"$$\" >> \"$YIELDD_CACHE_SOCKET.starts\"\nexec /usr/bin/nc -lU \"$YIELDD_CACHE_SOCKET\"\n")
    let service = try ArchiveCacheService(stateDirectory: root, policy: Data("{}".utf8), stop: RunnerPoolStop(), executable: exe, volumeForLaunch: { volume })
    defer {
        service.stop()
        if (try? volume.detach()) != nil { try? fm.removeItem(at: root) }
        try? fm.removeItem(at: service.socketURL.deletingLastPathComponent())
    }
    try service.ensureRunning()
    let starts = service.socketURL.appendingPathExtension("starts")
    let launches: () throws -> [pid_t] = { try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) } }
    let first = try #require(launches().first)
    try Data().write(to: service.socketURL.appendingPathExtension("fail-once"))
    try #require(kill(first, SIGKILL) == 0)
    let deadline = DispatchTime.now() + 30
    while try launches().count < 2, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    let restarted = try launches(); try #require(restarted.count == 2); #expect(restarted[0] != restarted[1])
    service.stop()
    #expect(throws: CancellationError.self) { try service.ensureRunning() }
    #expect(!fm.fileExists(atPath: service.socketURL.path) && kill(restarted[1], 0) < 0 && errno == ESRCH && !fm.fileExists(atPath: volume.mount.appendingPathComponent("store").path))
}

@Test func archiveVolumeIgnoresUnrelatedDiskImagesWithUnexpectedPlistShapes() throws {
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>images</key><array>
        <dict><key>image-path</key><integer>42</integer><key>system-entities</key><string>unexpected</string></dict>
        <dict><key>image-path</key><string>/tmp/archive.sparseimage</string><key>system-entities</key><array>
            <dict><key>mount-point</key><string>/tmp/archive-mount</string><key>dev-entry</key><string>/dev/disk1s2</string></dict>
        </array></dict>
    </array></dict></plist>
    """
    let data = Data(plist.utf8)
    #expect(try ArchiveCacheVolume.parseAttachedImage(data, imagePath: "/tmp/archive.sparseimage", mountPath: "/tmp/archive-mount") == .mounted(devicePath: "/dev/disk1s2"))
    #expect(try ArchiveCacheVolume.parseAttachedImage(data, imagePath: "/tmp/other.sparseimage", mountPath: "/tmp/archive-mount") == .absent)
}

@Test func archiveVolumeRecoversFromIncompleteDiskImageInventory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try RunnerNetworkDirectories.createPrivateDirectory(root)
    let volume = ArchiveCacheVolume(directory: root, mount: ArchiveCacheVolume.mountPoint(in: root), maximumMiB: 128, ownershipDescriptor: nil)
    defer { if (try? volume.detach()) != nil { try? FileManager.default.removeItem(at: root) } }
    let empty = try archiveInventory([])
    let unmounted = try archiveInventory([["image-path": root.appendingPathComponent("archives.sparseimage").path, "system-entities": []]])
    let inventory = ArchiveTestExecutor()
    var tested = volume
    tested.executor = inventory
    inventory.replacements[2] = empty
    let store = try tested.open()
    let marker = store.directory.appendingPathComponent("kept")
    try Data("keep".utf8).write(to: marker)

    inventory.replacements[inventory.reads + 1] = empty
    #expect(try tested.open().directory == store.directory)
    inventory.replacements[inventory.reads + 1] = empty
    try tested.detach()
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    inventory.replacements[inventory.reads + 1] = unmounted
    _ = try tested.open()
    #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")

    let other = root.appendingPathComponent("other")
    try RunnerNetworkDirectories.createPrivateDirectory(other)
    let foreign = ArchiveCacheVolume(directory: other, mount: volume.mount, maximumMiB: 128, ownershipDescriptor: nil)
    #expect(throws: (any Error).self) { try foreign.open() }
    #expect(throws: (any Error).self) { try foreign.detach() }
    #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")
}

@Test func archiveVolumeReopensAndDetachesAnUnmountedImage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try RunnerNetworkDirectories.createPrivateDirectory(root)
    let volume = ArchiveCacheVolume(directory: root, mount: ArchiveCacheVolume.mountPoint(in: root), maximumMiB: 128, ownershipDescriptor: nil)
    defer { if (try? volume.detach()) != nil { try? FileManager.default.removeItem(at: root) } }
    let marker = try volume.open().directory.appendingPathComponent("kept")
    try Data("keep".utf8).write(to: marker)
    let executor = ProcessExecutor()
    func unmount() throws {
        _ = try executor.run(URL(fileURLWithPath: "/usr/sbin/diskutil"), ["unmount", volume.mount.path], timeout: 30)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    try unmount()
    let image = root.appendingPathComponent("archives.sparseimage").resolvingSymlinksInPath().path
    let missingNode = ["dev-entry": root.appendingPathComponent("missing").path]
    let incompleteListings: [[[String: Any]]] = [
        [],
        [["image-path": image, "system-entities": []]],
        [["image-path": image, "system-entities": [missingNode]]],
    ]
    for images in incompleteListings {
        let response = ProcessResult(stdout: try archiveInventory(images), stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        let recorder = RecordingProcessExecutor(outcomes: Array(repeating: .success(response), count: 8))
        var tested = volume
        tested.executor = recorder
        #expect(throws: (any Error).self) { try tested.detach() }
        #expect(recorder.requests.count == 4 && recorder.requests.allSatisfy { $0.arguments == ["info", "-plist"] })
    }
    _ = try volume.open()
    #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")
    try unmount()
    try RunnerNetworkDirectories.createPrivateDirectory(volume.mount)
    let hostFile = volume.mount.appendingPathComponent("host-file")
    try Data("host contents".utf8).write(to: hostFile)
    defer { try? FileManager.default.removeItem(at: hostFile) }
    #expect(throws: (any Error).self) { try volume.open() }
    let refused = ArchiveTestExecutor()
    refused.attachFailure = processResult(stderr: "no mountable file systems", status: 1)
    var failedCleanup = volume
    failedCleanup.executor = refused
    let failure = try #require(#expect(throws: (any Error).self) { try failedCleanup.detach() })
    #expect(failure.localizedDescription.contains(volume.directory.appendingPathComponent("archives.sparseimage").path))
    #expect(failure.localizedDescription.contains("no mountable file systems"))
    let info = ArchiveTestExecutor()
    info.replacements[1] = try archiveInventory([])
    let cleanup = ArchiveCacheVolume(directory: root, mount: volume.mount, maximumMiB: 0, ownershipDescriptor: nil, executor: info)
    try cleanup.detach()
    // DiskImages holds the backing file open for the entire attachment, including while unmounted.
    let fd = Darwin.open(image, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
    try #require(fd >= 0)
    close(fd)
    #expect(try String(contentsOf: hostFile, encoding: .utf8) == "host contents")
    try FileManager.default.removeItem(at: hostFile)
    _ = try volume.open()
    #expect(try String(contentsOf: marker, encoding: .utf8) == "keep")
}

private func archiveInventory(_ images: [[String: Any]]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: ["images": images], format: .binary, options: 0)
}

private func checkArchiveMountOwnership(_ volume: ArchiveCacheVolume, otherMount: URL) throws {
    let image = volume.directory.appendingPathComponent("archives.sparseimage").path
    func listing(deviceAt mounted: URL) throws -> Data {
        var fs = statfs()
        guard statfs(mounted.path, &fs) == 0 else { throw lastPOSIXError() }
        let device = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return try archiveInventory([["image-path": image, "system-entities": [["mount-point": volume.mount.path, "dev-entry": device]]]])
    }
    let missing = try archiveInventory([]), foreign = try listing(deviceAt: otherMount), owned = try listing(deviceAt: volume.mount)
    for (data, verified) in [(missing, false), (foreign, false), (owned, true)] {
        let response = ProcessResult(stdout: data, stderr: Data(), terminationReason: .exit, terminationStatus: 0)
        let recorder = RecordingProcessExecutor(outcomes: Array(repeating: .success(response), count: 8))
        var tested = volume; tested.executor = recorder
        if verified {
            try tested.detach()
            #expect(recorder.requests.map(\.arguments) == [["info", "-plist"], ["detach", "-quiet", volume.mount.path]])
        } else {
            #expect(throws: (any Error).self) { try tested.detach() }
            #expect(recorder.requests.count == 4 && recorder.requests.allSatisfy { $0.arguments == ["info", "-plist"] })
        }
    }
}

private final class ArchiveTestExecutor: ProcessExecuting {
    var reads = 0, replacements: [Int: Data] = [:]
    var attachFailure: ProcessResult?
    func execute(_ request: ProcessRequest) throws -> ProcessResult {
        if request.arguments.first == "attach", let attachFailure { return attachFailure }
        let result = try ProcessExecutor().execute(request)
        if request.arguments == ["info", "-plist"], result.terminationReason == .exit, result.terminationStatus == 0 {
            reads += 1
            if let data = replacements[reads] {
                return ProcessResult(stdout: data, stderr: result.stderr, terminationReason: result.terminationReason,
                                     terminationStatus: result.terminationStatus)
            }
        }
        return result
    }
}

private func fillArchiveVolume(_ file: URL, bytes: Int) throws -> Int {
    let fd = open(file.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let chunk = [UInt8](repeating: 0xa3, count: 1 << 20)
    return try chunk.withUnsafeBytes { data in
        var written = 0
        while written < bytes {
            let n = Darwin.write(fd, data.baseAddress, min(bytes - written, data.count))
            if n < 0 { if errno == ENOSPC { return written }; throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard n > 0 else { throw POSIXError(.EIO) }
            written += n
        }
        return written
    }
}
