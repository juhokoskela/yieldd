import Darwin
import Foundation
import Testing
@testable import Yieldd

@Test
func linuxJITDeliveryArgumentValidationAndReservedRunnerResult() throws {
    let fx = try LinuxRunnerScriptFixture(), exec = ProcessExecutor()
    #expect(try exec.execute(fx.request("control", ["output"])).terminationStatus != 0 && !FileManager.default.fileExists(atPath: fx.temp.child("starts").path))
    let cfg = fx.request("configure", ["--jit"], input: "private-jit\n")
    try exec.execute(cfg).requireSuccess(for: cfg)
    let jitFile = fx.temp.child("runner/.yieldd-runner/jit-config")
    try #expect(!FileManager.default.fileExists(atPath: fx.temp.child("config-arguments").path)
        && String(contentsOf: jitFile, encoding: .utf8) == "private-jit\n" && permissions(of: jitFile) == 0o600
        && exec.execute(cfg).terminationStatus == 2)
    let start = fx.request("control", ["start"])
    try exec.execute(start).requireSuccess(for: start)
    try #expect(!FileManager.default.fileExists(atPath: jitFile.path)
        && String(contentsOf: fx.temp.child("jit-received"), encoding: .utf8) == "private-jit")
    try exec.execute(start).requireSuccess(for: start)
    #expect(try String(contentsOf: fx.temp.child("starts"), encoding: .utf8) == "start\n")

    let fxBad = try LinuxRunnerScriptFixture()
    for args in [[], ["--jit", "unused-name"], ["owner/repo"], ["owner/repo", "name"], ["owner/repo", "name", "label"], ["a", "b", "c", "d"]] {
        #expect(try exec.execute(fxBad.request("configure", args)).terminationStatus == 2)
    }

    let status = fx.request("control", ["status"])
    let statusRes = try exec.execute(status).requireSuccess(for: status)
    #expect(statusRes.stdoutText == "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":7,\"workflowRunID\":98765432101}\n")
    let replay = try exec.execute(fx.request("control", ["output"]))
    #expect(replay.terminationStatus == 0 && replay.stdoutText == "listener output\n")
    let (backend, rec) = try readyLinuxBackend(outcomes: [.success(processResult()), .success(statusRes), .success(replay)],
        containerURL: URL(fileURLWithPath: "/test/container"), id: RunnerID(value: "yieldd-test"))
    let err = try #require(#expect(throws: RunnerAssignmentError.self) {
        try ReservedRunnerJob(backend: backend, checkCancellation: {}, wait: { _ in Issue.record("Already completed") }, stateChanged: { _ in })
            .run(id: RunnerID(value: "yieldd-test"), pickupTimeout: 300)
    })
    #expect(err == .listenerFailed(7, output: "listener output")
        && describeError(err).contains("listener output") && describeError(err).contains("listener exited with status 7")
        && rec.requests.last?.outputCapture == .tail(maxBytes: 1_024 * 1_024))
}

@Test(arguments: [true, false])
func linuxWorkerPublishesGroupInterruptAndFinalOutput(handlesInterrupt: Bool) throws {
    let fx = try LinuxRunnerScriptFixture(), exec = ProcessExecutor()
    let disp = handlesInterrupt ? #"sub { print "shutdown\n"; exit 0 }"# : "'DEFAULT'"
    try writeExecutable(at: fx.temp.child("runner/run.sh"), contents: "#!/usr/bin/perl\n$| = 1;\n$SIG{INT} = \(disp);\nprint \"listening\\n\";\nkill 'INT', -getpgrp() or die $!;\nexit 1;\n")
    let cfg = fx.request("configure", ["--jit"], input: "fixture\n"); try exec.execute(cfg).requireSuccess(for: cfg)
    let worker = ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/perl"),
        arguments: ["-e", "setpgrp(0,0) or die $!; exec @ARGV", fx.temp.child("control").path, "_worker"], timeout: 5)
    #expect(try exec.execute(worker).terminationStatus == (handlesInterrupt ? 0 : 130))
    let status = fx.request("control", ["status"]), output = fx.request("control", ["output"])
    #expect(try exec.execute(status).requireSuccess(for: status).stdoutText.contains("\"exitStatus\":\(handlesInterrupt ? 0 : 130)"))
    #expect(try exec.execute(output).requireSuccess(for: output).stdoutText == (handlesInterrupt ? "listening\nshutdown\n" : "listening\n"))
}

