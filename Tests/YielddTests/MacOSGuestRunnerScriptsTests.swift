import Darwin
import Foundation
import Testing
@testable import Yieldd

private let macOSGuestDirectory = repositoryRoot().appendingPathComponent("Guest/macOS", isDirectory: true)
private let macOSConfigureRunnerURL = macOSGuestDirectory.appendingPathComponent("configure-runner", isDirectory: false)
private let macOSRunnerControlURL = macOSGuestDirectory.appendingPathComponent("runner-control", isDirectory: false)

@Test
func macOSJITIsPrivateConsumedOnceAndReportsPickup() throws {
    let fixture = try MacOSGuestRunnerFixture(runScript: """
        #!/bin/bash
        test "$ACTIONS_RUNNER_INPUT_JITCONFIG" = private-jit || exit 9
        test ! -f "$HOME/actions-runner/.yieldd-runner/jit-config" || exit 10
        /usr/bin/env -u GITHUB_RUN_ID "$ACTIONS_RUNNER_HOOK_JOB_STARTED"
        printf 'started\\n' >> "$HOME/runner-starts"
        """, configScript: "#!/bin/bash\nexit 11\n")
    #expect(try ProcessExecutor().execute(fixture.controlRequest("output")).terminationStatus != 0)
    #expect(!FileManager.default.fileExists(atPath: fixture.homeURL.appendingPathComponent("runner-starts").path))
    let configure = fixture.request(script: macOSConfigureRunnerURL, arguments: ["--jit"], standardInput: Data("private-jit\n".utf8))
    let res = try ProcessExecutor().execute(configure).requireSuccess(for: configure)
    #expect(res.stdout.isEmpty && res.stderr.isEmpty)
    let file = fixture.diagnosticsDirectory.appendingPathComponent("jit-config")
    #expect(try permissions(of: file) == 0o600)
    #expect(try ProcessExecutor().execute(configure).terminationStatus == 2)
    try fixture.startAndWaitForExit()
    let run = fixture.controlRequest("output")
    try ProcessExecutor().execute(run).requireSuccess(for: run)
    try ProcessExecutor().execute(run).requireSuccess(for: run)
    try #expect(fixture.recordedLines("runner-starts").count == 1 && !FileManager.default.fileExists(atPath: file.path))
    #expect(try ProcessExecutor().execute(fixture.controlRequest("status")).stdoutText == "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":0}\n")
}

@Test
func macOSRunnerFindsBundledToolsAfterTemplateTools() throws {
    let fixture = try MacOSGuestRunnerFixture(runScript: """
        #!/bin/bash
        bundled-test-tool && [[ $(command -v sh) != "$PWD/externals/zstd/sh" ]]
        """)
    let tools = fixture.homeURL.appendingPathComponent("actions-runner/externals/zstd")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    for name in ["bundled-test-tool", "sh"] {
        try writeExecutable(at: tools.appendingPathComponent(name), contents: "#!/bin/sh\nexit 0\n")
    }
    try fixture.configure(); try fixture.startAndWaitForExit()
    let status = fixture.controlRequest("status")
    #expect(try ProcessExecutor().execute(status).requireSuccess(for: status).stdoutText.contains(#""exitStatus":0"#))
}

