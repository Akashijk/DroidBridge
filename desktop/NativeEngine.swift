import Darwin
import Foundation

/// Native Swift engine module replacing `droidbridge.py` core helpers:
/// ADB discovery/validation, device/volume discovery, local & remote listing
/// (Sync v2 + NUL-delimited shell fallback), metadata, safe rename/delete,
/// settings, activity log, and diagnostics.
/// Byte-exact UTF-8 key preserving NFC vs NFD distinction in sets and dictionaries (REM-08).
struct ByteKey: Hashable {
    let bytes: Data
    init(_ string: String) {
        self.bytes = Data(string.utf8)
    }
    init(bytes: Data) {
        self.bytes = bytes
    }
}

enum NativeEngineError: Error, LocalizedError {
    case adbMissing
    case commandFailed(String)
    case invalidPath(String)
    case conflict(String)
    case cancelled(String)
    case storageChanged(String)
    case persistenceFailed(String)
    case lockHeld(String)
    case spaceExhausted(String)

    var errorDescription: String? {
        switch self {
        case .adbMissing: return "Compatible native ADB not found. Install Android platform-tools for this Mac and relaunch DroidBridge."
        case .commandFailed(let message): return message
        case .invalidPath(let message): return message
        case .conflict(let message): return message
        case .cancelled(let message): return message
        case .storageChanged(let message): return message
        case .persistenceFailed(let message): return message
        case .lockHeld(let message): return message
        case .spaceExhausted(let message): return message
        }
    }
}

/// Optional deterministic fault-injection hooks for automated safety tests.
/// All hooks default to `nil` in production builds and incur only a lock-free/locked nil check.
enum NativeFaultHooks {
    private static let lock = NSLock()
    private static var _beforeJournalCreate: ((String) throws -> Void)?
    private static var _beforeJournalAppend: ((String, String) throws -> Void)?
    private static var _afterJournalAppendBeforeSync: ((String, String) throws -> Void)?
    private static var _beforeJournalDirSync: ((String) throws -> Void)?
    private static var _beforeFlush: ((String, String) throws -> Void)?
    private static var _beforeSafeRename: ((String, String, String) throws -> Void)?
    private static var _afterSafeRename: ((String, String, String) throws -> Void)?
    private static var _beforeRollbackRename: ((String, String, String) throws -> Void)?
    private static var _afterPublicationBeforeAck: ((String, String, String) throws -> Void)?
    private static var _beforeSourceRemoval: ((String, String) throws -> Void)?
    private static var _afterSourceRetiredBeforeVerify: ((String, String) throws -> Void)?
    private static var _beforeRetirementRestore: ((String, String) throws -> Void)?
    private static var _beforeDeleteItem: ((String, String) throws -> Void)?
    private static var _beforeFolderRmdir: ((String, String) throws -> Void)?
    private static var _afterFolderRmdir: ((String, String) throws -> Void)?
    private static var _beforeStagedCopy: ((String, String, String) throws -> Void)?
    private static var _beforeStageCleanup: ((String, String) throws -> Void)?
    private static var _beforePreviewUnlink: ((String, String) throws -> Void)?
    private static var _beforeSetupCleanup: ((String, String) throws -> Void)?
    private static var _probeADBServer: ((String, Int) -> ADBServerProbeResult)?
    private static var _beforeManagedADBDelete: ((String) throws -> Void)?
    private static var _beforeManagedADBSelect: ((String) throws -> Void)?
    private static var _beforeQueueSave: ((String) throws -> Void)?
    private static var _afterQueueClaimBeforeStart: ((String) throws -> Void)?
    private static var _afterQueueStartBeforeRemove: ((String) throws -> Void)?
    private static var _simulatedFreeBytes: ((String, String) -> (known: Bool, free: UInt64?))?
    private static var _onLocalCopyChunk: ((String, Int64) throws -> Void)?
    private static var _checkpointMinSizeOverride: Int64?
    private static var _checkpointIntervalOverride: Int64?
    private static var _simulatedOffsetCapability: ((String) -> Bool?)?
    private static var _onCheckpointPersisted: ((String, Int64) throws -> Void)?
    private static var _maxImportBytesOverride: Int64?
    private static var _simulatedMountRoot: ((String) -> String?)?
    private static var _simulatedDeviceID: ((String) -> String?)?
    private static var _simulatedServerGeneration: (() -> String?)?
    private static var _beforeRetiredUnlink: ((String, String) throws -> Void)?

    static var beforeJournalCreate: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeJournalCreate }
        set { lock.lock(); defer { lock.unlock() }; _beforeJournalCreate = newValue }
    }
    static var beforeJournalAppend: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeJournalAppend }
        set { lock.lock(); defer { lock.unlock() }; _beforeJournalAppend = newValue }
    }
    static var afterJournalAppendBeforeSync: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterJournalAppendBeforeSync }
        set { lock.lock(); defer { lock.unlock() }; _afterJournalAppendBeforeSync = newValue }
    }
    static var beforeJournalDirSync: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeJournalDirSync }
        set { lock.lock(); defer { lock.unlock() }; _beforeJournalDirSync = newValue }
    }
    static var beforeFlush: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeFlush }
        set { lock.lock(); defer { lock.unlock() }; _beforeFlush = newValue }
    }
    static var beforeSafeRename: ((String, String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeSafeRename }
        set { lock.lock(); defer { lock.unlock() }; _beforeSafeRename = newValue }
    }
    static var afterSafeRename: ((String, String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterSafeRename }
        set { lock.lock(); defer { lock.unlock() }; _afterSafeRename = newValue }
    }
    static var beforeRollbackRename: ((String, String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeRollbackRename }
        set { lock.lock(); defer { lock.unlock() }; _beforeRollbackRename = newValue }
    }
    static var afterPublicationBeforeAck: ((String, String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterPublicationBeforeAck }
        set { lock.lock(); defer { lock.unlock() }; _afterPublicationBeforeAck = newValue }
    }
    static var beforeSourceRemoval: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeSourceRemoval }
        set { lock.lock(); defer { lock.unlock() }; _beforeSourceRemoval = newValue }
    }
    static var afterSourceRetiredBeforeVerify: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterSourceRetiredBeforeVerify }
        set { lock.lock(); defer { lock.unlock() }; _afterSourceRetiredBeforeVerify = newValue }
    }
    static var beforeRetirementRestore: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeRetirementRestore }
        set { lock.lock(); defer { lock.unlock() }; _beforeRetirementRestore = newValue }
    }
    static var beforeDeleteItem: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeDeleteItem }
        set { lock.lock(); defer { lock.unlock() }; _beforeDeleteItem = newValue }
    }
    static var beforeFolderRmdir: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeFolderRmdir }
        set { lock.lock(); defer { lock.unlock() }; _beforeFolderRmdir = newValue }
    }
    static var afterFolderRmdir: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterFolderRmdir }
        set { lock.lock(); defer { lock.unlock() }; _afterFolderRmdir = newValue }
    }
    static var beforeStagedCopy: ((String, String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeStagedCopy }
        set { lock.lock(); defer { lock.unlock() }; _beforeStagedCopy = newValue }
    }
    static var beforeStageCleanup: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeStageCleanup }
        set { lock.lock(); defer { lock.unlock() }; _beforeStageCleanup = newValue }
    }
    static var beforePreviewUnlink: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforePreviewUnlink }
        set { lock.lock(); defer { lock.unlock() }; _beforePreviewUnlink = newValue }
    }
    static var beforeSetupCleanup: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeSetupCleanup }
        set { lock.lock(); defer { lock.unlock() }; _beforeSetupCleanup = newValue }
    }
    static var probeADBServer: ((String, Int) -> ADBServerProbeResult)? {
        get { lock.lock(); defer { lock.unlock() }; return _probeADBServer }
        set { lock.lock(); defer { lock.unlock() }; _probeADBServer = newValue }
    }
    static var beforeManagedADBDelete: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeManagedADBDelete }
        set { lock.lock(); defer { lock.unlock() }; _beforeManagedADBDelete = newValue }
    }
    static var beforeManagedADBSelect: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeManagedADBSelect }
        set { lock.lock(); defer { lock.unlock() }; _beforeManagedADBSelect = newValue }
    }
    static var beforeQueueSave: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeQueueSave }
        set { lock.lock(); defer { lock.unlock() }; _beforeQueueSave = newValue }
    }
    static var afterQueueClaimBeforeStart: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterQueueClaimBeforeStart }
        set { lock.lock(); defer { lock.unlock() }; _afterQueueClaimBeforeStart = newValue }
    }
    static var afterQueueStartBeforeRemove: ((String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _afterQueueStartBeforeRemove }
        set { lock.lock(); defer { lock.unlock() }; _afterQueueStartBeforeRemove = newValue }
    }
    static var simulatedFreeBytes: ((String, String) -> (known: Bool, free: UInt64?))? {
        get { lock.lock(); defer { lock.unlock() }; return _simulatedFreeBytes }
        set { lock.lock(); defer { lock.unlock() }; _simulatedFreeBytes = newValue }
    }
    static var onLocalCopyChunk: ((String, Int64) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onLocalCopyChunk }
        set { lock.lock(); defer { lock.unlock() }; _onLocalCopyChunk = newValue }
    }
    static var checkpointMinSizeOverride: Int64? {
        get { lock.lock(); defer { lock.unlock() }; return _checkpointMinSizeOverride }
        set { lock.lock(); defer { lock.unlock() }; _checkpointMinSizeOverride = newValue }
    }
    static var checkpointIntervalOverride: Int64? {
        get { lock.lock(); defer { lock.unlock() }; return _checkpointIntervalOverride }
        set { lock.lock(); defer { lock.unlock() }; _checkpointIntervalOverride = newValue }
    }
    static var simulatedOffsetCapability: ((String) -> Bool?)? {
        get { lock.lock(); defer { lock.unlock() }; return _simulatedOffsetCapability }
        set { lock.lock(); defer { lock.unlock() }; _simulatedOffsetCapability = newValue }
    }
    static var onCheckpointPersisted: ((String, Int64) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onCheckpointPersisted }
        set { lock.lock(); defer { lock.unlock() }; _onCheckpointPersisted = newValue }
    }
    static var maxImportBytesOverride: Int64? {
        get { lock.lock(); defer { lock.unlock() }; return _maxImportBytesOverride }
        set { lock.lock(); defer { lock.unlock() }; _maxImportBytesOverride = newValue }
    }
    static var simulatedMountRoot: ((String) -> String?)? {
        get { lock.lock(); defer { lock.unlock() }; return _simulatedMountRoot }
        set { lock.lock(); defer { lock.unlock() }; _simulatedMountRoot = newValue }
    }
    static var simulatedDeviceID: ((String) -> String?)? {
        get { lock.lock(); defer { lock.unlock() }; return _simulatedDeviceID }
        set { lock.lock(); defer { lock.unlock() }; _simulatedDeviceID = newValue }
    }
    static var simulatedServerGeneration: (() -> String?)? {
        get { lock.lock(); defer { lock.unlock() }; return _simulatedServerGeneration }
        set { lock.lock(); defer { lock.unlock() }; _simulatedServerGeneration = newValue }
    }
    static var beforeRetiredUnlink: ((String, String) throws -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _beforeRetiredUnlink }
        set { lock.lock(); defer { lock.unlock() }; _beforeRetiredUnlink = newValue }
    }

    static func reset() {
        lock.lock()
        _beforeJournalCreate = nil
        _beforeJournalAppend = nil
        _afterJournalAppendBeforeSync = nil
        _beforeJournalDirSync = nil
        _beforeFlush = nil
        _beforeSafeRename = nil
        _afterSafeRename = nil
        _beforeRollbackRename = nil
        _afterPublicationBeforeAck = nil
        _beforeSourceRemoval = nil
        _afterSourceRetiredBeforeVerify = nil
        _beforeRetirementRestore = nil
        _beforeDeleteItem = nil
        _beforeFolderRmdir = nil
        _afterFolderRmdir = nil
        _beforeStagedCopy = nil
        _beforeStageCleanup = nil
        _beforePreviewUnlink = nil
        _beforeSetupCleanup = nil
        _beforeManagedADBDelete = nil
        _beforeManagedADBSelect = nil
        _beforeQueueSave = nil
        _afterQueueClaimBeforeStart = nil
        _afterQueueStartBeforeRemove = nil
        _simulatedFreeBytes = nil
        _onLocalCopyChunk = nil
        _checkpointMinSizeOverride = nil
        _checkpointIntervalOverride = nil
        _simulatedOffsetCapability = nil
        _onCheckpointPersisted = nil
        _maxImportBytesOverride = nil
        _simulatedMountRoot = nil
        _simulatedDeviceID = nil
        _simulatedServerGeneration = nil
        _beforeRetiredUnlink = nil
        lock.unlock()
    }
}

/// Cross-process advisory file lock (`flock`) protecting shared config/journal/queue ownership.
/// The kernel releases the lock automatically if the owning process terminates unexpectedly.
final class NativeProcessLock {
    let url: URL
    private let mutex = NSLock()
    private var fd: Int32 = -1
    private var depth: Int = 0

    init(url: URL) {
        self.url = url
    }

    deinit {
        forceUnlock()
    }

    func acquire(blocking: Bool = false) throws {
        mutex.lock()
        defer { mutex.unlock() }
        if fd >= 0 {
            depth += 1
            return
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let opened = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard opened >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not open ownership lock file: \(String(cString: strerror(errno)))")
        }
        let flags = blocking ? LOCK_EX : (LOCK_EX | LOCK_NB)
        if flock(opened, flags) != 0 {
            let err = errno
            close(opened)
            if err == EWOULDBLOCK {
                throw NativeEngineError.lockHeld("Another DroidBridge instance currently owns active operations for this configuration.")
            }
            throw NativeEngineError.persistenceFailed("Could not acquire ownership lock: \(String(cString: strerror(err)))")
        }
        _ = ftruncate(opened, 0)
        let info = "pid=\(getpid())\ntime=\(Date().timeIntervalSince1970)\n"
        _ = info.withCString { ptr in write(opened, ptr, strlen(ptr)) }
        fd = opened
        depth = 1
    }

    func release() {
        mutex.lock()
        defer { mutex.unlock() }
        guard fd >= 0 else { return }
        depth -= 1
        if depth <= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            fd = -1
            depth = 0
        }
    }

    func forceUnlock() {
        mutex.lock()
        defer { mutex.unlock() }
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            fd = -1
            depth = 0
        }
    }

    func withLock<T>(blocking: Bool = false, _ body: () throws -> T) throws -> T {
        try acquire(blocking: blocking)
        defer { release() }
        return try body()
    }
}

struct ADBDeviceInfo {
    let serial: String
    let state: String
    let transportID: String
    let model: String
    let product: String

    func asRecord() -> Record {
        [
            "serial": serial,
            "state": state,
            "transport_id": transportID,
            "model": model,
            "product": product
        ]
    }
}

enum NativeEngine {
    static let home: String = NSHomeDirectory()
    static let downloads: String = (home as NSString).appendingPathComponent("Downloads")
    static let activityLimit = 300
    static let settingsLock = NSLock()
    static let activityLock = NSLock()
    static let volumeLock = NSLock()
    private static var volumeCache: [String: (date: Date, volumes: [Record])] = [:]

