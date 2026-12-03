import ArgumentParser
import Darwin
import Foundation
import Testing
@testable import Yieldd

#if arch(arm64)
import Virtualization

@Test
func virtualMachineAudioExposesOnlyASilentOutput() throws {
    let device = MacOSVirtualMachineLifecycle.makeAudioDevice()
    #expect(device.streams.count == 1)
    let output = try #require(device.streams.first as? VZVirtioSoundDeviceOutputStreamConfiguration)
    #expect(output.sink == nil)
}
#endif

@Test
func virtualizationProbeCloneIsPrivateAndUsesFreshIdentity() throws {
    let fixture = try ProbeBundleFixture()
    try FileManager.default.createDirectory(at: fixture.cloneRootURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    for url in fixture.requiredFileURLs { try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path) }
    let clone = try MacOSVirtualizationProbeClone.create(templateURL: fixture.templateURL, cloneRootURL: fixture.cloneRootURL)
    try #expect(clone.url != fixture.templateURL
        && Data(contentsOf: clone.url.appendingPathComponent("HardwareModel")) == fixture.hardwareModel
        && Data(contentsOf: clone.url.appendingPathComponent("MachineIdentifier")) != fixture.machineIdentifier
        && permissions(of: fixture.cloneRootURL) == 0o700 && permissions(of: clone.url) == 0o700)
    for name in ["HardwareModel", "MachineIdentifier", "AuxiliaryStorage", "Disk.img"] {
        #expect(try permissions(of: clone.url.appendingPathComponent(name)) == 0o600)
    }
    try Data("changed-disk".utf8).write(to: clone.url.appendingPathComponent("Disk.img"))
    try Data("changed-auxiliary".utf8).write(to: clone.url.appendingPathComponent("AuxiliaryStorage"))
    try #expect(Data(contentsOf: fixture.templateURL.appendingPathComponent("Disk.img")) == fixture.disk
        && Data(contentsOf: fixture.templateURL.appendingPathComponent("AuxiliaryStorage")) == fixture.auxiliaryStorage
        && Data(contentsOf: fixture.templateURL.appendingPathComponent("MachineIdentifier")) == fixture.machineIdentifier)
}

@Test
func virtualizationProbeRejectsTemplateFIFOAndMissingFiles() throws {
    let f1 = try ProbeBundleFixture()
    let disk1 = f1.templateURL.appendingPathComponent("Disk.img")
    try FileManager.default.removeItem(at: disk1)
    #expect(Darwin.mkfifo(disk1.path, 0o600) == 0)
    let fifoErr = try #require(#expect(throws: MacOSVirtualizationProbeError.self) {
        _ = try MacOSVirtualizationProbeClone.create(templateURL: f1.templateURL, cloneRootURL: f1.cloneRootURL)
    })
    guard case .templateFileIsNotRegular(disk1.path) = fifoErr else { Issue.record("Unexpected: \(fifoErr)"); return }
    #expect(!FileManager.default.fileExists(atPath: f1.cloneRootURL.path))

    let f2 = try ProbeBundleFixture()
    let disk2 = f2.templateURL.appendingPathComponent("Disk.img")
    try FileManager.default.removeItem(at: disk2)
    let missingErr = try #require(#expect(throws: MacOSVirtualizationProbeError.self) {
        try MacOSVirtualizationProbeClone.validateTemplate(at: f2.templateURL)
    })
    guard case .fileOperationFailed(_, disk2.path, .ENOENT) = missingErr else { Issue.record("Unexpected: \(missingErr)"); return }
}

@Test
func virtualizationProbeExplainsCloneErrorsAndCompletionSemantics() throws {
    let tmpl = URL(fileURLWithPath: "/template.bundle"), root = URL(fileURLWithPath: "/clones"), dst = root.appendingPathComponent("Disk.img")
    if case .cloneRequiresSameVolume(tmpl.path, root.path) = MacOSVirtualizationProbeClone.cloneError(errorNumber: EXDEV, templateURL: tmpl, cloneRootURL: root, destinationURL: dst) {}
    else { Issue.record("Expected cloneRequiresSameVolume") }
    if case .cloneUnsupported(tmpl.path, root.path) = MacOSVirtualizationProbeClone.cloneError(errorNumber: ENOTSUP, templateURL: tmpl, cloneRootURL: root, destinationURL: dst) {}
    else { Issue.record("Expected cloneUnsupported") }

    let completion = VirtualMachineCompletion<Int>()
    DispatchQueue.global().async { completion.complete(.success(42)) }
    #expect(try completion.wait(operation: "testing asynchronous completion", deadline: continuousMonotonicSeconds() + 1, checkCancellation: {}) == 42)

    let timeoutErr = try #require(#expect(throws: MacOSVirtualizationProbeError.self) {
        try VirtualMachineCompletion<Void>().wait(operation: "testing timeout", deadline: continuousMonotonicSeconds() + 0.001, checkCancellation: {})
    })
    guard case .timedOut("testing timeout") = timeoutErr else { Issue.record("Unexpected: \(timeoutErr)"); return }
}

