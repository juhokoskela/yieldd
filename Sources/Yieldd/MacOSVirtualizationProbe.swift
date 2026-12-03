import Darwin
import Dispatch
import Foundation
import Security

#if arch(arm64)
import Virtualization
#endif

enum VirtualizationEntitlement {
    static let name = "com.apple.security.virtualization"

    static func requireCurrentProcess() throws {
        guard let task = SecTaskCreateFromSelf(nil) else { throw MacOSVirtualizationProbeError.entitlementLookupFailed }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(task, name as CFString, &error)
        let lookupError = error?.takeRetainedValue()
        guard (value as? NSNumber)?.boolValue == true else {
            throw lookupError != nil ? MacOSVirtualizationProbeError.entitlementLookupFailed : .missingEntitlement
        }
    }
}

struct MacOSVirtualizationProbeClone {
    private static let clonedFiles = ["HardwareModel", "AuxiliaryStorage", "Disk.img"]
    private static let requiredFiles = clonedFiles + ["MachineIdentifier"]
    let url: URL

    static func validateTemplate(at templateURL: URL) throws {
        let resolved = templateURL.resolvingSymlinksInPath()
        let fd = try openDirectory(at: resolved, operation: "Opening the macOS VM template")
        defer { _ = Darwin.close(fd) }
        try validateRequiredFiles(in: fd, templateURL: resolved)
    }