    static var configURL: URL {
        if let env = ProcessInfo.processInfo.environment["DROIDBRIDGE_CONFIG"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("DroidBridge/settings.json")
    }

    static var configDir: URL { configURL.deletingLastPathComponent() }
    static var adbSelectionURL: URL { configDir.appendingPathComponent("adb-selection.json") }
    static var managedADBDir: URL { configDir.appendingPathComponent("managed-adb", isDirectory: true) }
    static var activityURL: URL { configDir.appendingPathComponent("activity.json") }

    static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    // MARK: - Mach-O & ADB discovery (REM-14)

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64? {
        guard let hi = readUInt32BE(data, at: offset), let lo = readUInt32BE(data, at: offset + 4) else { return nil }
        return (UInt64(hi) << 32) | UInt64(lo)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64? {
        guard let lo = readUInt32LE(data, at: offset), let hi = readUInt32LE(data, at: offset + 4) else { return nil }
        return (UInt64(hi) << 32) | UInt64(lo)
    }

    private static func preadExact(fd: Int32, offset: off_t, count: Int) -> Data? {
        guard count > 0, count <= 16_384, offset >= 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: count)
        var total = 0
        while total < count {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.pread(fd, ptr.baseAddress!.advanced(by: total), count - total, offset + off_t(total))
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            total += n
        }
        return Data(buf)
    }

    private static func validateThinMachOHeader(_ header: Data, expectedCPU: UInt32) -> Bool {
        guard let magicLE = readUInt32LE(header, at: 0), let magicBE = readUInt32BE(header, at: 0) else { return false }
        let is64LE = (magicLE == 0xfeedfacf)
        let is32LE = (magicLE == 0xfeedface)
        let is64BE = (magicBE == 0xfeedfacf)
        let is32BE = (magicBE == 0xfeedface)
        guard is64LE || is32LE || is64BE || is32BE else { return false }
        let minSize = (is64LE || is64BE) ? 32 : 28
        guard header.count >= minSize else { return false }
        let cpu: UInt32?
        let fileType: UInt32?
        if is64LE || is32LE {
            cpu = readUInt32LE(header, at: 4)
            fileType = readUInt32LE(header, at: 12)
        } else {
            cpu = readUInt32BE(header, at: 4)
            fileType = readUInt32BE(header, at: 12)
        }
        // Require MH_EXECUTE (2) and exact target CPU architecture.
        return cpu == expectedCPU && fileType == 2
    }

    /// Alignment-independent, bounded Mach-O executable inspection without executing translated code.
    static func isNativeMachO(_ path: String, arch: String = currentArch) -> Bool {
        let expected: UInt32 = (arch == "arm64") ? 0x0100000c : 0x01000007
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 28 else { return false }
        let fileSize = UInt64(st.st_size)
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let headLen = Int(min(fileSize, 32))
        guard let header = preadExact(fd: fd, offset: 0, count: headLen) else { return false }
        if validateThinMachOHeader(header, expectedCPU: expected) {
            return true
        }

        guard let magicBE = readUInt32BE(header, at: 0), let magicLE = readUInt32LE(header, at: 0) else { return false }
        let isFat32BE = (magicBE == 0xcafebabe)
        let isFat32LE = (magicLE == 0xcafebabe)
        let isFat64BE = (magicBE == 0xcafebabf)
        let isFat64LE = (magicLE == 0xcafebabf)
        guard isFat32BE || isFat32LE || isFat64BE || isFat64LE else { return false }

        let bigEndian = isFat32BE || isFat64BE
        let isFat64 = isFat64BE || isFat64LE
        guard let count = bigEndian ? readUInt32BE(header, at: 4) : readUInt32LE(header, at: 4),
              count >= 1 && count <= 32 else { return false }

        let entrySize = isFat64 ? 32 : 20
        let tableBytes = Int(count) * entrySize
        let headerEnd = UInt64(8 + tableBytes)
        guard headerEnd <= fileSize,
              let table = preadExact(fd: fd, offset: 8, count: tableBytes) else { return false }

        for i in 0..<Int(count) {
            let off = i * entrySize
            guard let cpu = bigEndian ? readUInt32BE(table, at: off) : readUInt32LE(table, at: off) else { return false }
            guard cpu == expected else { continue }
            let sliceOffset: UInt64
            let sliceSize: UInt64
            if isFat64 {
                guard let o = bigEndian ? readUInt64BE(table, at: off + 8) : readUInt64LE(table, at: off + 8),
                      let s = bigEndian ? readUInt64BE(table, at: off + 16) : readUInt64LE(table, at: off + 16) else { return false }
                sliceOffset = o
                sliceSize = s
            } else {
                guard let o = bigEndian ? readUInt32BE(table, at: off + 8) : readUInt32LE(table, at: off + 8),
                      let s = bigEndian ? readUInt32BE(table, at: off + 12) : readUInt32LE(table, at: off + 12) else { return false }
                sliceOffset = UInt64(o)
                sliceSize = UInt64(s)
            }
            guard sliceSize >= 28,
                  sliceOffset >= headerEnd,
                  sliceOffset <= fileSize,
                  sliceSize <= fileSize - sliceOffset,
                  sliceOffset <= UInt64(Int64.max) else { continue }
            let sliceReadLen = Int(min(sliceSize, 32))
            if let sliceHeader = preadExact(fd: fd, offset: off_t(sliceOffset), count: sliceReadLen),
               validateThinMachOHeader(sliceHeader, expectedCPU: expected) {
                return true
            }
        }
        return false
    }

    static func savedADBPath() -> String? {
        guard let data = try? Data(contentsOf: adbSelectionURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? Record else { return nil }
        return obj["path"] as? String
    }

    static func saveADBSelection(_ path: String?) throws {
        let payload: Record = ["path": path ?? NSNull()]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try writePrivateFile(data, to: adbSelectionURL)
    }

    private static func parseStructuredADBVersion(_ output: String) -> (proto: Int, version: String)? {
        // Strict allowlisted parsing: never accept or propagate arbitrary raw stdout lines.
        let lines = output.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        var proto: Int? = nil
        var version: String? = nil
        for rawLine in lines.prefix(16) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if proto == nil, line.hasPrefix("Android Debug Bridge version 1.0.") {
                let suffix = String(line.dropFirst("Android Debug Bridge version 1.0.".count))
                if !suffix.isEmpty, suffix.count <= 4, suffix.allSatisfy({ $0.isASCII && $0.isNumber }),
                   let val = Int(suffix), val >= 41 && val <= 999 {
                    proto = val
                }
            } else if version == nil, line.hasPrefix("Version ") {
                let candidate = String(line.dropFirst("Version ".count))
                if !candidate.isEmpty, candidate.count <= 40,
                   candidate.range(of: #"^[0-9]{1,8}(?:\.[0-9]{1,8}){1,3}(?:-[0-9A-Za-z._]{1,24})?$"#, options: .regularExpression) != nil {
                    version = candidate
                }
            }
        }
        guard let validProto = proto else { return nil }
        return (validProto, version ?? "1.0.\(validProto)")
    }

    private struct InspectADBCacheKey: Equatable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let mode: mode_t
        let managedPrefix: String
    }
    private static let adbInspectCacheLock = NSLock()
    private static var adbInspectCache: (key: InspectADBCacheKey, record: Record)?

    static func inspectADB(_ rawPath: String) throws -> Record {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let fm = FileManager.default
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              fm.isExecutableFile(atPath: path) else {
            throw NativeEngineError.commandFailed("Choose an executable ADB for this Mac’s native architecture.")
        }
        let managedPrefix = managedADBDir.standardizedFileURL.path + "/"
        let cacheKey = InspectADBCacheKey(
            path: path,
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            mode: st.st_mode,
            managedPrefix: managedPrefix
        )
        adbInspectCacheLock.lock()
        if let cached = adbInspectCache, cached.key == cacheKey {
            adbInspectCacheLock.unlock()
            return cached.record
        }
        adbInspectCacheLock.unlock()

        guard isNativeMachO(path) else {
            throw NativeEngineError.commandFailed("Choose an executable ADB for this Mac’s native architecture.")
        }
        let result = try runProcess(
            executable: path, arguments: ["version"], timeout: 8,
            maxOutputBytes: 64 * 1024, maxErrorBytes: 64 * 1024
        )
        guard result.status == 0, let parsed = parseStructuredADBVersion(result.stdout) else {
            throw NativeEngineError.commandFailed("ADB is unavailable or too old. Obtain current Android platform-tools.")
        }
        let source = path.hasPrefix(managedPrefix) ? "managed" : "external"
        let record: Record = [
            "path": path,
            "protocol": parsed.proto,
            "version": parsed.version,
            "source": source
        ]
        adbInspectCacheLock.lock()
        adbInspectCache = (cacheKey, record)
        adbInspectCacheLock.unlock()
        return record
    }

