import Foundation
import Testing
@testable import Yieldd

@Suite(.serialized)
struct MacOSTemplateValidationTests {
    @Test(arguments: [false, true], [false, true])
    func simulatorSelectionAcceptsAnyAvailableCompatiblePair(reverseRuntimes: Bool, reverseDevices: Bool) throws {
        let fx = try SimulatorScriptFixture()
        var runtimes = [
            SimulatorRuntime("iOS-18-0", devices: ["iPhone-16", "iPhone-16-Pro", "iPad-Pro"]),
            SimulatorRuntime("iOS-26-0", devices: ["iPad-Air", "iPhone-17", "iPhone-17-Pro"]),
            SimulatorRuntime("iOS-27-0", available: false, devices: ["iPhone-18"]),
            SimulatorRuntime("tvOS-26-0", devices: ["Apple-TV"]),
            SimulatorRuntime("iOS-17-0", devices: ["iPad-Pro"]),
        ]
        if reverseRuntimes { runtimes.reverse() }
        if reverseDevices { for i in runtimes.indices { runtimes[i].supportedDeviceTypes.reverse() } }
        try JSONEncoder().encode(SimulatorMetadata(runtimes: runtimes)).write(to: fx.metadata)
        let res = try fx.select()
        let allowed = Set(["iOS-18-0 iPhone-16", "iOS-18-0 iPhone-16-Pro", "iOS-26-0 iPhone-17", "iOS-26-0 iPhone-17-Pro"].map {
            let p = $0.split(separator: " ")
            return "com.apple.CoreSimulator.SimRuntime.\(p[0]) com.apple.CoreSimulator.SimDeviceType.\(p[1])"
        })
        #expect(res.terminationStatus == 0 && allowed.contains(res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @Test(arguments: [
        "missing", "{", "null", "{}", #"{"runtimes":{}}"#, #"{"runtimes":[null]}"#,
        #"{"runtimes":[{"identifier":42,"isAvailable":true}]}"#,
        #"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-0","isAvailable":true}]}"#,
    ])
    func simulatorSelectionDiagnosesMetadataFailures(metadata: String) throws {
        let fx = try SimulatorScriptFixture()
        if metadata != "missing" { try Data(metadata.utf8).write(to: fx.metadata) }
        let res = try fx.select()
        #expect(res.terminationStatus != 0 && res.stdout.isEmpty
            && res.stderrText.contains(metadata == "missing" ? "Could not read simulator runtime metadata" : "Malformed simulator runtime metadata")
            && !res.stderrText.contains("No available compatible iPhone simulator"))
    }

    @Test
    func simulatorSelectionStopsEarlyAndReportsNoCompatiblePair() throws {
        let f1 = try SimulatorScriptFixture(), runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0", device = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        try Data("{\"runtimes\":[{\"identifier\":\"\(runtime)\",\"isAvailable\":true,\"supportedDeviceTypes\":[{\"identifier\":\"\(device)\"},null]},null]}".utf8).write(to: f1.metadata)
        let r1 = try f1.select()
        #expect(r1.terminationStatus == 0 && r1.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "\(runtime) \(device)" && r1.stderr.isEmpty)

        let f2 = try SimulatorScriptFixture()
        try JSONEncoder().encode(SimulatorMetadata(runtimes: [
            SimulatorRuntime("iOS-26-0", available: false, devices: ["iPhone-17"]),
            SimulatorRuntime("iOS-18-0", devices: ["iPad-Pro"]), SimulatorRuntime("tvOS-26-0", devices: ["Apple-TV"]),
        ])).write(to: f2.metadata)
        let r2 = try f2.select()
        #expect(r2.terminationStatus != 0 && r2.stderrText.contains("No available compatible iPhone simulator was found") && !r2.stderrText.contains("Malformed simulator runtime metadata"))
    }

    @Test(arguments: ["success", "xcode-version", "first-launch", "swift-version", "find-simctl", "list", "metadata", "create", "bootstatus", "screenshot", "empty-screenshot"])
    func templateValidationExecutesComposedScriptAndPropagatesFailures(failure: String) throws {
        let fx = try SimulatorScriptFixture(), log = fx.temp.child("commands.log"), simctl = fx.temp.child("simctl")
        let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0", deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        let metadata = failure == "metadata" ? "{" : String(decoding: try JSONEncoder().encode(SimulatorMetadata(runtimes: [SimulatorRuntime("iOS-26-0", devices: ["iPhone-17"])])), as: UTF8.self)
        let prelude = "#!/bin/bash\nset -euo pipefail\nrecord() { printf '%s\\n' \"$1\" >> '\(log.path)'; if [[ \"$1\" == '\(failure)' ]]; then exit 7; fi; }\n"
        let xcodebuild = try fx.executable("xcodebuild", script: prelude + "case \"$*\" in -version) record xcode-version ;; -checkFirstLaunchStatus) record first-launch ;; *) exit 99 ;; esac\n")
        let xcrun = try fx.executable("xcrun", script: prelude + "case \"$*\" in 'swift --version') record swift-version ;; '--find simctl') record find-simctl; printf '%s\\n' '\(simctl.path)' ;; *) exit 99 ;; esac\n")
        let mktemp = try fx.executable("mktemp", script: prelude + "[[ \"$*\" == '-d /tmp/yieldd-template-test.XXXXXX' ]] || exit 99\nprintf '%s\\n' '\(fx.temp.url.path)'\n")
        _ = try fx.executable("simctl", script: prelude + """
            case "$*" in
                'list runtimes --json') record list; printf '%s\\n' '\(metadata)' ;;
                'create yieldd-template-test \(deviceType) \(runtime)') record create; printf '%s\\n' 'test-device' ;;
                'bootstatus test-device -b') record bootstatus ;;
                'io test-device screenshot \(fx.temp.url.path)/screenshot.png') record screenshot; : > "$4"; if [[ '\(failure)' != 'empty-screenshot' ]]; then printf png > "$4"; fi ;;
                *) exit 99 ;;
            esac
            """)
        let script = MacOSTemplateValidation.script
            .replacingOccurrences(of: "/usr/bin/xcodebuild", with: "'\(xcodebuild.path)'")
            .replacingOccurrences(of: "/usr/bin/xcrun", with: "'\(xcrun.path)'")
            .replacingOccurrences(of: "/usr/bin/mktemp", with: "'\(mktemp.path)'")
        let res = try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/bash"), arguments: ["-s"], standardInput: Data(script.utf8), timeout: 10))
        let stages = ["xcode-version", "first-launch", "swift-version", "find-simctl", "list", "create", "bootstatus", "screenshot"]
        let last = failure == "metadata" ? 4 : stages.firstIndex(of: failure) ?? (stages.count - 1)
        #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init) == Array(stages.prefix(last + 1)) && res.stdout.isEmpty)
        if failure == "success" {
            try #expect(res.terminationStatus == 0 && res.stderr.isEmpty && Data(contentsOf: fx.temp.child("screenshot.png")) == Data("png".utf8))
        } else {
            let diagnostics = [
                "xcode-version": "Install full Xcode", "first-launch": "accept its license", "swift-version": "toolchain is incomplete",
                "find-simctl": "Command Line Tools alone", "list": "CoreSimulator cannot list runtimes", "metadata": "Malformed simulator runtime metadata",
                "create": "CoreSimulator could not create a device", "bootstatus": "Simulator boot or startup failed",
                "screenshot": "Simulator screenshot failed", "empty-screenshot": "CoreSimulator produced an empty screenshot",
            ]
            let expected = try #require(diagnostics[failure])
            #expect(res.terminationStatus != 0 && res.stderrText.contains(expected))
        }
    }
}

private struct SimulatorMetadata: Encodable { let runtimes: [SimulatorRuntime] }
private struct SimulatorRuntime: Encodable {
    struct Device: Encodable { let identifier: String }
    let identifier: String, isAvailable: Bool
    var supportedDeviceTypes: [Device]
    init(_ runtime: String, available: Bool = true, devices: [String]) {
        identifier = "com.apple.CoreSimulator.SimRuntime.\(runtime)"; isAvailable = available
        supportedDeviceTypes = devices.map { Device(identifier: "com.apple.CoreSimulator.SimDeviceType.\($0)") }
    }
}

private final class SimulatorScriptFixture {
    let temp: TempDirectory
    var metadata: URL { temp.child("runtimes.json") }
    init() throws { temp = try TempDirectory(prefix: "yieldd-simulator") }
    func select() throws -> ProcessResult {
        try ProcessExecutor().execute(ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
            arguments: ["-l", "JavaScript", "-", metadata.path], standardInput: Data(MacOSTemplateValidation.simulatorSelectionScript.utf8), timeout: 10))
    }
    func executable(_ name: String, script: String) throws -> URL {
        let url = temp.child(name); try writeExecutable(at: url, contents: script); return url
    }
}