@Test
func localCacheRequiresTheInstalledWorkerAndEnablesItForTheJob() throws {
    let fixture = try MacOSGuestRunnerFixture(runScript: "#!/bin/bash\necho \"$YIELDD_LOCAL_CACHE\" > \"$HOME/cache-mode\"\n")
    let configure = fixture.request(script: macOSConfigureRunnerURL, arguments: ["--jit", "--local-cache"], standardInput: Data("private-jit\n".utf8))
    let executor = ProcessExecutor()
    let probe = fixture.request(script: macOSConfigureRunnerURL, arguments: ["--protocol-version", "--local-cache"])
    let missing = try executor.execute(probe)
    #expect(missing.terminationStatus != 0 && missing.stderrText.contains("Install the yieldd Actions worker"))
    #expect(try executor.execute(configure).terminationStatus != 0)
    #expect(!FileManager.default.fileExists(atPath: fixture.diagnosticsDirectory.appendingPathComponent("jit-config").path))

    let bin = fixture.homeURL.appendingPathComponent("actions-runner/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
    try Data().write(to: bin.appendingPathComponent("Runner.Worker.dll"))
    try "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  bin/Runner.Worker.dll\n"
        .write(to: bin.appendingPathComponent("yieldd-cache-worker.sha256"), atomically: true, encoding: .utf8)
    #expect(try executor.execute(probe).requireSuccess(for: probe).stdoutText == "3\n")
    let controlProbe = fixture.request(script: macOSRunnerControlURL, arguments: ["--protocol-version", "--local-cache"])
    #expect(try executor.execute(controlProbe).requireSuccess(for: controlProbe).stdoutText == "3\n")
    try executor.execute(configure).requireSuccess(for: configure)
    try fixture.startAndWaitForExit()
    #expect(try fixture.recordedLines("cache-mode") == ["1"])
}

@Test
func macOSRunnerControlReturnsTheListenerOutputAndStatus() throws {
    let fixture = try MacOSGuestRunnerFixture(runScript: "#!/bin/bash\nprintf 'started\\n' >> \"$HOME/runner-starts\"\nprintf 'job output\\n'\nexit 7\n")
    try fixture.configure(); try fixture.startAndWaitForExit()
    for result in try [ProcessExecutor().execute(fixture.controlRequest("output")), ProcessExecutor().execute(fixture.controlRequest("output"))] {
        #expect(result.terminationReason == .exit && result.terminationStatus == 0 && result.stdoutText == "job output\n" && result.stderr.isEmpty)
    }
    #expect(try fixture.recordedLines("runner-starts").count == 1)
}

@Test(arguments: [false, true])
func macOSStopPublishesSignalExitAndFinalListenerOutput(handlesInterrupt: Bool) throws {
    let disposition = handlesInterrupt ? #"sub { print "shutdown\n"; exit 0 }"# : "'DEFAULT'"
    let fixture = try MacOSGuestRunnerFixture(runScript: """
        #!/usr/bin/perl
        $| = 1; $SIG{INT} = \(disposition); alarm 10; print "listening\\n";
        open(my $ready, '>', "$ENV{HOME}/listener-ready") or die $!; close $ready; sleep 10;
        """)
    try fixture.configure()
    let executor = ProcessExecutor()
    try fixture.start()
    try waitForFile(fixture.homeURL.appendingPathComponent("listener-ready"), diagnosticsDirectory: fixture.diagnosticsDirectory)
    let stop = fixture.controlRequest("stop"); try executor.execute(stop).requireSuccess(for: stop)
    let status = fixture.controlRequest("status"), output = fixture.controlRequest("output")
    #expect(try executor.execute(status).requireSuccess(for: status).stdoutText.contains("\"exitStatus\":\(handlesInterrupt ? 0 : 130)"))
    #expect(try executor.execute(output).requireSuccess(for: output).stdoutText == (handlesInterrupt ? "listening\nshutdown\n" : "listening\n"))
}

@Test
func macOSReservedRunnerPublishesJobStartAndImmutableCompletion() throws {
    let fixture = try MacOSGuestRunnerFixture(
        runScript: "#!/bin/bash\nGITHUB_RUN_ID=98765432101 GITHUB_RUN_ATTEMPT=3 \"$ACTIONS_RUNNER_HOOK_JOB_STARTED\"\nprintf 'reserved job output\\n'\nexit 7\n",
        configScript: "#!/bin/bash\nprintf '%s\\n' \"$@\" > \"$HOME/config-arguments\"\n")
    let configure = fixture.request(script: macOSConfigureRunnerURL, arguments: ["--jit"], standardInput: Data("token\n".utf8))
    try ProcessExecutor().execute(configure).requireSuccess(for: configure)
    try fixture.startAndWaitForExit()
    let status = fixture.controlRequest("status")
    let first = try ProcessExecutor().execute(status).requireSuccess(for: status)
    #expect(first.stdoutText == "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":7,\"workflowRunID\":98765432101}\n")
    try fixture.start()
    #expect(try ProcessExecutor().execute(status).stdout == first.stdout)
    #expect(try ProcessExecutor().execute(configure).terminationStatus == 2)
}

@Test
func macOSRunnerControlKeepsOneListenerAliveAndSerializesConcurrentStarts() throws {
    let f1 = try MacOSGuestRunnerFixture(runScript: "#!/bin/bash\nprintf 'started\\n' >> \"$HOME/runner-starts\"\nsleep 1.5\n")
    try f1.configure(); try f1.start()
    try waitForFile(f1.homeURL.appendingPathComponent("runner-starts"), diagnosticsDirectory: f1.diagnosticsDirectory)
    let pgid = try #require(f1.recordedProcessGroup())
    #expect(Darwin.kill(-pgid, 0) == 0 || errno == EPERM)
    try f1.start()
    try #expect(f1.recordedLines("runner-starts").count == 1 && (Darwin.kill(-pgid, 0) == 0 || errno == EPERM))
    try waitForFile(f1.diagnosticsDirectory.appendingPathComponent("exit-status"), diagnosticsDirectory: f1.diagnosticsDirectory)

    let f2 = try MacOSGuestRunnerFixture(runScript: "#!/bin/bash\nprintf 'started\\n' >> \"$HOME/runner-starts\"\n/bin/ps -o pgid= -p \"$$\" | tr -d ' ' >> \"$HOME/runner-groups\"\nsleep 1.5\n")
    try f2.configure()
    let req = ProcessRequest(executableURL: URL(fileURLWithPath: "/bin/bash"), arguments: ["-c", """
        for _ in {1..20}; do HOME="$1" "$2" start >/dev/null 2>&1 & done
        for _ in {1..300}; do [[ -f "$1/runner-starts" ]] && break; sleep 0.01; done
        sleep 0.25; wait || true
        """, "parallel-runner-starts", f2.homeURL.path, macOSRunnerControlURL.path], timeout: 10)
    try ProcessExecutor().execute(req).requireSuccess(for: req)
    try #expect(f2.recordedLines("runner-starts").count == 1 && f2.recordedPIDs("runner-groups").count == 1)
    try waitForFile(f2.diagnosticsDirectory.appendingPathComponent("exit-status"), diagnosticsDirectory: f2.diagnosticsDirectory)
}

@Test
func macOSRunnerControlBoundsRetainedOutput() throws {
    let fixture = try MacOSGuestRunnerFixture(runScript: "#!/bin/bash\nfor ((i = 0; i < 200000; i++)); do printf '0123456789abcdef'; done\nprintf 'final output\\n'\n")
    try fixture.configure(); try fixture.startAndWaitForExit()
    let req = fixture.controlRequest("output", timeout: 15)
    let res = try ProcessExecutor().execute(req).requireSuccess(for: req)
    #expect(res.stdout.count <= 1_024 * 1_024 && res.stdoutText.hasSuffix("final output\n"))
    #expect(try Data(contentsOf: fixture.diagnosticsDirectory.appendingPathComponent("output.log")) == res.stdout)
}

private func waitForFile(_ url: URL, diagnosticsDirectory: URL, timeout: TimeInterval = 3) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return }
        Thread.sleep(forTimeInterval: 0.01)
    }
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: diagnosticsDirectory.path)) ?? []
    let output = (try? String(contentsOf: diagnosticsDirectory.appendingPathComponent("output.log"), encoding: .utf8)) ?? ""
    throw MacOSGuestRunnerTestError.fileDidNotAppear("\(url.path); state: \(entries.sorted()); output: \(output)")
}

