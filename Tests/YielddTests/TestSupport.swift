import Foundation
import IOKit.pwr_mgt
import os
import Synchronization
import Testing
@testable import Yieldd

let unconfiguredContainerStateDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("yieldd-unconfigured-\(UUID().uuidString)")
let testOwnerUUID = "01234567-89ab-4def-8123-456789abcdef"
let testRunnerName = "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef"
let testRunnerSecond = "yieldd-bootstrap-11234567-89ab-4def-8123-456789abcdef"

extension UInt64 { static let gib: UInt64 = 1_024 * 1_024 * 1_024 }

final class TempDirectory: @unchecked Sendable {
    let url: URL
    init(prefix: String = "yieldd-test", base: URL = FileManager.default.temporaryDirectory, create: Bool = true) throws {
        url = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(12))")
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
    deinit {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        try? FileManager.default.removeItem(at: url)
    }
    func child(_ name: String) -> URL { url.appendingPathComponent(name) }
}

func testOffer(_ platform: RunnerPlatform = .linux, runner: String = testRunnerName, slot: Int = 0,
               owner: String = testOwnerUUID, repository: String = "owner/repo") -> ConnectedOffer {
    try! ConnectedOffer(owner: owner, runner: runner, repository: repository,
                        platform: platform == .macOS ? "macos" : "linux", architecture: "arm64", slot: slot)
}

func testJIT(runner: String = testRunnerName, settings: [String: Any]? = nil) throws -> String {
    let value = settings ?? ["AgentName": runner, "WorkFolder": "_work", "Ephemeral": "True"]
    let encoded = try JSONSerialization.data(withJSONObject: value).base64EncodedString()
    return try JSONEncoder().encode([".runner": encoded, ".credentials": "e30="]).base64EncodedString()
}

func hostPower(_ source: HostPowerSource = .ac, percent: Int? = 100, lowPower: Bool = false, drainingOnAC: Bool = false) -> HostPowerStatus {
    HostPowerStatus(source: source, batteryPercent: percent, lowPowerMode: lowPower, drainingOnAC: drainingOnAC)
}

