import Darwin
import Foundation

struct MacOSGuestSSH {
    static let privateKeyFilename = "SSHPrivateKey"
    static let knownHostsFilename = "SSHKnownHosts"
    static let hostKeyAlias = "yieldd-macos-template"
    static let outputTailBytes = 64 * 1_024

    private let executableURL: URL, privateKeyURL: URL, knownHostsURL: URL, socketURL: URL
    private let executor: any ProcessExecuting

    init(templateURL: URL, executableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"), socketURL: URL, executor: any ProcessExecuting) {
        self.executableURL = executableURL
        privateKeyURL = templateURL.appendingPathComponent(Self.privateKeyFilename)
        knownHostsURL = templateURL.appendingPathComponent(Self.knownHostsFilename)
        self.executor = executor
        self.socketURL = socketURL
    }

    static func validateTemplate(at templateURL: URL) throws {
        let keyURL = templateURL.appendingPathComponent(privateKeyFilename)
        let hostsURL = templateURL.appendingPathComponent(knownHostsFilename)
        let keyMode = try permissions(ofRegularFile: keyURL)
        guard keyMode & 0o077 == 0 else { throw MacOSGuestSSHError.insecurePrivateKey(path: keyURL.path, permissions: keyMode) }
        let hostsMode = try permissions(ofRegularFile: hostsURL)
        guard hostsMode & 0o022 == 0 else { throw MacOSGuestSSHError.insecureKnownHosts(path: hostsURL.path, permissions: hostsMode) }
    }

    @discardableResult func execute(_ arguments: [String], standardInput: Data? = nil, timeout: TimeInterval?,
                                    outputCapture: ProcessOutputCapture, cancellable: Bool = true) throws -> ProcessResult {
        guard let first = arguments.first, !first.isEmpty else { throw RunnerBackendError.emptyCommand }
        guard arguments.allSatisfy({ !$0.utf8.contains(0) }) else { throw MacOSGuestSSHError.invalidCommandArgument }
        let command = arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        return try run(command, timeout: timeout, standardInput: standardInput, outputCapture: outputCapture, cancellable: cancellable)
    }

    @discardableResult private func run(_ command: String, timeout: TimeInterval?, standardInput: Data? = nil,
                                        outputCapture: ProcessOutputCapture = .tail(maxBytes: Self.outputTailBytes),
                                        cancellable: Bool = true) throws -> ProcessResult {
        let proxyPath = socketURL.path.replacingOccurrences(of: "'", with: "'\\''").replacingOccurrences(of: "%", with: "%%")
        let knownHosts = "\"" + knownHostsURL.path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "%", with: "%%") + "\""
        let connectTimeout = max(1, Int(min(timeout ?? 10, 10).rounded(.up)))
        let args = [
            "-o", "ProxyCommand=/usr/bin/nc -U '\(proxyPath)'",
            "-F", "/dev/null", "-i", privateKeyURL.path,
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=\(connectTimeout)",
            "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3",
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlias=\(Self.hostKeyAlias)",
            "-o", "IdentitiesOnly=yes", "-o", "KbdInteractiveAuthentication=no",
            "-o", "PasswordAuthentication=no", "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(knownHosts)", "runner@\(Self.hostKeyAlias)", command,
        ]
        return try executor.run(executableURL, args, standardInput: standardInput, timeout: timeout, outputCapture: outputCapture, cancellable: cancellable)
    }

    private static func permissions(ofRegularFile url: URL) throws -> mode_t {
        let path = url.path
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            throw MacOSGuestSSHError.fileOperationFailed(operation: "Opening the macOS guest SSH file", path: path, code: POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            let code = errno
            throw MacOSGuestSSHError.fileOperationFailed(operation: "Inspecting the macOS guest SSH file", path: path, code: POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw MacOSGuestSSHError.notRegularFile(path: path) }
        return info.st_mode & 0o777
    }
}

extension MacOSGuestSSH {
    private static let readinessTimeout: TimeInterval = 60
    private static let retryDelay: TimeInterval = 0.5
    private static let sshAttemptTimeout: TimeInterval = 5
    // A NUL from the guest shell distinguishes a stalled GUI check from a stalled SSH handshake.
    private static let readinessCommand = #"printf '\000'; /Users/runner/bin/yieldd-runner-control ready"#

    func waitUntilReady(timeout: TimeInterval = Self.readinessTimeout, currentTime: () -> TimeInterval = continuousMonotonicSeconds,
                        checkCancellation: () throws -> Void = {},
                        wait: (TimeInterval) throws -> Void = Thread.sleep(forTimeInterval:)) throws {
        precondition(timeout.isFinite && timeout > 0)
        let deadline = currentTime() + timeout
        var lastError: ProcessExecutionError?, readinessError: ProcessExecutionError?
        while true {
            try checkCancellation()
            let remaining = deadline - currentTime()
            guard remaining > 0 else {
                if let readinessError { throw MacOSGuestConnectionError.guestReadinessTimedOut(lastError: readinessError) }
                throw MacOSGuestConnectionError.transportTimedOut(lastError: lastError)
            }
            do {
                try run(Self.readinessCommand, timeout: min(Self.sshAttemptTimeout, remaining))
                return
            } catch let error as ProcessExecutionError {
                switch error {
                case let .timedOut(_, result):
                    if result.stdout.contains(0), readinessError == nil { readinessError = error }
                case let .nonZeroExit(_, result) where result.terminationStatus == 1 && result.stdout.contains(0):
                    readinessError = error
                case let .nonZeroExit(_, result) where result.terminationStatus == 255:
                    break
                default: throw error
                }
                lastError = error
            }
            let after = deadline - currentTime()
            if after > 0 { try wait(min(Self.retryDelay, after)) }
        }
    }
}

enum MacOSGuestSSHError: Error, Equatable, LocalizedError {
    case invalidCommandArgument
    case insecurePrivateKey(path: String, permissions: mode_t)
    case insecureKnownHosts(path: String, permissions: mode_t)
    case notRegularFile(path: String)
    case fileOperationFailed(operation: String, path: String, code: POSIXErrorCode)

    var errorDescription: String? {
        switch self {
        case .invalidCommandArgument: "macOS guest command arguments must not contain NUL bytes."
        case let .insecurePrivateKey(p, m): "The macOS guest SSH private key at \(p) has permissions \(String(m, radix: 8)); expected 600 or stricter."
        case let .insecureKnownHosts(p, m): "The macOS guest known-hosts file at \(p) has permissions \(String(m, radix: 8)); it must not be group- or world-writable."
        case let .notRegularFile(p): "The macOS guest SSH file is not a regular file: \(p)"
        case let .fileOperationFailed(op, p, c): "\(op) failed for \(p): \(POSIXError(c).localizedDescription)"
        }
    }
}

enum MacOSGuestConnectionError: Error, LocalizedError {
    case transportTimedOut(lastError: ProcessExecutionError?)
    case guestReadinessTimedOut(lastError: ProcessExecutionError?)

    var errorDescription: String? {
        let (target, cause): (String, ProcessExecutionError?) = switch self {
        case let .transportTimedOut(e): ("SSH", e)
        case let .guestReadinessTimedOut(e): ("the runner GUI session", e)
        }
        let suffix = cause.map { ": \(describeError($0))" } ?? "."
        return "Timed out waiting for \(target) on macOS guest \(MacOSGuestSSH.hostKeyAlias)\(suffix)"
    }
}
