import Compression
import Darwin
import Foundation

/// Native Swift ADB setup & management (replaces `import_platform_tools`,
/// `install_adb_with_homebrew`, `remove_active_managed_adb`, etc. in `droidbridge.py`).
final class NativeADBManager {
    static let shared = NativeADBManager()

    private let lock = NSLock()
    private var _isChanging = false
    var isChanging: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isChanging
    }
    private var cancelled = false
    private var progress: Record = [:]
    private var activeProcess: Process?

    func progressSnapshot() -> Record {
        lock.lock()
        defer { lock.unlock() }
        return ["running": _isChanging, "progress": progress]
    }

    func requestCancel() {
        lock.lock()
        cancelled = true
        let proc = activeProcess
        lock.unlock()
        if let proc = proc, proc.isRunning {
            proc.terminate()
        }
    }

    private func setProgress(phase: String, bytes: Int64 = 0, total: Int64? = nil) {
        lock.lock()
        progress = ["phase": phase, "bytes": NSNumber(value: bytes), "total": total.map { NSNumber(value: $0) } ?? NSNull()]
        lock.unlock()
    }

    private func checkCancel() throws {
        lock.lock()
        let stop = cancelled
        lock.unlock()
        if stop {
            throw NativeEngineError.cancelled("ADB import cancelled. Previous configuration retained.")
        }
    }

    private func runExclusive(_ work: () throws -> Record?) throws -> Record? {
        try NativeTransferCoordinator.shared.withOperationGate(kind: .setup) {
            lock.lock()
            guard !_isChanging else {
                lock.unlock()
                throw NativeEngineError.commandFailed("Finish or dismiss active work before changing ADB.")
            }
            _isChanging = true
            cancelled = false
            progress = ["phase": "Checking", "bytes": NSNumber(value: 0), "total": NSNull()]
            lock.unlock()
            defer {
                lock.lock()
                _isChanging = false
                activeProcess = nil
                progress = [:]
                lock.unlock()
            }
            return try work()
        }
    }

    func selectADB(path: String) throws -> Record? {
        try runExclusive {
            let details = try NativeEngine.inspectADB(path)
            let resolved = details.text("path")
            try NativeEngine.saveADBSelection(resolved)
            NativeEngine.clearVolumeCache()
            NativeEngine.logActivity("ADB configuration changed", details: ["source": details.text("source")])
            return details
        }
    }

    func rediscoverADB() throws -> Record? {
        try runExclusive {
            guard let path = NativeEngine.findADB() else {
                NativeEngine.clearVolumeCache()
                return nil
            }
            let details = try NativeEngine.inspectADB(path)
            try NativeEngine.saveADBSelection(details.text("path"))
            NativeEngine.clearVolumeCache()
            return details
        }
    }

    private static let maxImportEntries = 2000
    private static let defaultMaxImportBytes: Int64 = 512 * 1024 * 1024

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func updateCRC32(_ crc: UInt32, bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c = crc ^ 0xffffffff
        for b in bytes {
            c = crc32Table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8)
        }
        return c ^ 0xffffffff
    }

    private static func readQuarantineXattr(path: String) -> Data? {
        let name = "com.apple.quarantine"
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size <= 4096 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        let got = getxattr(path, name, &buf, size, 0, XATTR_NOFOLLOW)
        guard got == size else { return nil }
        return Data(buf)
    }

    private static func applyQuarantineXattr(_ data: Data?, to path: String) {
        guard let data = data, !data.isEmpty else { return }
        _ = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Int32(0) }
            return setxattr(path, "com.apple.quarantine", base, raw.count, 0, XATTR_NOFOLLOW)
        }
    }

    private static func readU16LE(_ data: Data, at off: Int) -> UInt16? {
        guard off >= 0, off + 2 <= data.count else { return nil }
        return UInt16(data[off]) | (UInt16(data[off + 1]) << 8)
    }

    private static func readU32LE(_ data: Data, at off: Int) -> UInt32? {
        guard off >= 0, off + 4 <= data.count else { return nil }
        return UInt32(data[off])
            | (UInt32(data[off + 1]) << 8)
            | (UInt32(data[off + 2]) << 16)
            | (UInt32(data[off + 3]) << 24)
    }

    private struct ValidatedZIPEntry {
        let relComponents: [String]
        let isDirectory: Bool
        let method: UInt16
        let crc32: UInt32
        let compressedSize: Int64
        let uncompressedSize: Int64
        let localHeaderOffset: Int64
        let posixMode: UInt16
    }

    /// Parses and validates a ZIP archive's Central Directory before extracting a single byte (REM-16).
    private static func validateZIPCentralDirectory(zipData: Data, maxBytes: Int64) throws -> [ValidatedZIPEntry] {
        guard zipData.count >= 22 else {
            throw NativeEngineError.commandFailed("The platform-tools archive is incomplete or corrupted.")
        }
        // Locate End of Central Directory (PK\x05\x06) within trailing 64 KiB + 22 bytes.
        let searchMin = max(0, zipData.count - 65_557)
        var eocdOffset: Int? = nil
        var pos = zipData.count - 22
        while pos >= searchMin {
            if readU32LE(zipData, at: pos) == 0x06054b50 {
                let commentLen = Int(readU16LE(zipData, at: pos + 20) ?? 0)
                if pos + 22 + commentLen == zipData.count {
                    eocdOffset = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocd = eocdOffset,
              let diskNo = readU16LE(zipData, at: eocd + 4),
              let cdDisk = readU16LE(zipData, at: eocd + 6),
              let entryCount16 = readU16LE(zipData, at: eocd + 10),
              let cdSize32 = readU32LE(zipData, at: eocd + 12),
              let cdOffset32 = readU32LE(zipData, at: eocd + 16),
              diskNo == 0, cdDisk == 0 else {
            throw NativeEngineError.commandFailed("The platform-tools archive is incomplete or unsupported.")
        }
        let entryCount = Int(entryCount16)
        guard entryCount >= 1, entryCount <= maxImportEntries else {
            throw NativeEngineError.commandFailed("Platform-tools archive has an invalid entry count.")
        }
        let cdOffset = Int(cdOffset32)
        let cdSize = Int(cdSize32)
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocd else {
            throw NativeEngineError.commandFailed("The platform-tools archive directory is truncated or corrupt.")
        }

        var cursor = cdOffset
        var entries: [ValidatedZIPEntry] = []
        var seenFolded = Set<String>()
        var declaredTotalBytes: Int64 = 0
        var hasADB = false

        for _ in 0..<entryCount {
            guard cursor + 46 <= cdOffset + cdSize,
                  readU32LE(zipData, at: cursor) == 0x02014b50,
                  let versionMadeBy = readU16LE(zipData, at: cursor + 4),
                  let flags = readU16LE(zipData, at: cursor + 8),
                  let method = readU16LE(zipData, at: cursor + 10),
                  let crc = readU32LE(zipData, at: cursor + 16),
                  let compSize32 = readU32LE(zipData, at: cursor + 20),
                  let uncompSize32 = readU32LE(zipData, at: cursor + 24),
                  let nameLen = readU16LE(zipData, at: cursor + 28),
                  let extraLen = readU16LE(zipData, at: cursor + 30),
                  let commentLen = readU16LE(zipData, at: cursor + 32),
                  let extAttrs = readU32LE(zipData, at: cursor + 38),
                  let localOff32 = readU32LE(zipData, at: cursor + 42) else {
                throw NativeEngineError.commandFailed("The platform-tools archive contains a corrupt entry header.")
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(nameLen)
            let nextCursor = nameEnd + Int(extraLen) + Int(commentLen)
            guard nextCursor <= cdOffset + cdSize else {
                throw NativeEngineError.commandFailed("The platform-tools archive entry extends past the central directory.")
            }
            // Reject encrypted entries before extraction.
            if (flags & 0x0001) != 0 || (flags & 0x0040) != 0 {
                throw NativeEngineError.commandFailed("Encrypted platform-tools archives are not supported.")
            }
            // Only allow store (0) or deflate (8).
            guard method == 0 || method == 8 else {
                throw NativeEngineError.commandFailed("Unsupported compression method in platform-tools archive.")
            }
            // Reject ZIP64 sentinel sizes (platform-tools is well under 512 MiB).
            guard compSize32 != 0xffffffff, uncompSize32 != 0xffffffff, localOff32 != 0xffffffff else {
                throw NativeEngineError.commandFailed("Platform-tools archive entry exceeds allowed size.")
            }

            let rawNameData = zipData.subdata(in: nameStart..<nameEnd)
            guard let rawName = String(data: rawNameData, encoding: .utf8), !rawName.isEmpty else {
                throw NativeEngineError.commandFailed("Platform-tools archive contains an invalid filename.")
            }
            if rawName.contains("\0") || rawName.contains("\\") || rawName.hasPrefix("/") {
                throw NativeEngineError.commandFailed("Platform-tools archive contains an unsafe path.")
            }
            let isDirBySlash = rawName.hasSuffix("/")
            let trimmed = isDirBySlash ? String(rawName.dropLast()) : rawName
            let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard rawParts.first == "platform-tools",
                  !rawParts.contains(""), !rawParts.contains("."), !rawParts.contains("..") else {
                throw NativeEngineError.commandFailed("Platform-tools archive contains an unsafe or out-of-root path.")
            }

            // Inspect Unix mode bits when versionMadeBy indicates Unix (3) or macOS/OSX (19).
            let hostOS = versionMadeBy >> 8
            let unixMode = UInt16((extAttrs >> 16) & 0xffff)
            let fileType = unixMode & UInt16(S_IFMT)
            if hostOS == 3 || hostOS == 19 || fileType != 0 {
                if fileType == UInt16(S_IFLNK) {
                    throw NativeEngineError.commandFailed("The platform-tools archive contains a symbolic link.")
                }
                if fileType != 0 && fileType != UInt16(S_IFREG) && fileType != UInt16(S_IFDIR) {
                    throw NativeEngineError.commandFailed("The platform-tools archive contains a non-regular file entry.")
                }
            }
            let isDir = isDirBySlash || (fileType == UInt16(S_IFDIR))
            let relComponents = Array(rawParts.dropFirst())
            if relComponents.isEmpty {
                // Root `platform-tools/` directory entry.
                if !isDir {
                    throw NativeEngineError.commandFailed("Platform-tools root entry must be a directory.")
                }
                cursor = nextCursor
                continue
            }

            // Detect exact and NFC/case-folding duplicate paths BEFORE extraction.
            let foldedKey = relComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
            if !seenFolded.insert(foldedKey).inserted {
                throw NativeEngineError.commandFailed("Platform-tools archive contains duplicate or colliding entry paths.")
            }

            let uncompSize = Int64(uncompSize32)
            let compSize = Int64(compSize32)
            if isDir {
                guard uncompSize == 0 else {
                    throw NativeEngineError.commandFailed("Platform-tools archive directory entry has non-zero payload.")
                }
            } else {
                declaredTotalBytes += uncompSize
                guard declaredTotalBytes <= maxBytes else {
                    throw NativeEngineError.commandFailed("Platform-tools archive exceeds maximum allowed size.")
                }
                if relComponents == ["adb"] { hasADB = true }
            }

            entries.append(ValidatedZIPEntry(
                relComponents: relComponents,
                isDirectory: isDir,
                method: method,
                crc32: crc,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: Int64(localOff32),
                posixMode: unixMode & 0o777
            ))
            cursor = nextCursor
        }

        guard hasADB else {
            throw NativeEngineError.commandFailed("Platform-tools archive does not contain platform-tools/adb.")
        }
        return entries
    }

    private func writeVerifiedRegularFile(
        destination: URL,
        expectedRootReal: String,
        quarantine: Data?,
        producer: (_ writeChunk: (UnsafeRawBufferPointer) throws -> Void) throws -> Void
    ) throws {
        let parent = destination.deletingLastPathComponent()
        try ensureContainedDirectory(parent, rootReal: expectedRootReal)
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NativeEngineError.commandFailed("Could not create staged package file: \(String(cString: strerror(errno)))")
        }
        var committed = false
        defer {
            if !committed { _ = unlink(destination.path) }
        }
        do {
            try producer { chunk in
                try self.checkCancel()
                guard let base = chunk.baseAddress, chunk.count > 0 else { return }
                var written = 0
                while written < chunk.count {
                    let w = Darwin.write(fd, base.advanced(by: written), chunk.count - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw NativeEngineError.commandFailed("Error writing staged package file: \(String(cString: strerror(errno)))")
                    }
                    written += w
                }
            }
            if fsync(fd) != 0 {
                throw NativeEngineError.persistenceFailed("Could not flush staged package file: \(String(cString: strerror(errno)))")
            }
            if Darwin.close(fd) != 0 {
                throw NativeEngineError.persistenceFailed("Could not close staged package file: \(String(cString: strerror(errno)))")
            }
            committed = true
        } catch {
            _ = Darwin.close(fd)
            throw error
        }
        Self.applyQuarantineXattr(quarantine, to: destination.path)
    }

    private func ensureContainedDirectory(_ dirURL: URL, rootReal: String) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dirURL.path) {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var st = stat()
        guard lstat(dirURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeEngineError.commandFailed("Staged package path is not a directory.")
        }
        let resolved = dirURL.resolvingSymlinksInPath().path
        guard resolved == rootReal || resolved.hasPrefix(rootReal + "/") else {
            throw NativeEngineError.commandFailed("Staged package path escaped staging directory.")
        }
    }

    private func extractValidatedZIP(
        zipData: Data,
        entries: [ValidatedZIPEntry],
        destURL: URL,
        stageRootReal: String,
        maxBytes: Int64,
        quarantine: Data?
    ) throws {
        var actualTotalBytes: Int64 = 0
        for entry in entries {
            try checkCancel()
            var target = destURL
            for comp in entry.relComponents { target.appendPathComponent(comp) }
            if entry.isDirectory {
                try ensureContainedDirectory(target, rootReal: stageRootReal)
                continue
            }

            let lh = Int(entry.localHeaderOffset)
            guard lh >= 0, lh + 30 <= zipData.count,
                  Self.readU32LE(zipData, at: lh) == 0x04034b50,
                  let lhNameLen = Self.readU16LE(zipData, at: lh + 26),
                  let lhExtraLen = Self.readU16LE(zipData, at: lh + 28) else {
                throw NativeEngineError.commandFailed("The platform-tools archive contains a corrupt local file header.")
            }
            let dataStart = lh + 30 + Int(lhNameLen) + Int(lhExtraLen)
            let dataEnd = dataStart + Int(entry.compressedSize)
            guard dataStart >= 0, dataEnd <= zipData.count else {
                throw NativeEngineError.commandFailed("The platform-tools archive payload is truncated.")
            }

            var entryBytes: Int64 = 0
            var runningCRC: UInt32 = 0
            try writeVerifiedRegularFile(destination: target, expectedRootReal: stageRootReal, quarantine: quarantine) { writeChunk in
                if entry.method == 0 {
                    // Store (uncompressed)
                    guard entry.compressedSize == entry.uncompressedSize else {
                        throw NativeEngineError.commandFailed("Stored archive entry size mismatch.")
                    }
                    let slice = zipData.subdata(in: dataStart..<dataEnd)
                    let chunkSize = 65_536
                    var offset = 0
                    while offset < slice.count {
                        let end = min(slice.count, offset + chunkSize)
                        let sub = slice.subdata(in: offset..<end)
                        entryBytes += Int64(sub.count)
                        actualTotalBytes += Int64(sub.count)
                        guard entryBytes <= entry.uncompressedSize, actualTotalBytes <= maxBytes else {
                            throw NativeEngineError.commandFailed("Platform-tools archive exceeded maximum extracted size.")
                        }
                        try sub.withUnsafeBytes { raw in
                            runningCRC = Self.updateCRC32(runningCRC, bytes: raw)
                            try writeChunk(raw)
                        }
                        offset = end
                        self.setProgress(phase: "Importing", bytes: actualTotalBytes)
                    }
                } else {
                    // Raw DEFLATE (method 8) via libcompression COMPRESSION_ZLIB streaming decoder.
                    var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1), dst_size: 0, src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
                    stream.dst_ptr.deallocate()
                    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                        throw NativeEngineError.commandFailed("Could not initialize archive decompressor.")
                    }
                    defer { compression_stream_destroy(&stream) }

                    let outCap = 65_536
                    let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outCap)
                    defer { outBuf.deallocate() }

                    try zipData.withUnsafeBytes { rawZip in
                        guard let base = rawZip.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        stream.src_ptr = base.advanced(by: dataStart)
                        stream.src_size = Int(entry.compressedSize)

                        while true {
                            try self.checkCancel()
                            stream.dst_ptr = outBuf
                            stream.dst_size = outCap
                            let flags: Int32 = stream.src_size == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                            let status = compression_stream_process(&stream, flags)
                            let produced = outCap - stream.dst_size
                            if produced > 0 {
                                entryBytes += Int64(produced)
                                actualTotalBytes += Int64(produced)
                                guard entryBytes <= entry.uncompressedSize, actualTotalBytes <= maxBytes else {
                                    throw NativeEngineError.commandFailed("Platform-tools archive exceeded declared or maximum extracted size.")
                                }
                                let view = UnsafeRawBufferPointer(start: outBuf, count: produced)
                                runningCRC = Self.updateCRC32(runningCRC, bytes: view)
                                try writeChunk(view)
                                self.setProgress(phase: "Importing", bytes: actualTotalBytes)
                            }
                            if status == COMPRESSION_STATUS_END {
                                break
                            }
                            guard status == COMPRESSION_STATUS_OK else {
                                throw NativeEngineError.commandFailed("Platform-tools archive is corrupted or incomplete.")
                            }
                            if produced == 0 && stream.src_size == 0 {
                                throw NativeEngineError.commandFailed("Platform-tools archive ended unexpectedly during decompression.")
                            }
                        }
                    }
                }
            }
            guard entryBytes == entry.uncompressedSize, runningCRC == entry.crc32 else {
                throw NativeEngineError.commandFailed("Platform-tools archive integrity check failed (CRC/size mismatch).")
            }
        }
    }

    func importPlatformTools(source rawSource: String) throws -> Record? {
        try runExclusive {
            let fm = FileManager.default
            let expanded = (rawSource as NSString).expandingTildeInPath
            let rawInputURL = URL(fileURLWithPath: expanded).standardizedFileURL
            let maxBytes = NativeFaultHooks.maxImportBytesOverride ?? Self.defaultMaxImportBytes

            // Reject symbolic link input directly before resolving aliases (REM-16).
            var inputSt = stat()
            guard lstat(rawInputURL.path, &inputSt) == 0 else {
                throw NativeEngineError.commandFailed("Choose the official platform-tools ZIP or extracted folder.")
            }
            if (inputSt.st_mode & S_IFMT) == S_IFLNK {
                throw NativeEngineError.commandFailed("Choose the actual platform-tools package, not a symbolic link.")
            }
            let inputKind = inputSt.st_mode & S_IFMT
            guard inputKind == S_IFDIR || inputKind == S_IFREG else {
                throw NativeEngineError.commandFailed("Choose the official platform-tools ZIP or extracted folder.")
            }
            let sourceQuarantine = Self.readQuarantineXattr(path: rawInputURL.path)

            let managed = NativeEngine.managedADBDir
            try fm.createDirectory(at: managed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = chmod(managed.path, 0o700)
            let stageURL = managed.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stageURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let destURL = stageURL.appendingPathComponent("platform-tools", isDirectory: true)
            try fm.createDirectory(at: destURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer {
                if fm.fileExists(atPath: stageURL.path) {
                    _ = try? NativeEngine.deleteLocalTreeSafely(root: stageURL.path)
                }
            }
            let stageRootReal = stageURL.resolvingSymlinksInPath().path

            setProgress(phase: "Importing")

            if inputKind == S_IFDIR {
                // Resolve parent path aliases (/tmp -> /private/tmp) and walk via component-relative paths (fixes CODEX-032).
                var sourceRoot = rawInputURL.resolvingSymlinksInPath()
                let directADB = sourceRoot.appendingPathComponent("adb").path
                let nested = sourceRoot.appendingPathComponent("platform-tools")
                var nestedSt = stat()
                if !fm.fileExists(atPath: directADB),
                   lstat(nested.path, &nestedSt) == 0,
                   (nestedSt.st_mode & S_IFMT) == S_IFDIR {
                    sourceRoot = nested
                }

                var entryCount = 0
                var totalBytes: Int64 = 0
                var seenFolded = Set<String>()
                var hasADB = false

                func walkFolder(currentDir: URL, relComponents: [String]) throws {
                    try self.checkCancel()
                    // contentsOfDirectory propagates permission/enumeration failures rather than silently skipping!
                    let names = try fm.contentsOfDirectory(atPath: currentDir.path)
                    for name in names {
                        try self.checkCancel()
                        entryCount += 1
                        guard entryCount <= Self.maxImportEntries else {
                            throw NativeEngineError.commandFailed("Platform-tools package contains too many files.")
                        }
                        let childRel = relComponents + [name]
                        let foldedKey = childRel.map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
                        guard seenFolded.insert(foldedKey).inserted else {
                            throw NativeEngineError.commandFailed("Platform-tools package contains colliding filenames.")
                        }
                        let childSrc = currentDir.appendingPathComponent(name)
                        var childSt = stat()
                        guard lstat(childSrc.path, &childSt) == 0 else {
                            throw NativeEngineError.commandFailed("Could not inspect package entry '\(name)'.")
                        }
                        let kind = childSt.st_mode & S_IFMT
                        if kind == S_IFLNK {
                            throw NativeEngineError.commandFailed("The selected package contains a symbolic link.")
                        }
                        var childDst = destURL
                        for comp in childRel { childDst.appendPathComponent(comp) }

                        if kind == S_IFDIR {
                            try self.ensureContainedDirectory(childDst, rootReal: stageRootReal)
                            try walkFolder(currentDir: childSrc, relComponents: childRel)
                        } else if kind == S_IFREG {
                            if childRel == ["adb"] { hasADB = true }
                            let itemQ = Self.readQuarantineXattr(path: childSrc.path) ?? sourceQuarantine
                            let srcFD = open(childSrc.path, O_RDONLY | O_NOFOLLOW)
                            guard srcFD >= 0 else {
                                throw NativeEngineError.commandFailed("Could not read package file '\(name)'.")
                            }
                            defer { Darwin.close(srcFD) }
                            var fSt = stat()
                            guard fstat(srcFD, &fSt) == 0, (fSt.st_mode & S_IFMT) == S_IFREG else {
                                throw NativeEngineError.commandFailed("Package entry '\(name)' is not a regular file.")
                            }
                            try self.writeVerifiedRegularFile(destination: childDst, expectedRootReal: stageRootReal, quarantine: itemQ) { writeChunk in
                                var buf = [UInt8](repeating: 0, count: 65_536)
                                while true {
                                    try self.checkCancel()
                                    let n = Darwin.read(srcFD, &buf, buf.count)
                                    if n < 0 {
                                        if errno == EINTR { continue }
                                        throw NativeEngineError.commandFailed("Error reading package file '\(name)'.")
                                    }
                                    if n == 0 { break }
                                    totalBytes += Int64(n)
                                    guard totalBytes <= maxBytes else {
                                        throw NativeEngineError.commandFailed("Platform-tools package is unexpectedly large.")
                                    }
                                    try buf.withUnsafeBytes { raw in
                                        try writeChunk(UnsafeRawBufferPointer(rebasing: raw[0..<n]))
                                    }
                                    self.setProgress(phase: "Importing", bytes: totalBytes)
                                }
                            }
                        } else {
                            throw NativeEngineError.commandFailed("The selected package contains a non-regular file.")
                        }
                    }
                }

                try walkFolder(currentDir: sourceRoot, relComponents: [])
                guard hasADB else {
                    throw NativeEngineError.commandFailed("The selected folder does not contain platform-tools/adb.")
                }
            } else if rawInputURL.pathExtension.lowercased() == "zip" {
                // Stage a stable private snapshot of the ZIP first to prevent TOCTOU (REM-16).
                let zipFD = open(rawInputURL.path, O_RDONLY | O_NOFOLLOW)
                guard zipFD >= 0 else {
                    throw NativeEngineError.commandFailed("Could not open platform-tools archive.")
                }
                defer { Darwin.close(zipFD) }
                var zSt = stat()
                guard fstat(zipFD, &zSt) == 0, (zSt.st_mode & S_IFMT) == S_IFREG else {
                    throw NativeEngineError.commandFailed("Choose a regular platform-tools ZIP file.")
                }
                guard zSt.st_size >= 22, Int64(zSt.st_size) <= maxBytes else {
                    throw NativeEngineError.commandFailed("Platform-tools archive is incomplete or unexpectedly large.")
                }
                var zipData = Data()
                zipData.reserveCapacity(Int(zSt.st_size))
                var buf = [UInt8](repeating: 0, count: 65_536)
                while true {
                    try checkCancel()
                    let n = Darwin.read(zipFD, &buf, buf.count)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw NativeEngineError.commandFailed("Could not read platform-tools archive.")
                    }
                    if n == 0 { break }
                    guard Int64(zipData.count + n) <= maxBytes else {
                        throw NativeEngineError.commandFailed("Platform-tools archive is unexpectedly large.")
                    }
                    zipData.append(buf, count: n)
                }

                let entries = try Self.validateZIPCentralDirectory(zipData: zipData, maxBytes: maxBytes)
                try checkCancel()
                try extractValidatedZIP(
                    zipData: zipData,
                    entries: entries,
                    destURL: destURL,
                    stageRootReal: stageRootReal,
                    maxBytes: maxBytes,
                    quarantine: sourceQuarantine
                )
            } else {
                throw NativeEngineError.commandFailed("Choose the official platform-tools ZIP or extracted folder.")
            }

            setProgress(phase: "Checking native ADB")
            try checkCancel()

            // Verify containment, regular file type, quarantine propagation, and native Mach-O BEFORE chmod or execution!
            let adbURL = destURL.appendingPathComponent("adb")
            var adbSt = stat()
            guard lstat(adbURL.path, &adbSt) == 0, (adbSt.st_mode & S_IFMT) == S_IFREG else {
                throw NativeEngineError.commandFailed("Staged ADB binary is missing or not a regular file.")
            }
            let adbReal = adbURL.resolvingSymlinksInPath().path
            guard adbReal.hasPrefix(stageRootReal + "/") else {
                throw NativeEngineError.commandFailed("Staged ADB binary escaped staging containment.")
            }
            Self.applyQuarantineXattr(sourceQuarantine, to: adbURL.path)
            guard NativeEngine.isNativeMachO(adbURL.path) else {
                throw NativeEngineError.commandFailed("Choose an executable ADB for this Mac’s native architecture.")
            }
            guard chmod(adbURL.path, 0o755) == 0 else {
                throw NativeEngineError.commandFailed("Could not mark staged ADB executable.")
            }
            Self.applyQuarantineXattr(sourceQuarantine, to: adbURL.path)
            _ = try NativeEngine.inspectADB(adbURL.path)
            try checkCancel()

            let finalName = String(format: "%012x%012x", UInt64.random(in: 0..<0x1000000000000), UInt64.random(in: 0..<0x1000000000000))
            let finalDir = managed.appendingPathComponent(finalName, isDirectory: true)
            // Write ownership manifest inside the staged directory BEFORE publishing (REM-15).
            let manifest: Record = [
                "managed_by": "com.droidbridge.desktop",
                "install_id": finalName,
                "adb_rel": "platform-tools/adb",
                "created": Date().timeIntervalSince1970
            ]
            let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            try NativeEngine.writePrivateFile(manifestData, to: stageURL.appendingPathComponent(".droidbridge-managed.json"))
            try NativeEngine.safeRename(side: "local", src: stageURL.path, dst: finalDir.path)
            let finalADB = finalDir.appendingPathComponent("platform-tools/adb").path
            Self.applyQuarantineXattr(sourceQuarantine, to: finalADB)
            let details: Record
            do {
                try NativeFaultHooks.beforeManagedADBSelect?(finalADB)
                details = try NativeEngine.inspectADB(finalADB)
                try NativeEngine.saveADBSelection(details.text("path"))
            } catch {
                // Roll back newly published managed install on validation/selection failure, preserving prior config!
                _ = try? NativeEngine.deleteLocalTreeSafely(root: finalDir.path)
                throw error
            }
            NativeEngine.clearVolumeCache()
            NativeEngine.logActivity("ADB configuration changed", details: ["source": "managed"])
            return details
        }
    }

    func installWithHomebrew(confirmed: Bool) throws -> Record? {
        guard confirmed else {
            throw NativeEngineError.commandFailed("Confirm installation using Homebrew first.")
        }
        return try runExclusive {
            if let existing = NativeEngine.findADB(), (try? NativeEngine.inspectADB(existing)) != nil {
                throw NativeEngineError.commandFailed("A compatible ADB is already configured.")
            }
            guard let brew = NativeEngine.findHomebrew() else {
                throw NativeEngineError.commandFailed("Native Homebrew was not found in its standard location. Install Homebrew or download platform-tools manually.")
            }
            setProgress(phase: "Installing Android platform-tools with Homebrew")
            var env = ProcessInfo.processInfo.environment
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            env["HOMEBREW_NO_INSTALL_CLEANUP"] = "1"
            env["HOMEBREW_NO_ANALYTICS"] = "1"
            env["NONINTERACTIVE"] = "1"

            let result = try NativeEngine.runProcess(
                executable: brew,
                arguments: ["install", "--cask", "android-platform-tools"],
                timeout: 600,
                environment: env,
                onProcess: { [weak self] proc in
                    self?.lock.lock()
                    self?.activeProcess = proc
                    if self?.cancelled == true { proc.terminate() }
                    self?.lock.unlock()
                }
            )
            try checkCancel()
            guard result.status == 0 else {
                let tail = String((result.stderr + "\n" + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines).suffix(1200))
                throw NativeEngineError.commandFailed("Homebrew could not install platform-tools. \(tail)")
            }
            setProgress(phase: "Validating the installed native ADB")
            guard let adbPath = NativeEngine.findADB() else {
                throw NativeEngineError.commandFailed("Homebrew finished, but compatible ADB was not found. Choose Locate ADB or import platform-tools.")
            }
            let details = try NativeEngine.inspectADB(adbPath)
            try NativeEngine.saveADBSelection(adbPath)
            NativeEngine.clearVolumeCache()
            NativeEngine.logActivity("ADB configuration changed", details: ["source": details.text("source")])
            return details
        }
    }

    func removeManagedADB(confirmed: Bool) throws -> Record? {
        guard confirmed else {
            throw NativeEngineError.commandFailed("Confirm removal of the managed ADB copy first.")
        }
        return try runExclusive {
            guard let active = NativeEngine.findADB(),
                  let details = try? NativeEngine.inspectADB(active),
                  details.text("source") == "managed" else {
                throw NativeEngineError.commandFailed("The active ADB installation is not managed by DroidBridge.")
            }
            // Refuse removal if a shared ADB server is live or its state is uncertain (REM-15).
            let probe = ADBSyncClient.probeServerProtocol(expectedProtocol: details.number("protocol"))
            switch probe {
            case .absent:
                break
            case .compatible(_, let endpoint), .incompatible(_, _, let endpoint):
                throw NativeEngineError.commandFailed("Cannot remove managed ADB while an ADB server is active at \(endpoint). Stop the ADB server first.")
            case .unreadable(let reason, let endpoint):
                throw NativeEngineError.commandFailed("Cannot verify whether an ADB server is active at \(endpoint) (\(reason)); refusing managed ADB removal.")
            }

            // Verify managed root and install directory ancestry, non-symlink status, ownership manifest, and inventory.
            let managedPath = NativeEngine.managedADBDir.standardizedFileURL.path
            guard let managedInfo = try NativeEngine.getInfo(side: "local", path: managedPath),
                  managedInfo.flag("directory"), !managedInfo.flag("link") else {
                throw NativeEngineError.commandFailed("Managed ADB directory cannot be verified.")
            }
            let owner = NativeEngine.managedADBDir.resolvingSymlinksInPath()
            let activeURL = URL(fileURLWithPath: active).resolvingSymlinksInPath()
            guard activeURL.path.hasPrefix(owner.path + "/") else {
                throw NativeEngineError.commandFailed("Active ADB is outside DroidBridge managed storage.")
            }
            let rel = activeURL.path.dropFirst(owner.path.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let parts = rel.split(separator: "/").map(String.init)
            guard parts.count == 3, parts[1] == "platform-tools", parts[2] == "adb",
                  parts[0].count == 24, parts[0].allSatisfy(\.isHexDigit) else {
                throw NativeEngineError.commandFailed("Cannot verify ownership of this managed installation.")
            }
            let installDir = owner.appendingPathComponent(parts[0], isDirectory: true)
            guard let installInfo = try NativeEngine.getInfo(side: "local", path: installDir.path),
                  installInfo.flag("directory"), !installInfo.flag("link") else {
                throw NativeEngineError.commandFailed("Managed installation directory is missing or a symbolic link.")
            }
            // Require explicit ownership manifest and zero unexpected sibling items inside the install directory.
            let manifestURL = installDir.appendingPathComponent(".droidbridge-managed.json")
            guard let manifestInfo = try NativeEngine.getInfo(side: "local", path: manifestURL.path),
                  !manifestInfo.flag("directory"), !manifestInfo.flag("link"),
                  let mData = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONSerialization.jsonObject(with: mData) as? Record,
                  manifest.text("managed_by") == "com.droidbridge.desktop",
                  manifest.text("install_id") == parts[0] else {
                throw NativeEngineError.commandFailed("Managed installation lacks verified DroidBridge ownership manifest; refusing removal.")
            }
            let topEntries = try FileManager.default.contentsOfDirectory(atPath: installDir.path)
            let unexpected = Set(topEntries).subtracting(["platform-tools", ".droidbridge-managed.json"])
            guard unexpected.isEmpty else {
                throw NativeEngineError.commandFailed("Managed installation contains unexpected files (\(unexpected.sorted().joined(separator: ", "))); refusing removal.")
            }

            // Stage removal exclusively and preserve the prior working selection if any step fails.
            let stagedRemoval = owner.appendingPathComponent(".removing-\(UUID().uuidString)", isDirectory: true)
            try NativeEngine.safeRename(side: "local", src: installDir.path, dst: stagedRemoval.path)
            do {
                try NativeFaultHooks.beforeManagedADBDelete?(stagedRemoval.path)
                try NativeEngine.deleteLocalTreeSafely(root: stagedRemoval.path)
            } catch {
                // Restore original install dir if removal failed, keeping old selection intact!
                if FileManager.default.fileExists(atPath: stagedRemoval.path),
                   !FileManager.default.fileExists(atPath: installDir.path) {
                    _ = try? NativeEngine.safeRename(side: "local", src: stagedRemoval.path, dst: installDir.path)
                }
                throw NativeEngineError.commandFailed("Could not remove managed ADB (\(error.localizedDescription)); previous selection retained.")
            }

            // Only clear selection AFTER verified removal succeeded.
            try NativeEngine.saveADBSelection(nil)
            NativeEngine.clearVolumeCache()
            NativeEngine.logActivity("Managed ADB removed")
            if let fallback = NativeEngine.findADB() {
                return try? NativeEngine.inspectADB(fallback)
            }
            return nil
        }
    }
}
