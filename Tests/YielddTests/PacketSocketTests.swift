@testable import Yieldd
import Darwin
import Foundation
import Testing
import Virtualization

struct PacketSocketTests {
    @Test func connectsTransfersPreservesReplacementAndCleansOwnEndpoint() throws {
        let f1 = try SocketFixture(); try f1.bindRelay()
        var prev: PacketSocket? = try PacketSocket(path: f1.path)
        try #require(prev).handle.write(contentsOf: Data([1]))
        #expect(unlink(f1.path + ".vm") == 0)
        let rep = try PacketSocket(path: f1.path)
        prev = nil
        withExtendedLifetime(rep) { #expect(FileManager.default.fileExists(atPath: f1.path + ".vm")) }

        let f2 = try SocketFixture(); try f2.bindRelay()
        do {
            let sock = try PacketSocket(path: f2.path)
            try #expect(fcntl(sock.handle.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0 && permissions(of: URL(fileURLWithPath: f2.path + ".vm")) == 0o600)
            let dev = sock.device()
            #expect(dev.macAddress.string == "02:00:00:00:00:02" && dev.attachment is VZFileHandleNetworkDeviceAttachment)
            try sock.handle.write(contentsOf: Data([1, 2, 3, 4]))
            #expect(try f2.handle.read(upToCount: 4) == Data([1, 2, 3, 4]))
        }
        #expect(!FileManager.default.fileExists(atPath: f2.path + ".vm") && FileManager.default.fileExists(atPath: f2.path))
    }

    @Test func rejectsMissingRelayOccupiedSharedSymlinkInvalidAndOversizedPaths() throws {
        let f1 = try SocketFixture()
        #expect(throws: POSIXError.self) { try PacketSocket(path: f1.path) }
        #expect(!FileManager.default.fileExists(atPath: f1.path + ".vm"))

        let occupied = URL(fileURLWithPath: f1.path + ".vm"), orig = Data("owned by another attachment".utf8)
        try orig.write(to: occupied)
        #expect(throws: POSIXError.self) { try PacketSocket(path: f1.path) }
        #expect(try Data(contentsOf: occupied) == orig)

        let f2 = try SocketFixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f2.directory.path)
        #expect(throws: POSIXError(.EACCES)) { try PacketSocket(path: f2.path) }
        #expect(!FileManager.default.fileExists(atPath: f2.path + ".vm"))

        let f3 = try SocketFixture(), link = f3.directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f3.directory)
        #expect(throws: POSIXError(.EACCES)) { try PacketSocket(path: link.appendingPathComponent("relay.sock").path) }

        for bad in ["relative.sock", "/tmp/bad\0name"] {
            #expect(throws: POSIXError(.EINVAL)) { try PacketSocket(path: bad) }
        }

        let f4 = try SocketFixture()
        #expect(throws: POSIXError(.ENAMETOOLONG)) { try PacketSocket(path: f4.directory.appendingPathComponent(String(repeating: "x", count: 104)).path) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f4.directory.path).isEmpty)
    }
}

private final class SocketFixture {
    let directory: URL, handle: FileHandle
    var path: String { directory.appendingPathComponent("relay.sock").path }

    init() throws {
        var parent = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        if parent.utf8.count + "/yn-XXXXXX/relay.sock.vm".utf8.count >= 104 { parent = "/tmp" }
        var tmpl = Array(URL(fileURLWithPath: parent).appendingPathComponent("yn-XXXXXX").path.utf8CString)
        guard mkdtemp(&tmpl) != nil else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        directory = URL(fileURLWithPath: String(decoding: tmpl.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self))
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { let e = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO); try? FileManager.default.removeItem(at: directory); throw e }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func bindRelay() throws {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX); addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(handle.fileDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(handle.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { try? handle.close(); try? FileManager.default.removeItem(at: directory) }
}
