import Darwin
import Foundation

/// Read-only ADB Sync v2 metadata client (Swift port of `adb_fast.py`).
/// All mutations continue to use the standard `adb` CLI.
///
/// Protocol layout from Android Open Source Project, `adb/file_sync_protocol.h`.
/// Uses 64-bit `LIS2` / `STA2` / `LST2` frames so large ISO/CHD sizes stay exact.
enum ADBSyncError: Error, LocalizedError {
    case fastUnavailable(String)
    case remoteMetadata(String)

    var errorDescription: String? {
        switch self {
        case .fastUnavailable(let message): return message
        case .remoteMetadata(let message): return message
        }
    }
}

enum ADBServerProbeResult: Equatable {
    case absent(endpoint: String)
    case compatible(protocolVersion: Int, endpoint: String)
    case incompatible(serverProtocol: Int, expectedProtocol: Int, endpoint: String)
    case unreadable(reason: String, endpoint: String)
}

struct ADBRemoteEntry {
    let name: String
    let path: String?
    var directory: Bool
    let link: Bool
    let special: Bool
    var size: UInt64?
    let modified: Int64?
    let identity: [Any]?
    let mode: String?

    func asRecord() -> Record {
        var record: Record = [
            "name": name,
            "directory": directory,
            "link": link,
            "special": special,
            "size": (directory || size == nil) ? NSNull() : NSNumber(value: size!),
            "modified": modified == nil ? NSNull() : NSNumber(value: modified!)
        ]
        if let path = path { record["path"] = path }
        if let identity = identity { record["identity"] = identity }
        if let mode = mode { record["mode"] = mode }
        return record
    }
}

private extension Data {
    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(at: offset))
            | (UInt64(readUInt32LE(at: offset + 4)) << 32)
    }

    func readInt64LE(at offset: Int) -> Int64 {
        Int64(bitPattern: readUInt64LE(at: offset))
    }
}

final class ADBSyncConnection {
    static let dentSize = 76 // <4sIQQIIIIQqqqI
    static let statSize = 72 // <4sIQQIIIIQqqq

    let serial: String
    let transportID: String?
    let host: String
    let port: UInt16
    private var fd: Int32 = -1

    init(serial: String, host: String, port: UInt16, transportID: String? = nil) throws {
        self.serial = serial
        self.host = host
        self.port = port
        self.transportID = transportID

        do {
            fd = try Self.connectTCP(host: host, port: port, timeoutSeconds: 15)
            try service(transportID.map { "host:transport-id:\($0)" } ?? "host:transport:\(serial)")
            try service("sync:")
        } catch {
            close()
            throw error
        }
    }

