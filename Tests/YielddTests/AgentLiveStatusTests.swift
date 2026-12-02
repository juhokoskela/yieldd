import Foundation
import Synchronization
import Testing
@testable import Yieldd

@Test
func runLinksFollowTheAssignmentThroughPickupInterruptionAndSlotReuse() throws {
    let f = try AgentControlFixture(linuxSlots: 1), worker = "linux-0"
    let first = testOffer(), second = testOffer(runner: testRunnerSecond, repository: "owner/next")
    let firstID = RunnerID(value: first.runner), secondID = RunnerID(value: second.runner)
    #expect(f.control.beginAssignment(worker: worker, offer: first))
    f.control.session(worker: worker, state: .jobStarted(firstID, workflowRunID: 45))
    let early = try #require(f.control.snapshot.workers.first)
    #expect(early.githubRunURL?.absoluteString == "https://github.com/owner/repo/actions/runs/45")
    #expect(early.workflowRunID == nil)
    f.control.session(worker: worker, state: .interrupted(firstID, reason: .operatorAborted))
    f.control.session(worker: worker, state: .capacityReleased(firstID))
    f.control.recordWorkflowRun(worker: worker, runner: first.runner, runID: 46)
    f.control.finishAssignment(worker: worker)
    let finished = f.control.snapshot
    let corrected = "https://github.com/owner/repo/actions/runs/46"
    #expect(finished.lastRun?.url?.absoluteString == corrected && finished.lastRun?.interruption == .operatorAbort)
    #expect(finished.workers.first?.lastInterruption?.runURL?.absoluteString == corrected)
    #expect(finished.workers.first?.githubRunURL == nil)
    let report = AgentStatusReport(registration: .enabled, configuration: nil, live: finished,
                                   unavailableReason: nil, lastFailure: nil)
    #expect(renderAgentStatus(report).contains("Last GitHub run: " + corrected))

    #expect(f.control.beginAssignment(worker: worker, offer: second))
    f.control.recordWorkflowRun(worker: worker, runner: first.runner, runID: 100)
    f.control.session(worker: worker, state: .jobStarted(firstID, workflowRunID: 101))
    #expect(f.control.snapshot.workers.first?.githubRunURL == nil && f.control.snapshot.workers.first?.phase == .provisioning)
    f.control.recordWorkflowRun(worker: worker, runner: second.runner, runID: 55)
    f.control.session(worker: worker, state: .jobStarted(secondID, workflowRunID: 56))
    #expect(f.control.snapshot.workers.first?.githubRunURL?.absoluteString == "https://github.com/owner/next/actions/runs/55")
    f.control.finishAssignment(worker: worker)
    #expect(f.control.snapshot.lastRun?.workflowRunID == 55 && f.control.snapshot.lastRun?.interruption == nil)
    #expect(f.control.snapshot.workers.first?.lastInterruption?.runURL?.absoluteString == corrected)
}

@Test
func latestRunFollowsGuestRemovalOrderWhenTheMacClockMovesBack() throws {
    let f = try AgentControlFixture(linuxSlots: 1), worker = "linux-0"
    for (name, id): (String, Int64) in [(testRunnerName, 11), (testRunnerSecond, 12)] {
        let offer = testOffer(runner: name), runner = RunnerID(value: name)
        try #require(f.control.beginAssignment(worker: worker, offer: offer))
        f.control.session(worker: worker, state: .jobStarted(runner, workflowRunID: id))
        f.control.session(worker: worker, state: .capacityReleased(runner))
        f.control.finishAssignment(worker: worker)
        f.advance(-60)
    }
    #expect(f.control.snapshot.lastRun?.workflowRunID == 12)
}

@Test
func slowCleanupDoesNotReplaceANewerFinishedRun() throws {
    let f = try AgentControlFixture(linuxSlots: 2)
    let first = testOffer(), second = testOffer(runner: testRunnerSecond, slot: 1)
    #expect(f.control.beginAssignment(worker: "linux-0", offer: first))
    #expect(f.control.beginAssignment(worker: "linux-1", offer: second))
    f.control.session(worker: "linux-0", state: .capacityReleased(RunnerID(value: first.runner)))
    f.advance(10)
    f.control.session(worker: "linux-1", state: .jobStarted(RunnerID(value: second.runner), workflowRunID: 20))
    f.control.session(worker: "linux-1", state: .capacityReleased(RunnerID(value: second.runner)))
    f.control.finishAssignment(worker: "linux-1")
    f.advance(50)
    f.control.recordWorkflowRun(worker: "linux-0", runner: first.runner, runID: 10)
    f.control.finishAssignment(worker: "linux-0")
    let settled = f.control.snapshot
    #expect(settled.lastRun?.workflowRunID == 20)
    #expect(try JSONDecoder().decode(AgentControlSnapshot.self, from: JSONEncoder().encode(settled)).lastRun == settled.lastRun)
}

