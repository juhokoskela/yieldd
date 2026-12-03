import Foundation
import Testing
@testable import Yieldd

@Test
func doctorReportsSuccessMissingContainerAggregatedFailuresAndMacOSMode() throws {
    let temp = try TempDirectory(prefix: "yieldd-doctor")
    let container = temp.child("container"); try writeExecutable(at: container, contents: "")
    let okExec = RecordingProcessExecutor(outcomes: [processResult(), processResult(stdout: "--network-socket"), processResult(), processResult()].map(Result.success))
    let ok = Doctor(stateDirectory: unconfiguredContainerStateDirectory, executor: okExec, executableLocator: ExecutableLocator(searchPath: temp.url.path),
        loadStorage: { nil }, relayURL: URL(fileURLWithPath: "/usr/bin/true"), supportsAppleSilicon: { true }).run()
    #expect(ok.succeeded && ok.checks.map(\.status) == [.passed("supported"), .passed(container.path), .passed("reachable"), .passed("available"), .passed("available"), .passed("quota-backed")])
    #expect(okExec.requests.map(\.arguments) == [["system", "status", "--format", "json"], ["machine", "create", "--help"], ["machine", "boot", "--help"], ["machine", "list", "--quiet"]])
    try ok.requireSuccess()

    let missingExec = RecordingProcessExecutor(outcomes: [])
    let missing = Doctor(stateDirectory: unconfiguredContainerStateDirectory, executor: missingExec,
        executableLocator: ExecutableLocator(searchPath: "/tmp/yieldd-empty-path-\(UUID().uuidString)"), loadStorage: { throw RunnerStorageError.notConfigured }, supportsAppleSilicon: { true }).run()
    #expect(!missing.succeeded && missing.checks.count == 6 && missingExec.requests.isEmpty
        && missing.checks[2].status == .skipped("container executable is unavailable") && missing.checks[3].status == .skipped("container executable is unavailable"))
    #expect(throws: DoctorReportError.checksFailed) { try missing.requireSuccess() }
    #expect(missing.checks.last?.status == .failed(describeError(RunnerStorageError.notConfigured)))

    let volume = try TempDirectory(prefix: "yieldd-doctor-storage")
    let storage = RunnerStorage(volumePath: volume.url.resolvingSymlinksInPath().path, volumeUUID: UUID().uuidString)
    let failExec = RecordingProcessExecutor(outcomes: [.success(processResult(stderr: "not running", status: 1))])
    let fail = Doctor(stateDirectory: unconfiguredContainerStateDirectory, executor: failExec, executableLocator: ExecutableLocator(searchPath: temp.url.path),
        loadStorage: { storage }, supportsAppleSilicon: { false }).run()
    #expect(fail.checks[0].status == .failed("this host does not report Apple Silicon support")
        && fail.checks[3].status == .skipped("container system is unreachable") && failExec.requests.map(\.arguments) == [["system", "status", "--format", "json"]])
    if case .failed = fail.checks[2].status {} else { Issue.record("Expected container system check to fail") }
    #expect(fail.checks.last?.status == .failed(describeError(RunnerStorageError.containerUnavailable(detail: "not running"))))

    let macTemp = try TempDirectory(prefix: "yieldd-doctor-mac"); try writeExecutable(at: macTemp.child("gh"), contents: "")
    let macExec = RecordingProcessExecutor.succeeding(1)
    let mac = Doctor(stateDirectory: unconfiguredContainerStateDirectory, executor: macExec, executableLocator: ExecutableLocator(searchPath: macTemp.url.path),
        loadStorage: { nil }, supportsAppleSilicon: { true }).run(templateURL: macTemp.child("missing.bundle"))
    #expect(!mac.succeeded && !mac.checks.contains { $0.name.hasPrefix("container") } && macExec.requests.isEmpty)
    for name in ["network relay", "macOS template"] {
        if case .failed = try #require(mac.checks.first { $0.name == name }).status {} else { Issue.record("Expected \(name) failure") }
    }
}

@Test(arguments: [true, false])
func doctorChecksContainerReachabilityAndStorageWithOneStatusRequest(matchingRoot: Bool) throws {
    let tools = try TempDirectory(prefix: "yieldd-doctor-tools"), volume = try TempDirectory(prefix: "yieldd-doctor-volume")
    let container = tools.child("container")
    try writeExecutable(at: container, contents: "")
    let storage = RunnerStorage(volumePath: volume.url.resolvingSymlinksInPath().path, volumeUUID: UUID().uuidString)
    try FileManager.default.createDirectory(at: storage.containerURL, withIntermediateDirectories: true)
    let root = matchingRoot ? storage.containerURL.path : "/other/container"
    let status = processResult(stdout: #"{"status":"running","paths":{"appRoot":"\#(root)"}}"#)
    let executor = RecordingProcessExecutor(outcomes: [status, processResult(stdout: "--network-socket"), processResult(), processResult()].map(Result.success))
    let doctor = Doctor(stateDirectory: tools.url, executor: executor, executableLocator: ExecutableLocator(searchPath: tools.url.path),
                        loadStorage: { storage }, relayURL: URL(fileURLWithPath: "/usr/bin/true"), supportsAppleSilicon: { true })
    let checks = doctor.run().checks
    #expect(checks[2].status == .passed("reachable"))
    let expected: DoctorCheckStatus = matchingRoot ? .passed("quota-backed") : .failed(describeError(RunnerStorageError.containerRootMismatch(path: storage.containerURL.path)))
    #expect(checks.last?.status == expected)
    #expect(executor.requests.count == 4)
    #expect(executor.requests.filter { $0.arguments == ["system", "status", "--format", "json"] }.count == 1)
    #expect(executor.requests.allSatisfy { $0.timeout != nil })
}