    static func create(
        templateURL: URL, cloneRootURL: URL,
        id: RunnerID = RunnerID(value: "yieldd-virtualization-probe-\(UUID().uuidString.lowercased())")
    ) throws -> Self {
        let store = MacOSRunnerCloneStore(rootURL: cloneRootURL)
        let cloneURL = try store.creatingURL(for: id), publishedURL = try store.bundleURL(for: id)
        let fm = FileManager.default
        let machineID = try machineIdentifierData()
        let templateURL = templateURL.resolvingSymlinksInPath()
        let templateFD = try openDirectory(at: templateURL, operation: "Opening the macOS VM template")
        defer { _ = Darwin.close(templateFD) }
        try validateRequiredFiles(in: templateFD, templateURL: templateURL)

        try fm.createDirectory(at: cloneRootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cloneRootURL.path)
        let resolvedRoot = cloneRootURL.resolvingSymlinksInPath()
        guard Darwin.mkdir(cloneURL.path, 0o700) == 0 else { throw lastPOSIXError() }

        do {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cloneURL.path)
            let cloneFD = try openDirectory(at: cloneURL, operation: "Opening the macOS VM clone")
            defer { _ = Darwin.close(cloneFD) }
            for name in clonedFiles {
                try cloneFile(named: name, from: templateFD, to: cloneFD, templateURL: templateURL, cloneRootURL: resolvedRoot, cloneURL: cloneURL)
            }
            let idURL = cloneURL.appendingPathComponent("MachineIdentifier")
            try machineID.write(to: idURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: idURL.path)
            // moveItem refuses an existing destination; publish only a complete clone.
            try fm.moveItem(at: cloneURL, to: publishedURL)
            return Self(url: publishedURL)
        } catch {
            do { try fm.removeItem(at: cloneURL) }
            catch let cleanup { throw MacOSVirtualizationProbeError.operationAndCleanupFailed(operation: error, cleanup: cleanup) }
            throw error
        }
    }

    private static func cloneFile(named name: String, from srcDir: Int32, to dstDir: Int32,
                                  templateURL: URL, cloneRootURL: URL, cloneURL: URL) throws {
        let srcFD = try openRegular(named: name, in: srcDir, url: templateURL.appendingPathComponent(name))
        defer { _ = Darwin.close(srcFD) }
        let dstURL = cloneURL.appendingPathComponent(name)
        let (res, err) = name.withCString { c in
            let r = Darwin.fclonefileat(srcFD, dstDir, c, UInt32(CLONE_NOOWNERCOPY | CLONE_NOFOLLOW_ANY))
            return (r, r == 0 ? 0 : errno)
        }
        guard res == 0 else { throw cloneError(errorNumber: err, templateURL: templateURL, cloneRootURL: cloneRootURL, destinationURL: dstURL) }
        let (cRes, cErr) = name.withCString { c in
            let r = Darwin.fchmodat(dstDir, c, 0o600, AT_SYMLINK_NOFOLLOW)
            return (r, r == 0 ? 0 : errno)
        }
        guard cRes == 0 else { throw fileError("Setting private permissions", dstURL, cErr) }
    }

    static func cloneError(errorNumber: Int32, templateURL: URL, cloneRootURL: URL, destinationURL: URL) -> MacOSVirtualizationProbeError {
        switch errorNumber {
        case EXDEV: .cloneRequiresSameVolume(templatePath: templateURL.path, cloneRootPath: cloneRootURL.path)
        case ENOTSUP: .cloneUnsupported(templatePath: templateURL.path, cloneRootPath: cloneRootURL.path)
        default: fileError("Cloning the macOS VM template file", destinationURL, errorNumber)
        }
    }

    private static func validateRequiredFiles(in dirFD: Int32, templateURL: URL) throws {
        for name in requiredFiles { _ = Darwin.close(try openRegular(named: name, in: dirFD, url: templateURL.appendingPathComponent(name))) }
    }

    private static func openRegular(named name: String, in dirFD: Int32, url: URL) throws -> Int32 {
        let (fd, err) = name.withCString { c in
            let d = Darwin.openat(dirFD, c, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            return (d, d >= 0 ? 0 : errno)
        }
        guard fd >= 0 else { throw fileError("Opening the macOS VM template file", url, err) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            let e = errno; _ = Darwin.close(fd)
            throw fileError("Inspecting the macOS VM template file", url, e)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            _ = Darwin.close(fd)
            throw MacOSVirtualizationProbeError.templateFileIsNotRegular(path: url.path)
        }
        return fd
    }

    private static func openDirectory(at url: URL, operation: String) throws -> Int32 {
        let (fd, err) = url.path.withCString { c in
            let d = Darwin.open(c, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
            return (d, d >= 0 ? 0 : errno)
        }
        guard fd >= 0 else { throw fileError(operation, url, err) }
        return fd
    }

    private static func fileError(_ op: String, _ url: URL, _ code: Int32) -> MacOSVirtualizationProbeError {
        .fileOperationFailed(operation: op, path: url.path, code: POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func machineIdentifierData() throws -> Data {
#if arch(arm64)
        VZMacMachineIdentifier().dataRepresentation
#else
        throw MacOSVirtualizationProbeError.requiresAppleSilicon
#endif
    }
}

enum MacOSVirtualMachineState { case stopped, running, stoppable, transitioning, failed(any Error) }
enum MacOSVirtualMachineStopOutcome: Sendable { case stopped, retry }

protocol MacOSVirtualMachineControlling: Sendable {
    var state: MacOSVirtualMachineState { get }
    func start(completion: @escaping @Sendable (Result<Void, any Error>) -> Void)
    func forceStop(completion: @escaping @Sendable (Result<MacOSVirtualMachineStopOutcome, any Error>) -> Void)
}

private let vmCheckInterval: TimeInterval = 0.1

enum MacOSVirtualMachineLifecycle {
    static let bootTimeout: TimeInterval = 60
    static let stopTimeout: TimeInterval = 15
    static let memoryBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    static let constrainedMemoryBytes = memoryBytes * 3 / 4

    static func requireRunning(_ machine: any MacOSVirtualMachineControlling) throws {
        switch machine.state {
        case .running: break
        case let .failed(error): throw MacOSVirtualizationProbeError.virtualMachineFailed(error)
        case .stopped, .stoppable, .transitioning: throw MacOSVirtualizationProbeError.stoppedUnexpectedly
        }
    }

    static func forceStop(_ machine: any MacOSVirtualMachineControlling, timeout: TimeInterval, checkDeadline: () throws -> Void = {}) throws {
        let deadline = continuousMonotonicSeconds() + timeout
        while true {
            if case .failed = machine.state { return }
            try checkDeadline()
            let completion = VirtualMachineCompletion<MacOSVirtualMachineStopOutcome>()
            machine.forceStop(completion: completion.complete)
            let outcome: MacOSVirtualMachineStopOutcome
            do { outcome = try completion.wait(operation: "stopping the macOS virtual machine", deadline: deadline, checkCancellation: checkDeadline) }
            catch { if case .failed = machine.state { return }; throw error }
            if outcome == .stopped { return }
            let remaining = deadline - continuousMonotonicSeconds()
            guard remaining > 0 else { throw MacOSVirtualizationProbeError.timedOut(operation: "stopping the macOS virtual machine") }
            Thread.sleep(forTimeInterval: min(remaining, vmCheckInterval))
        }
    }

    static func memoryBytes(for allocation: RunnerMemoryAllocation) -> UInt64 {
        allocation == .constrained ? constrainedMemoryBytes : memoryBytes
    }

    static func requireSupportedHost() throws {
#if arch(arm64)
        guard VZVirtualMachine.isSupported else { throw MacOSVirtualizationProbeError.virtualizationUnavailable }
#else
        throw MacOSVirtualizationProbeError.requiresAppleSilicon
#endif
    }

#if arch(arm64)
    static func makeAudioDevice() -> VZVirtioSoundDeviceConfiguration {
        let device = VZVirtioSoundDeviceConfiguration()
        device.streams = [VZVirtioSoundDeviceOutputStreamConfiguration()]
        return device
    }
#endif

    static func makeMachine(bundleURL: URL, memoryBytes: UInt64, networkSocketURL: URL) throws -> any MacOSVirtualMachineControlling {
#if arch(arm64)
        try requireSupportedHost()
        return try VirtualizationFrameworkMachine(bundleURL: bundleURL, memoryBytes: memoryBytes, packetSocket: try PacketSocket(path: networkSocketURL.path))
#else
        throw MacOSVirtualizationProbeError.requiresAppleSilicon
#endif
    }
}

#if arch(arm64)
private final class VirtualizationFrameworkMachine: NSObject, @unchecked Sendable, MacOSVirtualMachineControlling, VZVirtualMachineDelegate {
    private let queue: DispatchQueue
    private let machine: VZVirtualMachine
    private let packetSocket: PacketSocket
    private var failure: (any Error)?

    init(bundleURL: URL, memoryBytes: UInt64, packetSocket: PacketSocket) throws {
        self.packetSocket = packetSocket
        let config = try Self.configuration(bundleURL: bundleURL, memoryBytes: memoryBytes, packetSocket: packetSocket)
        try config.validate()
        let queue = DispatchQueue(label: "dev.yieldd.macos-vm-probe")
        self.queue = queue
        machine = VZVirtualMachine(configuration: config, queue: queue)
        super.init()
        queue.sync { machine.delegate = self }
    }

    var state: MacOSVirtualMachineState {
        queue.sync {
            switch machine.state {
            case .stopped: .stopped
            case .error: .failed(failure ?? MacOSVirtualizationProbeError.virtualMachineEnteredErrorState)
            case .running: .running
            default: machine.canStop ? .stoppable : .transitioning
            }
        }
    }

    func start(completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        queue.async { self.machine.start(completionHandler: completion) }
    }

    func forceStop(completion: @escaping @Sendable (Result<MacOSVirtualMachineStopOutcome, any Error>) -> Void) {
        queue.async {
            switch self.machine.state {
            case .stopped: completion(.success(.stopped)); return
            case .error: completion(.failure(self.failure ?? MacOSVirtualizationProbeError.virtualMachineEnteredErrorState)); return
            default: guard self.machine.canStop else { completion(.success(.retry)); return }
            }
            self.machine.stop { completion($0.map(Result.failure) ?? .success(.stopped)) }
        }
    }

    func virtualMachine(_: VZVirtualMachine, didStopWithError error: any Error) { failure = error }

    private static func configuration(bundleURL: URL, memoryBytes: UInt64, packetSocket: PacketSocket) throws -> VZVirtualMachineConfiguration {
        let hwURL = bundleURL.appendingPathComponent("HardwareModel")
        let idURL = bundleURL.appendingPathComponent("MachineIdentifier")
        guard let hw = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: hwURL)) else {
            throw MacOSVirtualizationProbeError.invalidHardwareModel(path: hwURL.path)
        }
        guard hw.isSupported else { throw MacOSVirtualizationProbeError.unsupportedHardwareModel }
        guard let mid = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: idURL)) else {
            throw MacOSVirtualizationProbeError.invalidMachineIdentifier(path: idURL.path)
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hw
        platform.machineIdentifier = mid
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: bundleURL.appendingPathComponent("AuxiliaryStorage"))

        let disk = try VZDiskImageStorageDeviceAttachment(
            url: bundleURL.appendingPathComponent("Disk.img"), readOnly: false, cachingMode: .automatic, synchronizationMode: .full)
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: 1_920, heightInPixels: 1_080, pixelsPerInch: 80)]

        let cfg = VZVirtualMachineConfiguration()
        cfg.bootLoader = VZMacOSBootLoader()
        cfg.platform = platform
        cfg.cpuCount = 4
        cfg.memorySize = memoryBytes
        cfg.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
        cfg.graphicsDevices = [graphics]
        cfg.networkDevices = [packetSocket.device()]
        cfg.audioDevices = [MacOSVirtualMachineLifecycle.makeAudioDevice()]
        cfg.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        cfg.keyboards = [VZMacKeyboardConfiguration()]
        cfg.pointingDevices = [VZMacTrackpadConfiguration()]
        return cfg
    }
}
#endif

