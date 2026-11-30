import Darwin
import Foundation

struct RunnerLeaseStore {
    let directory: URL
    fileprivate(set) var ownershipDescriptor: Int32?

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}

func synchronizeRunnerState(_ url: URL) throws {
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw lastPOSIXError() }
    defer { _ = Darwin.close(fd) }
    guard Darwin.fsync(fd) == 0 else { throw lastPOSIXError() }
}

func withRunnerOwnership(in directory: URL? = nil, connected: Bool = false, recoveringMachineTest: Bool = false,
                         operation: (RunnerLeaseStore) throws -> Void) throws {
    let dir = try directory ?? yielddApplicationSupportDirectory()
    var store = try RunnerLeaseStore(directory: dir)
    let lockURL = dir.appendingPathComponent("runner.lock")
    let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, mode_t(S_IRUSR | S_IWUSR))
    guard fd >= 0 else { throw errno == EWOULDBLOCK ? RunnerOwnershipError.alreadyRunning : lastPOSIXError() }
    defer { _ = Darwin.close(fd) }
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent("active-runner.json").path) { throw RunnerOwnershipError.previousLease }
    if !connected, ConnectedRunnerStore.hasRecovery(in: dir) { throw ConnectedRunnerError.recoveryRequired }
    if !recoveringMachineTest, try store.pendingMachineTest() != nil { throw MachineTestError.recoveryRequired }
    store.ownershipDescriptor = fd
    try operation(store)
}

func yielddApplicationSupportDirectory() throws -> URL {
    try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("yieldd", isDirectory: true)
}

enum RunnerLeaseError: Error, Equatable, LocalizedError {
    case invalidRunnerID(path: String)
    var errorDescription: String? {
        switch self { case let .invalidRunnerID(p): "The saved runner lease at \(p) contains an invalid runner ID." }
    }
}

enum RunnerOwnershipError: Error, Equatable, LocalizedError {
    case previousLease, alreadyRunning
    var errorDescription: String? {
        switch self {
        case .previousLease: "Finish runner cleanup with the previous yieldd binary before continuing."
        case .alreadyRunning: "Another yieldd runner command is already active."
        }
    }
}