    init(connectedFD: Int32, serial: String, transportID: String? = nil) throws {
        self.serial = serial
        self.host = "local-fd"
        self.port = 0
        self.transportID = transportID
        self.fd = connectedFD
        do {
            try service(transportID.map { "host:transport-id:\($0)" } ?? "host:transport:\(serial)")
            try service("sync:")
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    var isOpen: Bool { fd >= 0 }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private static func connectTCP(host: String, port: UInt16, timeoutSeconds: Int) throws -> Int32 {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw ADBSyncError.fastUnavailable("Could not create ADB socket") }

        var noDelay: Int32 = 1
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            Darwin.close(sock)
            throw ADBSyncError.fastUnavailable("Invalid ADB server address")
        }

        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(sock)
            throw ADBSyncError.fastUnavailable("Could not connect to ADB server at \(host):\(port)")
        }
        return sock
    }

    private func sendAll(_ data: Data) throws {
        guard fd >= 0 else { throw ADBSyncError.fastUnavailable("ADB sync connection closed") }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 {
                    throw ADBSyncError.fastUnavailable("ADB sync write failed")
                }
                sent += n
            }
        }
    }

    private func readExact(_ count: Int) throws -> Data {
        guard fd >= 0 else { throw ADBSyncError.fastUnavailable("ADB sync connection closed") }
        var data = Data(count: count)
        var received = 0
        try data.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while received < count {
                let n = Darwin.recv(fd, base.advanced(by: received), count - received, 0)
                if n <= 0 {
                    throw ADBSyncError.fastUnavailable("ADB sync connection closed")
                }
                received += n
            }
        }
        return data
    }

    private func service(_ name: String) throws {
        let payload = Data(name.utf8)
        guard payload.count <= 0xffff else {
            throw ADBSyncError.fastUnavailable("ADB service name too long")
        }
        let header = Data(String(format: "%04x", payload.count).utf8)
        try sendAll(header + payload)
        let status = try readExact(4)
        if status == Data("FAIL".utf8) {
            let lenHex = String(decoding: try readExact(4), as: UTF8.self)
            guard let len = Int(lenHex, radix: 16) else {
                throw ADBSyncError.fastUnavailable("Invalid ADB service response")
            }
            let message = String(decoding: try readExact(len), as: UTF8.self)
            throw ADBSyncError.fastUnavailable(message)
        }
        if status != Data("OKAY".utf8) {
            throw ADBSyncError.fastUnavailable("Invalid ADB service response")
        }
    }

    private func request(_ command: String, path: String) throws {
        let pathData = Data(path.utf8)
        guard !pathData.isEmpty, pathData.count <= 1024, !pathData.contains(0) else {
            throw ADBSyncError.fastUnavailable("Path exceeds sync protocol limits")
        }
        var packet = Data(command.utf8)
        var lengthLE = UInt32(pathData.count).littleEndian
        withUnsafeBytes(of: &lengthLE) { packet.append(contentsOf: $0) }
        packet.append(pathData)
        try sendAll(packet)
    }

    private func readFrame(size: Int, expected: String, allowDone: Bool = false) throws -> (tag: String, data: Data) {
        let prefix = try readExact(4)
        let tag = String(decoding: prefix, as: UTF8.self)
        if tag == "FAIL" {
            let len = Int((try readExact(4)).readUInt32LE(at: 0))
            guard len <= 65536 else {
                throw ADBSyncError.fastUnavailable("Invalid sync failure response")
            }
            let message = String(decoding: try readExact(len), as: UTF8.self)
            throw ADBSyncError.fastUnavailable(message)
        }
        if tag != expected && !(allowDone && tag == "DONE") {
            throw ADBSyncError.fastUnavailable("Device does not support expected Sync v2 response")
        }
        return (tag, prefix + (try readExact(size - 4)))
    }

    func metadata(path: String, follow: Bool = false) throws -> ADBRemoteEntry? {
        let command = follow ? "STA2" : "LST2"
        try request(command, path: path)
        let (_, frame) = try readFrame(size: Self.statSize, expected: command)
        let error = frame.readUInt32LE(at: 4)
        if error == 2 { return nil } // Linux ENOENT
        if error != 0 {
            let messages: [UInt32: String] = [
                13: "Permission denied",
                20: "Not a directory",
                40: "Too many symbolic links"
            ]
            throw ADBSyncError.remoteMetadata("\(messages[error] ?? "Android error \(error)"): \(path)")
        }
        let dev = frame.readUInt64LE(at: 8)
        let ino = frame.readUInt64LE(at: 16)
        let mode = frame.readUInt32LE(at: 24)
        let size = frame.readUInt64LE(at: 40)
        let modified = frame.readInt64LE(at: 56)

        let isDir = (mode & UInt32(S_IFMT)) == UInt32(S_IFDIR)
        let isLink = (mode & UInt32(S_IFMT)) == UInt32(S_IFLNK)
        let isReg = (mode & UInt32(S_IFMT)) == UInt32(S_IFREG)
        let name = path.split(separator: "/").last.map(String.init) ?? ""
        return ADBRemoteEntry(
            name: name,
            path: path,
            directory: isDir,
            link: isLink,
            special: !(isDir || isLink || isReg),
            size: isDir ? nil : size,
            modified: modified,
            identity: [String(dev), String(ino), NSNumber(value: size), NSNumber(value: modified)],
            mode: String(mode & 0o7777, radix: 8)
        )
    }

    func listing(path: String) throws -> [ADBRemoteEntry]? {
        try request("LIS2", path: path)
        var results: [ADBRemoteEntry] = []
        var gotEntries = false
        while true {
            let (tag, frame) = try readFrame(size: Self.dentSize, expected: "DNT2", allowDone: true)
            if tag == "DONE" { break }
            let error = frame.readUInt32LE(at: 4)
            let mode = frame.readUInt32LE(at: 24)
            let size = frame.readUInt64LE(at: 40)
            let modified = frame.readInt64LE(at: 56)
            let nameLen = Int(frame.readUInt32LE(at: 72))
            guard nameLen > 0, nameLen <= 255 else {
                throw ADBSyncError.fastUnavailable("Invalid Android filename length")
            }
            let raw = try readExact(nameLen)
            gotEntries = true
            if raw == Data(".".utf8) || raw == Data("..".utf8) { continue }
            if raw.contains(UInt8(ascii: "/")) || raw.contains(0) {
                throw ADBSyncError.fastUnavailable("Invalid Android filename")
            }
            guard let name = String(data: raw, encoding: .utf8) else {
                throw ADBSyncError.remoteMetadata("Android directory contains an entry with an unsupported non-UTF-8 filename; incomplete listing rejected.")
            }
            let isDir = error == 0 && (mode & UInt32(S_IFMT)) == UInt32(S_IFDIR)
            let isLink = error == 0 && (mode & UInt32(S_IFMT)) == UInt32(S_IFLNK)
            let isReg = error == 0 && (mode & UInt32(S_IFMT)) == UInt32(S_IFREG)
            results.append(ADBRemoteEntry(
                name: name,
                path: nil,
                directory: isDir,
                link: isLink,
                special: error != 0 || !(isDir || isLink || isReg),
                size: (isDir || error != 0) ? nil : size,
                modified: error == 0 ? modified : nil,
                identity: nil,
                mode: nil
            ))
        }
        if !gotEntries { return nil }

        // Preserve exact byte spelling of parent path (do NOT normalize NFD to NFC).
        let trimmed = path == "/" ? "" : path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = trimmed.isEmpty ? "" : "/" + trimmed
        for i in results.indices where results[i].link {
            do {
                if let target = try metadata(path: prefix + "/" + results[i].name, follow: true), target.directory {
                    results[i].directory = true
                    results[i].size = nil
                }
            } catch ADBSyncError.remoteMetadata {
                continue
            }
        }
        return results
    }
}

