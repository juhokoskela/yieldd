import Darwin
import Foundation
import Testing
@testable import Yieldd

@Suite struct RunnerNetworkRelayTests {
    @Test(arguments: [RunnerPlatform.linux, .macOS])
    func networkBindsDiagnosticsToGuestPlatform(platform: RunnerPlatform) throws {
        let fx = try RelayProcessFixture()
        let dirs = try RunnerNetworkDirectories(stateDirectory: fx.root)
        defer { try? FileManager.default.removeItem(at: dirs.rootURL) }
        let id = RunnerID(value: "yieldd-diagnostic-platform"), dir = try dirs.create(for: id)
        let argsFile = fx.root.appendingPathComponent("arguments")
        let ready = "{\"version\":2,\"ssh\":\"\(dir.appendingPathComponent("n.ssh").path)\"}"
        let exe = try fx.script("printf '%s\\n' \"$@\" > '\(argsFile.path)'\nprintf '%s\\n' '\(ready)'\nexec /bin/cat")
        let relay = try RunnerNetwork(stateDirectory: fx.root, platform: platform, executableURL: exe).start(for: id, checkCancellation: {})
        defer { try? relay.stop(deadline: nil) }
        #expect(try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
            == ["--socket", relay.socketURL.path, "--runner", id.value, "--platform", platform.rawValue.lowercased()])
    }

    @Test(arguments: [("linux", "linux"), ("macOS", "macos"), ("macos", "macos")])
    func forwardsDiagnosticIdentityAsSeparateArguments(platform: String, expected: String) throws {
        let fx = try RelayProcessFixture(), argsFile = fx.root.appendingPathComponent("arguments")
        let exe = try fx.script("printf '%s\\n' \"$@\" > '\(argsFile.path)'\nprintf '%s\\n' '\(fx.ready)'\nexec /bin/cat")
        let relay = try RunnerNetworkRelay.start(executableURL: exe, directory: fx.directory, identity: (runner: "yieldd-diagnostic-test", platform: platform))
        defer { try? relay.stop() }
        #expect(try String(contentsOf: argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
            == ["--socket", relay.socketURL.path, "--runner", "yieldd-diagnostic-test", "--platform", expected])
    }

    @Test func readinessShutdownRemovedDirectoryAndOwnerDrop() throws {
        let fx1 = try RelayProcessFixture()
        let r1 = try RunnerNetworkRelay.start(executableURL: fx1.script("printf '%s\\n' '\(fx1.ready)'\nexec /bin/cat"), directory: fx1.directory)
        let dir = r1.socketURL.deletingLastPathComponent()
        try r1.check()
        try #expect(r1.sshSocketURL == fx1.directory.appendingPathComponent("n.ssh") && permissions(of: dir) == 0o700)
        try r1.stop(); try r1.stop()
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(throws: RunnerNetworkRelayError.self) { try r1.check() }
        try fx1.requireExited()

        let fx2 = try RelayProcessFixture()
        let r2 = try RunnerNetworkRelay.start(executableURL: fx2.script("printf '%s\\n' '\(fx2.ready)'\nexec /bin/cat"), directory: fx2.directory)
        try FileManager.default.removeItem(at: fx2.directory)
        try r2.stop(deadline: .distantFuture); try r2.stop(); try fx2.requireExited()

        let fx3 = try RelayProcessFixture()
        do {
            let r3 = try RunnerNetworkRelay.start(executableURL: fx3.script("printf '%s\\n' '\(fx3.ready)'\nexec /bin/cat"), directory: fx3.directory)
            try r3.check(); withExtendedLifetime(r3) {}
        }
        try fx3.requireExited(); #expect(try fx3.relayDirectories().isEmpty)
    }

    @Test(arguments: [
        "not JSON", "{\"version\":2,\"ssh\":\"127.0.0.1:12345\"}", "{\"version\":1,\"ssh\":\"192.168.1.1:22\"}",
        "{\"version\":1,\"ssh\":\"127.0.0.1:0\"}", "{\"version\":1,\"ssh\":\"127.0.0.1:65536\"}", String(repeating: "x", count: 1_025),
    ])
    func rejectsReadinessAndReapsChild(payload: String) throws {
        let fx = try RelayProcessFixture()
        let exe = try fx.script("printf '%s\\n' '\(payload)'\nexec /bin/cat")
        let err = try #require(#expect(throws: RunnerNetworkRelayError.self) { _ = try RunnerNetworkRelay.start(executableURL: exe, directory: fx.directory) })
        guard case .invalidReadiness = err else { Issue.record("Unexpected: \(err)"); return }
        try fx.requireExited(); #expect(try fx.relayDirectories().isEmpty)
    }

    @Test func startupTimeoutClosedPipeCancellationLaunchAndNonemptyDirectory() throws {
        let fx1 = try RelayProcessFixture()
        let e1 = try #require(#expect(throws: RunnerNetworkRelayError.self) {
            _ = try RunnerNetworkRelay.start(executableURL: fx1.script("exec /bin/cat"), directory: fx1.directory, startupTimeout: 0.1)
        })
        guard case .startupTimedOut = e1 else { Issue.record("Unexpected: \(e1)"); return }
        try fx1.requireExited(); #expect(try fx1.relayDirectories().isEmpty)

        let fx2 = try RelayProcessFixture()
        let e2 = try #require(#expect(throws: RunnerNetworkRelayError.self) {
            _ = try RunnerNetworkRelay.start(executableURL: fx2.script("exec /bin/cat >/dev/null"), directory: fx2.directory)
        })
        guard case .invalidReadiness = e2 else { Issue.record("Unexpected: \(e2)"); return }
        try fx2.requireExited(); #expect(try fx2.relayDirectories().isEmpty)

        let fx3 = try RelayProcessFixture()
        struct Cancelled: Error {}
        #expect(throws: Cancelled.self) {
            _ = try RunnerNetworkRelay.start(executableURL: fx3.script("exec /bin/cat"), directory: fx3.directory) {
                if FileManager.default.fileExists(atPath: fx3.pid.path) { throw Cancelled() }
            }
        }
        try fx3.requireExited(); #expect(try fx3.relayDirectories().isEmpty)

        let fx4 = try RelayProcessFixture()
        #expect(throws: (any Error).self) { try RunnerNetworkRelay.start(executableURL: fx4.root.appendingPathComponent("absent"), directory: fx4.directory) }
        #expect(try fx4.relayDirectories().isEmpty)

        let fx5 = try RelayProcessFixture(), retained = fx5.directory.appendingPathComponent("retained")
        try Data("existing".utf8).write(to: retained)
        #expect(throws: POSIXError(.ENOTEMPTY)) { try RunnerNetworkRelay.start(executableURL: URL(fileURLWithPath: "/usr/bin/true"), directory: fx5.directory) }
        #expect(try String(contentsOf: retained, encoding: .utf8) == "existing")
    }

    @Test func forceStopDropAfterExpiredStopAndUnexpectedExit() throws {
        let fx1 = try RelayProcessFixture()
        let r1 = try RunnerNetworkRelay.start(executableURL: fx1.script("trap '' TERM\nprintf '%s\\n' '\(fx1.ready)'\nexec /usr/bin/tail -f /dev/null"), directory: fx1.directory)
        try r1.stop(); try fx1.requireExited(); #expect(try fx1.relayDirectories().isEmpty)

        let fx2 = try RelayProcessFixture()
        var r2: RunnerNetworkRelay? = try RunnerNetworkRelay.start(executableURL: fx2.script("trap '' TERM\nprintf '%s\\n' '\(fx2.ready)'\nexec /usr/bin/tail -f /dev/null"), directory: fx2.directory)
        do { try #require(r2).stop(deadline: .now()) } catch RunnerNetworkRelayError.stopTimedOut {}
        r2 = nil; try fx2.requireExited(); #expect(try fx2.relayDirectories().isEmpty)

        let fx3 = try RelayProcessFixture()
        let r3 = try RunnerNetworkRelay.start(executableURL: fx3.script("printf '%s\\n' '\(fx3.ready)'\nexec /bin/cat"), directory: fx3.directory)
        defer { try? r3.stop() }
        #expect(kill(try fx3.processID(), SIGKILL) == 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while true {
            do { try r3.check() } catch RunnerNetworkRelayError.exited(let status) { #expect(status == SIGKILL); break }
            guard ProcessInfo.processInfo.systemUptime < deadline else { Issue.record("Relay death was not reported"); break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        try r3.stop(); try fx3.requireExited(); #expect(try fx3.relayDirectories().isEmpty)
    }

    @Test(arguments: [0.0, 0.1])
    func shutdownRespectsTheRemainingBudget(seconds: TimeInterval) throws {
        let fx = try RelayProcessFixture()
        let relay = try RunnerNetworkRelay.start(executableURL: fx.script("trap '' TERM\nprintf '%s\\n' '\(fx.ready)'\nexec /usr/bin/tail -f /dev/null"), directory: fx.directory)
        defer { try? relay.stop() }
        let started = ProcessInfo.processInfo.systemUptime
        do { try relay.stop(deadline: .now() + seconds); #expect(try fx.relayDirectories().isEmpty) }
        catch RunnerNetworkRelayError.stopTimedOut { #expect(FileManager.default.fileExists(atPath: fx.directory.path)) }
        #expect(ProcessInfo.processInfo.systemUptime - started < seconds + 0.25)
        try relay.stop(); try fx.requireExited(); #expect(try fx.relayDirectories().isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"] != nil), arguments: [false, true])
    func actualRelayHandshakeAndShutdown(expiredDeadline: Bool) throws {
        let exe = try #require(ProcessInfo.processInfo.environment["YIELDD_TEST_RELAY"])
        let fx = try RelayProcessFixture()
        let relay = try RunnerNetworkRelay.start(executableURL: URL(fileURLWithPath: exe), directory: fx.directory,
            identity: (runner: "yieldd-diagnostic-test", platform: "macos"))
        defer { try? relay.stop() }
        try relay.check()
        #expect(FileManager.default.fileExists(atPath: relay.sshSocketURL.path))
        var info = stat(); #expect(lstat(relay.socketURL.path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK)
        if expiredDeadline { do { try relay.stop(deadline: .now()) } catch RunnerNetworkRelayError.stopTimedOut {} }
        try relay.stop()
        #expect(!FileManager.default.fileExists(atPath: relay.socketURL.deletingLastPathComponent().path))
    }
}

private final class RelayProcessFixture {
    var ready: String { "{\"version\":2,\"ssh\":\"\(directory.path)/n.ssh\"}" }
    let root: URL
    var directory: URL { root.appendingPathComponent("net") }
    var pid: URL { root.appendingPathComponent("pid") }

    init() throws {
        var parent = FileManager.default.temporaryDirectory
        if parent.path.utf8.count + 48 >= 104 { parent = URL(fileURLWithPath: "/tmp") }
        root = parent.appendingPathComponent("yrt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    func script(_ body: String) throws -> URL {
        let url = root.appendingPathComponent("relay")
        let pidPath = pid.path.replacingOccurrences(of: "'", with: "'\\''")
        try writeExecutable(at: url, contents: "#!/bin/sh\necho $$ > '\(pidPath)'\n\(body)\n")
        return url
    }
    func relayDirectories() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 == "net" } }
    func processID() throws -> Int32 { try #require(Int32(try String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))) }
    func requireExited() throws { #expect(kill(try processID(), 0) == -1 && errno == ESRCH) }
}