private final class MacOSGuestRunnerFixture {
    let temp: TempDirectory
    var homeURL: URL { temp.url }
    private var runnerDirectory: URL { homeURL.appendingPathComponent("actions-runner", isDirectory: true) }
    var diagnosticsDirectory: URL { runnerDirectory.appendingPathComponent(".yieldd-runner", isDirectory: true) }

    init(runScript: String = "#!/bin/bash\nexit 0\n", configScript: String = "#!/bin/bash\nexit 0\n") throws {
        temp = try TempDirectory(prefix: "yieldd-macos-runner")
        try FileManager.default.createDirectory(at: runnerDirectory, withIntermediateDirectories: true)
        try writeExecutable(at: runnerDirectory.appendingPathComponent("run.sh"), contents: runScript)
        try writeExecutable(at: runnerDirectory.appendingPathComponent("config.sh"), contents: configScript)
    }

    func request(script: URL, arguments: [String], standardInput: Data? = nil, timeout: TimeInterval? = 5) -> ProcessRequest {
        ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["HOME=\(homeURL.path)", script.path] + arguments, standardInput: standardInput, timeout: timeout)
    }
    func controlRequest(_ command: String, timeout: TimeInterval? = 5) -> ProcessRequest {
        request(script: macOSRunnerControlURL, arguments: [command], timeout: timeout)
    }
    func configure() throws {
        let cmd = request(script: macOSConfigureRunnerURL, arguments: ["--jit"], standardInput: Data("token\n".utf8))
        try ProcessExecutor().execute(cmd).requireSuccess(for: cmd)
    }
    func start() throws {
        let cmd = controlRequest("start"); try ProcessExecutor().execute(cmd).requireSuccess(for: cmd)
    }
    func startAndWaitForExit() throws {
        try start(); try waitForFile(diagnosticsDirectory.appendingPathComponent("exit-status"), diagnosticsDirectory: diagnosticsDirectory, timeout: 15)
    }
    func recordedProcessGroup() -> pid_t? {
        (try? String(contentsOf: diagnosticsDirectory.appendingPathComponent("process-group"), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 > 1 ? $0 : nil }
    }
    func recordedPIDs(_ filename: String) throws -> [pid_t] {
        try recordedLines(filename).compactMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 1 ? $0 : nil } }
    }
    func recordedLines(_ filename: String) throws -> [Substring] {
        try String(contentsOf: homeURL.appendingPathComponent(filename), encoding: .utf8).split(separator: "\n")
    }
}

private enum MacOSGuestRunnerTestError: Error { case fileDidNotAppear(String) }
