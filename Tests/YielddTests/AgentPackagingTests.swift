import Foundation
import Testing
@testable import Yieldd

private func loadPlist(_ relativePath: String) throws -> [String: Any] {
    let url = repositoryRoot().appendingPathComponent(relativePath, isDirectory: false)
    return try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
}

@Test
func packagingPlistsAndEntitlementsMatchAgentContract() throws {
    let agent = try loadPlist("Packaging/dev.yieldd.agent.plist")
    #expect(agent["BundleProgram"] as? String == "Contents/MacOS/yieldd-menu"
        && agent["ProgramArguments"] as? [String] == ["yieldd", "agent", "run"]
        && agent["ExitTimeOut"] as? Int == 60 && agent["ThrottleInterval"] as? Int == 30
        && agent["KeepAlive"] as? Bool == true
        && (agent["MachServices"] as? [String: Bool])?["dev.yieldd.agent.control"] == true
        && agent["AssociatedBundleIdentifiers"] == nil)

    let info = try loadPlist("Packaging/Info.plist")
    #expect(info["CFBundleExecutable"] as? String == "yieldd-menu" && info["LSUIElement"] as? Bool == true)
    #expect(try loadPlist("Packaging/yieldd.entitlements")["com.apple.security.virtualization"] as? Bool == true)
}

@Test(arguments: ["linux", "macos", "unexpected", "failure"])
func freshAgentInstallerChecksPreflightBeforeEnrollment(result: String) throws {
    let fx = try InstallerFixture(preflightResult: result)
    let exec = try fx.run(), events = try String(contentsOf: fx.logURL, encoding: .utf8)
    let valid = result == "linux" || result == "macos"
    #expect((exec.terminationStatus == 0) == valid && events.contains("container:build") == (result == "linux")
        && events.contains("new:agent install --server") == valid
        && FileManager.default.fileExists(atPath: fx.applicationsURL.appendingPathComponent("yieldd.app").path) == valid)
}

@Test
func installerInterruptExistingAppAndFailedEnrollmentRecovery() throws {
    let f1 = try InstallerFixture(preflightResult: "linux")
    let r1 = try f1.run(interruptBuild: true), e1 = try String(contentsOf: f1.logURL, encoding: .utf8)
    #expect(r1.terminationStatus == 143 && e1.contains("container:builder stop") && !e1.contains("new:agent install --server")
        && !FileManager.default.fileExists(atPath: f1.applicationsURL.appendingPathComponent(".yieldd-installer").path))

    let f2 = try InstallerFixture(preflightResult: "linux")
    try FileManager.default.createDirectory(at: f2.oldMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("original".utf8).write(to: f2.oldMarker)
    try #expect(f2.run().terminationStatus != 0 && String(contentsOf: f2.oldMarker, encoding: .utf8) == "original"
        && !FileManager.default.fileExists(atPath: f2.logURL.path))

    let f3 = try InstallerFixture(preflightResult: "macos", enrollmentFails: true)
    #expect(try f3.run().terminationStatus != 0)
    #expect(FileManager.default.isExecutableFile(atPath: f3.applicationsURL.appendingPathComponent("yieldd.app/Contents/MacOS/yieldd").path))
    let e3 = try String(contentsOf: f3.logURL, encoding: .utf8)
    #expect(e3.contains("new:agent install --server"))
    try #expect(f3.run().terminationStatus != 0 && String(contentsOf: f3.logURL, encoding: .utf8) == e3)
}

@Test(arguments: ["", "-", "Apple Development", "1234", String(repeating: "G", count: 40)])
func installerRequiresACertificateFingerprint(identity: String) throws {
    let fx = try InstallerFixture(preflightResult: "macos")
    let res = try fx.run(identity: identity)
    #expect(res.terminationStatus != 0 && res.stderrText.contains("YIELDD_SIGNING_IDENTITY") && !FileManager.default.fileExists(atPath: fx.logURL.path))
}

@Test(arguments: ["yieldd.app", "yieldd-network-relay", "yieldd-cache-server"])
func installerChecksTheSelectedCertificateBeforePreflight(artifact: String) throws {
    let fx = try InstallerFixture(preflightResult: "macos"), fp = "0123456789abcdef0123456789abcdef01234567"
    let res = try fx.run(identity: fp, rejectSignatureOf: artifact)
    let events = try String(contentsOf: fx.logURL, encoding: .utf8), line = try #require(events.split(separator: "\n").last)
    let id = artifact == "yieldd.app" ? "dev.yieldd" : "dev.yieldd." + artifact.dropFirst("yieldd-".count)
    #expect(res.terminationStatus != 0 && line.hasPrefix("codesign:") && line.hasSuffix("/\(artifact)"))
    #expect(line.contains("-R=identifier \"\(id)\" and anchor apple generic")
        && line.contains("certificate leaf = H\"\(fp)\"")
        && line.contains("certificate leaf[field.1.2.840.113635.100.6.1.12] exists")
        && !events.contains("new:agent"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fx.applicationsURL.path).isEmpty)
}

