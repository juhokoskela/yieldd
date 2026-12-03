import Darwin
import Foundation

struct ConnectedOffer: Codable, Equatable, Sendable {
    let slot: Int, owner: String, runner: String, repository: String, platform: String, architecture: String

    init(owner: String, runner: String, repository: String, platform: String, architecture: String, slot: Int = 0) throws {
        let suffix = String(runner.dropFirst("yieldd-bootstrap-".count))
        guard (0..<RunnerPool.maximumSlots).contains(slot), isLowercaseUUID(owner),
              runner.hasPrefix("yieldd-bootstrap-"), isLowercaseUUID(suffix),
              ["linux", "macos"].contains(platform), architecture == "arm64" else {
            throw ConnectedRunnerError.invalidOffer
        }
        do { try validateGitHubRepository(repository) } catch { throw ConnectedRunnerError.invalidOffer }
        self.slot = slot; self.owner = owner; self.runner = runner; self.repository = repository
        self.platform = platform; self.architecture = architecture
    }

    var runnerPlatform: RunnerPlatform { platform == "macos" ? .macOS : .linux }

    init(from decoder: any Decoder) throws {
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(owner: v.decode(String.self, forKey: .owner), runner: v.decode(String.self, forKey: .runner),
                      repository: v.decode(String.self, forKey: .repository), platform: v.decode(String.self, forKey: .platform),
                      architecture: v.decode(String.self, forKey: .architecture), slot: v.decode(Int.self, forKey: .slot))
    }
}

struct ConnectedLease: Codable, Equatable { let server: String; let deviceID: String; let offer: ConnectedOffer }

struct ConnectedRunnerStore {
    let directory: URL
    var platform: RunnerPlatform = .linux
    var slot: Int = 0
    var publish: (URL, URL) throws -> Void = { src, dst in
        guard Darwin.rename(src.path, dst.path) == 0 else { throw lastPOSIXError() }
    }
    var file: URL {
        let name = platform == .linux ? "connected-runner" : "connected-macos-runner"
        return directory.appendingPathComponent(slot == 0 ? "\(name).json" : "\(name)-\(slot).json")
    }

    static func all(in directory: URL) -> [ConnectedRunnerStore] {
        [RunnerPlatform.macOS, .linux].flatMap { p in (0..<RunnerPool.maximumSlots).map { ConnectedRunnerStore(directory: directory, platform: p, slot: $0) } }
    }

    static func hasRecovery(in directory: URL) -> Bool {
        all(in: directory).contains { FileManager.default.fileExists(atPath: $0.file.path) }
    }

    func load() throws -> ConnectedLease? {
        let data: Data?
        do { data = try readPrivateRunnerFile(file, maximumBytes: 8_192) }
        catch RunnerStateFileError.invalidFile { throw ConnectedRunnerError.invalidState }
        guard let data else { return nil }
        let lease: ConnectedLease
        do { lease = try JSONDecoder().decode(ConnectedLease.self, from: data) }
        catch let DecodingError.keyNotFound(key, ctx) where key.stringValue == "slot" && ctx.codingPath.map(\.stringValue) == ["offer"] {
            throw ConnectedRunnerError.previousVersionState
        } catch { throw ConnectedRunnerError.invalidState }
        guard lease.offer.runnerPlatform == platform, lease.offer.slot == slot else { throw ConnectedRunnerError.invalidState }
        return lease
    }

    func save(_ lease: ConnectedLease) throws {
        guard lease.offer.runnerPlatform == platform, lease.offer.slot == slot else { throw ConnectedRunnerError.invalidState }
        let data = try JSONEncoder().encode(lease)
        guard data.count <= 8_192 else { throw ConnectedRunnerError.invalidState }
        try writePrivateRunnerFile(data, to: file, publish: publish)
    }

    func clear() throws {
        try FileManager.default.removeItem(at: file)
        try synchronizeRunnerState(directory)
    }
}

enum ConnectedRunnerError: Error, Equatable, LocalizedError {
    case previousVersionState, invalidOffer, invalidState, invalidJIT, invalidServer, invalidToken
    case recoveryRequired, identityChanged, invalidResponse, responseTooLarge, transport, confirmationMismatch
    case http(Int, request: String, reason: String? = nil)
    case registrationReconciliationRequired(String)

    var httpStatus: Int? { if case let .http(status, _, _) = self { status } else { nil } }

    var errorDescription: String? {
        switch self {
        case .previousVersionState: "The connected journal belongs to the previous single-worker version. Finish recovery with the previous yieldd version before upgrading. Do not delete unresolved recovery state."
        case .invalidOffer: "The coordinator offer must identify one supported Linux or macOS ARM64 runner."
        case .invalidState: "The connected runner journal is invalid or not private. Do not delete unresolved recovery state."
        case .invalidJIT: "JIT credentials do not identify the offered ephemeral runner and _work directory."
        case .invalidServer: "--server must be an HTTPS origin, or HTTP on a loopback IP for local testing."
        case .invalidToken: "YIELDD_CLIENT_TOKEN must contain 32 to 256 non-whitespace characters."
        case .recoveryRequired: "A connected runner needs cleanup. Run connect with its original server and device ID before using standalone commands."
        case .identityChanged: "The connected runner journal belongs to another server or device. Reconnect with its original settings to recover it."
        case .invalidResponse: "The coordinator returned a malformed response."
        case .responseTooLarge: "The coordinator response exceeded its size limit."
        case .transport: "The coordinator request failed. Outstanding cleanup remains in the local journal."
        case let .http(status, request, reason):
            "The coordinator returned HTTP \(status) for \(request)\(reason.map { ": \($0)" } ?? ""). Any unacknowledged cleanup remains in the local journal."
        case let .registrationReconciliationRequired(runner):
            "The coordinator no longer recognizes this assignment. Restore its original state, or manually remove GitHub runner \(runner), then run connect with --confirm-registration-removed \(runner) and the original server and device ID."
        case .confirmationMismatch: "The confirmed runner must match the outstanding connected journal. No recovery state was cleared."
        }
    }
}

func validateConnectedJIT(_ encoded: String, runner: String) throws {
    guard encoded.utf8.count <= 1_024 * 1_024,
          let data = Data(base64Encoded: encoded),
          let files = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          files[".credentials"] != nil,
          Set(files.keys).isSubset(of: [".runner", ".credentials", ".credentials_rsaparams"]),
          files.values.allSatisfy({ Data(base64Encoded: $0).map { !$0.isEmpty } == true }),
          let settings = files[".runner"].flatMap({ Data(base64Encoded: $0) }),
          let decoded = try? JSONSerialization.jsonObject(with: settings) as? [String: Any] else {
        throw ConnectedRunnerError.invalidJIT
    }
    var normalized: [String: Any] = [:]
    for (k, v) in decoded {
        guard normalized.updateValue(v, forKey: k.lowercased()) == nil else { throw ConnectedRunnerError.invalidJIT }
    }
    let eph = normalized["ephemeral"]
    guard normalized["agentname"] as? String == runner, normalized["workfolder"] as? String == "_work",
          (eph as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            || (eph as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue }) == true else {
        throw ConnectedRunnerError.invalidJIT
    }
}
