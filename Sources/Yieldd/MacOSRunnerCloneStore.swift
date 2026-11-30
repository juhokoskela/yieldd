import Darwin
import Foundation

func removeMacOSRunnerFiles(_ id: RunnerID, in directory: URL, executor: any ProcessExecuting,
                            makeCloneStore: (() throws -> MacOSRunnerCloneStore)? = nil) throws {
    var failures: [RunnerSessionCleanupFailure] = []
    do { try RunnerNetworkDirectories(stateDirectory: directory).remove(id) } catch { failures.append(.init(step: .network, error: error)) }
    do {
        let store = try (makeCloneStore ?? { try MacOSRunnerCloneStore(stateDirectory: directory, executor: executor) })()
        try store.remove(id)
    } catch { failures.append(.init(step: .machine, error: error)) }
    if !failures.isEmpty { throw RunnerSessionError.cleanupFailed(failures) }
}

func removeUnleasedRunnerFiles(in directory: URL, ownershipDescriptor: Int32? = nil, executor: ProcessExecutor = ProcessExecutor(),
                               checkCancellation: () throws -> Void = {},
                               makeCloneStore: (() throws -> MacOSRunnerCloneStore)? = nil) throws {
    let makeStore = makeCloneStore ?? { try MacOSRunnerCloneStore(stateDirectory: directory, executor: executor) }
    var failures: [RunnerSessionCleanupFailure] = []
    try checkCancellation()
    do { try RunnerNetworkDirectories(stateDirectory: directory).removeUnleased() }
    catch {
        if isCancellation(error) { throw error }
        if case let RunnerSessionError.cleanupFailed(entries) = error { failures.append(contentsOf: entries) }
        else { failures.append(.init(step: .network, error: error)) }
    }
    do { try ArchiveCacheVolume.recover(in: directory, ownershipDescriptor: ownershipDescriptor, executor: executor) }
    catch {
        if isCancellation(error) { throw error }
        failures.append(.init(step: .archiveCache, error: error))
    }
    do { try makeStore().removeUnleased(checkCancellation: checkCancellation) }
    catch {
        if isCancellation(error) { throw error }
        failures.append(.init(step: .machine, error: error))
    }
    if !failures.isEmpty { throw RunnerSessionError.cleanupFailed(failures) }
}

struct MacOSRunnerCloneStore {
    let rootURL: URL
    private let legacyProbeRootURL: URL?
    private let validateRoot: (URL) throws -> Void

    init(rootURL: URL, legacyProbeRootURL: URL? = nil) {
        self.rootURL = rootURL
        self.legacyProbeRootURL = legacyProbeRootURL
        validateRoot = { _ in }
    }

    init(stateDirectory: URL, executor: any ProcessExecuting = ProcessExecutor()) throws {
        let storage = try RunnerStorage.required(in: stateDirectory)
        rootURL = storage.clonesURL
        // Keep sweeping legacy macos-probes clones left by pre-retirement probe crashes on the shared quota volume.
        legacyProbeRootURL = storage.volumeURL.appendingPathComponent("macos-probes", isDirectory: true)
        validateRoot = { url in
            let current = try RunnerStorage.validated(in: stateDirectory, executor: executor)
            guard current == storage else { throw RunnerStorageError.volumeUnavailable(path: storage.volumePath) }
            try current.validatePath(url)
        }
    }

    func removeUnleased(checkCancellation: () throws -> Void = {}) throws {
        var failures: [any Error] = []
        let roots = [rootURL] + (legacyProbeRootURL.map { [$0] } ?? [])
        for root in roots {
            try checkCancellation()
            do { try removeUnleased(in: root, checkCancellation: checkCancellation) }
            catch {
                if isCancellation(error) { throw error }
                if case let MacOSRunnerCloneStoreError.cleanupFailed(entries) = error { failures.append(contentsOf: entries) }
                else { failures.append(error) }
            }
        }
        if failures.count == 1, let cloneError = failures[0] as? MacOSRunnerCloneStoreError { throw cloneError }
        if !failures.isEmpty { throw MacOSRunnerCloneStoreError.cleanupFailed(failures) }
    }

    private func removeUnleased(in root: URL, checkCancellation: () throws -> Void) throws {
        guard try rootExists(at: root) else { return }
        var failures: [any Error] = []
        for entry in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            try checkCancellation()
            guard ["creating", "bundle"].contains(entry.pathExtension),
                  RunnerID(value: entry.deletingPathExtension().lastPathComponent).isValid else { continue }
            do {
                let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isDirectory == true, values.isSymbolicLink != true { try FileManager.default.removeItem(at: entry) }
            } catch { failures.append(error) }
        }
        if !failures.isEmpty { throw MacOSRunnerCloneStoreError.cleanupFailed(failures) }
    }

    private func rootExists(at url: URL) throws -> Bool {
        try validateRoot(url)
        var status = stat()
        guard Darwin.lstat(url.path, &status) == 0 else {
            if errno == ENOENT { return false }
            throw lastPOSIXError()
        }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw MacOSRunnerCloneStoreError.invalidRoot(url.path) }
        return true
    }

    func creatingURL(for id: RunnerID) throws -> URL { try url(for: id, suffix: "creating") }
    func bundleURL(for id: RunnerID) throws -> URL { try url(for: id, suffix: "bundle") }

    func remove(_ id: RunnerID) throws {
        let urls = try [creatingURL(for: id), bundleURL(for: id)]
        guard try rootExists(at: rootURL) else { return }
        var failures: [any Error] = []
        for url in urls {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { continue }
            catch { failures.append(error) }
        }
        if !failures.isEmpty { throw MacOSRunnerCloneStoreError.cleanupFailed(failures) }
    }

    private func url(for id: RunnerID, suffix: String) throws -> URL {
        guard id.isValid else { throw RunnerLeaseError.invalidRunnerID(path: rootURL.path) }
        return rootURL.appendingPathComponent("\(id.value).\(suffix)", isDirectory: true)
    }
}

enum MacOSRunnerCloneStoreError: Error, LocalizedError {
    case invalidRoot(String), cleanupFailed([any Error])

    var errorDescription: String? {
        switch self {
        case let .invalidRoot(path): "The macOS runner clone root must be a directory, not a symbolic link: \(path)"
        case let .cleanupFailed(errors): "Could not remove macOS runner clones: \(errors.map(describeError).joined(separator: "; "))"
        }
    }
}