@Test
func liveStatusKeepsCleanupActiveAfterMachineCapacityIsReleased() throws {
    let fx = try AgentControlFixture(ready: false)
    let memory = RunnerMemoryAdmission(physicalMemoryBytes: 16 * .gib, readMemoryPressure: { .normal })
    fx.control.configure(workers: [ConnectedWorker(backend: .linux(containerURL: URL(fileURLWithPath: "/container")), slot: 0)], memory: memory)
    fx.control.markReady()
    let reservation = try #require(try memory.tryAcquire(reserving: RunnerPlatform.linux.memoryReservationBytes))
    let offer = testOffer()
    #expect(fx.control.beginAssignment(worker: "linux-0", offer: offer))
    fx.control.connection(worker: "linux-0", state: .connected, error: nil)
    fx.control.session(worker: "linux-0", state: .jobStarted(RunnerID(value: offer.runner)))
    #expect(fx.control.snapshot.workers.first?.phase == .running && fx.control.snapshot.workers.first?.lastContactAt != nil
        && fx.control.snapshot.memory?.reservedBytes == reservation.bytes)
    _ = try fx.control.request("pause")
    memory.release(reservation)
    fx.control.session(worker: "linux-0", state: .capacityReleased(RunnerID(value: offer.runner)))
    let cleaning = fx.control.snapshot
    #expect(cleaning.memory?.reservedBytes == 0 && cleaning.activeAssignments == 1 && !cleaning.drained
        && cleaning.workers.first?.phase == .cleaningUp && cleaning.workers.first?.repository == "owner/repo")
    fx.control.finishAssignment(worker: "linux-0")
    let complete = fx.control.snapshot
    #expect(complete.drained && complete.workers.first?.runner == nil)
    #expect(try JSONDecoder().decode(AgentControlSnapshot.self, from: JSONEncoder().encode(complete)) == complete)
}

@Test
func liveStatusReportsRecoveryStoppingAndRetainsLastErrorAfterReconnect() throws {
    let fx = try AgentControlFixture(ready: false), offer = testOffer()
    fx.control.recovering([ConnectedLease(server: "https://coordinator.example", deviceID: offer.owner, offer: offer)])
    #expect(fx.control.snapshot.phase == .recovering && !fx.control.snapshot.ready
        && fx.control.snapshot.activeAssignments == 1 && fx.control.snapshot.workers.first?.phase == .recovering)
    fx.control.connection(worker: "linux-0", state: .retrying, error: "Coordinator unavailable")
    let errorDate = fx.control.snapshot.lastError?.occurredAt
    fx.control.connection(worker: "linux-0", state: .connected, error: nil)
    #expect(fx.control.snapshot.lastError?.occurredAt == errorDate && fx.control.snapshot.workers.first?.connection == .connected)
    fx.control.stopping()
    #expect(fx.control.snapshot.phase == .stopping && !fx.control.snapshot.ready)

    let fx2 = try AgentControlFixture()
    #expect(fx2.control.beginAssignment(worker: "linux-0", offer: testOffer()))
    let stop = RunnerPoolStop(shutdownTimeout: 50, onStop: fx2.control.stopping)
    stop.request()
    #expect(stop.executionDeadline() != nil)
    #expect(throws: CancellationError.self) { try stop.check() }
    fx2.control.markReady(); fx2.control.recovering([])
    let stopping = fx2.control.snapshot
    #expect(stopping.phase == .stopping && !stopping.ready && stopping.activeAssignments == 1 && !stopping.drained)
    fx2.control.finishAssignment(worker: "linux-0")
    #expect(fx2.control.snapshot.activeAssignments == 0)
}

