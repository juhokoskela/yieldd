import CryptoKit
import Darwin
import Foundation

protocol RunnerNetworkRelaying: AnyObject {
    var socketURL: URL { get }
    var sshSocketURL: URL { get }
    var isRunning: Bool { get }
    func check() throws
    func stop(deadline: DispatchTime?) throws
}

extension RunnerNetworkRelay: RunnerNetworkRelaying {}

protocol RunnerNetworking {
    func start(for id: RunnerID, checkCancellation: () throws -> Void) throws -> any RunnerNetworkRelaying
}

struct RunnerNetwork: RunnerNetworking {
    private let executableURL: URL, directories: RunnerNetworkDirectories, cacheSocket: URL?, platform: RunnerPlatform
    static var bundledRelayURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/yieldd-network-relay") }

    init(stateDirectory: URL, platform: RunnerPlatform, executableURL: URL = bundledRelayURL, cacheSocket: URL? = nil) throws {
        self.cacheSocket = cacheSocket; self.executableURL = executableURL; self.platform = platform
        directories = try RunnerNetworkDirectories(stateDirectory: stateDirectory)
    }

    static func requireRelay(at executableURL: URL = bundledRelayURL) throws {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw RunnerNetworkError.missingRelay(executableURL.path)
        }
    }

    func start(for id: RunnerID, checkCancellation: () throws -> Void) throws -> any RunnerNetworkRelaying {
        try checkCancellation()
        let directory = try directories.create(for: id)
        guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw POSIXError(.ENOTEMPTY)
        }
        do {
            return try RunnerNetworkRelay.start(executableURL: executableURL, directory: directory,
                identity: (runner: id.value, platform: platform.rawValue), cacheSocket: cacheSocket, checkCancellation: checkCancellation)
        } catch {
            if let relayError = error as? RunnerNetworkRelayError, case .startAndCleanupFailed = relayError { throw error }
            do { try directories.remove(id) }
            catch let cleanup { throw RunnerNetworkRelayError.startAndCleanupFailed(start: error, cleanup: cleanup) }
            throw error
        }
    }
}

// Callers hold runner ownership; every directory check rejects replaced paths rather than following symlinks.
struct RunnerNetworkDirectories {
    let rootURL: URL
    private static let keyBytes = 12

    init(stateDirectory: URL) throws {
        rootURL = try RunnerNetworkRelay.userTemporaryDirectory()
            .appendingPathComponent("yn-\(Self.key(stateDirectory.resolvingSymlinksInPath().path).prefix(16))", isDirectory: true)
    }

    func create(for id: RunnerID) throws -> URL {
        let dir = try directory(for: id)
        try Self.createPrivateDirectory(rootURL); try Self.createPrivateDirectory(dir)
        return dir
    }

    func remove(_ id: RunnerID) throws {
        let dir = try directory(for: id)
        guard try Self.exists(rootURL), try Self.exists(dir) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    func removeUnleased() throws {
        guard try Self.exists(rootURL) else { return }
        var failures: [RunnerSessionCleanupFailure] = []
        for entry in try FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            guard name.count == Self.keyBytes * 2, name.allSatisfy({ "0123456789abcdef".contains($0) }) else { continue }
            do { if try Self.exists(entry) { try FileManager.default.removeItem(at: entry) } }
            catch { failures.append(.init(step: .network, error: error)) }
        }
        if !failures.isEmpty { throw RunnerSessionError.cleanupFailed(failures) }
    }

    private func directory(for id: RunnerID) throws -> URL {
        guard id.isValid else { throw RunnerLeaseError.invalidRunnerID(path: rootURL.path) }
        return rootURL.appendingPathComponent(Self.key(id.value), isDirectory: true)
    }

    private static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(keyBytes).map { String(format: "%02x", $0) }.joined()
    }

    static func createPrivateDirectory(_ url: URL) throws {
        if mkdir(url.path, 0o700) == 0 { guard chmod(url.path, 0o700) == 0 else { throw lastPOSIXError() } }
        else if errno != EEXIST { throw lastPOSIXError() }
        guard try exists(url) else { throw POSIXError(.ENOENT) }
    }

    private static func exists(_ url: URL) throws -> Bool {
        do { try RunnerNetworkRelay.requirePrivateDirectory(url); return true }
        catch let error as POSIXError where error.code == .ENOENT { return false }
    }
}

enum RunnerNetworkError: Error, LocalizedError {
    case missingRelay(String)
    var errorDescription: String? {
        switch self { case let .missingRelay(p): "The runner network relay is missing at \(p). Build and use yieldd.app with Scripts/build-local-app.sh." }
    }
}