func writeExecutable(at url: URL, contents: String) throws {
    try Data(contents.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
}

func permissions(of url: URL) throws -> Int {
    try #require((FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue)
}

func repositoryRoot(file: String = #filePath) -> URL {
    URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

func testCloneStore(in directory: URL) -> () -> MacOSRunnerCloneStore {
    { MacOSRunnerCloneStore(rootURL: directory.appendingPathComponent("macos-runners")) }
}

func saveTestStorageBinding(in directory: URL) throws {
    try RunnerStorage(volumePath: directory.resolvingSymlinksInPath().path, volumeUUID: UUID().uuidString).save(in: directory)
}

func runnerSleepAssertions(_ id: RunnerID) throws -> [[String: Any]] {
    var result: Unmanaged<CFDictionary>?
    try #require(IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess)
    let assertions = try #require(result).takeRetainedValue() as NSDictionary
    let own = assertions[NSNumber(value: ProcessInfo.processInfo.processIdentifier)] as? [[String: Any]] ?? []
    return own.filter { $0[kIOPMAssertionNameKey] as? String == "yieldd runner \(id.value)" }
}

func expectRunnerPreventsIdleSleep(_ id: RunnerID) throws {
    let assertions = try runnerSleepAssertions(id)
    let assertion = try #require(assertions.first)
    #expect(assertions.count == 1)
    #expect(assertion[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep)
    #expect(assertion[kIOPMAssertionLevelKey] as? Int == Int(kIOPMAssertionLevelOn))
}

extension RunnerMemoryAdmission {
    func acquireWithoutWaiting(reserving bytes: UInt64) throws -> RunnerMemoryReservation {
        var blocked = false
        return try acquire(reserving: bytes, checkCancellation: {
            if blocked { throw TestFailure.memoryAllocation }
        }, onBlocked: { blocked = true })
    }
}

final class TestBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private let expected: Int
    private var arrived = 0
    init(expected: Int) { self.expected = expected }
    func arrive(check: () throws -> Void = {}) throws {
        condition.lock()
        defer { condition.unlock() }
        arrived += 1
        if arrived == expected {
            defer { condition.broadcast() }
            try check()
        } else {
            let deadline = Date(timeIntervalSinceNow: 5)
            while arrived < expected { guard condition.wait(until: deadline) else { throw TestFailure.runnerJob } }
        }
    }
}

final class AgentControlFixture: Sendable {
    let temp: TempDirectory
    let power: OSAllocatedUnfairLock<HostPowerStatus>
    let thermal: OSAllocatedUnfairLock<HostThermalState>
    let darkWake: OSAllocatedUnfairLock<Bool>
    let now: OSAllocatedUnfairLock<Date>
    let elapsed: OSAllocatedUnfairLock<TimeInterval>
    let control: ConnectedAgentControl

    init(power: HostPowerStatus = hostPower(), thermal: HostThermalState = .nominal, darkWake: Bool = false,
         now: Date = Date(timeIntervalSince1970: 1_000_000), liveClock: Bool = false,
         hardware: HostHardwareProfile = HostHardwareProfile(modelIdentifier: "Mac16,7", logicalCPUs: 16),
         synchronizePauseDirectory: @escaping @Sendable (URL) throws -> Void = synchronizeRunnerState,
         notificationName: String? = nil, ready: Bool = true, linuxSlots: Int = 0, memoryGiB: UInt64 = 48) throws {
        temp = try TempDirectory(prefix: "agent-ctl")
        _ = try RunnerLeaseStore(directory: temp.url)
        let p = OSAllocatedUnfairLock(initialState: power)
        let th = OSAllocatedUnfairLock(initialState: thermal)
        let dw = OSAllocatedUnfairLock(initialState: darkWake)
        let n = OSAllocatedUnfairLock(initialState: now)
        let elapsed = OSAllocatedUnfairLock(initialState: TimeInterval.zero)
        self.elapsed = elapsed
        self.power = p; self.thermal = th; self.darkWake = dw; self.now = n
        control = ConnectedAgentControl(directory: temp.url, powerStatus: { p.withLock { $0 } },
            thermalState: { th.withLock { $0 } }, isDarkWake: { dw.withLock { $0 } },
            currentDate: { liveClock ? Date() : n.withLock { $0 } },
            currentMonotonicTime: { liveClock ? continuousMonotonicSeconds() : elapsed.withLock { $0 } },
            synchronizePauseDirectory: synchronizePauseDirectory, hardwareProfile: hardware, notificationName: notificationName)
        if linuxSlots > 0 {
            let workers = (0..<linuxSlots).map { ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/usr/bin/true")), slot: $0) }
            control.configure(workers: workers, memory: RunnerMemoryAdmission(physicalMemoryBytes: memoryGiB * .gib))
        }
        if ready { control.markReady() }
    }

    @discardableResult
    func meetingMode(enabled: Bool? = nil, cpus: Int? = nil, duration: TimeInterval? = nil) throws -> AgentControlSnapshot {
        try control.request(AgentControlRequest(action: "meeting-mode", durationSeconds: duration, enabled: enabled, cpus: cpus).encodedCommand())
    }

    func advance(_ seconds: TimeInterval) {
        now.withLock { $0.addTimeInterval(seconds) }
        elapsed.withLock { $0 += seconds }
    }
}

func runTestConnectedClient(
    checkCancellation: () throws -> Void = {},
    recover: () throws -> Void = {},
    acquire: () throws -> RunnerMemoryReservation? = { RunnerMemoryReservation(allocation: .full, bytes: 1) },
    release: @escaping (RunnerMemoryReservation) -> Void = { _ in },
    prepareToPoll: () throws -> Void = {},
    poll: () throws -> ConnectedOffer? = { nil },
    decline: (ConnectedOffer) throws -> Void = { _ in Issue.record("Unexpected decline") },
    run: (ConnectedOffer, RunnerMemoryAllocation, () -> Void) throws -> Void = { _, _, _ in },
    wait: (TimeInterval) throws -> Void = { _ in },
    retrying: (any Error) -> Void = { _ in },
    available: () -> Bool = { true },
    blocked: () -> Void = {},
    waitForAdmission: ((() -> Bool) throws -> Void)? = nil,
    paused: () -> Bool = { false },
    beginAssignment: (ConnectedOffer) -> Bool = { _ in true },
    finishAssignment: () -> Void = {},
    slotReservation: ConnectedSlotReservation = ConnectedSlotReservation()
) throws {
    try runConnectedClient(checkCancellation: checkCancellation, recover: recover, acquire: acquire, release: release,
                           prepareToPoll: prepareToPoll, poll: poll, decline: decline, run: run, wait: wait, retrying: retrying,
                           available: available, blocked: blocked, waitForAdmission: waitForAdmission, paused: paused,
                           beginAssignment: beginAssignment, finishAssignment: finishAssignment, slotReservation: slotReservation)
}

final class RecordingProcessExecutor: ProcessExecuting {
    private(set) var requests: [ProcessRequest] = []
    private var outcomes: [Result<ProcessResult, any Error>]

    init(outcomes: [Result<ProcessResult, any Error>]) { self.outcomes = outcomes }
    static func succeeding(_ count: Int) -> RecordingProcessExecutor {
        RecordingProcessExecutor(outcomes: Array(repeating: .success(processResult()), count: count))
    }

    func execute(_ request: ProcessRequest) throws -> ProcessResult {
        requests.append(request)
        guard !outcomes.isEmpty else { throw TestFailure.unexpectedProcessRequest }
        return try outcomes.removeFirst().get()
    }
    func clearRequests() { requests.removeAll() }
}

final class BackendRelay: RunnerNetworkRelaying, @unchecked Sendable {
    static let socket = URL(fileURLWithPath: "/unused/network.sock")
    let socketURL: URL
    let sshSocketURL: URL
    var failure: (any Error)?
    var stopFailure: (any Error)?
    var stops = 0
    var stopDeadline: DispatchTime?
    var isRunning: Bool { failure == nil && !stopped }
    private var stopped = false
    init(socketURL: URL = BackendRelay.socket, sshSocketURL: URL? = nil) {
        self.socketURL = socketURL
        self.sshSocketURL = sshSocketURL ?? socketURL.appendingPathExtension("ssh")
    }
    func check() throws {
        if let failure { throw failure }
        if stopped { throw RunnerNetworkRelayError.exited(status: 0) }
    }
    func stop(deadline: DispatchTime?) throws {
        stops += 1; stopDeadline = deadline
        if let stopFailure { throw stopFailure }
        stopped = true
    }
}

final class BackendNetwork: RunnerNetworking {
    var startError: (any Error)?
    var relays: [BackendRelay] = []
    var relayFailure: (any Error)?
    var relayStopFailure: (any Error)?
    private let fixedRelay: BackendRelay?
    private let directory: URL?
    init(relay: BackendRelay? = nil, directory: URL? = nil) { fixedRelay = relay; self.directory = directory }
    func start(for id: RunnerID, checkCancellation: () throws -> Void) throws -> any RunnerNetworkRelaying {
        try checkCancellation()
        if let startError { throw startError }
        let relay = fixedRelay ?? directory.map { BackendRelay(socketURL: $0.appendingPathComponent("relay.sock"), sshSocketURL: $0.appendingPathComponent("ssh.sock")) } ?? BackendRelay()
        relays.append(relay)
        if let relayFailure { relay.failure = relayFailure }
        if let relayStopFailure { relay.stopFailure = relayStopFailure }
        return relay
    }
}

func linuxInspection(id: RunnerID, socket: String = BackendRelay.socket.path) -> ProcessResult {
    processResult(stdout: "[{\"id\":\"\(id.value)\",\"homeMount\":\"none\",\"networkSocket\":\"\(socket)\"}]")
}

func makeLinuxBackend(containerURL: URL = URL(fileURLWithPath: "/usr/local/bin/container"),
                      executor: any ProcessExecuting, stateDirectory: URL = unconfiguredContainerStateDirectory,
                      network: any RunnerNetworking = BackendNetwork(), checkCancellation: @escaping () throws -> Void = {},
                      dockerReadiness: DockerReadiness = DockerReadiness()) throws -> AppleContainerBackend {
    try AppleContainerBackend(containerURL: containerURL, executor: executor, stateDirectory: stateDirectory,
        loadStorage: { nil }, network: network, checkCancellation: checkCancellation, dockerReadiness: dockerReadiness)
}

func readyLinuxBackend(outcomes: [Result<ProcessResult, any Error>], containerURL: URL, id: RunnerID) throws
    -> (backend: AppleContainerBackend, executor: RecordingProcessExecutor) {
    let executor = RecordingProcessExecutor(outcomes:
        [processResult(), linuxInspection(id: id), processResult(), processResult(), processResult()].map(Result.success) + outcomes)
    let backend = try makeLinuxBackend(containerURL: containerURL, executor: executor)
    try backend.create(id: id, memory: .full)
    executor.clearRequests()
    return (backend, executor)
}

func processResult(stdout: String = "", stderr: String = "", status: Int32 = 0, reason: Process.TerminationReason = .exit) -> ProcessResult {
    ProcessResult(stdout: Data(stdout.utf8), stderr: Data(stderr.utf8), terminationReason: reason, terminationStatus: status)
}

enum TestFailure: Error, Equatable {
    case create, memoryAllocation, dockerInfo, helloWorld, runnerJob, runnerStop, runnerConfiguration
    case cleanup, githubCleanup, machineCleanup, cancelled, unexpectedProcessRequest, unexpectedBackendCall
}