enum ADBSyncClient {
    private static let lock = NSLock()
    private static var cooldown: [String: Date] = [:]

    /// Validates and resolves the local loopback ADB server endpoint used identically by Sync and CLI (REM-15).
    static func resolvedLocalEndpoint() throws -> (host: String, port: UInt16, socketSpec: String) {
        let env = ProcessInfo.processInfo.environment
        var host = env["ANDROID_ADB_SERVER_ADDRESS"] ?? "127.0.0.1"
        var portText = env["ANDROID_ADB_SERVER_PORT"] ?? "5037"
        if let custom = env["ADB_SERVER_SOCKET"], !custom.isEmpty {
            if custom.hasPrefix("tcp:localhost:") {
                host = "127.0.0.1"
                portText = String(custom.dropFirst("tcp:localhost:".count))
            } else if custom.hasPrefix("tcp:127.0.0.1:") {
                host = "127.0.0.1"
                portText = String(custom.dropFirst("tcp:127.0.0.1:".count))
            } else if custom.hasPrefix("tcp:"), !custom.dropFirst(4).isEmpty, custom.dropFirst(4).allSatisfy(\.isNumber) {
                host = "127.0.0.1"
                portText = String(custom.dropFirst(4))
            } else {
                throw ADBSyncError.fastUnavailable("Unsupported or non-loopback ADB_SERVER_SOCKET endpoint.")
            }
        }
        guard ["localhost", "127.0.0.1", ""].contains(host),
              !portText.isEmpty, portText.allSatisfy(\.isNumber),
              let port = UInt16(portText), port >= 1 else {
            throw ADBSyncError.fastUnavailable("Invalid or non-loopback ADB server address or port.")
        }
        return ("127.0.0.1", port, "tcp:127.0.0.1:\(port)")
    }

    static func serverAddress(requireFast: Bool = true) throws -> (host: String, port: UInt16) {
        let env = ProcessInfo.processInfo.environment
        if requireFast && env["DROIDBRIDGE_FAST_ADB"] == "0" {
            throw ADBSyncError.fastUnavailable("Fast metadata disabled")
        }
        let ep = try resolvedLocalEndpoint()
        return (ep.host, ep.port)
    }

    private static func readExactSocket(_ fd: Int32, count: Int) -> Data? {
        guard count > 0, count <= 1024 else { return nil }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: count)
        while out.count < count {
            let need = count - out.count
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.recv(fd, ptr.baseAddress!, need, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            out.append(buf, count: n)
        }
        return out
    }

