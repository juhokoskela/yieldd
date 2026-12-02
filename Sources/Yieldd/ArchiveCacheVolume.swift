import Darwin
import Foundation

struct ArchiveCacheVolume {
    let directory: URL, mount: URL, maximumMiB: UInt64, ownershipDescriptor: Int32?
    var executor: any ProcessExecuting = ProcessExecutor()
    private var image: URL { directory.appendingPathComponent("archives.sparseimage") }

    struct Store { let directory: URL; let evictionBytes: UInt64 }

    func open() throws -> Store {
        let fm = FileManager.default
        let contents = Set(try fm.contentsOfDirectory(atPath: directory.path))
        // The owner lock is inherited by hdiutil, so recovery cannot race an old create.
        if contents.contains("creating.sparseimage") {
            guard unlink(directory.appendingPathComponent("creating.sparseimage").path) == 0 else { throw lastPOSIXError() }
        }
        if !contents.contains("archives.sparseimage") {
            let size = min(maximumMiB, (try filesystemSize(directory, available: true) / 4) >> 20)
            guard size >= 128 else { throw VolumeError.insufficientSpace }
            let staging = directory.appendingPathComponent("creating.sparseimage")
            try run(["create", "-quiet", "-fs", "APFS", "-type", "SPARSE", "-size", "\(size)m", "-volname", "yieldd archives", staging.path])
            try fm.moveItem(at: staging, to: image)
            try synchronizeRunnerState(directory)
        }
        try validateImage()
        if try attachment() != .mounted { try mountImage() }
        let size = try filesystemSize(mount, available: false)
        guard size <= maximumMiB << 20 else { throw VolumeError.quotaReduced(maximumMiB) }
        let store = mount.appendingPathComponent("store", isDirectory: true)
        try RunnerNetworkDirectories.createPrivateDirectory(store)
        let writeFloor = min(size / 8, 64 << 20), fsAllowance = min(size / 16, 64 << 20)
        return Store(directory: store, evictionBytes: (size - writeFloor - fsAllowance) / 2)
    }

    static func mountPoint(in stateDirectory: URL) -> URL { stateDirectory.appendingPathComponent("archive-volume", isDirectory: true) }

    static func recover(in stateDirectory: URL, ownershipDescriptor: Int32?, executor: ProcessExecutor) throws {
        guard let storage = try RunnerStorage.load(in: stateDirectory) else { return }
        let volume = ArchiveCacheVolume(directory: storage.volumeURL.appendingPathComponent("job-caches/archives"),
            mount: mountPoint(in: stateDirectory), maximumMiB: 0, ownershipDescriptor: ownershipDescriptor, executor: executor)
        var info = stat()
        guard lstat(volume.image.path, &info) == 0 else { if errno == ENOENT { return }; throw lastPOSIXError() }
        _ = try storage.validate(stateDirectory: stateDirectory)
        try storage.validatePath(volume.image)
        try volume.detach()
    }

    func detach() throws {
        switch try attachment(cancellable: false) {
        case .absent: return
        case .unmounted:
            try validateImage()
            try mountImage(forDetachment: true)
        case .mounted: break
        }
        try run(["detach", "-quiet", mount.path], cancellable: false)
    }

    private func validateImage() throws {
        var info = stat()
        guard lstat(image.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw VolumeError.wrongImage
        }
    }

    private func mountImage(forDetachment: Bool = false) throws {
        try RunnerNetworkDirectories.createPrivateDirectory(mount)
        guard try mountedDevice() == nil else { throw VolumeError.wrongImage }
        // A temporary remount for ejection can cover existing host files without changing them.
        if !forDetachment, try !FileManager.default.contentsOfDirectory(atPath: mount.path).isEmpty { throw VolumeError.wrongImage }
        do {
            try run(["attach", "-quiet", "-nobrowse", "-owners", "off", "-mountpoint", mount.path, image.path], cancellable: !forDetachment)
        } catch let error as ProcessExecutionError where forDetachment {
            guard case .nonZeroExit = error else { throw error }
            throw VolumeError.cannotRemountForCleanup(image, error)
        }
        guard try attachment(cancellable: !forDetachment) == .mounted else { throw VolumeError.wrongImage }
    }

    private enum Attachment { case absent, unmounted, mounted }