    static func findADB() -> String? {
        let env = ProcessInfo.processInfo.environment
        // Apply identical native Mach-O + protocol >= 41 validation to ADB_PATH overrides (REM-14).
        if let explicit = env["ADB_PATH"], !explicit.isEmpty {
            if let info = try? inspectADB(explicit), let path = info["path"] as? String {
                return path
            }
            return nil
        }
        let fm = FileManager.default
        var candidates: [String] = []
        if let saved = savedADBPath() { candidates.append(saved) }
        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/adb")
            }
        }
        candidates += [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "\(home)/Android/Sdk/platform-tools/adb",
            "\(home)/platform-tools/adb"
        ]
        for candidate in candidates {
            let expanded = (candidate as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded), isNativeMachO(expanded),
               let info = try? inspectADB(expanded), let path = info["path"] as? String {
                return path
            }
        }
        return nil
    }

    static func findHomebrew() -> String? {
        let fm = FileManager.default
        #if arch(arm64)
        let prefix = "/opt/homebrew"
        #else
        let prefix = "/usr/local"
        #endif
        let candidate = "\(prefix)/bin/brew"
        guard fm.isExecutableFile(atPath: candidate) else { return nil }
        let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
        let resolvedPrefix = URL(fileURLWithPath: prefix).resolvingSymlinksInPath().path
        return (resolved == resolvedPrefix || resolved.hasPrefix(resolvedPrefix + "/")) ? candidate : nil
    }

    static func adbVersion(adbPath: String) -> String? {
        guard let info = try? inspectADB(adbPath), let ver = info["version"] as? String else { return nil }
        return ver
    }

    static func clearVolumeCache() {
        volumeLock.lock()
        volumeCache.removeAll()
        volumeLock.unlock()
    }

    // MARK: - Subprocess execution (REM-13)

    static let defaultMaxProcessOutputBytes = 64 * 1024 * 1024
    static let defaultMaxProcessErrorBytes = 4 * 1024 * 1024
    static let defaultProcessDrainTimeout: TimeInterval = 2.0

    static func runProcess(executable: String, arguments: [String], timeout: TimeInterval = 30,
                           environment: [String: String]? = nil,
                           maxOutputBytes: Int = defaultMaxProcessOutputBytes,
                           maxErrorBytes: Int = defaultMaxProcessErrorBytes,
                           drainTimeout: TimeInterval = defaultProcessDrainTimeout,
                           shouldCancel: (() -> Bool)? = nil,
                           onProcess: ((Process) -> Void)? = nil,
                           onProcessExited: (() -> Void)? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
        let (status, outData, errData) = try runProcessData(
            executable: executable, arguments: arguments, timeout: timeout,
            environment: environment, maxOutputBytes: maxOutputBytes,
            maxErrorBytes: maxErrorBytes, drainTimeout: drainTimeout,
            shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited
        )
        return (status, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }

    private static func setFDFlags(_ fd: Int32, nonBlocking: Bool) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        if nonBlocking {
            let statusFlags = fcntl(fd, F_GETFL)
            if statusFlags >= 0 { _ = fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK) }
        }
    }

    /// Reaps only our direct owned child PID without ever signaling a process group or shared daemon.
    private static func terminateAndReapOwnedChild(_ process: Process, graceSeconds: TimeInterval = 2.0) {
        let pid = process.processIdentifier
        if pid > 0 && process.isRunning {
            _ = Darwin.kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(graceSeconds)
            while process.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if process.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
        if pid > 0 {
            process.waitUntilExit()
        }
    }

    static func runProcessData(executable: String, arguments: [String], timeout: TimeInterval = 30,
                               environment: [String: String]? = nil,
                               stdinData: Data? = nil,
                               maxOutputBytes: Int = defaultMaxProcessOutputBytes,
                               maxErrorBytes: Int = defaultMaxProcessErrorBytes,
                               drainTimeout: TimeInterval = defaultProcessDrainTimeout,
                               shouldCancel: (() -> Bool)? = nil,
                               onProcess: ((Process) -> Void)? = nil,
                               onProcessExited: (() -> Void)? = nil) throws -> (status: Int32, stdout: Data, stderr: Data) {
        if shouldCancel?() == true {
            throw NativeEngineError.cancelled("Operation cancelled before launch.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment = environment { process.environment = environment }

        let inPipe: Pipe? = stdinData != nil ? Pipe() : nil
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        var wakeFDs: [Int32] = [-1, -1]
        guard pipe(&wakeFDs) == 0 else {
            try? inPipe?.fileHandleForReading.close()
            try? inPipe?.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            throw NativeEngineError.commandFailed("Could not allocate process wakeup pipe: \(String(cString: strerror(errno)))")
        }
        setFDFlags(wakeFDs[0], nonBlocking: true)
        setFDFlags(wakeFDs[1], nonBlocking: true)

        let wakeLock = NSLock()
        var childExited = false
        var wakeWriteFD = wakeFDs[1]
        let wakeReadFD = wakeFDs[0]

        defer {
            wakeLock.lock()
            let wfd = wakeWriteFD
            wakeWriteFD = -1
            wakeLock.unlock()
            if wfd >= 0 { Darwin.close(wfd) }
            if wakeReadFD >= 0 { Darwin.close(wakeReadFD) }
            try? inPipe?.fileHandleForReading.close()
            try? inPipe?.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
        }

        // Register termination handler BEFORE launch so fast exits are never missed.
        process.terminationHandler = { _ in
            wakeLock.lock()
            childExited = true
            if wakeWriteFD >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(wakeWriteFD, &byte, 1)
            }
            wakeLock.unlock()
        }

        try process.run()
        // Close parent's write ends immediately so EOF is observed as soon as child closes them.
        try? inPipe?.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        if let inData = stdinData, let writer = inPipe?.fileHandleForWriting {
            DispatchQueue.global(qos: .userInitiated).async {
                let wfd = writer.fileDescriptor
                if wfd >= 0 {
                    inData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var sent = 0
                        while sent < raw.count {
                            let n = Darwin.write(wfd, base.advanced(by: sent), raw.count - sent)
                            if n < 0 {
                                if errno == EINTR { continue }
                                break
                            }
                            if n == 0 { break }
                            sent += n
                        }
                    }
                }
                try? writer.close()
            }
        }
        onProcess?(process)
        defer { onProcessExited?() }

        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        setFDFlags(outFD, nonBlocking: true)
        setFDFlags(errFD, nonBlocking: true)

        var outData = Data()
        var errData = Data()
        var outEOF = (outFD < 0)
        var errEOF = (errFD < 0)
        var outOverflow = false
        var errOverflow = false
        var buffer = [UInt8](repeating: 0, count: 65_536)

        let overallDeadline = Date().addingTimeInterval(max(0.05, timeout))
        var drainDeadline: Date? = nil
        var timedOut = false
        var cancelledRun = false

        func readAvailable(fd: Int32, into data: inout Data, limit: Int, eof: inout Bool, overflow: inout Bool) {
            while !eof {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    if data.count + n > limit {
                        overflow = true
                        return
                    }
                    data.append(buffer, count: n)
                } else if n == 0 {
                    eof = true
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    eof = true
                    return
                }
            }
        }

        while true {
            wakeLock.lock()
            let exitedNow = childExited
            wakeLock.unlock()

            if exitedNow {
                if drainDeadline == nil {
                    drainDeadline = Date().addingTimeInterval(max(0.05, drainTimeout))
                }
                if outEOF && errEOF { break }
                if let dd = drainDeadline, Date() >= dd { break }
            } else {
                if shouldCancel?() == true {
                    cancelledRun = true
                    break
                }
                if Date() >= overallDeadline {
                    timedOut = true
                    break
                }
            }

            var pfds: [pollfd] = []
            var outIdx = -1
            var errIdx = -1
            var wakeIdx = -1
            if !outEOF {
                outIdx = pfds.count
                pfds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0))
            }
            if !errEOF {
                errIdx = pfds.count
                pfds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0))
            }
            if !exitedNow {
                wakeIdx = pfds.count
                pfds.append(pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0))
            }
            if pfds.isEmpty { break }

            let targetDeadline = exitedNow ? (drainDeadline ?? Date()) : overallDeadline
            let remainingMs = max(1, min(100, Int32(ceil(targetDeadline.timeIntervalSinceNow * 1000.0))))
            let rc = pfds.withUnsafeMutableBufferPointer { ptr in
                Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), remainingMs)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }

            if wakeIdx >= 0 && (pfds[wakeIdx].revents & Int16(POLLIN)) != 0 {
                var scratch = [UInt8](repeating: 0, count: 16)
                while Darwin.read(wakeReadFD, &scratch, scratch.count) > 0 {}
            }
            if outIdx >= 0 && (pfds[outIdx].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                readAvailable(fd: outFD, into: &outData, limit: maxOutputBytes, eof: &outEOF, overflow: &outOverflow)
            }
            if errIdx >= 0 && (pfds[errIdx].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                readAvailable(fd: errFD, into: &errData, limit: maxErrorBytes, eof: &errEOF, overflow: &errOverflow)
            }
            if outOverflow || errOverflow {
                terminateAndReapOwnedChild(process)
                throw NativeEngineError.commandFailed("Command output exceeded the maximum allowed buffer size.")
            }
        }

        if cancelledRun {
            terminateAndReapOwnedChild(process, graceSeconds: 1.0)
            throw NativeEngineError.cancelled("Operation cancelled.")
        }

        if timedOut {
            terminateAndReapOwnedChild(process)
            let secs = max(1, Int(round(timeout)))
            throw NativeEngineError.commandFailed("Command timed out after \(secs)s.")
        }

        // Ensure the direct child is always reaped cleanly before returning.
        process.waitUntilExit()
        return (process.terminationStatus, outData, errData)
    }

    struct StreamingProcessResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
        let cancelled: Bool
        let timedOut: Bool
        let terminatedBySignal: Bool
        let reapedCleanly: Bool
        let stdinBytesWritten: Int64
        let stdoutBytesRead: Int64
        let streamError: Error?
    }

    /// Bounded non-blocking single-`poll(2)` + self-pipe streaming subprocess runner (F-03 / REM-13/23/24).
    /// Continuously drains stderr (preventing pipe-full deadlocks), enforces overall & cancel-grace deadlines,
    /// performs bounded SIGTERM->SIGKILL reaping (never unbounded waitUntilExit), and reports whether the
    /// child exited cleanly on its own without signal termination.
    static func runStreamingProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 300,
        environment: [String: String]? = nil,
        maxStdoutBytes: Int = 64 * 1024,
        maxErrorBytes: Int = 64 * 1024,
        cancelGraceSeconds: TimeInterval = 1.5,
        drainTimeout: TimeInterval = 0.5,
        shouldCancel: (() -> Bool)? = nil,
        onProcess: ((Process) -> Void)? = nil,
        onProcessExited: (() -> Void)? = nil,
        provideStdinChunk: (() throws -> Data?)? = nil,
        onStdinProgress: ((Int64) -> Void)? = nil,
        onStdoutChunk: ((UnsafeRawBufferPointer) throws -> Void)? = nil
    ) throws -> StreamingProcessResult {
        if shouldCancel?() == true {
            throw NativeEngineError.cancelled("Operation cancelled before launch.")
        }

        var wakeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakeFDs) == 0 else {
            throw NativeEngineError.commandFailed("Could not allocate wakeup pipe: \(String(cString: strerror(errno)))")
        }
        let wakeReadFD = wakeFDs[0]
        var wakeWriteFD = wakeFDs[1]
        setFDFlags(wakeReadFD, nonBlocking: true)
        setFDFlags(wakeWriteFD, nonBlocking: true)

        let inPipe: Pipe? = (provideStdinChunk != nil) ? Pipe() : nil
        let outPipe = Pipe()
        let errPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment = environment { process.environment = environment }
        process.standardInput = inPipe ?? FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let wakeLock = NSLock()
        var childExited = false
        var inWriteClosed = (inPipe == nil)

        func closeStdinWriter() {
            if !inWriteClosed {
                inWriteClosed = true
                try? inPipe?.fileHandleForWriting.close()
            }
        }

        defer {
            wakeLock.lock()
            let wfd = wakeWriteFD
            wakeWriteFD = -1
            wakeLock.unlock()
            if wfd >= 0 { Darwin.close(wfd) }
            if wakeReadFD >= 0 { Darwin.close(wakeReadFD) }
            try? inPipe?.fileHandleForReading.close()
            closeStdinWriter()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
        }

        process.terminationHandler = { _ in
            wakeLock.lock()
            childExited = true
            if wakeWriteFD >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(wakeWriteFD, &byte, 1)
            }
            wakeLock.unlock()
        }

        try process.run()
        try? inPipe?.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        onProcess?(process)
        defer { onProcessExited?() }

        let inFD: Int32 = inPipe?.fileHandleForWriting.fileDescriptor ?? -1
        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        if inFD >= 0 {
            setFDFlags(inFD, nonBlocking: true)
            _ = fcntl(inFD, F_SETNOSIGPIPE, 1)
        }
        setFDFlags(outFD, nonBlocking: true)
        setFDFlags(errFD, nonBlocking: true)

        var outData = Data()
        var errData = Data()
        var outEOF = (outFD < 0)
        var errEOF = (errFD < 0)
        var stdinDone = (inFD < 0)
        var pendingStdin = Data()
        var pendingStdinOffset = 0
        var totalStdinWritten: Int64 = 0
        var totalStdoutRead: Int64 = 0
        var readBuf = [UInt8](repeating: 0, count: 65_536)

        let overallDeadline = Date().addingTimeInterval(max(0.05, timeout))
        var cancelGraceDeadline: Date? = nil
        var drainDeadline: Date? = nil
        var cancelledRun = false
        var timedOut = false
        var terminatedBySignal = false
        var streamError: Error? = nil

        func isExited() -> Bool {
            wakeLock.lock()
            defer { wakeLock.unlock() }
            return childExited
        }

        func drainWakePipe() {
            var scratch = [UInt8](repeating: 0, count: 16)
            while Darwin.read(wakeReadFD, &scratch, scratch.count) > 0 {}
        }

        func waitBoundedForExit(seconds: TimeInterval) -> Bool {
            let limit = Date().addingTimeInterval(max(0.02, seconds))
            while !isExited() && Date() < limit {
                var pfd = pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0)
                let remMs = max(1, min(50, Int32(ceil(limit.timeIntervalSinceNow * 1000.0))))
                let rc = Darwin.poll(&pfd, 1, remMs)
                if rc > 0 { drainWakePipe() }
            }
            return isExited()
        }

        func forceTerminateBounded() -> Bool {
            terminatedBySignal = true
            let pid = process.processIdentifier
            if process.isRunning {
                process.terminate()
            }
            if waitBoundedForExit(seconds: 0.5) { return true }
            if pid > 0 && process.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
            return waitBoundedForExit(seconds: 0.5)
        }

        func drainStdout() {
            while !outEOF {
                let n = Darwin.read(outFD, &readBuf, readBuf.count)
                if n > 0 {
                    totalStdoutRead += Int64(n)
                    if let handler = onStdoutChunk {
                        do {
                            try readBuf.withUnsafeBytes { raw in
                                try handler(UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
                            }
                        } catch {
                            streamError = error
                            outEOF = true
                            return
                        }
                    } else if outData.count < maxStdoutBytes {
                        let keep = min(n, maxStdoutBytes - outData.count)
                        outData.append(readBuf, count: keep)
                    }
                } else if n == 0 {
                    outEOF = true
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    outEOF = true
                }
            }
        }

        func drainStderr() {
            while !errEOF {
                let n = Darwin.read(errFD, &readBuf, readBuf.count)
                if n > 0 {
                    // Continuously drain stderr even past cap so verbose children NEVER deadlock on a full pipe!
                    if errData.count < maxErrorBytes {
                        let keep = min(n, maxErrorBytes - errData.count)
                        errData.append(readBuf, count: keep)
                    }
                } else if n == 0 {
                    errEOF = true
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    errEOF = true
                }
            }
        }

        func pumpStdin() {
            guard !stdinDone && !inWriteClosed && inFD >= 0 else { return }
            while !stdinDone && !inWriteClosed {
                if pendingStdinOffset >= pendingStdin.count {
                    pendingStdin.removeAll(keepingCapacity: true)
                    pendingStdinOffset = 0
                    if let provider = provideStdinChunk {
                        do {
                            if let nextChunk = try provider(), !nextChunk.isEmpty {
                                pendingStdin = nextChunk
                            } else {
                                stdinDone = true
                                closeStdinWriter()
                                return
                            }
                        } catch {
                            streamError = error
                            stdinDone = true
                            closeStdinWriter()
                            return
                        }
                    } else {
                        stdinDone = true
                        closeStdinWriter()
                        return
                    }
                }
                let remaining = pendingStdin.count - pendingStdinOffset
                let w = pendingStdin.withUnsafeBytes { raw in
                    Darwin.write(inFD, raw.baseAddress!.advanced(by: pendingStdinOffset), remaining)
                }
                if w > 0 {
                    pendingStdinOffset += w
                    totalStdinWritten += Int64(w)
                    onStdinProgress?(totalStdinWritten)
                } else if w < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    // Broken pipe / write error: stop feeding stdin and let child exit/stderr surface cleanly.
                    if errno != EPIPE {
                        streamError = NativeEngineError.commandFailed("Streaming write failed: \(String(cString: strerror(errno)))")
                    }
                    stdinDone = true
                    closeStdinWriter()
                    break
                } else {
                    break
                }
            }
        }

        while true {
            let exitedNow = isExited()
            if exitedNow {
                if drainDeadline == nil {
                    drainDeadline = Date().addingTimeInterval(drainTimeout)
                }
                drainStdout()
                drainStderr()
                if (outEOF && errEOF) || Date() >= (drainDeadline ?? Date()) {
                    break
                }
            } else {
                if streamError != nil {
                    closeStdinWriter()
                    _ = forceTerminateBounded()
                    break
                }
                if !cancelledRun && shouldCancel?() == true {
                    cancelledRun = true
                    stdinDone = true
                    closeStdinWriter()
                    if provideStdinChunk != nil && cancelGraceSeconds > 0 {
                        // Give healthy push remote dd a bounded window to flush EOF and exit cleanly on its own.
                        cancelGraceDeadline = Date().addingTimeInterval(cancelGraceSeconds)
                    } else {
                        _ = forceTerminateBounded()
                        break
                    }
                }
                if let grace = cancelGraceDeadline, Date() >= grace {
                    _ = forceTerminateBounded()
                    break
                }
                if Date() >= overallDeadline {
                    timedOut = true
                    stdinDone = true
                    closeStdinWriter()
                    _ = forceTerminateBounded()
                    break
                }
            }

            var pfds: [pollfd] = []
            var inIdx = -1
            var outIdx = -1
            var errIdx = -1
            var wakeIdx = -1

            if !exitedNow && !stdinDone && !inWriteClosed && inFD >= 0 && !cancelledRun {
                inIdx = pfds.count
                pfds.append(pollfd(fd: inFD, events: Int16(POLLOUT), revents: 0))
            }
            if !outEOF {
                outIdx = pfds.count
                pfds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0))
            }
            if !errEOF {
                errIdx = pfds.count
                pfds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0))
            }
            if !exitedNow {
                wakeIdx = pfds.count
                pfds.append(pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0))
            }
            if pfds.isEmpty { break }

            let nextLimit: Date
            if exitedNow {
                nextLimit = drainDeadline ?? Date()
            } else if let grace = cancelGraceDeadline {
                nextLimit = min(grace, overallDeadline)
            } else {
                nextLimit = overallDeadline
            }
            let pollMs = max(1, min(50, Int32(ceil(nextLimit.timeIntervalSinceNow * 1000.0))))
            let rc = pfds.withUnsafeMutableBufferPointer { ptr in
                Darwin.poll(ptr.baseAddress, nfds_t(ptr.count), pollMs)
            }
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }

            if wakeIdx >= 0 && (pfds[wakeIdx].revents & Int16(POLLIN)) != 0 {
                drainWakePipe()
            }
            if errIdx >= 0 && (pfds[errIdx].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                drainStderr()
            }
            if outIdx >= 0 && (pfds[outIdx].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                drainStdout()
            }
            if inIdx >= 0 && (pfds[inIdx].revents & Int16(POLLOUT | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                if (pfds[inIdx].revents & Int16(POLLERR | POLLNVAL | POLLHUP)) != 0 {
                    stdinDone = true
                    closeStdinWriter()
                } else {
                    pumpStdin()
                }
            }
        }

        let reaped = isExited() || waitBoundedForExit(seconds: 0.2)
        if reaped {
            drainStdout()
            drainStderr()
        }
        let status: Int32 = reaped ? process.terminationStatus : -1
        let exitedBySignal = terminatedBySignal || (reaped && process.terminationReason == .uncaughtSignal)
        return StreamingProcessResult(
            status: status,
            stdout: outData,
            stderr: errData,
            cancelled: cancelledRun,
            timedOut: timedOut,
            terminatedBySignal: exitedBySignal,
            reapedCleanly: reaped,
            stdinBytesWritten: totalStdinWritten,
            stdoutBytesRead: totalStdoutRead,
            streamError: streamError
        )
    }

    // MARK: - Path helpers

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func normalizePath(side: String, path: String) throws -> String {
        guard !path.contains("\0") else { throw NativeEngineError.invalidPath("Invalid path.") }
        if side == "local" {
            let expanded = (path as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        } else if side == "remote" {
            guard path.hasPrefix("/") else {
                throw NativeEngineError.invalidPath("Enter an absolute Android path starting with /.")
            }
            let components = path.split(separator: "/")
            var stack: [Substring] = []
            for part in components {
                if part == "." || part.isEmpty { continue }
                if part == ".." { if !stack.isEmpty { stack.removeLast() } }
                else { stack.append(part) }
            }
            return "/" + stack.joined(separator: "/")
        }
        throw NativeEngineError.invalidPath("Invalid pane.")
    }

    static func validateItemName(_ name: String) throws -> String {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\0"), name != ".", name != ".." else {
            throw NativeEngineError.invalidPath("Enter a valid file or folder name.")
        }
        return name
    }

    // MARK: - ADB commands & pinned server coordination (REM-15 / F-04)

    struct PinnedADBContext: Equatable {
        let executablePath: String
        let clientProtocol: Int
        let version: String
        let source: String
        let host: String
        let port: UInt16
        let socketSpec: String
        let serverGeneration: String
    }

    /// The loopback probe is IPv4. Only the listening socket for its port identifies the server;
    /// ordinary adb clients can share the process name and appear/disappear during transfers.
    static func adbListenerGeneration(_ socket: socket_fdinfo, port: UInt16) -> UInt64? {
        guard socket.psi.soi_kind == SOCKINFO_TCP else { return nil }
        let tcp = socket.psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN,
              UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port,
              socket.psi.soi_family == AF_INET || (socket.psi.soi_family == AF_INET6 && tcp.tcpsi_ini.insi_vflag & UInt8(INI_IPV4) != 0) else { return nil }
        let address = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
        guard address == inet_addr("127.0.0.1") || address == INADDR_ANY else { return nil }
        return tcp.tcpsi_ini.insi_gencnt
    }

    /// PID, process start time and listening socket generation for the selected endpoint.
    private static func localADBServerProcessSignature(port: UInt16) -> String? {
        let countBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard countBytes > 0 else { return nil }
        let capacity = Int(countBytes) / MemoryLayout<pid_t>.size + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let filled = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return nil }
        let n = Int(filled) / MemoryLayout<pid_t>.size
        let myUID = getuid()
        var tokens = Set<String>()
        for i in 0..<n {
            let pid = pids[i]
            if pid <= 0 { continue }
            var info = proc_bsdinfo()
            let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            guard got == Int32(MemoryLayout<proc_bsdinfo>.size), info.pbi_uid == myUID else { continue }
            let comm = withUnsafePointer(to: &info.pbi_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) {
                    String(cString: $0)
                }
            }
            guard comm == "adb" else { continue }
            let fdSize = MemoryLayout<proc_fdinfo>.size
            let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytes > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(fdBytes) / fdSize + 16)
            let fdFilled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize))
            guard fdFilled > 0 else { continue }
            for fd in fds.prefix(Int(fdFilled) / fdSize) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var socket = socket_fdinfo()
                let socketBytes = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, Int32(MemoryLayout<socket_fdinfo>.size))
                guard socketBytes == Int32(MemoryLayout<socket_fdinfo>.size),
                      let listener = adbListenerGeneration(socket, port: port) else { continue }
                tokens.insert("\(pid):\(info.pbi_start_tvsec).\(info.pbi_start_tvusec):\(listener)")
            }
        }
        guard tokens.count == 1 else { return nil }
        return tokens.first
    }

    static func pinADBContext(adbPath: String? = nil) throws -> PinnedADBContext {
        guard let candidate = adbPath ?? findADB() else { throw NativeEngineError.adbMissing }
        let inspected = try inspectADB(candidate)
        let proto = inspected.number("protocol")
        let ep: (host: String, port: UInt16, socketSpec: String)
        do {
            ep = try ADBSyncClient.resolvedLocalEndpoint()
        } catch {
            throw NativeEngineError.commandFailed("Cannot verify local ADB server endpoint (\(error.localizedDescription)). Refusing to invoke ADB.")
        }
        let probe = ADBSyncClient.probeServerProtocol(expectedProtocol: proto)
        switch probe {
        case .compatible, .absent:
            let genSuffix: String
            if let sim = NativeFaultHooks.simulatedServerGeneration?(), !sim.isEmpty {
                genSuffix = "sim:\(sim)"
            } else if case .compatible = probe {
                if NativeFaultHooks.probeADBServer != nil {
                    genSuffix = "simulated-probe"
                } else if let listener = localADBServerProcessSignature(port: ep.port) {
                    genSuffix = listener
                } else {
                    throw NativeEngineError.storageChanged("Unable to establish the ADB listening server identity at \(ep.socketSpec). Operation stopped for review.")
                }
            } else {
                genSuffix = "absent"
            }
            let serverGen = "\(ep.socketSpec)|\(proto)|\(genSuffix)"
            return PinnedADBContext(
                executablePath: inspected.text("path"),
                clientProtocol: proto,
                version: inspected.text("version"),
                source: inspected.text("source"),
                host: ep.host,
                port: ep.port,
                socketSpec: ep.socketSpec,
                serverGeneration: serverGen
            )
        case .incompatible(let serverProto, let expectedProto, let endpoint):
            throw NativeEngineError.commandFailed(
                "An incompatible ADB server (protocol \(serverProto), expected \(expectedProto)) is running on \(endpoint). DroidBridge will not restart another client’s ADB server."
            )
        case .unreadable(let reason, let endpoint):
            throw NativeEngineError.commandFailed(
                "Cannot verify the ADB server at \(endpoint) (\(reason)). DroidBridge refused to invoke ADB to protect other active tools."
            )
        }
    }

    static func pinnedADBEnvironment(for ctx: PinnedADBContext) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["ADB_SERVER_SOCKET"] = ctx.socketSpec
        env["ANDROID_ADB_SERVER_ADDRESS"] = ctx.host
        env["ANDROID_ADB_SERVER_PORT"] = String(ctx.port)
        return env
    }

    static func adbArgs(serial: String? = nil, transportID: String? = nil, _ args: [String]) -> [String] {
        var result: [String] = []
        if let t = transportID, !t.isEmpty {
            result += ["-t", t]
        } else if let s = serial, !s.isEmpty {
            result += ["-s", s]
        }
        result += args
        return result
    }

    static func adbShell(serial: String, transportID: String? = nil, command: String, adbPath: String? = nil, timeout: TimeInterval = 30,
                         expectedServerGeneration: String? = nil,
                         shouldCancel: (() -> Bool)? = nil, onProcess: ((Process) -> Void)? = nil, onProcessExited: (() -> Void)? = nil) throws -> String {
        let data = try adbShellData(serial: serial, transportID: transportID, command: command, adbPath: adbPath, timeout: timeout,
                                    expectedServerGeneration: expectedServerGeneration,
                                    shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited)
        return String(decoding: data, as: UTF8.self)
    }

    static func adbShellData(serial: String, transportID: String? = nil, command: String, adbPath: String? = nil, timeout: TimeInterval = 30,
                             stdinData: Data? = nil,
                             expectedServerGeneration: String? = nil,
                             shouldCancel: (() -> Bool)? = nil, onProcess: ((Process) -> Void)? = nil, onProcessExited: (() -> Void)? = nil) throws -> Data {
        let ctx = try pinADBContext(adbPath: adbPath)
        if let expGen = expectedServerGeneration, !expGen.isEmpty, ctx.serverGeneration != expGen {
            throw NativeEngineError.storageChanged("ADB server generation changed (\(expGen) -> \(ctx.serverGeneration)). Operation stopped.")
        }
        let args = adbArgs(serial: serial, transportID: transportID, ["shell", "-T", command])
        let result = try runProcessData(executable: ctx.executablePath, arguments: args, timeout: timeout,
                                        environment: pinnedADBEnvironment(for: ctx),
                                        stdinData: stdinData,
                                        shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited)
        guard result.status == 0 else {
            let err = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let out = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = err.isEmpty ? out : err
            if msg.localizedCaseInsensitiveContains("No space left on device") || msg.contains("ENOSPC") {
                throw NativeEngineError.spaceExhausted("Destination storage ran out of free space. Existing files were preserved.")
            }
            throw NativeEngineError.commandFailed(msg.isEmpty ? "ADB shell command failed (\(result.status))." : msg)
        }
        return result.stdout
    }

    static func listDevices(adbPath: String? = nil) throws -> [ADBDeviceInfo] {
        guard let candidate = adbPath ?? findADB() else { return [] }
        let ctx = try pinADBContext(adbPath: candidate)
        let result = try runProcess(executable: ctx.executablePath, arguments: ["devices", "-l"], timeout: 15, environment: pinnedADBEnvironment(for: ctx))
        guard result.status == 0 else {
            throw NativeEngineError.commandFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var devices: [ADBDeviceInfo] = []
        for rawLine in result.stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            var transportID = ""
            var model = "Android device"
            var product = ""
            for token in parts.dropFirst(2) {
                if token.hasPrefix("transport_id:") {
                    transportID = String(token.dropFirst("transport_id:".count))
                } else if token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ")
                } else if token.hasPrefix("product:") {
                    product = String(token.dropFirst("product:".count))
                }
            }
            devices.append(ADBDeviceInfo(serial: serial, state: state, transportID: transportID, model: model, product: product))
        }
        return devices
    }

    struct BoundAndroidDevice: Equatable {
        let serial: String
        let transportID: String
        let bootID: String
        let serverEndpoint: String
        let serverGeneration: String
        let adbPath: String
    }

    static func bindDevice(serial: String, expectedTransport: String? = nil) throws -> (serial: String, transportID: String) {
        let all = try listDevices()
        let serialMatches = all.filter { $0.serial == serial && $0.state == "device" }
        let matched: [ADBDeviceInfo]
        if let expected = expectedTransport, !expected.isEmpty {
            matched = serialMatches.filter { $0.transportID == expected }
            if matched.isEmpty {
                if !serialMatches.isEmpty {
                    throw NativeEngineError.commandFailed("Android connection changed. Refresh the folder before trying again.")
                }
                throw NativeEngineError.commandFailed("Original Android device is disconnected or unauthorized.")
            }
        } else {
            matched = serialMatches
        }
        guard !matched.isEmpty else {
            throw NativeEngineError.commandFailed("Original Android device is disconnected or unauthorized.")
        }
        guard matched.count == 1 else {
            throw NativeEngineError.storageChanged("Multiple Android devices share serial '\(serial)'. Connect only one or re-select an unambiguous connection.")
        }
        let device = matched[0]
        guard !device.transportID.isEmpty, device.transportID.allSatisfy(\.isNumber) else {
            throw NativeEngineError.commandFailed("ADB cannot identify this connection safely. Update Android platform-tools.")
        }
        return (serial, device.transportID)
    }

    /// Strict mutation-boundary binding: pins ADB executable + server endpoint + server generation,
    /// requires unambiguous authorized device, and verifies live kernel boot continuity (REM-18 / F-04).
    static func bindDeviceStrict(
        serial: String,
        expectedTransport: String? = nil,
        expectedBootID: String? = nil,
        expectedServerEndpoint: String? = nil,
        expectedServerGeneration: String? = nil,
        adbPath: String? = nil
    ) throws -> BoundAndroidDevice {
        let ctx = try pinADBContext(adbPath: adbPath)
        if let expEP = expectedServerEndpoint, !expEP.isEmpty, ctx.socketSpec != expEP {
            throw NativeEngineError.storageChanged("ADB server endpoint changed (\(expEP) -> \(ctx.socketSpec)). Operation stopped.")
        }
        if let expGen = expectedServerGeneration, !expGen.isEmpty, ctx.serverGeneration != expGen {
            throw NativeEngineError.storageChanged("ADB server restarted or changed generation (\(expGen) -> \(ctx.serverGeneration)). Operation stopped.")
        }
        let all = try listDevices(adbPath: ctx.executablePath)
        let serialMatches = all.filter { $0.serial == serial && $0.state == "device" }
        let matched: [ADBDeviceInfo]
        if let expected = expectedTransport, !expected.isEmpty {
            matched = serialMatches.filter { $0.transportID == expected }
            if matched.isEmpty {
                if !serialMatches.isEmpty {
                    throw NativeEngineError.storageChanged("Android connection changed (transport ID mismatch). Operation stopped.")
                }
                throw NativeEngineError.storageChanged("Original Android device is disconnected or unauthorized.")
            }
        } else {
            matched = serialMatches
        }
        guard !matched.isEmpty else {
            throw NativeEngineError.storageChanged("Original Android device is disconnected or unauthorized.")
        }
        guard matched.count == 1 else {
            throw NativeEngineError.storageChanged("Multiple Android devices share serial '\(serial)'. Operation refused to prevent misdirection.")
        }
        let device = matched[0]
        guard !device.transportID.isEmpty, device.transportID.allSatisfy(\.isNumber) else {
            throw NativeEngineError.storageChanged("ADB cannot identify this connection safely. Update Android platform-tools.")
        }
        guard let liveBoot = androidBootID(serial: serial, transportID: device.transportID, adbPath: ctx.executablePath),
              !liveBoot.isEmpty else {
            throw NativeEngineError.storageChanged("Android device boot continuity cannot be verified. Operation stopped for review.")
        }
        if let expBoot = expectedBootID, !expBoot.isEmpty, liveBoot != expBoot {
            throw NativeEngineError.storageChanged("Android device rebooted or was substituted (boot identity changed). Operation stopped.")
        }
        return BoundAndroidDevice(
            serial: serial,
            transportID: device.transportID,
            bootID: liveBoot,
            serverEndpoint: ctx.socketSpec,
            serverGeneration: ctx.serverGeneration,
            adbPath: ctx.executablePath
        )
    }

    // MARK: - Local & remote listing

    static func listLocal(path: String, capacity: Bool = true) throws -> (entries: [Record], free: UInt64?, capacity: Record?) {
        let cleanPath = try normalizePath(side: "local", path: path)
        let fm = FileManager.default
        let url = URL(fileURLWithPath: cleanPath)
        let items = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
        let entries: [Record] = items.map { itemURL in
            let itemPath = itemURL.path
            var st = stat()
            if lstat(itemPath, &st) != 0 {
                return [
                    "name": itemURL.lastPathComponent,
                    "directory": false,
                    "link": false,
                    "special": true,
                    "size": NSNull(),
                    "modified": NSNull()
                ]
            }
            let isLink = (st.st_mode & S_IFMT) == S_IFLNK
            var targetStat = st
            let hasTarget = isLink ? (stat(itemPath, &targetStat) == 0) : true
            let isDir = hasTarget && (targetStat.st_mode & S_IFMT) == S_IFDIR
            let isReg = hasTarget && (targetStat.st_mode & S_IFMT) == S_IFREG
            let size: Any = isDir || !hasTarget ? NSNull() : NSNumber(value: targetStat.st_size)
            let modified: Any = hasTarget ? NSNumber(value: targetStat.st_mtimespec.tv_sec) : NSNull()
            let mtimeNS = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
            let devString = NativeFaultHooks.simulatedDeviceID?(itemPath) ?? String(st.st_dev)
            return [
                "name": itemURL.lastPathComponent,
                "directory": isDir,
                "link": isLink,
                "special": !(isDir || isLink || isReg),
                "size": size,
                "modified": modified,
                "identity": [devString, String(st.st_ino), NSNumber(value: st.st_size), NSNumber(value: mtimeNS)]
            ]
        }
        var free: UInt64?
        var cap: Record?
        if capacity {
            var fs = statfs()
            if statfs(cleanPath, &fs) == 0 {
                let block = UInt64(fs.f_bsize)
                let total = UInt64(fs.f_blocks) * block
                let avail = UInt64(fs.f_bavail) * block
                let used = total > avail ? total - avail : 0
                free = avail
                cap = [
                    "total": NSNumber(value: total),
                    "used": NSNumber(value: used),
                    "free": NSNumber(value: avail)
                ]
            }
        }
        return (entries, free, cap)
    }

    static func listRemote(serial: String, path: String, transportID: String? = nil) throws -> [Record] {
        let cleanPath = try normalizePath(side: "remote", path: path)
        do {
            if let fast = try ADBSyncClient.listing(serial: serial, path: cleanPath, transportID: transportID) {
                return fast.map { $0.asRecord() }
            }
        } catch ADBSyncError.remoteMetadata(let msg) {
            throw NativeEngineError.commandFailed(msg)
        } catch {
            // Fall through to shell listing when Sync v2 is unavailable.
        }
        return try listRemoteShell(serial: serial, path: cleanPath, transportID: transportID)
    }

    /// NUL-delimited shell listing fallback matching `droidbridge.py`.
    /// Rejects undecodable non-UTF-8 entries explicitly rather than silently dropping them (REM-08).
    static func listRemoteShell(serial: String, path: String, transportID: String? = nil) throws -> [Record] {
        let q = shellQuote(path)
        let script = """
        p=\(q)
        if [ ! -d "$p" ]; then echo "Not a directory: $p" >&2; exit 1; fi
        if [ ! -r "$p" ] || [ ! -x "$p" ]; then echo "Permission denied: $p" >&2; exit 1; fi
        emit_one() {
            f=$1; meta=$2
            kind=x; [ -f "$f" ] && kind=f; [ -d "$f" ] && kind=d
            link=0; [ -L "$f" ] && link=1
            printf '%s\\0%s\\0%s\\0%s\\0' "${f##*/}" "$kind" "$link" "$meta"
        }
        emit_batch() {
            if [ "$#" -eq 0 ]; then return; fi
            if metas=$(stat -c '%s %Y' -- "$@" 2>/dev/null); then
                oldifs=$IFS
                IFS='
        '
                set -f
                for meta in $metas; do
                    if [ "$#" -eq 0 ]; then break; fi
                    emit_one "$1" "$meta"
                    shift
                done
                IFS=$oldifs
                set +f
                for f in "$@"; do
                    meta=$(stat -c '%s %Y' -- "$f" 2>/dev/null) || meta="?"
                    emit_one "$f" "$meta"
                done
            else
                for f in "$@"; do
                    meta=$(stat -c '%s %Y' -- "$f" 2>/dev/null) || meta="?"
                    emit_one "$f" "$meta"
                done
            fi
        }
        set --
        for f in "$p"/* "$p"/.[!.]* "$p"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            set -- "$@" "$f"
            if [ "$#" -ge 100 ]; then emit_batch "$@"; set --; fi
        done
        emit_batch "$@"
        """
        let raw = try adbShellData(serial: serial, transportID: transportID, command: script, timeout: 120)
        var fields = raw.split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
        if fields.last?.isEmpty == true { fields.removeLast() }
        guard fields.count % 4 == 0 else {
            throw NativeEngineError.commandFailed("Unexpected Android directory listing. Try refreshing or reconnecting.")
        }
        var entries: [Record] = []
        var i = 0
        while i < fields.count {
            defer { i += 4 }
            guard let name = String(data: fields[i], encoding: .utf8) else {
                throw NativeEngineError.commandFailed("Android directory contains an entry with an unsupported non-UTF-8 filename; incomplete listing rejected.")
            }
            let typ = String(decoding: fields[i + 1], as: UTF8.self)
            let isLink = fields[i + 2] == Data("1".utf8)
            let metaParts = String(decoding: fields[i + 3], as: UTF8.self).split(separator: " ")
            let size = metaParts.count >= 1 ? Int64(metaParts[0]) : nil
            let modified = metaParts.count >= 2 ? Int64(metaParts[1]) : nil
            let isDir = (typ == "d")
            entries.append([
                "name": name,
                "directory": isDir,
                "size": (isDir || size == nil) ? NSNull() : NSNumber(value: size!),
                "modified": modified == nil ? NSNull() : NSNumber(value: modified!),
                "link": isLink,
                "special": typ == "x"
            ])
        }
        return entries
    }

    // MARK: - Metadata & identity

    static func getInfo(side: String, serial: String? = nil, transportID: String? = nil, path: String) throws -> Record? {
        let name = (path as NSString).lastPathComponent
        if side == "local" {
            var st = stat()
            if lstat(path, &st) != 0 {
                if errno == ENOENT { return nil }
                throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
            }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            let isLink = (st.st_mode & S_IFMT) == S_IFLNK
            let isReg = (st.st_mode & S_IFMT) == S_IFREG
            let mtimeNS = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
            let devString = NativeFaultHooks.simulatedDeviceID?(path) ?? String(st.st_dev)
            return [
                "name": name,
                "path": path,
                "directory": isDir,
                "link": isLink,
                "special": !(isDir || isLink || isReg),
                "size": isDir ? NSNull() : NSNumber(value: st.st_size),
                "modified": NSNumber(value: st.st_mtimespec.tv_sec),
                "identity": [devString, String(st.st_ino), NSNumber(value: st.st_size), NSNumber(value: mtimeNS)],
                "mode": String(st.st_mode & 0o7777, radix: 8)
            ]
        }
        guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
        do {
            return try ADBSyncClient.metadata(serial: serial, path: path, follow: false, transportID: transportID)?.asRecord()
        } catch ADBSyncError.remoteMetadata(let msg) {
            throw NativeEngineError.commandFailed(msg)
        } catch {
            // Fall through to shell stat
        }
        let q = shellQuote(path)
        let script = """
        p=\(q)
        if [ ! -e "$p" ] && [ ! -L "$p" ]; then exit 0; fi
        kind=x
        [ -d "$p" ] && kind=d
        [ -f "$p" ] && kind=f
        [ -L "$p" ] && kind=l
        meta=$(stat -c '%s %Y %d %i %a' -- "$p") || exit 1
        printf '%s %s' "$kind" "$meta"
        """
        let raw = try adbShell(serial: serial, transportID: transportID, command: script).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return nil }
        let parts = raw.split(separator: " ").map(String.init)
        guard parts.count == 6, let size = Int64(parts[1]), let modified = Int64(parts[2]) else {
            throw NativeEngineError.commandFailed("Could not read Android metadata for \(path)")
        }
        let isDir = parts[0] == "d"
        return [
            "name": name,
            "path": path,
            "directory": isDir,
            "link": parts[0] == "l",
            "special": parts[0] == "x",
            "size": isDir ? NSNull() : NSNumber(value: size),
            "modified": NSNumber(value: modified),
            "identity": [parts[3], parts[4], NSNumber(value: size), NSNumber(value: modified)],
            "mode": parts[5]
        ]
    }

    static func sameIdentity(_ a: Record?, _ b: Record?) -> Bool {
        guard let a = a, let b = b,
              let idA = a["identity"] as? [Any], let idB = b["identity"] as? [Any],
              idA.count == idB.count,
              a.flag("link") == b.flag("link"),
              a.flag("directory") == b.flag("directory") else { return false }
        for (x, y) in zip(idA, idB) {
            if String(describing: x) != String(describing: y) { return false }
        }
        return true
    }

    static func sameObject(_ a: Record?, _ b: Record?) -> Bool {
        guard let a = a, let b = b,
              let idA = a["identity"] as? [Any], let idB = b["identity"] as? [Any],
              idA.count >= 2, idB.count >= 2 else { return false }
        return String(describing: idA[0]) == String(describing: idB[0])
            && String(describing: idA[1]) == String(describing: idB[1])
    }

    static func canonicalPath(side: String, serial: String? = nil, transportID: String? = nil, path: String) throws -> String {
        if side == "local" {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
        // Strip ONLY the single protocol trailing LF (or CRLF), preserving real trailing spaces and newlines (REM-08).
        var raw = try adbShellData(serial: serial, transportID: transportID, command: "realpath -- \(shellQuote(path))")
        if raw.last == 0x0A {
            raw.removeLast()
            if raw.last == 0x0D { raw.removeLast() }
        }
        guard let out = String(data: raw, encoding: .utf8), out.hasPrefix("/") else {
            throw NativeEngineError.commandFailed("Unable to resolve Android path safely.")
        }
        return out
    }

    /// Returns whether the target directory's filesystem is case-insensitive (folds ASCII/Unicode case).
    static func isCaseInsensitiveDestination(side: String, path: String) -> Bool {
        if side == "local" {
            let url = URL(fileURLWithPath: path)
            if let values = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
               let sensitive = values.volumeSupportsCaseSensitiveNames {
                return !sensitive
            }
            return true // Conservative default on macOS APFS/HFS+
        }
        // Android shared storage (/sdcard, /storage/*) uses case-insensitive FUSE/sdcardfs.
        return path == "/sdcard" || path.hasPrefix("/sdcard/") || path.hasPrefix("/storage/")
    }

    static func androidBootID(serial: String, transportID: String? = nil, adbPath: String? = nil) -> String? {
        guard let raw = try? adbShell(serial: serial, transportID: transportID, command: "cat /proc/sys/kernel/random/boot_id", adbPath: adbPath, timeout: 10) else {
            return nil
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil ? value : nil
    }

    /// Queries authoritative free bytes on the actual destination mount (REM-22). Returns nil when capacity is unavailable.
    static func availableDestinationBytes(side: String, serial: String? = nil, transportID: String? = nil, path: String) -> UInt64? {
        if let hook = NativeFaultHooks.simulatedFreeBytes {
            let candidates = (side == "local")
                ? [path, URL(fileURLWithPath: path).standardizedFileURL.path, URL(fileURLWithPath: path).resolvingSymlinksInPath().path]
                : [path]
            for c in candidates {
                let sim = hook(side, c)
                if sim.known { return sim.free }
            }
        }
        if side == "local" {
            var fs = statfs()
            guard statfs(path, &fs) == 0 else { return nil }
            let avail = UInt64(fs.f_bavail)
            let bsize = UInt64(fs.f_bsize)
            let (prod, overflow) = avail.multipliedReportingOverflow(by: bsize)
            return overflow ? UInt64.max : prod
        } else {
            guard let serial = serial, !serial.isEmpty else { return nil }
            guard let raw = try? adbShell(serial: serial, transportID: transportID, command: "df -k -- \(shellQuote(path)) 2>/dev/null || df -k \(shellQuote(path))", timeout: 10) else {
                return nil
            }
            return parseDiskCapacity(raw).free
        }
    }

    static func checkJournalSpace(minBytes: UInt64 = 256 * 1024) throws {
        let dirPath = configDir.path
        if let free = availableDestinationBytes(side: "local", path: dirPath), free < minBytes {
            throw NativeEngineError.persistenceFailed("Insufficient free space on the Mac configuration volume to persist transfer journals.")
        }
    }

    // MARK: - Volumes & capacity

    static func parseDiskCapacity(_ raw: String) -> (total: UInt64?, used: UInt64?, free: UInt64?) {
        let lines = raw.split(whereSeparator: \.isNewline)
        guard lines.count >= 2 else { return (nil, nil, nil) }
        let line = String(lines.last!) + " "
        guard let range = line.range(of: #"\s(\d+)\s+(\d+)\s+(\d+)\s+\d+%\s"#, options: .regularExpression) else {
            return (nil, nil, nil)
        }
        let nums = line[range].split(whereSeparator: \.isWhitespace).compactMap { UInt64($0) }
        guard nums.count >= 3 else { return (nil, nil, nil) }
        return (nums[0] * 1024, nums[1] * 1024, nums[2] * 1024)
    }

    static func listVolumes(serial: String, transportID: String? = nil, adbPath: String? = nil) throws -> [Record] {
        let key = "\(serial)|\(transportID ?? "")"
        volumeLock.lock()
        if let cached = volumeCache[key], Date().timeIntervalSince(cached.date) < 25 {
            volumeLock.unlock()
            return cached.volumes
        }
        volumeLock.unlock()

        let script = """
        for p in /sdcard /storage/*; do
            case "$p" in /storage/emulated|/storage/self|'/storage/*') continue;; esac
            [ -d "$p" ] || continue
            resolved=$(realpath "$p" 2>/dev/null) || resolved="$p"
            accessible=no
            capacity=""
            if [ -r "$p" ] && [ -x "$p" ]; then
                accessible=yes
                capacity=$(df -k "$p" 2>/dev/null) || capacity=""
            fi
            printf '%s\\0%s\\0%s\\0%s\\0' "$p" "$resolved" "$accessible" "$capacity"
        done
        """
        let raw = try adbShellData(serial: serial, transportID: transportID, command: script, adbPath: adbPath, timeout: 30)
        var fields = raw.split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
        if fields.last?.isEmpty == true { fields.removeLast() }
        guard fields.count % 4 == 0 else {
            throw NativeEngineError.commandFailed("Unexpected Android storage information.")
        }
        var volumes: [Record] = []
        var seen = Set<String>()
        var i = 0
        while i < fields.count {
            defer { i += 4 }
            let path = String(decoding: fields[i], as: UTF8.self)
            let canonical = String(decoding: fields[i + 1], as: UTF8.self)
            if seen.contains(canonical) { continue }
            seen.insert(canonical)
            let accessible = fields[i + 2] == Data("yes".utf8)
            let capText = String(decoding: fields[i + 3], as: UTF8.self)
            let cap = parseDiskCapacity(capText)
            volumes.append([
                "path": path,
                "canonical": canonical,
                "name": path == "/sdcard" ? "Internal storage" : (path as NSString).lastPathComponent,
                "accessible": accessible,
                "total": cap.total.map { NSNumber(value: $0) } ?? NSNull(),
                "used": cap.used.map { NSNumber(value: $0) } ?? NSNull(),
                "free": cap.free.map { NSNumber(value: $0) } ?? NSNull()
            ])
        }
        volumeLock.lock()
        if volumeCache.count >= 16 { volumeCache.removeAll() }
        volumeCache[key] = (Date(), volumes)
        volumeLock.unlock()
        return volumes
    }

    // MARK: - Safe mutations & mount protection (REM-07)

    static func localMountRoot(for path: String) -> String? {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let canon = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if let sim = NativeFaultHooks.simulatedMountRoot?(path)
            ?? NativeFaultHooks.simulatedMountRoot?(std)
            ?? NativeFaultHooks.simulatedMountRoot?(canon) {
            return sim
        }
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafePointer(to: &fs.f_mntonname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    static func isLocalMountPoint(_ path: String, isLink: Bool) -> Bool {
        guard !isLink else { return false }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let canon = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if std == "/" || canon == "/" { return true }
        // Individual mounted disks under /Volumes/<name> (or /private/Volumes/<name>)
        for candidate in [std, canon] {
            if candidate.hasPrefix("/Volumes/") || candidate.hasPrefix("/private/Volumes/") {
                let comps = candidate.split(separator: "/")
                if (candidate.hasPrefix("/Volumes/") && comps.count == 2)
                    || (candidate.hasPrefix("/private/Volumes/") && comps.count == 3) {
                    return true
                }
            }
        }
        if let mount = localMountRoot(for: path) {
            let mountCanon = URL(fileURLWithPath: mount).resolvingSymlinksInPath().path
            if mount == path || mount == std || mount == canon || mountCanon == canon {
                return true
            }
        }
        let parent = (canon as NSString).deletingLastPathComponent
        var st = stat()
        var pst = stat()
        if lstat(canon, &st) == 0 && lstat(parent, &pst) == 0 {
            let devSelf = NativeFaultHooks.simulatedDeviceID?(canon) ?? NativeFaultHooks.simulatedDeviceID?(std) ?? String(st.st_dev)
            let devParent = NativeFaultHooks.simulatedDeviceID?(parent) ?? String(pst.st_dev)
            if devSelf != devParent || st.st_ino == pst.st_ino {
                return true
            }
        }
        return false
    }

    static func protectDelete(side: String, serial: String? = nil, transportID: String? = nil, path: String) throws -> Record {
        let cleanPath = try normalizePath(side: side, path: path)
        guard let info = try getInfo(side: side, serial: serial, transportID: transportID, path: cleanPath) else {
            throw NativeEngineError.commandFailed("Item no longer exists.")
        }
        if side == "local" {
            let fixed: Set<String> = [
                "/", "/System", "/Library", "/Applications", "/Users", "/Volumes", home,
                URL(fileURLWithPath: home).resolvingSymlinksInPath().path,
                "/bin", "/sbin", "/usr", "/private", "/etc", "/private/etc",
                "/dev", "/opt", "/var", "/private/var", "/tmp", "/private/tmp"
            ]
            let resolved = info.flag("link") ? cleanPath : URL(fileURLWithPath: cleanPath).resolvingSymlinksInPath().path
            if fixed.contains(cleanPath) || fixed.contains(resolved) {
                throw NativeEngineError.commandFailed("Protected system or volume root.")
            }
            if isLocalMountPoint(cleanPath, isLink: info.flag("link")) {
                throw NativeEngineError.commandFailed("Protected mounted volume root.")
            }
            // Reject symlinks whose target is a protected system/mount root? Note: deleting a user symlink itself
            // does not delete its target, EXCEPT if someone passes an alias path like /tmp or /etc or /var which is in `fixed` above.
        } else {
            let fixed: Set<String> = [
                "/", "/sdcard", "/storage", "/storage/emulated", "/storage/emulated/0",
                "/storage/self", "/storage/self/primary", "/mnt", "/mnt/sdcard",
                "/data", "/system", "/vendor", "/proc", "/dev", "/sys"
            ]
            let resolved = info.flag("link") ? cleanPath : ((try? canonicalPath(side: "remote", serial: serial, transportID: transportID, path: cleanPath)) ?? cleanPath)
            for candidate in [cleanPath, resolved] {
                let slashCount = candidate.filter { $0 == "/" }.count
                if fixed.contains(candidate)
                    || (candidate.hasPrefix("/storage/") && slashCount == 2)
                    || (candidate.hasPrefix("/mnt/") && slashCount == 2) {
                    throw NativeEngineError.commandFailed("Protected Android storage or system root.")
                }
            }
            // Also compare device ID against parent to catch mounted remote volumes at nonstandard paths.
            if !info.flag("link"), info.flag("directory"),
               let id = info["identity"] as? [Any], !id.isEmpty {
                let parent = (resolved as NSString).deletingLastPathComponent
                if let pInfo = try? getInfo(side: "remote", serial: serial, transportID: transportID, path: parent),
                   let pID = pInfo["identity"] as? [Any], !pID.isEmpty,
                   String(describing: id[0]) != String(describing: pID[0]) {
                    throw NativeEngineError.commandFailed("Protected Android mounted volume root.")
                }
            }
        }
        return info
    }

    static func makeDirectory(side: String, base: String, name: String, serial: String? = nil, transportID: String? = nil, adbPath: String? = nil, privateMode: Bool = false, expectedServerGeneration: String? = nil) throws {
        let cleanBase = try normalizePath(side: side, path: base)
        let cleanName = try validateItemName(name)
        let target = joinedPath(cleanBase, cleanName)
        if side == "local" {
            let attrs: [FileAttributeKey: Any]? = privateMode ? [.posixPermissions: 0o700] : nil
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false, attributes: attrs)
            if privateMode { _ = chmod(target, 0o700) }
        } else {
            guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
            _ = try adbShell(serial: serial, transportID: transportID, command: "mkdir -- \(shellQuote(target))", adbPath: adbPath, expectedServerGeneration: expectedServerGeneration)
        }
    }

    /// Determines whether two paths on the same side reside on the same filesystem/volume (REM-35).
    static func sameVolume(side: String, serial: String? = nil, transportID: String? = nil,
                           pathA: String, pathB: String, infoA: Record? = nil) -> Bool {
        func simulatedDev(_ p: String) -> String? {
            guard let hook = NativeFaultHooks.simulatedDeviceID else { return nil }
            if let v = hook(p) { return v }
            let std = URL(fileURLWithPath: p).standardizedFileURL.path
            if let v = hook(std) { return v }
            let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            return hook(real)
        }
        if let simA = simulatedDev(pathA), let simB = simulatedDev(pathB) {
            return simA == simB
        }
        if side == "local" {
            var stA = stat()
            var stB = stat()
            guard lstat(pathA, &stA) == 0, lstat(pathB, &stB) == 0 else { return false }
            return stA.st_dev == stB.st_dev
        } else {
            guard let a = infoA ?? (try? getInfo(side: "remote", serial: serial, transportID: transportID, path: pathA)),
                  let b = try? getInfo(side: "remote", serial: serial, transportID: transportID, path: pathB),
                  let idA = a["identity"] as? [Any], !idA.isEmpty,
                  let idB = b["identity"] as? [Any], !idB.isEmpty else {
                return false
            }
            return String(describing: idA[0]) == String(describing: idB[0])
        }
    }

    static func safeRename(side: String, serial: String? = nil, transportID: String? = nil, src: String, dst: String,
                           expectedSrcInfo: Record? = nil, expectedServerGeneration: String? = nil) throws {
        if src == dst { return }
        try NativeFaultHooks.beforeSafeRename?(side, src, dst)
        if side == "local" {
            if let expectedSrcInfo = expectedSrcInfo, !sameIdentity(expectedSrcInfo, try getInfo(side: side, path: src)) {
                throw NativeEngineError.conflict("Source changed before rename.")
            }
            let rc = renamex_np(src, dst, UInt32(RENAME_EXCL))
            if rc != 0 {
                let err = errno
                if err == EEXIST { throw NativeEngineError.conflict("Destination already exists.") }
                throw NativeEngineError.commandFailed(String(cString: strerror(err)))
            }
        } else {
            guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
            let a = shellQuote(src)
            let b = shellQuote(dst)
            // Require the native no-target-directory mode. Plain mv -n can move into a concurrently created directory.
            // Prevent unintended destination overwrites and verify source/destination identity continuity.
            var expCheck = ""
            if let exp = expectedSrcInfo, let expID = exp["identity"] as? [Any], expID.count >= 2 {
                let expectedDevIno = shellQuote("\(expID[0]):\(expID[1])")
                expCheck = "if [ \"$src_id\" != \(expectedDevIno) ]; then echo \"__DB_SRC_CHANGED__\" >&2; exit 43; fi; "
            }
            let script = """
            a=\(a); b=\(b); \
            src_id=$(stat -c '%d:%i' -- "$a" 2>/dev/null) || { echo "Source unavailable." >&2; exit 1; }; \
            \(expCheck)\
            if [ -e "$b" ] || [ -L "$b" ]; then echo "__DB_DST_EXISTS__" >&2; exit 17; fi; \
            mv -nT -- "$a" "$b" || { if [ -e "$b" ] || [ -L "$b" ]; then echo "__DB_DST_EXISTS__" >&2; exit 17; fi; echo "Safe native rename requires mv -nT support." >&2; exit 1; }; \
            if [ -e "$a" ] || [ -L "$a" ]; then echo "__DB_DST_EXISTS__" >&2; exit 17; fi; \
            dst_id=$(stat -c '%d:%i' -- "$b" 2>/dev/null) || { echo "Destination verification failed after rename." >&2; exit 1; }; \
            if [ "$dst_id" != "$src_id" ]; then echo "__DB_SRC_CHANGED__" >&2; exit 43; fi
            """
            do {
                _ = try adbShell(serial: serial, transportID: transportID, command: script, expectedServerGeneration: expectedServerGeneration)
            } catch NativeEngineError.commandFailed(let msg) {
                if msg.contains("__DB_DST_EXISTS__") || msg.localizedCaseInsensitiveContains("Destination already exists") {
                    throw NativeEngineError.conflict("Destination already exists.")
                }
                if msg.contains("__DB_SRC_CHANGED__") {
                    throw NativeEngineError.storageChanged("Remote source identity changed at mutation boundary (\(src)).")
                }
                throw NativeEngineError.commandFailed(msg)
            }
        }
        try NativeFaultHooks.afterSafeRename?(side, src, dst)
    }

    static var renameRecoveryDir: URL { configDir.appendingPathComponent("rename-recovery", isDirectory: true) }

    private static func writeRenameRecovery(_ id: String, record: Record) throws -> URL {
        let dir = renameRecoveryDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent("\(id).json")
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        let tmp = dir.appendingPathComponent(".\(id).tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not persist rename recovery mapping: \(String(cString: strerror(errno)))")
        }
        var committed = false
        defer {
            close(fd)
            if !committed { _ = unlink(tmp.path) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NativeEngineError.persistenceFailed("Could not write rename recovery mapping: \(String(cString: strerror(errno)))")
                }
                written += n
            }
        }
        if fsync(fd) != 0 {
            throw NativeEngineError.persistenceFailed("Could not sync rename recovery mapping: \(String(cString: strerror(errno)))")
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            throw NativeEngineError.persistenceFailed("Could not publish rename recovery mapping: \(String(cString: strerror(errno)))")
        }
        committed = true
        try flushPath(side: "local", path: dir.path)
        return url
    }

    private static func isDistinctDirectoryEntry(side: String, base: String, exactName: String, serial: String?, transportID: String?) throws -> Bool {
        if side == "local" {
            let names = try FileManager.default.contentsOfDirectory(atPath: base)
            return names.contains(exactName)
        } else {
            guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
            let entries = try listRemote(serial: serial, path: base, transportID: transportID)
            return entries.contains { $0.text("name") == exactName }
        }
    }

    static func renameItem(side: String, base: String, oldName: String, newName: String, serial: String? = nil, transportID: String? = nil, adbPath: String? = nil, expectedServerGeneration: String? = nil, expectedSourceInfo: Record? = nil) throws {
        let cleanBase = try normalizePath(side: side, path: base)
        let cleanOld = try validateItemName(oldName)
        let cleanNew = try validateItemName(newName)
        let src = joinedPath(cleanBase, cleanOld)
        let dst = joinedPath(cleanBase, cleanNew)
        if src == dst { return }

        let serverGeneration = side == "remote" ? try pinADBContext(adbPath: adbPath).serverGeneration : nil
        if let expectedServerGeneration = expectedServerGeneration, serverGeneration != expectedServerGeneration {
            throw NativeEngineError.storageChanged("ADB server generation changed before rename.")
        }
        // Guard against renaming protected system or mount roots.
        let srcInfo = try protectDelete(side: side, serial: serial, transportID: transportID, path: src)
        if var expectedSourceInfo = expectedSourceInfo {
            // Listings display the target type of a symlink; rename acts on the link itself.
            if expectedSourceInfo.flag("link") && srcInfo.flag("link") { expectedSourceInfo["directory"] = srcInfo.flag("directory") }
            guard sameIdentity(expectedSourceInfo, srcInfo) else {
                throw NativeEngineError.storageChanged("Source changed before rename. Refresh and try again.")
            }
        }

        let dstInfo = try getInfo(side: side, serial: serial, transportID: transportID, path: dst)
        if dstInfo == nil {
            try safeRename(side: side, serial: serial, transportID: transportID, src: src, dst: dst, expectedSrcInfo: srcInfo, expectedServerGeneration: serverGeneration)
            try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
            return
        }

        // Restrict two-step case-rename strictly to genuine case-only aliases on case-insensitive volumes:
        // reject same-inode hard links (different names or both exact names present in directory listing).
        let isCaseOnlyFold = (cleanOld != cleanNew) && (cleanOld.lowercased() == cleanNew.lowercased())
        guard isCaseOnlyFold, sameObject(srcInfo, dstInfo) else {
            throw NativeEngineError.conflict("A file or folder with that name already exists.")
        }
        if try isDistinctDirectoryEntry(side: side, base: cleanBase, exactName: cleanNew, serial: serial, transportID: transportID) {
            throw NativeEngineError.conflict("A file or folder with that name already exists.")
        }

        let recoveryID = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let stageName = ".droidbridge-rename-\(recoveryID.prefix(12))"
        let stage = joinedPath(cleanBase, stageName)
        let temp = joinedPath(stage, cleanOld)

        // Persist recovery mapping BEFORE mutating the filesystem (REM-06).
        var recoveryRecord: Record = [
            "id": recoveryID,
            "side": side,
            "base": cleanBase,
            "src": src,
            "dst": dst,
            "stage": stage,
            "temp": temp,
            "src_info": srcInfo,
            "status": "staging",
            "time": Date().timeIntervalSince1970
        ]
        let recoveryURL = try writeRenameRecovery(recoveryID, record: recoveryRecord)

        try makeDirectory(side: side, base: cleanBase, name: stageName, serial: serial, transportID: transportID, adbPath: adbPath, privateMode: true, expectedServerGeneration: serverGeneration)
        try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)

        var stageRemoved = false
        defer {
            // ONLY attempt empty-only rmdir — NEVER recursive removeItem!
            if !stageRemoved {
                if (try? deleteItem(side: side, path: stage, directory: true, recursive: false, serial: serial, transportID: transportID, adbPath: adbPath, expectedServerGeneration: serverGeneration)) != nil {
                    _ = try? flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
                    _ = try? FileManager.default.removeItem(at: recoveryURL)
                    stageRemoved = true
                }
            }
        }

        try safeRename(side: side, serial: serial, transportID: transportID, src: src, dst: temp, expectedSrcInfo: srcInfo, expectedServerGeneration: serverGeneration)
        try flushPath(side: side, serial: serial, transportID: transportID, path: stage)
        try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)

        do {
            try safeRename(side: side, serial: serial, transportID: transportID, src: temp, dst: dst, expectedSrcInfo: srcInfo, expectedServerGeneration: serverGeneration)
            try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
            // Stage must now be verified empty before removal.
            try deleteItem(side: side, path: stage, directory: true, recursive: false, serial: serial, transportID: transportID, adbPath: adbPath, expectedServerGeneration: serverGeneration)
            try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
            stageRemoved = true
            try? FileManager.default.removeItem(at: recoveryURL)
        } catch let publishError {
            // Attempt exclusive restoration back to src.
            do {
                try NativeFaultHooks.beforeRollbackRename?(side, temp, src)
                try safeRename(side: side, serial: serial, transportID: transportID, src: temp, dst: src, expectedSrcInfo: srcInfo, expectedServerGeneration: serverGeneration)
                try flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
                // Remove empty stage only; keep recovery record if stage isn't empty.
                if (try? deleteItem(side: side, path: stage, directory: true, recursive: false, serial: serial, transportID: transportID, adbPath: adbPath, expectedServerGeneration: serverGeneration)) != nil {
                    _ = try? flushPath(side: side, serial: serial, transportID: transportID, path: cleanBase)
                    stageRemoved = true
                    try? FileManager.default.removeItem(at: recoveryURL)
                }
            } catch let rollbackError {
                // Retain stranded item and persist recovery mapping for user review.
                recoveryRecord["status"] = "stranded"
                recoveryRecord["publish_error"] = publishError.localizedDescription
                recoveryRecord["rollback_error"] = rollbackError.localizedDescription
                _ = try? writeRenameRecovery(recoveryID, record: recoveryRecord)
                stageRemoved = true // Prevent defer from touching non-empty stage
                throw NativeEngineError.storageChanged(
                    "Case rename failed (\(publishError.localizedDescription)) and restoration failed (\(rollbackError.localizedDescription)). Original item is preserved intact at \(temp)."
                )
            }
            throw publishError
        }
    }

    /// Safely deletes a local directory tree bottom-up using FD-anchored `openat`/`fstatat`/`unlinkat`
    /// without following symlinks, crossing nested mount boundaries, or permitting mid-delete parent substitution (REM-07 / V-02).
    static func deleteLocalTreeSafely(root: String) throws {
        var rootSt = stat()
        guard lstat(root, &rootSt) == 0 else {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
        let isRootDir = (rootSt.st_mode & S_IFMT) == S_IFDIR
        if !isRootDir {
            if unlink(root) != 0 {
                throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
            }
            return
        }

        let rootDevID = NativeFaultHooks.simulatedDeviceID?(root) ?? String(rootSt.st_dev)
        let rootRealDev = rootSt.st_dev
        let rootMount = localMountRoot(for: root)

        struct ScannedLeaf {
            let name: String
            let dev: dev_t
            let ino: ino_t
        }
        final class ScannedDir {
            let name: String
            let fullPath: String
            let dev: dev_t
            let ino: ino_t
            var leaves: [ScannedLeaf] = []
            var subdirs: [ScannedDir] = []
            init(name: String, fullPath: String, dev: dev_t, ino: ino_t) {
                self.name = name; self.fullPath = fullPath; self.dev = dev; self.ino = ino
            }
        }

        func readDirNames(fd: Int32) throws -> [String] {
            let dupFD = dup(fd)
            guard dupFD >= 0 else {
                throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
            }
            guard let dirStream = fdopendir(dupFD) else {
                let err = errno
                close(dupFD)
                throw NativeEngineError.commandFailed(String(cString: strerror(err)))
            }
            defer { closedir(dirStream) }
            var names: [String] = []
            while let ent = readdir(dirStream) {
                let name = withUnsafePointer(to: &ent.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                names.append(name)
            }
            return names
        }

        // Pass 1: FD-anchored pre-scan verifying mount boundaries and capturing exact (dev, ino) of every node before mutating anything.
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
        var openedRootSt = stat()
        guard fstat(rootFD, &openedRootSt) == 0,
              openedRootSt.st_dev == rootSt.st_dev,
              openedRootSt.st_ino == rootSt.st_ino else {
            close(rootFD)
            throw NativeEngineError.storageChanged("Target directory changed before deletion scan at \(root).")
        }

        let rootNode = ScannedDir(name: (root as NSString).lastPathComponent, fullPath: root, dev: openedRootSt.st_dev, ino: openedRootSt.st_ino)
        func scan(dirFD: Int32, node: ScannedDir) throws {
            let names = try readDirNames(fd: dirFD)
            for name in names {
                let childPath = joinedPath(node.fullPath, name)
                var st = stat()
                guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                }
                let kind = st.st_mode & S_IFMT
                if kind == S_IFDIR {
                    let childDevID = NativeFaultHooks.simulatedDeviceID?(childPath) ?? String(st.st_dev)
                    let childMount = localMountRoot(for: childPath)
                    if st.st_dev != rootRealDev || childDevID != rootDevID
                        || (rootMount != nil && childMount != nil && childMount != rootMount)
                        || isLocalMountPoint(childPath, isLink: false) {
                        throw NativeEngineError.storageChanged("Nested mount boundary detected at \(childPath). Deletion aborted to protect mounted storage.")
                    }
                    let subFD = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    guard subFD >= 0 else {
                        throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                    }
                    var subSt = stat()
                    guard fstat(subFD, &subSt) == 0, subSt.st_dev == rootRealDev, subSt.st_ino == st.st_ino else {
                        close(subFD)
                        throw NativeEngineError.storageChanged("Subdirectory changed or crossed mount boundary during scan at \(childPath).")
                    }
                    let subNode = ScannedDir(name: name, fullPath: childPath, dev: subSt.st_dev, ino: subSt.st_ino)
                    do {
                        try scan(dirFD: subFD, node: subNode)
                    } catch {
                        close(subFD)
                        throw error
                    }
                    close(subFD)
                    node.subdirs.append(subNode)
                } else {
                    node.leaves.append(ScannedLeaf(name: name, dev: st.st_dev, ino: st.st_ino))
                }
            }
        }
        do {
            try scan(dirFD: rootFD, node: rootNode)
        } catch {
            close(rootFD)
            throw error
        }

        // Pass 2: FD-anchored bottom-up unlink verifying every directory & leaf identity via `fstat`/`fstatat` on the pinned FD!
        func deleteTree(dirFD: Int32, node: ScannedDir) throws {
            for sub in node.subdirs {
                let subFD = openat(dirFD, sub.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard subFD >= 0 else {
                    if errno == ENOENT { continue }
                    throw NativeEngineError.storageChanged("Subdirectory '\(sub.fullPath)' could not be opened safely for deletion (\(String(cString: strerror(errno)))).")
                }
                var subSt = stat()
                guard fstat(subFD, &subSt) == 0, subSt.st_dev == sub.dev, subSt.st_ino == sub.ino, subSt.st_dev == rootRealDev else {
                    close(subFD)
                    throw NativeEngineError.storageChanged("Subdirectory '\(sub.fullPath)' changed or was substituted during deletion. Aborted.")
                }
                do {
                    try deleteTree(dirFD: subFD, node: sub)
                } catch {
                    close(subFD)
                    throw error
                }
                close(subFD)
                if unlinkat(dirFD, sub.name, AT_REMOVEDIR) != 0 {
                    throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                }
            }
            for leaf in node.leaves {
                var st = stat()
                guard fstatat(dirFD, leaf.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                }
                guard (st.st_mode & S_IFMT) != S_IFDIR, st.st_dev == leaf.dev, st.st_ino == leaf.ino else {
                    throw NativeEngineError.storageChanged("Item '\(joinedPath(node.fullPath, leaf.name))' changed or was replaced during deletion. Aborted.")
                }
                if unlinkat(dirFD, leaf.name, 0) != 0 {
                    throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                }
            }
        }
        do {
            try deleteTree(dirFD: rootFD, node: rootNode)
        } catch {
            close(rootFD)
            throw error
        }
        close(rootFD)

        // Finally remove the verified root directory itself via parent FD so root cannot be swapped to an unrelated dir!
        let parentPath = (root as NSString).deletingLastPathComponent
        let rootName = (root as NSString).lastPathComponent
        let parentFD = open(parentPath, O_RDONLY | O_DIRECTORY)
        guard parentFD >= 0 else {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
        defer { close(parentFD) }
        var finalSt = stat()
        guard fstatat(parentFD, rootName, &finalSt, AT_SYMLINK_NOFOLLOW) == 0,
              (finalSt.st_mode & S_IFMT) == S_IFDIR,
              finalSt.st_dev == rootNode.dev,
              finalSt.st_ino == rootNode.ino else {
            throw NativeEngineError.storageChanged("Target directory '\(root)' was replaced before final removal. Aborted.")
        }
        if unlinkat(parentFD, rootName, AT_REMOVEDIR) != 0 {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
    }

    /// FD-anchored verified unlink of a single regular file inside a verified directory (REM-09/11 / V-07 / F-05).
    /// Fails closed unless BOTH the parent staging directory identity AND the leaf identity match immediately prior to unlink.
    static func unlinkVerifiedLocalLeaf(parentDir: String, expectedParentInfo: Record, leafName: String, expectedLeafInfo: Record) throws {
        guard let expID = expectedParentInfo["identity"] as? [Any], expID.count >= 2 else {
            throw NativeEngineError.storageChanged("Missing verified parent staging directory identity for '\(parentDir)'; unlink aborted.")
        }
        let dirFD = open(parentDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            throw NativeEngineError.storageChanged("Could not open verified parent directory '\(parentDir)': \(String(cString: strerror(errno)))")
        }
        defer { close(dirFD) }
        var dirSt = stat()
        guard fstat(dirFD, &dirSt) == 0 else {
            throw NativeEngineError.storageChanged("Could not stat verified parent directory '\(parentDir)'.")
        }
        let liveDev = NativeFaultHooks.simulatedDeviceID?(parentDir) ?? String(dirSt.st_dev)
        guard liveDev == String(describing: expID[0]) && String(dirSt.st_ino) == String(describing: expID[1]) else {
            throw NativeEngineError.storageChanged("Parent staging directory identity changed at '\(parentDir)'; unlink aborted.")
        }
        var leafSt = stat()
        guard fstatat(dirFD, leafName, &leafSt, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NativeEngineError.storageChanged("Verified leaf '\(leafName)' disappeared before unlink.")
        }
        guard (leafSt.st_mode & S_IFMT) == S_IFREG else {
            throw NativeEngineError.storageChanged("Verified leaf '\(leafName)' is no longer a regular file; unlink aborted.")
        }
        let leafPath = joinedPath(parentDir, leafName)
        let leafDev = NativeFaultHooks.simulatedDeviceID?(leafPath) ?? String(leafSt.st_dev)
        let leafMtimeNS = Int64(leafSt.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(leafSt.st_mtimespec.tv_nsec)
        let liveLeafRecord: Record = [
            "directory": false,
            "link": false,
            "special": false,
            "size": NSNumber(value: leafSt.st_size),
            "modified": NSNumber(value: leafSt.st_mtimespec.tv_sec),
            "identity": [leafDev, String(leafSt.st_ino), NSNumber(value: leafSt.st_size), NSNumber(value: leafMtimeNS)]
        ]
        guard sameIdentity(expectedLeafInfo, liveLeafRecord) else {
            throw NativeEngineError.storageChanged("Verified leaf '\(leafName)' changed immediately before unlink; retained for review.")
        }
        if unlinkat(dirFD, leafName, 0) != 0 {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
        if fsync(dirFD) != 0 {
            throw NativeEngineError.persistenceFailed("Could not flush parent directory after unlink: \(String(cString: strerror(errno)))")
        }
    }

    /// FD-anchored verified removal of an empty local directory (F-05 / V-07).
    /// Pins parent FD, checks exact `(dev, ino)` via `fstatat`, removes via `unlinkat(..., AT_REMOVEDIR)`, and flushes parent FD.
    static func rmdirVerifiedLocalDir(parentDir: String, dirName: String, expectedDirInfo: Record?) throws {
        guard let exp = expectedDirInfo, let expID = exp["identity"] as? [Any], expID.count >= 2 else {
            throw NativeEngineError.storageChanged("Missing verified directory identity for '\(joinedPath(parentDir, dirName))'; removal refused.")
        }
        let parentFD = open(parentDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard parentFD >= 0 else {
            throw NativeEngineError.storageChanged("Could not open parent directory '\(parentDir)' for verified rmdir: \(String(cString: strerror(errno)))")
        }
        defer { close(parentFD) }
        var st = stat()
        guard fstatat(parentFD, dirName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NativeEngineError.storageChanged("Verified directory '\(dirName)' disappeared before removal.")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeEngineError.storageChanged("Verified directory '\(dirName)' was replaced by a non-directory; removal refused.")
        }
        let fullPath = joinedPath(parentDir, dirName)
        let liveDev = NativeFaultHooks.simulatedDeviceID?(fullPath) ?? String(st.st_dev)
        guard liveDev == String(describing: expID[0]) && String(st.st_ino) == String(describing: expID[1]) else {
            throw NativeEngineError.storageChanged("Verified directory '\(dirName)' identity changed before removal; preserved for review.")
        }
        if unlinkat(parentFD, dirName, AT_REMOVEDIR) != 0 {
            throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
        }
        if fsync(parentFD) != 0 {
            throw NativeEngineError.persistenceFailed("Could not flush parent directory after verified rmdir: \(String(cString: strerror(errno)))")
        }
    }

    /// FD-anchored exclusive local rollback of a retired leaf back to its original parent directory via `renameatx_np(..., RENAME_EXCL)` (F-05 / V-07).
    static func restoreVerifiedLocalLeaf(stageDir: String, expectedStageInfo: Record?, leafName: String,
                                         dstParentDir: String, dstName: String) throws {
        let stageFD = open(stageDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard stageFD >= 0 else {
            throw NativeEngineError.storageChanged("Could not open local retirement stage '\(stageDir)' for restoration.")
        }
        defer { close(stageFD) }
        if let expStage = expectedStageInfo, let expID = expStage["identity"] as? [Any], expID.count >= 2 {
            var stageSt = stat()
            guard fstat(stageFD, &stageSt) == 0 else {
                throw NativeEngineError.storageChanged("Could not stat local retirement stage '\(stageDir)'.")
            }
            let liveDev = NativeFaultHooks.simulatedDeviceID?(stageDir) ?? String(stageSt.st_dev)
            guard liveDev == String(describing: expID[0]) && String(stageSt.st_ino) == String(describing: expID[1]) else {
                throw NativeEngineError.storageChanged("Local retirement stage '\(stageDir)' identity changed; restoration aborted.")
            }
        }
        var leafSt = stat()
        guard fstatat(stageFD, leafName, &leafSt, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NativeEngineError.storageChanged("Retired entry '\(leafName)' is missing; restoration aborted.")
        }
        let dstParentFD = open(dstParentDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dstParentFD >= 0 else {
            throw NativeEngineError.storageChanged("Could not open original parent directory '\(dstParentDir)' for restoration.")
        }
        defer { close(dstParentFD) }
        let rc = renameatx_np(stageFD, leafName, dstParentFD, dstName, UInt32(RENAME_EXCL))
        if rc != 0 {
            let err = errno
            if err == EEXIST { throw NativeEngineError.conflict("Original source path is occupied by another file.") }
            throw NativeEngineError.commandFailed(String(cString: strerror(err)))
        }
        if fsync(dstParentFD) != 0 {
            throw NativeEngineError.persistenceFailed("Could not flush parent directory after local restoration: \(String(cString: strerror(errno)))")
        }
        if fsync(stageFD) != 0 {
            throw NativeEngineError.persistenceFailed("Could not flush retirement stage after local restoration: \(String(cString: strerror(errno)))")
        }
    }

    /// Single-shell identity-bound remote leaf unlink + sync for move retirement (F-04 / V-07).
    /// Fails closed unless BOTH stage directory `(dev:ino)` AND leaf `(dev:ino:size:mtime)` match immediately prior to unlink.
    static func deleteVerifiedRemoteLeaf(stageDir: String, expectedStageInfo: Record?, leafName: String,
                                         expectedLeafInfo: Record, serial: String, transportID: String? = nil, adbPath: String? = nil, expectedServerGeneration: String? = nil) throws {
        guard let expStage = expectedStageInfo, let stageID = expStage["identity"] as? [Any], stageID.count >= 2 else {
            throw NativeEngineError.storageChanged("Missing verified remote retirement stage identity for '\(stageDir)'; retired source retained.")
        }
        guard let leafID = expectedLeafInfo["identity"] as? [Any], leafID.count >= 2 else {
            throw NativeEngineError.storageChanged("Missing verified remote leaf identity for '\(leafName)'; retired source retained.")
        }
        let expStageToken = "\(stageID[0]):\(stageID[1])"
        let expSize = (expectedLeafInfo["size"] as? NSNumber)?.int64Value ?? -1
        let expMod = (expectedLeafInfo["modified"] as? NSNumber)?.int64Value ?? -1
        let expLeafToken = "\(leafID[0]):\(leafID[1]):\(expSize):\(expMod)"
        let qs = shellQuote(stageDir)
        let qf = shellQuote(joinedPath(stageDir, leafName))
        let script = """
        s=\(qs); f=\(qf); \
        [ -d "$s" ] && [ ! -L "$s" ] || { echo "__DB_REMOTE_MISMATCH__: stage missing" >&2; exit 43; }; \
        sid=$(stat -c '%d:%i' -- "$s" 2>/dev/null) || { echo "__DB_REMOTE_MISMATCH__: stage stat failed" >&2; exit 43; }; \
        [ "$sid" = \(shellQuote(expStageToken)) ] || { echo "__DB_REMOTE_MISMATCH__: stage identity changed" >&2; exit 43; }; \
        [ -f "$f" ] && [ ! -L "$f" ] || { echo "__DB_REMOTE_MISMATCH__: leaf not regular file" >&2; exit 43; }; \
        fid=$(stat -c '%d:%i:%s:%Y' -- "$f" 2>/dev/null) || { echo "__DB_REMOTE_MISMATCH__: leaf stat failed" >&2; exit 43; }; \
        [ "$fid" = \(shellQuote(expLeafToken)) ] || { echo "__DB_REMOTE_MISMATCH__: leaf identity changed" >&2; exit 43; }; \
        rm -f -- "$f" || exit 1; \
        (sync -f "$s" 2>/dev/null || sync) || { echo "__DB_REMOTE_SYNC_FAILED__" >&2; exit 44; }
        """
        do {
            _ = try adbShell(serial: serial, transportID: transportID, command: script, adbPath: adbPath, timeout: 120, expectedServerGeneration: expectedServerGeneration)
        } catch NativeEngineError.commandFailed(let msg) {
            if msg.contains("__DB_REMOTE_MISMATCH__") {
                throw NativeEngineError.storageChanged("Remote retired object or stage identity changed before unlink; preserved for review (\(msg)).")
            }
            if msg.contains("__DB_REMOTE_SYNC_FAILED__") {
                throw NativeEngineError.persistenceFailed("Remote directory durability sync failed after retirement unlink.")
            }
            throw NativeEngineError.commandFailed(msg)
        }
    }

    /// Single-shell identity-bound empty remote directory removal (F-04 / V-07).
    static func rmdirVerifiedRemoteDir(dirPath: String, expectedDirInfo: Record?, serial: String, transportID: String? = nil, adbPath: String? = nil, expectedServerGeneration: String? = nil) throws {
        guard let exp = expectedDirInfo, let id = exp["identity"] as? [Any], id.count >= 2 else {
            throw NativeEngineError.storageChanged("Missing verified remote directory identity for '\(dirPath)'; removal refused.")
        }
        let expToken = "\(id[0]):\(id[1])"
        let qd = shellQuote(dirPath)
        let script = """
        d=\(qd); \
        [ -d "$d" ] && [ ! -L "$d" ] || { echo "__DB_REMOTE_MISMATCH__: dir missing" >&2; exit 43; }; \
        did=$(stat -c '%d:%i' -- "$d" 2>/dev/null) || { echo "__DB_REMOTE_MISMATCH__: dir stat failed" >&2; exit 43; }; \
        [ "$did" = \(shellQuote(expToken)) ] || { echo "__DB_REMOTE_MISMATCH__: dir identity changed" >&2; exit 43; }; \
        rmdir -- "$d"
        """
        do {
            _ = try adbShell(serial: serial, transportID: transportID, command: script, adbPath: adbPath, timeout: 30, expectedServerGeneration: expectedServerGeneration)
        } catch NativeEngineError.commandFailed(let msg) where msg.contains("__DB_REMOTE_MISMATCH__") {
            throw NativeEngineError.storageChanged("Remote directory identity changed before removal (\(dirPath)).")
        }
    }

    static func deleteItem(side: String, path: String, directory: Bool = true, recursive: Bool = true,
                           serial: String? = nil, transportID: String? = nil, adbPath: String? = nil,
                           expectedInfo: Record? = nil, expectedServerGeneration: String? = nil) throws {
        let cleanPath = try normalizePath(side: side, path: path)
        guard cleanPath != "/" else { throw NativeEngineError.invalidPath("Cannot delete root path.") }
        if side == "local" {
            if !directory {
                var st = stat()
                guard lstat(cleanPath, &st) == 0 else {
                    throw NativeEngineError.commandFailed(String(cString: strerror(errno)))
                }
                guard (st.st_mode & S_IFMT) != S_IFDIR else {
                    throw NativeEngineError.storageChanged("Refusing to remove directory via file-unlink path: \(cleanPath)")
                }
                if unlink(cleanPath) != 0 { throw NativeEngineError.commandFailed(String(cString: strerror(errno))) }
            } else if !recursive {
                if rmdir(cleanPath) != 0 { throw NativeEngineError.commandFailed(String(cString: strerror(errno))) }
            } else {
                try deleteLocalTreeSafely(root: cleanPath)
            }
        } else {
            guard let serial = serial, !serial.isEmpty else { throw NativeEngineError.adbMissing }
            let q = shellQuote(cleanPath)
            if directory && recursive {
                // F-04 / V-06: Guard remote recursive deletion against BOTH cross-device nested mounts AND same-device bind mounts
                // (via mountinfo/mounts + stat -c %d) and delete bottom-up with per-entry re-verification instead of blind `rm -rf`.
                var expRootCheck = ""
                if let exp = expectedInfo, let id = exp["identity"] as? [Any], id.count >= 2 {
                    let expToken = shellQuote("\(id[0]):\(id[1])")
                    expRootCheck = "[ \"$rdev:$rino\" = \(expToken) ] || { echo \"Target directory identity changed before deletion at $p\" >&2; exit 42; }; "
                }
                let guardedCmd = """
                p=\(q); \
                [ -d "$p" ] && [ ! -L "$p" ] || { echo "Target directory unavailable or substituted at $p" >&2; exit 42; }; \
                rdev=$(stat -c %d -- "$p") || exit 1; \
                rino=$(stat -c %i -- "$p") || exit 1; \
                \(expRootCheck)\
                rpath=$(realpath -- "$p" 2>/dev/null || printf '%s' "$p"); \
                check_mounts() { \
                  mf=""; \
                  if [ -n "${FAKE_ADB_MOUNTINFO_FILE:-}" ] && [ -r "$FAKE_ADB_MOUNTINFO_FILE" ]; then mf="$FAKE_ADB_MOUNTINFO_FILE"; \
                  elif [ -r /proc/self/mountinfo ]; then mf="/proc/self/mountinfo"; \
                  elif [ -r /proc/mounts ]; then mf="/proc/mounts"; fi; \
                  if [ -z "$mf" ]; then \
                    if [ "$(uname -s 2>/dev/null)" = "Linux" ] || [ -n "${FAKE_ADB_REQUIRE_MOUNTINFO:-}" ]; then \
                      echo "Mount table unavailable for safe recursive deletion" >&2; return 42; \
                    fi; \
                    return 0; \
                  fi; \
                  while IFS= read -r line; do \
                    mp=""; \
                    case "$mf" in \
                      *mountinfo*) mp=$(printf '%s' "$line" | awk '{print $5}') ;; \
                      *) mp=$(printf '%s' "$line" | awk '{print $2}') ;; \
                    esac; \
                    mp=$(printf '%s' "$mp" | sed 's/\\\\040/ /g; s/\\\\011/\t/g'); \
                    case "$mp" in \
                      "$rpath"|"$rpath"/*) echo "Nested mount boundary detected at $mp" >&2; return 42 ;; \
                    esac; \
                  done < "$mf"; \
                  return 0; \
                }; \
                check_mounts || exit 42; \
                find "$p" -type d -exec sh -c 'rdev="$1"; shift; for d do [ "$(stat -c %d -- "$d")" = "$rdev" ] || { echo "Nested mount boundary detected at $d" >&2; exit 42; }; done' _ "$rdev" {} + || exit 42; \
                find "$p" -depth -exec sh -c 'p="$1"; rdev="$2"; rino="$3"; shift 3; \
                  for e do \
                    [ -d "$p" ] && [ ! -L "$p" ] && [ "$(stat -c %d:%i -- "$p")" = "$rdev:$rino" ] || { echo "Target root changed during deletion at $p" >&2; exit 42; }; \
                    if [ -L "$e" ] || [ ! -d "$e" ]; then \
                      par=$(dirname -- "$e"); \
                      [ "$(stat -c %d -- "$par")" = "$rdev" ] || { echo "Nested mount boundary detected at $e" >&2; exit 42; }; \
                      rm -f -- "$e" || exit 1; \
                    else \
                      [ "$(stat -c %d -- "$e")" = "$rdev" ] || { echo "Nested mount boundary detected at $e" >&2; exit 42; }; \
                      rmdir -- "$e" || exit 1; \
                    fi; \
                  done' _ "$p" "$rdev" "$rino" {} + || exit 42
                """
                do {
                    _ = try adbShell(serial: serial, transportID: transportID, command: guardedCmd, adbPath: adbPath, timeout: 86400, expectedServerGeneration: expectedServerGeneration)
                } catch NativeEngineError.commandFailed(let msg) where msg.localizedCaseInsensitiveContains("Nested mount boundary") || msg.localizedCaseInsensitiveContains("changed during deletion") || msg.localizedCaseInsensitiveContains("changed before deletion") || msg.localizedCaseInsensitiveContains("substituted") || msg.localizedCaseInsensitiveContains("Mount table unavailable") {
                    throw NativeEngineError.storageChanged(msg)
                }
            } else {
                let cmd = directory ? "rmdir -- " : "rm -f -- "
                _ = try adbShell(serial: serial, transportID: transportID, command: cmd + q, adbPath: adbPath, timeout: 30, expectedServerGeneration: expectedServerGeneration)
            }
        }
    }

    static func flushPath(side: String, serial: String? = nil, transportID: String? = nil, path: String) throws {
        try NativeFaultHooks.beforeFlush?(side, path)
        if side == "local" {
            let fd = open(path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else {
                throw NativeEngineError.persistenceFailed("Could not open \(path) for durability flush: \(String(cString: strerror(errno)))")
            }
            var flushErr: Int32 = 0
            if fcntl(fd, F_FULLFSYNC) != 0 {
                let err = errno
                if err == ENOTSUP || err == EINVAL || err == ENOTTY {
                    if fsync(fd) != 0 { flushErr = errno }
                } else {
                    flushErr = err
                }
            }
            let closeRC = close(fd)
            if flushErr != 0 {
                throw NativeEngineError.persistenceFailed("Durability flush failed for \(path): \(String(cString: strerror(flushErr)))")
            }
            if closeRC != 0 {
                throw NativeEngineError.persistenceFailed("Closing flushed handle failed for \(path): \(String(cString: strerror(errno)))")
            }
        } else {
            guard let serial = serial, !serial.isEmpty else {
                throw NativeEngineError.persistenceFailed("Cannot prove remote durability without a bound Android device.")
            }
            do {
                _ = try adbShell(serial: serial, transportID: transportID, command: "sync -f \(shellQuote(path)) 2>/dev/null || sync", timeout: 120)
            } catch {
                throw NativeEngineError.persistenceFailed("Remote storage durability flush failed for \(path). Original data and recovery staging were retained: \(error.localizedDescription)")
            }
        }
    }

    /// Enforces copy-only drag-and-drop provenance and builds fresh requests without trusting pasteboard fields (REM-19).
    enum DragDropPolicy {
        /// Ephemeral per-process random provenance secret; never persisted or shared outside this process.
        static let localDragSecret: String = UUID().uuidString + "-" + UUID().uuidString

        static func makeInternalDragRecord(
            sourceSide: String,
            fullPath: String,
            serial: String,
            transportID: String
        ) -> Record {
            let parent = (fullPath as NSString).deletingLastPathComponent
            let name = (fullPath as NSString).lastPathComponent
            return [
                "drag_token": localDragSecret,
                "source_side": sourceSide,
                "source": parent,
                "full_path": fullPath,
                "names": [name],
                "serial": serial,
                "transport_id": transportID,
                "move": false
            ]
        }

        private static func pruneDescendants(_ paths: [String]) -> [String] {
            var deduped: [String] = []
            var seen = Set<ByteKey>()
            for p in paths {
                if seen.insert(ByteKey(p)).inserted { deduped.append(p) }
            }
            return deduped.filter { path in
                !deduped.contains { other in
                    if ByteKey(other) == ByteKey(path) { return false }
                    let prefix = other == "/" ? "/" : other + "/"
                    return path.hasPrefix(prefix)
                }
            }
        }

        private static func validatedAbsolutePath(_ raw: String, side: String) -> String? {
            guard raw.hasPrefix("/"), !raw.contains("\0") else { return nil }
            let parts = raw.split(separator: "/")
            if parts.contains(".") || parts.contains("..") { return nil }
            return try? NativeEngine.normalizePath(side: side, path: raw)
        }

        /// Constructs a brand-new copy-only transfer request from validated internal drag records or Finder URLs.
        /// Rejects stale, foreign, mixed, malformed, or unauthorized internal records; NEVER forwards `move: true`.
        static func buildValidatedDropRequest(
            internalRecords: [Record],
            finderPaths: [String],
            destinationSide: String,
            destination: String,
            connected: Bool,
            activeSerial: String,
            activeTransport: String
        ) -> Record? {
            guard ["local", "remote"].contains(destinationSide),
                  let cleanDest = validatedAbsolutePath(destination, side: destinationSide) else {
                return nil
            }
            if destinationSide == "remote" && (!connected || activeSerial.isEmpty || activeTransport.isEmpty) {
                return nil
            }

            if !internalRecords.isEmpty {
                // Require EVERY internal record to carry the current local process provenance secret!
                guard internalRecords.allSatisfy({ $0.text("drag_token") == localDragSecret }) else {
                    return nil
                }
                guard let first = internalRecords.first else { return nil }
                let sourceSide = first.text("source_side")
                guard ["local", "remote"].contains(sourceSide) else { return nil }
                guard internalRecords.allSatisfy({ $0.text("source_side") == sourceSide }) else { return nil }

                if sourceSide == "remote" {
                    guard connected, !activeSerial.isEmpty, !activeTransport.isEmpty else { return nil }
                    guard internalRecords.allSatisfy({
                        $0.text("serial") == activeSerial && $0.text("transport_id") == activeTransport
                    }) else {
                        return nil
                    }
                }

                // Extract validated full paths from all records (supporting multi-parent outline drags).
                var fullPaths: [String] = []
                for rec in internalRecords {
                    if let fp = rec["full_path"] as? String, !fp.isEmpty {
                        guard let norm = validatedAbsolutePath(fp, side: sourceSide) else { return nil }
                        fullPaths.append(norm)
                    } else {
                        // Legacy/fallback internal shape: reconstruct full paths strictly from source + names.
                        let parent = rec.text("source")
                        guard let normParent = validatedAbsolutePath(parent, side: sourceSide),
                              let names = rec["names"] as? [String], !names.isEmpty else { return nil }
                        for name in names {
                            guard (try? NativeEngine.validateItemName(name)) != nil else { return nil }
                            let joined = normParent == "/" ? "/\(name)" : "\(normParent)/\(name)"
                            guard let norm = validatedAbsolutePath(joined, side: sourceSide) else { return nil }
                            fullPaths.append(norm)
                        }
                    }
                }
                let roots = pruneDescendants(fullPaths)
                guard !roots.isEmpty else { return nil }

                // Reject dropping every item onto its own immediate parent directory on the same side.
                if sourceSide == destinationSide {
                    let allSameParent = roots.allSatisfy { p in
                        let parent = (p as NSString).deletingLastPathComponent
                        return parent == cleanDest || p == cleanDest
                    }
                    if allSameParent { return nil }
                }

                // Construct a fresh copy-only request from scratch (NEVER copy extra keys or move intent!).
                return [
                    "source_side": sourceSide,
                    "source_paths": roots,
                    "destination_side": destinationSide,
                    "destination": cleanDest,
                    "serial": (sourceSide == "remote" || destinationSide == "remote") ? activeSerial : "",
                    "transport_id": (sourceSide == "remote" || destinationSide == "remote") ? activeTransport : "",
                    "move": false
                ]
            }

            // External Finder file URLs handled independently as local copy-only sources.
            guard !finderPaths.isEmpty else { return nil }
            var validFinder: [String] = []
            for p in finderPaths {
                guard let norm = validatedAbsolutePath(p, side: "local") else { return nil }
                validFinder.append(norm)
            }
            let roots = pruneDescendants(validFinder)
            guard !roots.isEmpty else { return nil }
            if destinationSide == "local" {
                let allSameParent = roots.allSatisfy { p in
                    let parent = (p as NSString).deletingLastPathComponent
                    return parent == cleanDest || p == cleanDest
                }
                if allSameParent { return nil }
            }
            return [
                "source_side": "local",
                "source_paths": roots,
                "destination_side": destinationSide,
                "destination": cleanDest,
                "serial": destinationSide == "remote" ? activeSerial : "",
                "transport_id": destinationSide == "remote" ? activeTransport : "",
                "move": false
            ]
        }
    }

    /// Verified Finder request expiration & overflow cleanup without touching unrelated files (REM-29).
    enum FinderRequestStore {
        static let maxPendingRequests = 20
        static let maxRequestBytes = 16 * 1024 * 1024

        /// Removes ONLY verified regular non-symlink `<UUID>.json` request files older than `maxAge` seconds.
        @discardableResult
        static func expireAbandonedRequests(in directory: URL, maxAge: TimeInterval = 3600) -> Int {
            var dirSt = stat()
            guard lstat(directory.path, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else { return 0 }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
            let cutoff = Date().timeIntervalSince1970 - maxAge
            var removed = 0
            for name in names {
                guard name.hasSuffix(".json") else { continue }
                let stem = String(name.dropLast(5))
                guard UUID(uuidString: stem) != nil else { continue }
                let filePath = directory.appendingPathComponent(name).path
                var st = stat()
                guard lstat(filePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
                let mtime = TimeInterval(st.st_mtimespec.tv_sec)
                if mtime < cutoff {
                    if unlink(filePath) == 0 { removed += 1 }
                }
            }
            return removed
        }

        /// Removes a single verified `<UUID>.json` request file (never follows symlinks or deletes non-UUID files).
        @discardableResult
        static func removeVerifiedRequestFile(id: String, in directory: URL) -> Bool {
            guard UUID(uuidString: id) != nil else { return false }
            let filePath = directory.appendingPathComponent("\(id).json").path
            var st = stat()
            guard lstat(filePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
            return unlink(filePath) == 0
        }
    }

    // MARK: - Settings, Activity & Diagnostics

    /// Writes a private (`0o600`) file atomically via exclusive temp file + fsync + rename (REM-15/20).
    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(dir.path, 0o700)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not create private file: \(String(cString: strerror(errno)))")
        }
        _ = fchmod(fd, 0o600)
        var committed = false
        defer {
            if !committed { _ = unlink(tmp.path) }
        }
        var writeErr: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeErr = errno
                    break
                }
                written += n
            }
        }
        if writeErr == 0 && fsync(fd) != 0 { writeErr = errno }
        let closeRC = Darwin.close(fd)
        if writeErr != 0 {
            throw NativeEngineError.persistenceFailed("Could not write private file: \(String(cString: strerror(writeErr)))")
        }
        if closeRC != 0 {
            throw NativeEngineError.persistenceFailed("Could not close private file: \(String(cString: strerror(errno)))")
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            throw NativeEngineError.persistenceFailed("Could not publish private file: \(String(cString: strerror(errno)))")
        }
        committed = true
        try flushPath(side: "local", path: dir.path)
    }

    /// Checks whether a local directory/file carries an extended macOS ACL (REM-20).
    static func hasExtendedACL(_ path: String) -> Bool {
        guard let acl = acl_get_file(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t? = nil
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }

    /// Tightens permissions on app-owned private directories (`0o700`) and files (`0o600`) without following symlinks or modifying user payloads (REM-20).
    static func hardenPrivateStatePermissions() {
        let privateDirs: [URL] = [
            configDir,
            configDir.appendingPathComponent("transfer-journals", isDirectory: true),
            configDir.appendingPathComponent("transfer-journals/damaged", isDirectory: true),
            configDir.appendingPathComponent("legacy-backups", isDirectory: true),
            renameRecoveryDir,
            managedADBDir,
            configDir.appendingPathComponent("preview-exports", isDirectory: true),
            configDir.appendingPathComponent("clipboard-exports", isDirectory: true)
        ]
        for dir in privateDirs {
            var st = stat()
            if lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                // Only strip excessive group/other bits; never widen a restricted/unreadable mode.
                if (st.st_mode & 0o077) != 0 { _ = chmod(dir.path, st.st_mode & 0o700) }
            }
        }
        let privateFiles: [URL] = [
            configURL,
            adbSelectionURL,
            activityURL,
            configDir.appendingPathComponent("transfer-queue.json"),
            configDir.appendingPathComponent("journal-migration-v2.json"),
            configDir.appendingPathComponent(".droidbridge-owner.lock")
        ]
        for file in privateFiles {
            var st = stat()
            if lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                if (st.st_mode & 0o177) != 0 { _ = chmod(file.path, st.st_mode & 0o600) }
            }
        }
        let journalDir = configDir.appendingPathComponent("transfer-journals", isDirectory: true)
        if let names = try? FileManager.default.contentsOfDirectory(atPath: journalDir.path) {
            for name in names where name.hasSuffix(".jsonl") {
                let p = journalDir.appendingPathComponent(name).path
                var st = stat()
                if lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o177) != 0 {
                    _ = chmod(p, st.st_mode & 0o600)
                }
            }
        }
    }

    private static let allowedActivityKeys: Set<String> = [
        "time", "event", "operation", "status", "action", "copied", "skipped", "failed",
        "duration_ms", "has_recovery_stage", "has_persistence_error",
        "cleared", "retained", "connected", "unauthorized", "offline",
        "source", "side", "items", "reason"
    ]

    private static func redactSensitiveText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        // Strip absolute local/remote path segments so raw user paths never enter activity or diagnostics.
        if let regex = try? NSRegularExpression(pattern: #"(?:/(?:Users|Volumes|private|tmp|var|sdcard|storage|mnt|data)/[^\s"'`,;)\]]+)"#) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "<redacted-path>")
        }
        if text.count > 240 { text = String(text.prefix(240)) + "…" }
        return text
    }

    /// Filters an activity entry strictly by allowlist so paths, serials, tokens, and raw tool output never enter exports (REM-20).
    static func sanitizeActivityEntry(_ entry: Record) -> Record {
        var clean: Record = [:]
        for key in allowedActivityKeys {
            guard let value = entry[key] else { continue }
            if let s = value as? String {
                clean[key] = redactSensitiveText(s)
            } else if value is NSNumber || value is Bool || value is Int || value is Double {
                clean[key] = value
            }
        }
        return clean
    }

    static func readSettings() -> Record {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        guard let data = try? Data(contentsOf: configURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? Record else { return [:] }
        return obj
    }

    static func saveSettings(_ data: Record) throws -> Record {
        let encoded = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
        guard encoded.count <= 200_000 else {
            throw NativeEngineError.commandFailed("Too many saved preferences.")
        }
        settingsLock.lock()
        defer { settingsLock.unlock() }
        try writePrivateFile(encoded, to: configURL)
        return data
    }

    static func readActivity() -> [Record] {
        activityLock.lock()
        defer { activityLock.unlock() }
        guard let data = try? Data(contentsOf: activityURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [Record] else { return [] }
        return Array(obj.suffix(activityLimit)).map { sanitizeActivityEntry($0) }
    }

    static func writeActivity(_ entries: [Record]) {
        activityLock.lock()
        defer { activityLock.unlock() }
        let clipped = Array(entries.suffix(activityLimit)).map { sanitizeActivityEntry($0) }
        if let data = try? JSONSerialization.data(withJSONObject: clipped, options: [.sortedKeys]) {
            try? writePrivateFile(data, to: activityURL)
        }
    }

    static func logActivity(_ event: String, details: Record = [:]) {
        activityLock.lock()
        defer { activityLock.unlock() }
        var entries: [Record] = []
        if let data = try? Data(contentsOf: activityURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [Record] {
            entries = Array(obj.suffix(activityLimit))
        }
        var record = details
        record["time"] = Date().timeIntervalSince1970
        record["event"] = event
        entries.append(sanitizeActivityEntry(record))
        let clipped = Array(entries.suffix(activityLimit)).map { sanitizeActivityEntry($0) }
        if let data = try? JSONSerialization.data(withJSONObject: clipped, options: [.sortedKeys]) {
            try? writePrivateFile(data, to: activityURL)
        }
    }

    static func diagnostics() -> Record {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let adb = findADB()
        let adbVer = adb.flatMap { adbVersion(adbPath: $0) } ?? "Unavailable"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        var cfgSt = stat()
        let cfgPrivate = (lstat(configDir.path, &cfgSt) == 0) && ((cfgSt.st_mode & 0o077) == 0)
        return [
            "app_version": version,
            "macOS": "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
            "architecture": currentArch,
            "runtime": "native-swift",
            "adb_version": adbVer,
            "config_dir_private": cfgPrivate,
            "config_dir_has_acl": hasExtendedACL(configDir.path),
            "activity": readActivity()
        ]
    }
}