@Test
func linuxGuestStatusIgnoresUnusableRunHints() throws {
    let fixture = try LinuxRunnerScriptFixture()
    let state = fixture.temp.child("runner/.yieldd-runner")
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
    let hint = state.appendingPathComponent("workflow-run-id"), start = state.appendingPathComponent("job-started")
    try FileManager.default.createSymbolicLink(atPath: hint.path, withDestinationPath: "12345")
    let executor = ProcessExecutor()
    let configure = fixture.request("configure", ["--jit"], input: "fixture\n")
    #expect(try executor.execute(configure).terminationStatus == 2)

    try "0\n".write(to: state.appendingPathComponent("exit-status"), atomically: true, encoding: .utf8)
    let status = fixture.request("control", ["status"])
    func report() throws -> String { try executor.execute(status).requireSuccess(for: status).stdoutText }
    #expect(try report() == "{\"phase\":\"exited\",\"jobStarted\":false,\"exitStatus\":0}\n")

    try "started\n".write(to: start, atomically: true, encoding: .utf8)
    let legacy = "{\"phase\":\"exited\",\"jobStarted\":true,\"exitStatus\":0}\n"
    let invalid = ["0", "0123", "123\n", "9223372036854775808", "https://example.com/"]
    for target in invalid {
        try FileManager.default.removeItem(at: hint)
        try FileManager.default.createSymbolicLink(atPath: hint.path, withDestinationPath: target)
        #expect(try report() == legacy)
    }
    try FileManager.default.removeItem(at: hint)
    #expect(try report() == legacy)
    try #require(mkfifo(hint.path, 0o600) == 0)
    #expect(try report() == legacy)
}

private final class LinuxRunnerScriptFixture {
    let temp: TempDirectory
    init() throws {
        temp = try TempDirectory(prefix: "yieldd-linux-script")
        let bin = temp.child("bin"), runner = temp.child("runner"), guest = repositoryRoot().appendingPathComponent("Guest")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runner, withIntermediateDirectories: true)
        for (src, dst) in [("configure-runner", "configure"), ("runner-control", "control")] {
            let text = try String(contentsOf: guest.appendingPathComponent(src), encoding: .utf8)
                .replacingOccurrences(of: "/opt/actions-runner", with: runner.path)
                .replacingOccurrences(of: "/home/runner", with: temp.url.path)
                .replacingOccurrences(of: "/usr/local/bin/yieldd-runner-control", with: temp.child("control").path)
            try writeExecutable(at: temp.child(dst), contents: text)
        }
        try writeExecutable(at: runner.appendingPathComponent("config.sh"), contents: "#!/bin/bash\nprintf '%s\\n' \"$@\" > \"$HOME/config-arguments\"\n")
        try writeExecutable(at: runner.appendingPathComponent("run.sh"), contents: "#!/bin/bash\nprintf 'start\\n' >> \"$HOME/starts\"\nprintf '%s' \"${ACTIONS_RUNNER_INPUT_JITCONFIG:-}\" > \"$HOME/jit-received\"\nGITHUB_RUN_ID=98765432101 GITHUB_RUN_ATTEMPT=3 \"$ACTIONS_RUNNER_HOOK_JOB_STARTED\"\nprintf 'listener output\\n'\nexit 7\n")
        try writeExecutable(at: bin.appendingPathComponent("install"), contents: "#!/bin/bash\nmkdir -p \"${@: -1}\"\n")
        try writeExecutable(at: bin.appendingPathComponent("flock"), contents: "#!/bin/bash\nshift\nexec \"$@\"\n")
        try writeExecutable(at: bin.appendingPathComponent("systemctl"), contents: "#!/bin/bash\nexit 1\n")
        try writeExecutable(at: bin.appendingPathComponent("systemd-run"), contents: "#!/bin/bash\n\"${@: -2:1}\" \"${@: -1}\" || true\n")
    }
    func request(_ script: String, _ args: [String], input: String? = nil) -> ProcessRequest {
        ProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: ["HOME=\(temp.url.path)", "PATH=\(temp.child("bin").path):/usr/bin:/bin", temp.child(script).path] + args,
            standardInput: input.map { Data($0.utf8) }, timeout: 10)
    }
}