    private static func writeAllSocket(_ fd: Int32, data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), data.count - sent, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }

    /// Read-only `host:version` wire probe over an already-connected descriptor (used for TCP and socketpair tests).
    static func probeServerProtocol(fd: Int32, expectedProtocol: Int, endpoint: String) -> ADBServerProbeResult {
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let req = Data("000chost:version".utf8)
        guard writeAllSocket(fd, data: req) else {
            return .unreadable(reason: "Could not send read-only version probe to ADB server.", endpoint: endpoint)
        }
        guard let status = readExactSocket(fd, count: 4) else {
            return .unreadable(reason: "ADB server closed connection during version probe.", endpoint: endpoint)
        }
        if status == Data("FAIL".utf8) {
            return .unreadable(reason: "ADB server rejected version query or is busy.", endpoint: endpoint)
        }
        guard status == Data("OKAY".utf8),
              let lenRaw = readExactSocket(fd, count: 4),
              let lenStr = String(data: lenRaw, encoding: .ascii),
              let payloadLen = Int(lenStr, radix: 16),
              payloadLen >= 1 && payloadLen <= 16,
              let payloadRaw = readExactSocket(fd, count: payloadLen),
              let hexStr = String(data: payloadRaw, encoding: .ascii),
              let serverProto = Int(hexStr, radix: 16) else {
            return .unreadable(reason: "Malformed response from ADB server version probe.", endpoint: endpoint)
        }
        if serverProto == expectedProtocol {
            return .compatible(protocolVersion: serverProto, endpoint: endpoint)
        }
        return .incompatible(serverProtocol: serverProto, expectedProtocol: expectedProtocol, endpoint: endpoint)
    }

    /// Read-only loopback probe of the shared ADB server without starting or restarting any daemon (REM-15).
    static func probeServerProtocol(expectedProtocol: Int) -> ADBServerProbeResult {
        let ep: (host: String, port: UInt16, socketSpec: String)
        do {
            ep = try resolvedLocalEndpoint()
        } catch {
            return .unreadable(reason: error.localizedDescription, endpoint: "custom")
        }
        if let hook = NativeFaultHooks.probeADBServer {
            return hook(ep.socketSpec, expectedProtocol)
        }
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            return .unreadable(reason: "Could not create probe socket.", endpoint: ep.socketSpec)
        }
        defer { Darwin.close(sock) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = ep.port.bigEndian
        _ = inet_pton(AF_INET, ep.host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let err = errno
            if err == ECONNREFUSED {
                return .absent(endpoint: ep.socketSpec)
            }
            return .unreadable(reason: String(cString: strerror(err)), endpoint: ep.socketSpec)
        }
        return probeServerProtocol(fd: sock, expectedProtocol: expectedProtocol, endpoint: ep.socketSpec)
    }

    static func listing(serial: String, path: String, transportID: String? = nil) throws -> [ADBRemoteEntry]? {
        let addr = try serverAddress()
        let key = "\(serial)|\(addr.host):\(addr.port)|\(transportID ?? "")"
        lock.lock()
        let until = cooldown[key]
        lock.unlock()
        if let until = until, until > Date() {
            throw ADBSyncError.fastUnavailable("Using compatibility metadata temporarily")
        }
        do {
            let conn = try ADBSyncConnection(serial: serial, host: addr.host, port: addr.port, transportID: transportID)
            defer { conn.close() }
            return try conn.listing(path: path)
        } catch let error as ADBSyncError {
            if case .remoteMetadata = error { throw error }
            lock.lock()
            cooldown[key] = Date().addingTimeInterval(15)
            lock.unlock()
            throw error
        }
    }

    static func metadata(serial: String, path: String, follow: Bool = false, transportID: String? = nil) throws -> ADBRemoteEntry? {
        let addr = try serverAddress()
        let key = "\(serial)|\(addr.host):\(addr.port)|\(transportID ?? "")"
        lock.lock()
        let until = cooldown[key]
        lock.unlock()
        if let until = until, until > Date() {
            throw ADBSyncError.fastUnavailable("Using compatibility metadata temporarily")
        }
        do {
            let conn = try ADBSyncConnection(serial: serial, host: addr.host, port: addr.port, transportID: transportID)
            defer { conn.close() }
            return try conn.metadata(path: path, follow: follow)
        } catch let error as ADBSyncError {
            if case .remoteMetadata = error { throw error }
            lock.lock()
            cooldown[key] = Date().addingTimeInterval(15)
            lock.unlock()
            throw error
        }
    }
}
