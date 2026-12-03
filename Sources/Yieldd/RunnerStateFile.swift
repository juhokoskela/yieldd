import Darwin
import Foundation

func lastPOSIXError(_ code: Int32 = errno) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
}

func requirePOSIX(_ status: Int32) throws {
    guard status == 0 else { throw lastPOSIXError(status) }
}

func isLowercaseUUID(_ value: String) -> Bool {
    UUID(uuidString: value)?.uuidString.lowercased() == value
}

func readPrivateRunnerFile(_ file: URL, maximumBytes: Int) throws -> Data? {
    let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else {
        if errno == ENOENT { return nil }
        throw lastPOSIXError()
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
        throw RunnerStateFileError.invalidFile
    }
    let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
    guard data.count <= maximumBytes else { throw RunnerStateFileError.invalidFile }
    return data
}

func writePrivateRunnerFile(_ data: Data, to file: URL, publish: ((URL, URL) throws -> Void)? = nil,
                            synchronizeDirectory: (URL) throws -> Void = synchronizeRunnerState) throws {
    let directory = file.deletingLastPathComponent()
    let temporary = directory.appendingPathComponent(".runner-state-\(UUID().uuidString).tmp")
    let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw lastPOSIXError() }
    defer { try? FileManager.default.removeItem(at: temporary) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    defer { try? handle.close() }
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    if let publish {
        try publish(temporary, file)
    } else {
        guard Darwin.rename(temporary.path, file.path) == 0 else { throw lastPOSIXError() }
    }
    try synchronizeDirectory(directory)
}

func readPrivateJSON<T: Decodable>(_ type: T.Type, from file: URL, maximumBytes: Int = 65_536) throws -> T? {
    try readPrivateRunnerFile(file, maximumBytes: maximumBytes).map { try JSONDecoder().decode(type, from: $0) }
}

func writePrivateJSON<T: Encodable>(_ value: T, to file: URL, publish: ((URL, URL) throws -> Void)? = nil,
                                    synchronizeDirectory: (URL) throws -> Void = synchronizeRunnerState) throws {
    try writePrivateRunnerFile(try JSONEncoder().encode(value), to: file, publish: publish, synchronizeDirectory: synchronizeDirectory)
}

enum RunnerStateFileError: Error, LocalizedError {
    case invalidFile
    var errorDescription: String? { "The saved runner state file is invalid, too large, or not private." }
}
