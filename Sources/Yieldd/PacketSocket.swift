import Darwin
import Foundation
import Virtualization

// Self-contained: also copied into the Apple Container fork by Scripts/prepare-runner-container.sh.
final class PacketSocket: Sendable {
    static let macAddress = "02:00:00:00:00:02"
    let handle: FileHandle
    private let localPath: String, deviceID: dev_t, inode: ino_t

    init(path: String) throws {
        func posixErr() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700, info.st_uid == getuid() else {
            throw POSIXError(.EACCES)
        }
        localPath = path + ".vm"
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw posixErr() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var bound = false
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw posixErr() }
            var sendBuf: Int32 = 1 << 20, recvBuf: Int32 = 4 << 20
            guard setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuf, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuf, socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw posixErr() }
            try Self.address(localPath) { guard Darwin.bind(fd, $0, $1) == 0 else { throw posixErr() } }
            bound = true
            guard lstat(localPath, &info) == 0 else { throw posixErr() }
            deviceID = info.st_dev; inode = info.st_ino
            guard chmod(localPath, 0o600) == 0 else { throw posixErr() }
            try Self.address(path) { guard Darwin.connect(fd, $0, $1) == 0 else { throw posixErr() } }
        } catch {
            try? handle.close()
            if bound { unlink(localPath) }
            throw error
        }
        self.handle = handle
    }

    deinit {
        var info = stat()
        if lstat(localPath, &info) == 0, info.st_dev == deviceID, info.st_ino == inode { unlink(localPath) }
    }

    func device() -> VZVirtioNetworkDeviceConfiguration {
        let device = VZVirtioNetworkDeviceConfiguration()
        device.macAddress = VZMACAddress(string: Self.macAddress)!
        device.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: handle)
        return device
    }

    private static func address<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var addr = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        addr.sun_family = sa_family_t(AF_UNIX); addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return try withUnsafePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}