    private func attachment(cancellable: Bool = true) throws -> Attachment {
        let imagePath = image.resolvingSymlinksInPath().path, mountPath = mount.resolvingSymlinksInPath().path
        // DiskImages can briefly omit a mounted image or retain an old entry after detach.
        for _ in 0..<4 {
            let listed = try Self.parseAttachedImage(run(["info", "-plist"], cancellable: cancellable),
                imagePath: imagePath, mountPath: mountPath)
            switch (listed, try mountedDevice()) {
            case let (.mounted(path), mounted?):
                if Self.blockDevice(path) == mounted { return .mounted }
            case (.absent, nil), (.unmounted, nil):
                if try imageIsIdle() { return .absent }
                if case let .unmounted(devices) = listed, !devices.isEmpty,
                   devices.allSatisfy({ Self.blockDevice($0) != nil }) { return .unmounted }
            default: break
            }
        }
        throw VolumeError.wrongImage
    }

    private func imageIsIdle() throws -> Bool {
        // DiskImages locks its backing file even while the filesystem is unmounted.
        let fd = Darwin.open(image.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
        if fd >= 0 { _ = Darwin.close(fd); return true }
        switch errno {
        case ENOENT: return true
        case EWOULDBLOCK: return false
        default: throw lastPOSIXError()
        }
    }

    private static func blockDevice(_ path: String) -> dev_t? {
        var entry = stat()
        guard lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFBLK else { return nil }
        return entry.st_rdev
    }

    enum ImageListing: Equatable { case absent, unmounted(devices: [String]), mounted(devicePath: String) }

    static func parseAttachedImage(_ output: Data, imagePath: String, mountPath: String) throws -> ImageListing {
        // hdiutil reports hyphenated plist keys. Ignore unrelated disk images on the Mac.
        let plist = try PropertyListSerialization.propertyList(from: output, format: nil)
        guard let images = (plist as? [String: Any])?["images"] as? [[String: Any]] else { throw VolumeError.wrongImage }
        let matches = images.filter { item in
            guard let path = item["image-path"] as? String else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == imagePath
        }
        guard !matches.isEmpty else { return .absent }
        guard matches.count == 1, let entities = matches[0]["system-entities"] as? [[String: Any]] else { throw VolumeError.wrongImage }
        let mounted = entities.filter { $0["mount-point"] != nil }
        guard !mounted.isEmpty else {
            let devices = entities.compactMap { $0["dev-entry"] as? String }
            return .unmounted(devices: devices.count == entities.count ? devices : [])
        }
        guard mounted.count == 1, let path = mounted[0]["mount-point"] as? String,
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == mountPath,
              let device = mounted[0]["dev-entry"] as? String else { throw VolumeError.wrongImage }
        return .mounted(devicePath: device)
    }

    @discardableResult
    private func run(_ arguments: [String], cancellable: Bool = true) throws -> Data {
        try executor.run(URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments, timeout: 90, cancellable: cancellable, ownershipDescriptor: ownershipDescriptor).stdout
    }

    private func mountedDevice() throws -> dev_t? {
        var target = stat(), parent = stat()
        guard lstat(mount.path, &target) == 0 else {
            if errno == ENOENT { return nil }
            throw lastPOSIXError()
        }
        guard target.st_mode & S_IFMT == S_IFDIR,
              lstat(mount.deletingLastPathComponent().path, &parent) == 0, parent.st_mode & S_IFMT == S_IFDIR else { throw VolumeError.wrongImage }
        return target.st_dev == parent.st_dev ? nil : target.st_dev
    }

    private func filesystemSize(_ url: URL, available: Bool) throws -> UInt64 {
        var value = statfs()
        guard statfs(url.path, &value) == 0 else { throw lastPOSIXError() }
        return UInt64(value.f_bsize) * (available ? value.f_bavail : value.f_blocks)
    }

    private enum VolumeError: LocalizedError {
        case insufficientSpace, wrongImage, quotaReduced(UInt64), cannotRemountForCleanup(URL, ProcessExecutionError)
        var errorDescription: String? {
            switch self {
            case .insufficientSpace: "Runner storage needs more free space to create the archive disk."
            case let .quotaReduced(limit): "The archive disk exceeds the current \(limit) MiB allowance. Restore the previous runner quota or reset the archive store."
            case let .cannotRemountForCleanup(image, error):
                "Could not remount \(image.path) for cleanup. Inspect and eject this image in Disk Utility before restarting yieldd. \(error.localizedDescription)"
            case .wrongImage: "The archive disk or its private mount point does not match the configured store."
            }
        }
    }
}