@Test(arguments: [false, true])
func enrollmentRetryVerifiesInstalledBundleBeforeExecution(rejectRelay: Bool) throws {
    let fx = try InstallerFixture(preflightResult: "macos"), installed = fx.applicationsURL.appendingPathComponent("yieldd.app")
    try FileManager.default.createDirectory(at: fx.applicationsURL, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fx.temp.child(".build/yieldd.app"), to: installed)
    let res = try fx.run(retryEnrollment: true, rejectSignatureOf: rejectRelay ? "yieldd-network-relay" : nil)
    #expect((res.terminationStatus == 0) == !rejectRelay)
    let events = try String(contentsOf: fx.logURL, encoding: .utf8).split(separator: "\n")
    try #require(events.count == (rejectRelay ? 2 : 4))
    #expect(events[0].hasSuffix(installed.path) && events[1].hasSuffix(installed.appendingPathComponent("Contents/Helpers/yieldd-network-relay").path))
    if !rejectRelay {
        #expect(events[2].hasSuffix(installed.appendingPathComponent("Contents/Helpers/yieldd-cache-server").path) && events[3].hasPrefix("new:agent install --server"))
    }
}

@Test(arguments: [false, true])
func agentPreflightBinaryRejectsMissingStorageBeforeReturningInstallerToken(linux: Bool) throws {
    let fx = try ProbeBundleFixture(), bin = fx.rootURL.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    if linux { try writeExecutable(at: bin.appendingPathComponent("container"), contents: "#!/bin/sh\nexit 0\n") }
    let args = ["--server", "https://example.test", "--device-id", testOwnerUUID]
        + (linux ? [] : ["--platform", "macos", "--macos-template", fx.templateURL.path])
    let res = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
        arguments: ["CFFIXED_USER_HOME=\(fx.rootURL.path)", "PATH=\(bin.path)", repositoryRoot().appendingPathComponent(".build/debug/yieldd").path,
                    "agent", "install", "--preflight-only"] + args, timeout: 15))
    let phys = ProcessInfo.processInfo.physicalMemory, budget = phys - phys / 4
    let required = (linux ? RunnerPlatform.linux : .macOS).memoryReservationBytes
    let expected = required > budget
        ? describeError(RunnerMemoryAdmissionError.insufficientHostMemory(requiredBytes: required, budgetBytes: budget))
        : describeError(RunnerStorageError.notConfigured)
    #expect(res.terminationReason == .exit && res.terminationStatus == 1 && res.stdout.isEmpty && res.stderrText.contains(expected))
}

private final class InstallerFixture {
    let temp: TempDirectory
    var logURL: URL { temp.child("events") }
    var applicationsURL: URL { temp.child("Applications") }
    var oldMarker: URL { applicationsURL.appendingPathComponent("yieldd.app/old-marker") }
    let arguments = ["--server", "https://example.test", "--device-id", testOwnerUUID]

    init(preflightResult: String, enrollmentFails: Bool = false) throws {
        temp = try TempDirectory(prefix: "yieldd-installer")
        try executable("Scripts/build-local-app.sh", script: "echo build >> \(quote(logURL.path))")
        try executable(".build/yieldd.app/Contents/MacOS/yieldd", script: """
            printf 'new:%s\\n' "$*" >> \(quote(logURL.path))
            if [ "$#" -ge 3 ] && [ "$3" = --preflight-only ]; then \(preflightResult == "failure" ? "exit 2" : "echo \(preflightResult)"); exit 0; fi
            exit \(enrollmentFails ? 1 : 0)
            """)
    }

    func run(retryEnrollment: Bool = false, interruptBuild: Bool = false, identity: String = String(repeating: "A", count: 40),
             rejectSignatureOf artifact: String? = nil) throws -> ProcessResult {
        let original = try String(contentsOf: repositoryRoot().appendingPathComponent("Scripts/install-local-agent.sh"), encoding: .utf8)
        let dirAssign = #"script_directory=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"#
        let appAssign = #"applications_directory="${HOME:?}/Applications""#
        try #require(original.contains(dirAssign) && original.contains(appAssign))
        let script = """
            export YIELDD_SIGNING_IDENTITY=\(quote(identity))
            codesign() { printf 'codesign:%s\\n' "$*" >> \(quote(logURL.path)); case "$*" in */\(quote(artifact ?? ""))) return 1 ;; esac; }
            container() { printf 'container:%s\\n' "$*" >> \(quote(logURL.path)); if [ "$1" = build ] && \(interruptBuild ? "true" : "false"); then kill -TERM "$$"; fi; }
            """ + "\n" + original
            .replacingOccurrences(of: dirAssign, with: "script_directory=\(quote(temp.child("Scripts").path))")
            .replacingOccurrences(of: appAssign, with: "applications_directory=\(quote(applicationsURL.path))")
        return try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-s", "--"] + (retryEnrollment ? ["--retry-enrollment"] : []) + arguments, standardInput: Data(script.utf8), timeout: 20))
    }

    private func executable(_ path: String, script: String) throws {
        let url = temp.child(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeExecutable(at: url, contents: "#!/bin/sh\nset -eu\n" + script + "\n")
    }
    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