final class ProbeBundleFixture: @unchecked Sendable {
    let temp: TempDirectory
    var rootURL: URL { temp.url }
    let hardwareModel = Data("hardware".utf8), machineIdentifier = Data("template-identifier".utf8)
    let auxiliaryStorage = Data("auxiliary".utf8), disk = Data("disk".utf8)
    let privateKey = Data("private-key".utf8), knownHosts = Data("known-host".utf8)
    var templateURL: URL { rootURL.appendingPathComponent("Template.bundle", isDirectory: true) }
    var cloneRootURL: URL { rootURL.appendingPathComponent("Clones", isDirectory: true) }
    var requiredFileURLs: [URL] {
        ["HardwareModel", "MachineIdentifier", "AuxiliaryStorage", "Disk.img", "SSHPrivateKey", "SSHKnownHosts"].map(templateURL.appendingPathComponent)
    }

    init() throws {
        temp = try TempDirectory(prefix: "yieldd-macos-probe")
        try FileManager.default.createDirectory(at: templateURL, withIntermediateDirectories: true)
        for (name, data) in [("HardwareModel", hardwareModel), ("MachineIdentifier", machineIdentifier),
                             ("AuxiliaryStorage", auxiliaryStorage), ("Disk.img", disk),
                             ("SSHPrivateKey", privateKey), ("SSHKnownHosts", knownHosts)] {
            try data.write(to: templateURL.appendingPathComponent(name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: templateURL.appendingPathComponent("SSHPrivateKey").path)
    }

    func cloneRootContents() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: cloneRootURL, includingPropertiesForKeys: nil)
    }

    func remove() { try? FileManager.default.removeItem(at: rootURL) }
}

final class ProbeVirtualMachine: @unchecked Sendable, MacOSVirtualMachineControlling {
    private let lock = NSLock()
    private let stateAfterStart: MacOSVirtualMachineState, onForceStop: () -> Void
    private let startError: (any Error)?, stopError: (any Error)?
    private let completesStart: Bool, completesStopAsynchronously: Bool, leavesTransitioningState: Bool
    private var storedState: MacOSVirtualMachineState = .stopped, starts = 0, stops = 0

    init(stateAfterStart: MacOSVirtualMachineState = .running, onForceStop: @escaping () -> Void = {},
         startError: (any Error)? = nil, stopError: (any Error)? = nil, completesStart: Bool = true,
         completesStopAsynchronously: Bool = false, leavesTransitioningState: Bool = true) {
        self.stateAfterStart = stateAfterStart; self.onForceStop = onForceStop
        self.startError = startError; self.stopError = stopError
        self.completesStart = completesStart; self.completesStopAsynchronously = completesStopAsynchronously
        self.leavesTransitioningState = leavesTransitioningState
    }

    var state: MacOSVirtualMachineState { lock.withLock { storedState } }
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var isStopped: Bool { lock.withLock { if case .stopped = storedState { return true }; return false } }
    func setState(_ state: MacOSVirtualMachineState) { lock.withLock { storedState = state } }

    func start(completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        lock.withLock { starts += 1; if startError == nil { storedState = stateAfterStart } }
        guard completesStart else { return }
        completion(startError.map(Result.failure) ?? .success(()))
    }

    func forceStop(completion: @escaping @Sendable (Result<MacOSVirtualMachineStopOutcome, any Error>) -> Void) {
        onForceStop(); lock.withLock { stops += 1 }
        if completesStopAsynchronously { DispatchQueue.global().async { self.completeStop(completion) } }
        else { completeStop(completion) }
    }

    private func completeStop(_ completion: @escaping @Sendable (Result<MacOSVirtualMachineStopOutcome, any Error>) -> Void) {
        if let stopError { completion(.failure(stopError)); return }
        let outcome: Result<MacOSVirtualMachineStopOutcome, any Error> = lock.withLock {
            switch storedState {
            case .stopped: return .success(.stopped)
            case .running, .stoppable: storedState = .stopped; return .success(.stopped)
            case .transitioning: if leavesTransitioningState { storedState = .running }; return .success(.retry)
            case .failed(let error): return .failure(error)
            }
        }
        completion(outcome)
    }
}
