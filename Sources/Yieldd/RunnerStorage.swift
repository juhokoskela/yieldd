import Darwin
import Foundation

struct RunnerStorage: Codable, Equatable {
    static let maximumConfigurationBytes = 8 * 1_024
    static let machinesPath = "plugin-state/machine-apiserver/machines"
    let volumePath: String
    let volumeUUID: String

    var volumeURL: URL { URL(fileURLWithPath: volumePath, isDirectory: true) }
    var containerURL: URL { volumeURL.appendingPathComponent("container", isDirectory: true) }
    var clonesURL: URL { volumeURL.appendingPathComponent("macos-runners", isDirectory: true) }
    var legacyProbesURL: URL { volumeURL.appendingPathComponent("macos-probes", isDirectory: true) }
    var cleanupCloneRoots: [URL] { [clonesURL, legacyProbesURL] }
    static func cloneRoot(in directory: URL) throws -> URL { try required(in: directory).clonesURL }

    static func load(in directory: URL) throws -> Self? {
        let file = directory.appendingPathComponent("storage.json")
        let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { if errno == ENOENT { return nil }; throw lastPOSIXError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw lastPOSIXError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw RunnerStorageError.invalidConfiguration(path: file.path, reason: "not a regular file") }
        let data = try handle.read(upToCount: maximumConfigurationBytes + 1) ?? Data()
        guard data.count <= maximumConfigurationBytes else {
            throw RunnerStorageError.configurationTooLarge(path: file.path, maximumBytes: maximumConfigurationBytes)
        }
        let stored: Self
        do { stored = try JSONDecoder().decode(Self.self, from: data) }
        catch { throw RunnerStorageError.invalidConfiguration(path: file.path, reason: describeError(error)) }
        guard stored.volumePath.hasPrefix("/"), UUID(uuidString: stored.volumeUUID) != nil else {
            throw RunnerStorageError.invalidConfiguration(path: file.path, reason: "expected an absolute mount point and a volume UUID")
        }
        return stored
    }

    static func required(in directory: URL) throws -> Self {
        guard let storage = try load(in: directory) else { throw RunnerStorageError.notConfigured }
        return storage
    }

    static func validated(in directory: URL) throws -> Self {
        let storage = try required(in: directory)
        try storage.validate(stateDirectory: directory)
        return storage
    }

    func save(in directory: URL) throws {
        if let existing = try Self.load(in: directory) {
            guard existing == self else { throw RunnerStorageError.alreadyConfigured }
            return
        }
        try writePrivateJSON(self, to: directory.appendingPathComponent("storage.json"))
    }

    @discardableResult
    func validate(stateDirectory: URL) throws -> APFSQuotaVolume {
        let volume = try APFSQuotaVolume.read(at: volumeURL)
        try validate(volume, stateDirectory: stateDirectory)
        return volume
    }

    func validate(_ volume: APFSQuotaVolume, stateDirectory: URL) throws {
        guard volume.uuid == volumeUUID, volumeURL.resolvingSymlinksInPath().path == volumePath else {
            throw RunnerStorageError.volumeUnavailable(path: volumePath)
        }
        guard volume.quotaBytes > 0 else { throw RunnerStorageError.noQuota(path: volumePath) }
        guard try Self.device(at: stateDirectory) != Self.device(at: volumeURL) else { throw RunnerStorageError.journalOnGuestVolume }
    }

    func validatePath(_ url: URL) throws { try validatePaths([url]) }