@Test
func unavailableDamagedUnenrolledAndMeetingModeStatusReporting() throws {
    let t1 = try TempDirectory(prefix: "status-1"); _ = try RunnerLeaseStore(directory: t1.url)
    let failure = AgentReportedError(message: "Saved token is unavailable")
    try AgentFailureStore(directory: t1.url).save(failure)
    let r1 = connectedAgentStatus(registration: .enabled, directory: t1.url, request: { throw AgentControlError.unavailable })
    #expect(r1.live == nil && r1.lastFailure == failure && r1.unavailableReason != nil
        && ConnectedAgentControl(directory: t1.url).snapshot.lastError == nil
        && renderAgentStatus(r1).contains("Last recorded failure"))
    let json = try #require(JSONSerialization.jsonObject(with: try JSONEncoder().encode(r1)) as? [String: Any])
    try #expect(json["version"] as? Int == 1 && json["live"] == nil && permissions(of: t1.child("connected-agent-error.json")) == 0o600)

    let t2 = try TempDirectory(prefix: "status-2"); _ = try RunnerLeaseStore(directory: t2.url)
    try writePrivateRunnerFile(Data("damaged".utf8), to: t2.child("connected-agent-error.json"))
    let ctl2 = ConnectedAgentControl(directory: t2.url); ctl2.markReady()
    let r2 = connectedAgentStatus(registration: .enabled, directory: t2.url, request: { ctl2.snapshot })
    #expect(r2.live?.ready == true && r2.lastFailure == nil)

    let t3 = try TempDirectory(prefix: "status-3"); _ = try RunnerLeaseStore(directory: t3.url)
    let store = ConnectedAgentStore(directory: t3.url)
    let cfg = ConnectedAgentConfiguration(server: URL(string: "https://coordinator.example/")!,
        deviceID: testOwnerUUID, platforms: [.macOS], template: URL(fileURLWithPath: "/template.bundle"), container: nil)
    try store.save(cfg); try AgentFailureStore(directory: t3.url).save(AgentReportedError(message: "old failure"))
    let r3 = connectedAgentStatus(registration: .notRegistered, directory: t3.url, request: { throw AgentControlError.unavailable })
    #expect(r3.configuration == cfg && r3.live == nil && renderAgentStatus(r3).contains(cfg.deviceID))
    try store.remove()
    #expect(try AgentFailureStore(directory: t3.url).load() == nil)

    let t4 = try TempDirectory(prefix: "status-4"); _ = try RunnerLeaseStore(directory: t4.url)
    let r4 = connectedAgentStatus(registration: .notRegistered, directory: t4.url) { Issue.record("Unenrolled Mac attempted XPC"); throw AgentControlError.unavailable }
    #expect(r4.configuration == nil && r4.live == nil && r4.unavailableReason == nil && renderAgentStatus(r4) == "Agent is not enrolled.")

    let fx5 = try AgentControlFixture(ready: false)
    _ = try fx5.control.request("pause")
    let on = try fx5.meetingMode(enabled: true, cpus: 2, duration: 600)
    #expect(on.paused && on.meetingModeSummary.contains("target 2 vCPUs") && on.meetingModeSummary.contains("until"))
    let off = try fx5.meetingMode(enabled: false)
    #expect(off.paused && off.meetingModeSummary == "Meeting Mode is off.")
}

@Test
func transientACDischargeResetsOnRecoveryOrMissingSamples() {
    let drain = hostPower(.ac, percent: 75, drainingOnAC: true), ok = hostPower(.ac, percent: 75)
    var obs = ACDischargeObservation()
    #expect(!obs.observe(drain, at: 0).drainingOnAC && !obs.observe(drain, at: 10).drainingOnAC && obs.observe(drain, at: 20).drainingOnAC)
    #expect(!obs.observe(ok, at: 21).drainingOnAC && !obs.observe(drain, at: 22).drainingOnAC && !obs.observe(.unknown, at: 23).drainingOnAC)
    #expect(!obs.observe(drain, at: 50).drainingOnAC && !obs.observe(drain, at: 100).drainingOnAC)
}

@Test(arguments: [75, nil] as [Int?])
func dischargeSamplingPublishesWithoutStatusPolls(percent: Int?) throws {
    let now = Mutex<TimeInterval>(0), draining = Mutex(percent == nil)
    let sampled = DispatchSemaphore(value: 0), changed = DispatchSemaphore(value: 0)
    let source = AgentPowerSource(notifications: [], refreshTTL: 0.02, currentTime: { now.withLock { $0 } }, onStatusChange: { changed.signal() }, readStatus: {
        let active = draining.withLock { $0 }; if active { sampled.signal() }
        return hostPower(.ac, percent: percent, drainingOnAC: active)
    })
    draining.withLock { $0 = true }
    try #require(sampled.wait(timeout: .now() + 2) == .success && sampled.wait(timeout: .now() + 2) == .success)
    now.withLock { $0 = 20 }
    #expect(changed.wait(timeout: .now() + 2) == .success && source.status().drainingOnAC && changed.wait(timeout: .now() + 0.05) == .timedOut)
}

@Test
func connectedAgentStatusReadsFailureHistoryAfterRequest() throws {
    let dir = try TempDirectory(prefix: "status-order")
    _ = try RunnerLeaseStore(directory: dir.url)
    let lateFailure = AgentReportedError(message: "Recorded during probe")
    let report = connectedAgentStatus(registration: .enabled, directory: dir.url, request: {
        try AgentFailureStore(directory: dir.url).save(lateFailure)
        throw AgentControlError.unavailable
    })
    #expect(report.live == nil)
    #expect(report.lastFailure == lateFailure)
}
