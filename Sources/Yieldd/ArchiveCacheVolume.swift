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
        var info = stat()
        guard lstat(image.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
            throw VolumeError.wrongImage
        }
        if try !attached() {
            try RunnerNetworkDirectories.createPrivateDirectory(mount)
            guard try mountedDevice() == nil,
                  try fm.contentsOfDirectory(atPath: mount.path).isEmpty else { throw VolumeError.wrongImage }
            try run(["attach", "-quiet", "-nobrowse", "-owners", "off", "-mountpoint", mount.path, image.path])
            guard try attached() else { throw VolumeError.wrongImage }
        }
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

    func detach() throws { if try attached(cancellable: false) { try run(["detach", "-quiet", mount.path], cancellable: false) } }

    private func attached(cancellable: Bool = true) throws -> Bool {
        let imagePath = image.resolvingSymlinksInPath().path, mountPath = mount.resolvingSymlinksInPath().path
        // DiskImages can briefly omit a mounted image or retain an old entry after detach.
        for _ in 0..<4 {
            let listed = try Self.parseAttachedImage(run(["info", "-plist"], cancellable: cancellable),
                imagePath: imagePath, mountPath: mountPath)
            let mounted = try mountedDevice()
            switch listed {
            case .absent where mounted == nil: return false
            case let .mounted(path):
                var entry = stat()
                if let mounted, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFBLK, entry.st_rdev == mounted { return true }
            default: break
            }
        }
        throw VolumeError.wrongImage
    }

    enum ImageListing: Equatable { case absent, unmounted, mounted(devicePath: String) }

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
        guard !mounted.isEmpty else { return .unmounted }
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
        case insufficientSpace, wrongImage, quotaReduced(UInt64)
        var errorDescription: String? {
            switch self {
            case .insufficientSpace: "Runner storage needs more free space to create the archive disk."
            case let .quotaReduced(limit): "The archive disk exceeds the current \(limit) MiB allowance. Restore the previous runner quota or reset the archive store."
            case .wrongImage: "The archive disk or its private mount point does not match the configured store."
            }
        }
    }
}