    func validatePaths(_ urls: [URL]) throws {
        var root = stat()
        guard lstat(volumePath, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else { throw RunnerStorageError.volumeUnavailable(path: volumePath) }
        for url in urls {
            let path = url.standardizedFileURL
            guard path.pathComponents.starts(with: volumeURL.pathComponents) else { throw RunnerStorageError.outsideVolume(path: url.path) }
            var prefix = volumeURL
            for component in path.pathComponents.dropFirst(volumeURL.pathComponents.count) {
                prefix.appendPathComponent(component)
                var status = stat()
                if lstat(prefix.path, &status) != 0 {
                    if errno == ENOENT { break }
                    throw lastPOSIXError()
                }
                guard status.st_mode & S_IFMT != S_IFLNK, status.st_dev == root.st_dev else {
                    throw RunnerStorageError.outsideVolume(path: url.path)
                }
            }
        }
    }

    func validateMacOS(template: URL, clones: URL) throws {
        guard clones.standardizedFileURL == clonesURL else {
            throw RunnerStorageError.invalidCloneRoot(path: clones.path)
        }
        try validateTemplateLocation(template)
        try validatePaths([template, clones])
    }

    func validateTemplateLocation(_ template: URL) throws {
        for root in cleanupCloneRoots {
            try MacOSVirtualizationBackend.validateTemplateLocation(template, cloneRootURL: root)
        }
    }

    static func containerStatusRequest(_ executable: URL) -> ProcessRequest {
        ProcessRequest(executableURL: executable, arguments: ["system", "status", "--format", "json"],
                       timeout: 15, outputCapture: .tail(maxBytes: 64 * 1_024), cancellable: false)
    }

    func validateContainer(containerExecutable: URL, executor: any ProcessExecuting = ProcessExecutor()) throws {
        try validateContainer { try executor.execute(Self.containerStatusRequest(containerExecutable)) }
    }

    func validateContainer(readStatus: () throws -> ProcessResult) throws {
        try validatePaths([containerURL] + ["containers", "content", "snapshots", "volumes", "plugin-state", Self.machinesPath]
            .map { containerURL.appendingPathComponent($0) })
        let res = try readStatus()
        guard res.terminationReason == .exit, res.terminationStatus == 0 else { throw RunnerStorageError.containerUnavailable(detail: res.stderrText) }
        struct Status: Decodable { struct Paths: Decodable { let appRoot: String }; let status: String; let paths: Paths?; let appRoot: String? }
        let status: Status
        do { status = try JSONDecoder().decode(Status.self, from: res.stdout) }
        catch { throw RunnerStorageError.containerUnavailable(detail: describeError(error)) }
        guard status.status == "running" else { throw RunnerStorageError.containerUnavailable(detail: status.status) }
        guard let appRoot = status.paths?.appRoot ?? status.appRoot else {
            throw RunnerStorageError.containerUnavailable(detail: "system status did not report paths.appRoot")
        }
        guard URL(fileURLWithPath: appRoot).resolvingSymlinksInPath() == containerURL else {
            throw RunnerStorageError.containerRootMismatch(path: containerURL.path)
        }
    }

    func requireMachineRemoved(_ id: RunnerID) throws {
        guard id.isValid else { throw RunnerLeaseError.invalidRunnerID(path: containerURL.path) }
        let machines = containerURL.appendingPathComponent(Self.machinesPath)
        try validatePath(machines)
        let bundle = machines.appendingPathComponent(id.value)
        var status = stat()
        if lstat(bundle.path, &status) == 0 { throw RunnerStorageError.machineStorageRemains(runner: id.value, path: bundle.path) }
        guard errno == ENOENT else { throw lastPOSIXError() }
    }

    private static func device(at url: URL) throws -> dev_t {
        var current = url
        while true {
            var status = stat()
            if stat(current.path, &status) == 0 { return status.st_dev }
            guard errno == ENOENT, current.path != "/" else { throw lastPOSIXError() }
            current.deleteLastPathComponent()
        }
    }
}

struct APFSQuotaVolume: Equatable {
    let uuid: String, quotaBytes: UInt64