final class VirtualMachineCompletion<Success: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<Success, any Error>?

    func complete(_ result: Result<Success, any Error>) {
        condition.withLock {
            precondition(self.result == nil, "Virtual machine completion invoked more than once")
            self.result = result
            condition.broadcast()
        }
    }

    func wait(operation: String, deadline: TimeInterval, checkCancellation: () throws -> Void = {}) throws -> Success {
        while true {
            if let result = condition.withLock({ self.result }) { return try result.get() }
            try checkCancellation()
            let remaining = deadline - continuousMonotonicSeconds()
            guard remaining > 0 else { throw MacOSVirtualizationProbeError.timedOut(operation: operation) }
            condition.withLock {
                if self.result == nil { _ = condition.wait(until: Date(timeIntervalSinceNow: min(remaining, vmCheckInterval))) }
            }
        }
    }
}

enum MacOSVirtualizationProbeError: Error, LocalizedError {
    case missingEntitlement, entitlementLookupFailed, virtualizationUnavailable, requiresAppleSilicon
    case invalidHardwareModel(path: String), unsupportedHardwareModel, invalidMachineIdentifier(path: String)
    case templateFileIsNotRegular(path: String)
    case cloneRequiresSameVolume(templatePath: String, cloneRootPath: String)
    case cloneUnsupported(templatePath: String, cloneRootPath: String)
    case fileOperationFailed(operation: String, path: String, code: POSIXErrorCode)
    case timedOut(operation: String), stoppedUnexpectedly, virtualMachineEnteredErrorState
    case virtualMachineFailed(any Error)
    case operationAndCleanupFailed(operation: any Error, cleanup: any Error)

