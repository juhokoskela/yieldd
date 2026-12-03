import Darwin
import Dispatch
import Foundation

func describeError(_ error: any Error) -> String {
    (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
}

func terminalSafeOutput(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        let v = scalar.value
        if (v < 32 && v != 9 && v != 10) || (127...159).contains(v)
            || scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint {
            result += "\\u{\(String(v, radix: 16))}"
        } else {
            result.unicodeScalars.append(scalar)
        }
    }
    return result
}

// Monotonic clock that keeps advancing across system sleep (unlike CLOCK_UPTIME_RAW), so authorization grace periods and timeouts expire while the lid is closed.
func continuousMonotonicSeconds() -> TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

// Bridge blocking XPC or subprocess I/O onto GCD instead of Swift Concurrency's cooperative pool.
func runBlocking<T: Sendable>(qos: DispatchQoS.QoSClass, _ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: qos).async {
            do { continuation.resume(returning: try body()) }
            catch { continuation.resume(throwing: error) }
        }
    }
}

func runBlocking<T: Sendable>(qos: DispatchQoS.QoSClass, _ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: qos).async { continuation.resume(returning: body()) }
    }
}

enum HostThermalState: String, Codable, Equatable, Sendable {
    case nominal, fair, serious, critical
    init(_ state: ProcessInfo.ThermalState) {
        self = switch state { case .nominal: .nominal; case .fair: .fair; case .serious: .serious; case .critical: .critical; @unknown default: .nominal }
    }
    var isElevated: Bool { self != .nominal }
    var isSevere: Bool { self == .serious || self == .critical }
}

struct HostHardwareProfile: Equatable, Sendable {
    let modelIdentifier: String, logicalCPUs: Int
    private static let twoCPUModels: Set<String> = [
        "mac14,2", "mac14,15", "mac15,12", "mac15,13", "mac16,12", "mac16,13",
        "macbookpro18,3", "macbookpro18,4", "mac14,5", "mac14,9",
        "mac15,3", "mac15,6", "mac15,8", "mac15,10", "mac16,1", "mac16,6", "mac16,8", "mac17,2", "mac17,6", "mac17,8",
    ]
    var defaultMeetingModeCPUs: Int {
        let model = modelIdentifier.lowercased()
        return (model.contains("macbookair") || Self.twoCPUModels.contains(model) || logicalCPUs <= 10) ? 2 : 4
    }
    static var current: HostHardwareProfile {
        HostHardwareProfile(modelIdentifier: sysctlString("hw.model") ?? "unknown", logicalCPUs: ProcessInfo.processInfo.processorCount)
    }
    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return buf.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } }
    }
}

enum HostMemoryPressure: String, Codable, Sendable {
    case normal, warning, critical, unknown
    init(dispatchSourceRawValue: UInt32) {
        self = switch dispatchSourceRawValue {
        case UInt32(DispatchSource.MemoryPressureEvent.normal.rawValue): .normal
        case UInt32(DispatchSource.MemoryPressureEvent.warning.rawValue): .warning
        case UInt32(DispatchSource.MemoryPressureEvent.critical.rawValue): .critical
        default: .unknown
        }
    }
    static func current() -> HostMemoryPressure {
        var rawValue: UInt32 = 0, size = MemoryLayout.size(ofValue: rawValue)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &rawValue, &size, nil, 0) == 0,
              size == MemoryLayout.size(ofValue: rawValue) else { return .unknown }
        return HostMemoryPressure(dispatchSourceRawValue: rawValue)
    }
}

struct ExecutableLocator {
    let searchPath: String
    private let fileManager: FileManager

    init(searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "", fileManager: FileManager = .default) {
        self.searchPath = searchPath; self.fileManager = fileManager
    }

    func locate(_ name: String) throws -> URL {
        guard !name.isEmpty,
              !name.utf8.contains(UInt8(ascii: "/")),
              !name.utf8.contains(0) else {
            throw ExecutableLocatorError.invalidName(name)
        }

        // POSIX splits PATH on raw ":" bytes and tests absolute paths by leading "/" byte.
        let entries = searchPath.utf8
            .split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard entries.allSatisfy({ !$0.isEmpty }) else {
            throw ExecutableLocatorError.emptySearchPathComponent
        }
        let dirs = entries.filter { $0.utf8.first == UInt8(ascii: "/") }
        for dir in dirs {
            let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name, isDirectory: false)
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue,
               fileManager.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        throw ExecutableLocatorError.notFound(name: name, searchedDirectories: dirs)
    }
}

enum ExecutableLocatorError: Error, Equatable, LocalizedError {
    case invalidName(String), emptySearchPathComponent, notFound(name: String, searchedDirectories: [String])
    var errorDescription: String? {
        switch self {
        case let .invalidName(name): "Invalid executable name: \(name)"
        case .emptySearchPathComponent: "PATH must not contain empty components; yieldd does not interpret them as the working directory."
        case let .notFound(name, dirs): "Could not find executable \(name) in PATH directories: \(dirs.joined(separator: ", "))"
        }
    }
}

func validateGitHubRepository(_ value: String) throws {
    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
    let ownerAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
    let repoAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
    guard parts.count == 2, (1...39).contains(parts[0].count), parts[0].unicodeScalars.allSatisfy(ownerAllowed.contains),
          parts[0].first.map({ $0.isLetter || $0.isNumber }) == true, parts[0].last.map({ $0.isLetter || $0.isNumber }) == true,
          (1...100).contains(parts[1].count), parts[1] != ".", parts[1] != "..",
          parts[1].unicodeScalars.allSatisfy(repoAllowed.contains) else { throw GitHubRepositoryError.invalidFormat(value) }
}

enum GitHubRepositoryError: Error, Equatable, LocalizedError {
    case invalidFormat(String)
    var errorDescription: String? { "Repository must use the owner/name format accepted by GitHub." }
}