    static func read(at url: URL) throws -> Self {
        let path = url.path
        let unavailable = RunnerStorageError.volumeUnavailable(path: path)
        let fd = open(path, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw unavailable }
        defer { _ = close(fd) }

        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_SNAPSHOT) == 0,
              withUnsafeBytes(of: fs.f_fstypename, { $0.starts(with: "apfs\0".utf8) }) else { throw unavailable }
        let mountPoint = withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard mountPoint == path else { throw unavailable }

        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_UUID | ATTR_VOL_QUOTA_SIZE)

        // Darwin packs the total length, UUID and off_t at four-byte boundaries.
        let uuidOffset = MemoryLayout<UInt32>.size
        let quotaOffset = uuidOffset + MemoryLayout<uuid_t>.size
        let size = quotaOffset + MemoryLayout<off_t>.size
        return try withUnsafeTemporaryAllocation(byteCount: size, alignment: MemoryLayout<UInt32>.alignment) { buffer in
            guard fgetattrlist(fd, &attributes, buffer.baseAddress!, size, 0) == 0,
                  buffer.load(as: UInt32.self) == size else { throw unavailable }
            let uuid = buffer.loadUnaligned(fromByteOffset: uuidOffset, as: uuid_t.self)
            let quota = buffer.loadUnaligned(fromByteOffset: quotaOffset, as: off_t.self)
            guard quota >= 0 else { throw unavailable }
            return Self(uuid: UUID(uuid: uuid).uuidString, quotaBytes: UInt64(quota))
        }
    }
}

enum RunnerStorageError: Error, Equatable, LocalizedError {
    case notConfigured, alreadyConfigured, outstandingRecovery, journalOnGuestVolume
    case invalidConfiguration(path: String, reason: String), configurationTooLarge(path: String, maximumBytes: Int)
    case volumeUnavailable(path: String), noQuota(path: String), outsideVolume(path: String), invalidDirectory(path: String)
    case invalidCloneRoot(path: String), containerRootMismatch(path: String), containerUnavailable(detail: String)
    case machineStorageRemains(runner: String, path: String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: "Runner storage is not configured. If cleanup is pending, restore storage.json from your recovery records. Otherwise configure a quota-limited APFS volume with yieldd storage configure. Do not discard cleanup records. See Docs/runner-storage.md."
        case let .invalidConfiguration(p, r): "Invalid runner storage configuration at \(p): \(r). Restore this file; do not discard cleanup records."
        case let .configurationTooLarge(p, m): "Runner storage configuration at \(p) exceeds \(m) bytes. Restore this file; do not discard cleanup records."
        case .alreadyConfigured: "Runner storage is already bound to another volume. Recover all runners before changing storage; keep the original volume and storage.json available for cleanup."
        case .outstandingRecovery: "Recover all standalone and connected runners before configuring storage."
        case let .volumeUnavailable(p): "The configured runner volume is not mounted at \(p) with its original identity. Mount it before starting or recovering runners."
        case let .noQuota(p): "The APFS volume at \(p) has no hard quota. Set a volume quota before using it for runners."
        case .journalOnGuestVolume: "Recovery records must be on a different filesystem from the quota-limited guest storage."
        case let .outsideVolume(p): "Runner storage must remain on the configured quota-limited volume: \(p)"
        case let .invalidDirectory(p): "Runner storage must be a directory, not a file or symbolic link: \(p)"
        case let .invalidCloneRoot(p): "macOS clones must use the configured macos-runners directory: \(p)"
        case let .containerUnavailable(d): "Apple Container is not reachable as a running service. Start it with the configured --app-root, then retry. \(d)"
        case let .containerRootMismatch(p): "Apple Container is not using the configured storage. Stop it, then start it with --app-root \(p). Existing Container data was not moved."
        case let .machineStorageRemains(id, p): "The bundle for \(id) remains at \(p) after Container cleanup. Keep the cleanup records. Restart Container with the configured --app-root and retry recovery. If the bundle remains unlisted, follow the offline repair procedure in Docs/runner-storage.md; repeated recovery alone cannot remove it."
        }
    }
}