    var errorDescription: String? {
        switch self {
        case .missingEntitlement: "This executable lacks the com.apple.security.virtualization entitlement. Use the executable inside the packaged yieldd.app."
        case .entitlementLookupFailed: "Could not read the current process's virtualization entitlement."
        case .virtualizationUnavailable: "Virtualization.framework is unavailable on this host."
        case .requiresAppleSilicon: "macOS runners require Apple silicon."
        case let .invalidHardwareModel(path): "The macOS VM hardware model is invalid: \(path)"
        case .unsupportedHardwareModel: "The macOS VM hardware model is not supported on this host."
        case let .invalidMachineIdentifier(path): "The macOS VM machine identifier is invalid: \(path)"
        case let .templateFileIsNotRegular(path): "The macOS VM template file is not a regular file: \(path)"
        case let .cloneRequiresSameVolume(t, c): "The macOS VM template at \(t) must be on the same volume as \(c)."
        case let .cloneUnsupported(t, c): "The filesystem containing the macOS VM template at \(t) and clone root at \(c) does not support copy-on-write clones."
        case let .fileOperationFailed(op, path, code): "\(op) failed for \(path): \(POSIXError(code).localizedDescription)"
        case let .timedOut(op): "Timed out while \(op)."
        case .stoppedUnexpectedly: "The macOS virtual machine stopped before the probe completed."
        case .virtualMachineEnteredErrorState: "The macOS virtual machine entered an error state without reporting a reason."
        case let .virtualMachineFailed(error): "The macOS virtual machine failed: \(describeError(error))"
        case let .operationAndCleanupFailed(op, cl): "macOS VM probe failed: \(describeError(op)). Cleanup also failed: \(describeError(cl))"
        }
    }
}
