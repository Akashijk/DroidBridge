import Darwin
import Foundation

/// Durable LF-framed JSONL transfer journal, repair, quarantine, and legacy migration store (REM-02 / REM-03).
final class NativeJournal {
    static let currentSchemaVersion = 2
    private static let streamChunkSize = 64 * 1024

    /// Event types understood by the current Swift transfer/recovery engine.
    private static let supportedEvents: Set<String> = [
        "started", "roots", "transfer_plan", "file_state",
        "staging", "staging_payload", "staging_leaf",
        "publishing", "backup_created", "published", "publication_retry",
        "restoring_backup", "stage_closed", "outcome", "folder_ready",
        "conflict_decision", "reauth_required",
        "delete_intent", "deleting",
        "resumed", "finished", "discarded", "selected", "repair_note", "cleanup_failed"
    ]

    /// Legacy move and byte-offset checkpoint events preserved strictly for read-only review (DroidBridge 1.0 is copy-only with file-level resume).
    private static let legacyReadOnlyEvents: Set<String> = [
        "checkpoint", "offset", "partial_writer", "byte_partial",
        "retiring_source", "source_retired", "source_removed", "source_restored",
        "native_move", "folder_removed"
    ]

    enum JournalHealth: String {
        case valid
        case validMissingTrailingLF
        case tornTail
        case quarantined
    }

    struct DecodedJournal {
        let id: String
        let url: URL
        let health: JournalHealth
        let schemaVersion: Int
        let events: [Record]
        let report: Record?
        let lastValidByteOffset: UInt64
        let lastSequence: Int
        let quarantineReason: String?
        let legacyReviewOnly: Bool
        let legacyReviewReason: String?

        var isResumableFormat: Bool {
            health != .quarantined && !legacyReviewOnly
        }
    }

    struct MigrationSummary {
        let ran: Bool
        let migratedQueueItems: Int
        let linkedStartedItems: Int
        let quarantinedLegacyItems: Int
        let legacyReviewJournals: Int
        let backupPath: String?
    }

    let directory: URL
    private let lock = NSRecursiveLock()
    private let fileManager = FileManager.default
    private let processLock: NativeProcessLock
    private struct AppendCursor {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let lastSequence: Int
        let sawStarted: Bool
    }
    private var appendCursors: [String: AppendCursor] = [:]

    init(directory: URL? = nil) {
        if let directory = directory {
            self.directory = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.directory = appSupport.appendingPathComponent("DroidBridge/jobs", isDirectory: true)
        }
        self.processLock = NativeProcessLock(url: self.directory.appendingPathComponent(".journal-writer.lock"))
    }

    var damagedDirectory: URL {
        directory.appendingPathComponent("damaged", isDirectory: true)
    }

    private func ensureDirectory() throws {
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = chmod(directory.path, 0o700)
            try syncDirectory(directory)
        } else {
            var st = stat()
            guard lstat(directory.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                throw NativeEngineError.persistenceFailed("Transfer journal directory is unavailable or not a directory.")
            }
        }
    }

    private func syncDirectory(_ dir: URL) throws {
        try NativeFaultHooks.beforeJournalDirSync?(dir.path)
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not open journal directory for sync: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        if fsync(fd) != 0 {
            throw NativeEngineError.persistenceFailed("Could not fsync journal directory: \(String(cString: strerror(errno)))")
        }
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NativeEngineError.persistenceFailed("Journal write failed: \(String(cString: strerror(errno)))")
                }
                if n == 0 {
                    throw NativeEngineError.persistenceFailed("Journal write returned 0 bytes.")
                }
                written += n
            }
        }
    }

    private func fsyncFD(_ fd: Int32, jobID: String, eventName: String) throws {
        try NativeFaultHooks.afterJournalAppendBeforeSync?(jobID, eventName)
        if fsync(fd) != 0 {
            throw NativeEngineError.persistenceFailed("Journal fsync failed: \(String(cString: strerror(errno)))")
        }
    }

    func isValidJobID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    func journalURL(for id: String) -> URL {
        let safe = id.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        return directory.appendingPathComponent("\(safe).jsonl")
    }

    // MARK: - Single Streaming LF-Framed Decoder

    /// Streams raw bytes from disk framed strictly by 0x0A (LF).
    /// Preserves Unicode line separators (U+2028, U+2029, U+0085, CR) inside JSON strings,
    /// rejects interior corruption, newer schemas, identity mismatches, and duplicate/invalid transitions.
    func decodeJournal(at url: URL) -> DecodedJournal {
        let id = url.deletingPathExtension().lastPathComponent
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return DecodedJournal(
                id: id, url: url, health: .quarantined, schemaVersion: 0, events: [],
                report: quarantinedSummary(id: id, url: url, reason: "Journal file is missing or inaccessible."),
                lastValidByteOffset: 0, lastSequence: 0,
                quarantineReason: "Journal file is missing or inaccessible.",
                legacyReviewOnly: false, legacyReviewReason: nil
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return DecodedJournal(
                id: id, url: url, health: .quarantined, schemaVersion: 0, events: [],
                report: quarantinedSummary(id: id, url: url, reason: "Journal entry is not a regular file."),
                lastValidByteOffset: 0, lastSequence: 0,
                quarantineReason: "Journal entry is not a regular file.",
                legacyReviewOnly: false, legacyReviewReason: nil
            )
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let reason = "Journal file could not be read: \(String(cString: strerror(errno)))"
            return DecodedJournal(
                id: id, url: url, health: .quarantined, schemaVersion: 0, events: [],
                report: quarantinedSummary(id: id, url: url, reason: reason),
                lastValidByteOffset: 0, lastSequence: 0,
                quarantineReason: reason,
                legacyReviewOnly: false, legacyReviewReason: nil
            )
        }
        defer { close(fd) }

        var events: [Record] = []
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: Self.streamChunkSize)
        var offset: UInt64 = 0
        var lastValidOffset: UInt64 = 0
        var lineNumber = 0
        var maxSchema = 1
        var lastSeq = 0
        var seenStarted = false
        var finishedSinceActive = false
        var activeRun = false
        var legacyReviewOnly = false
        var legacyReviewReason: String? = nil

        enum LineValidation {
            case valid(Record)
            case invalid(String)
        }

        func validateRecord(_ rawLine: Data, lineNum: Int) -> LineValidation {
            // Strict UTF-8 decoding (no replacement characters).
            guard String(data: rawLine, encoding: .utf8) != nil else {
                return .invalid("Invalid UTF-8 in journal record at line \(lineNum).")
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: rawLine, options: []),
                  let obj = parsed as? Record else {
                return .invalid("Malformed JSON in journal record at line \(lineNum).")
            }
            // Schema version validation.
            if let rawSchema = obj["schema_version"] {
                guard let num = rawSchema as? NSNumber,
                      CFGetTypeID(num) != CFBooleanGetTypeID(),
                      num.doubleValue == Double(num.intValue),
                      num.intValue >= 1 else {
                    return .invalid("Invalid schema_version at line \(lineNum).")
                }
                if num.intValue > Self.currentSchemaVersion {
                    return .invalid("Journal uses newer unsupported schema_version \(num.intValue).")
                }
                if num.intValue > maxSchema { maxSchema = num.intValue }
            }
            // Sequence ordering validation (when present).
            if let rawSeq = obj["seq"] {
                guard let num = rawSeq as? NSNumber,
                      CFGetTypeID(num) != CFBooleanGetTypeID(),
                      num.intValue > lastSeq else {
                    return .invalid("Out-of-order or duplicate sequence number at line \(lineNum).")
                }
                lastSeq = num.intValue
            }
            // Identity validation.
            if let explicitID = obj["job_id"] as? String, explicitID != id {
                return .invalid("Journal record job_id '\(explicitID)' does not match '\(id)' at line \(lineNum).")
            }
            let event = obj.text("event")
            guard !event.isEmpty else {
                return .invalid("Missing event type at line \(lineNum).")
            }
            if ["started", "resumed", "finished", "selected"].contains(event) {
                guard let nested = obj["job"] as? Record else {
                    return .invalid("Missing job snapshot for '\(event)' at line \(lineNum).")
                }
                let nestedID = nested.text("id")
                if !nestedID.isEmpty && nestedID != id {
                    return .invalid("Nested job id '\(nestedID)' does not match '\(id)' at line \(lineNum).")
                }
            }
            // Transition order validation.
            if event == "started" {
                if seenStarted {
                    return .invalid("Duplicate 'started' transition at line \(lineNum).")
                }
                seenStarted = true
                activeRun = true
                finishedSinceActive = false
            } else {
                if !seenStarted {
                    return .invalid("Event '\(event)' appeared before 'started' at line \(lineNum).")
                }
                if event == "finished" {
                    if finishedSinceActive {
                        return .invalid("Duplicate 'finished' transition without intervening 'resumed' at line \(lineNum).")
                    }
                    finishedSinceActive = true
                    activeRun = false
                } else if event == "resumed" {
                    activeRun = true
                    finishedSinceActive = false
                } else if event == "roots" && !activeRun && finishedSinceActive {
                    return .invalid("Unexpected 'roots' after 'finished' without resume at line \(lineNum).")
                }
            }
            // Legacy move operations and byte-offset/retirement events are preserved strictly for read-only review.
            if event == "started", let nested = obj["job"] as? Record,
               nested.text("operation") == "move" || obj.flag("move") {
                legacyReviewOnly = true
                legacyReviewReason = legacyReviewReason ?? "Legacy move job is preserved for read-only review; DroidBridge 1.0 supports copy-only transfers."
            }
            if Self.legacyReadOnlyEvents.contains(event) {
                legacyReviewOnly = true
                legacyReviewReason = legacyReviewReason ?? "Contains legacy '\(event)' recovery state preserved for read-only review."
            } else if !Self.supportedEvents.contains(event) {
                legacyReviewOnly = true
                legacyReviewReason = legacyReviewReason ?? "Contains unrecognized event '\(event)' preserved for read-only review."
            }
            if let writerState = obj["writer_state"] as? String, writerState == "unknown" {
                legacyReviewOnly = true
                legacyReviewReason = legacyReviewReason ?? "Contains unknown writer state preserved for read-only review."
            }
            if let writerStopped = obj["writer_stopped"] as? Bool, !writerStopped {
                legacyReviewOnly = true
                legacyReviewReason = legacyReviewReason ?? "Contains unstopped writer state preserved for read-only review."
            }
            return .valid(obj)
        }

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                let reason = "Read error while streaming journal: \(String(cString: strerror(errno)))"
                return DecodedJournal(
                    id: id, url: url, health: .quarantined, schemaVersion: maxSchema, events: [],
                    report: quarantinedSummary(id: id, url: url, reason: reason),
                    lastValidByteOffset: 0, lastSequence: 0,
                    quarantineReason: reason, legacyReviewOnly: false, legacyReviewReason: nil
                )
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])

            while let lfIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<lfIndex)
                let consumed = buffer.distance(from: buffer.startIndex, to: lfIndex) + 1
                buffer.removeSubrange(buffer.startIndex...lfIndex)
                lineNumber += 1

                switch validateRecord(lineData, lineNum: lineNumber) {
                case .valid(let obj):
                    events.append(obj)
                    offset += UInt64(consumed)
                    lastValidOffset = offset
                case .invalid(let reason):
                    return DecodedJournal(
                        id: id, url: url, health: .quarantined, schemaVersion: maxSchema, events: [],
                        report: quarantinedSummary(id: id, url: url, reason: reason),
                        lastValidByteOffset: lastValidOffset, lastSequence: lastSeq,
                        quarantineReason: reason, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason
                    )
                }
            }
        }

        // Handle any trailing bytes after the last LF (0x0A).
        if !buffer.isEmpty {
            lineNumber += 1
            switch validateRecord(buffer, lineNum: lineNumber) {
            case .valid(let obj):
                events.append(obj)
                let rep = synthesizeReport(id: id, url: url, events: events, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason)
                return DecodedJournal(
                    id: id, url: url, health: .validMissingTrailingLF, schemaVersion: maxSchema,
                    events: events, report: rep,
                    lastValidByteOffset: offset + UInt64(buffer.count), lastSequence: lastSeq,
                    quarantineReason: nil, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason
                )
            case .invalid(let reason):
                // Only repairable as tornTail if at least one complete LF-terminated record precedes it.
                if !events.isEmpty {
                    let rep = synthesizeReport(id: id, url: url, events: events, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason)
                    return DecodedJournal(
                        id: id, url: url, health: .tornTail, schemaVersion: maxSchema,
                        events: events, report: rep,
                        lastValidByteOffset: lastValidOffset, lastSequence: lastSeq,
                        quarantineReason: reason, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason
                    )
                } else {
                    return DecodedJournal(
                        id: id, url: url, health: .quarantined, schemaVersion: maxSchema,
                        events: [], report: quarantinedSummary(id: id, url: url, reason: reason),
                        lastValidByteOffset: 0, lastSequence: 0,
                        quarantineReason: reason, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason
                    )
                }
            }
        }

        guard !events.isEmpty else {
            let reason = "Journal file is empty."
            return DecodedJournal(
                id: id, url: url, health: .quarantined, schemaVersion: maxSchema, events: [],
                report: quarantinedSummary(id: id, url: url, reason: reason),
                lastValidByteOffset: 0, lastSequence: 0,
                quarantineReason: reason, legacyReviewOnly: false, legacyReviewReason: nil
            )
        }

        let rep = synthesizeReport(id: id, url: url, events: events, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason)
        return DecodedJournal(
            id: id, url: url, health: .valid, schemaVersion: maxSchema,
            events: events, report: rep,
            lastValidByteOffset: lastValidOffset, lastSequence: lastSeq,
            quarantineReason: nil, legacyReviewOnly: legacyReviewOnly, legacyReviewReason: legacyReviewReason
        )
    }

    private func quarantinedSummary(id: String, url: URL, reason: String) -> Record {
        [
            "id": id,
            "status": "quarantined",
            "operation": "unknown",
            "source": "",
            "destination": "",
            "started": 0,
            "copied": 0,
            "skipped": 0,
            "failed": 0,
            "finished": 0,
            "total": 0,
            "quarantined": true,
            "resumable": false,
            "detail": "Quarantined for read-only review: \(reason)",
            "journal_path": url.path,
            "log": ["Quarantined journal at \(url.path): \(reason)"]
        ]
    }

    private func synthesizeReport(id: String, url: URL, events: [Record], legacyReviewOnly: Bool, legacyReviewReason: String?) -> Record? {
        var report: Record?
        var copied = 0
        var failed = 0
        var skipped = 0
        var recentLog: [String] = []
        var reauthRequired = false
        var reauthReason: String? = nil

        for obj in events {
            let event = obj.text("event")
            switch event {
            case "started", "resumed", "discarded":
                if let nested = obj["job"] as? Record {
                    report = nested
                }
                copied = 0
                failed = 0
                skipped = 0
                recentLog = []
            case "reauth_required", "source_restored":
                reauthRequired = true
                let r = obj.text("reason")
                if !r.isEmpty { reauthReason = r }
            case "outcome":
                let outcome = obj.text("outcome")
                if outcome == "copied" { copied += 1 }
                else if outcome == "failed" { failed += 1 }
                else if outcome == "skipped" { skipped += 1 }
                let reason = obj.text("reason")
                let line = "\(outcome.capitalized) • \(obj.text("path"))" + (reason.isEmpty ? "" : ": \(reason)")
                recentLog.append(line)
                if recentLog.count > 100 { recentLog = Array(recentLog.suffix(100)) }
            case "finished", "selected":
                if let nested = obj["job"] as? Record {
                    report = nested
                }
            default:
                break
            }
        }
        guard var final = report else { return nil }
        final["id"] = id
        // Inactive reports read from disk must NEVER stay in literal "running" state.
        if final.text("status") == "running" {
            final["status"] = "interrupted"
            final["detail"] = "Previous operation was interrupted. Review the transfer journal before retrying."
            final["cancel_requested"] = false
            final["conflict"] = NSNull()
            final["percent"] = NSNull()
            final["speed"] = NSNull()
            final["eta"] = NSNull()
            final["copied"] = copied
            final["failed"] = failed
            final["skipped"] = skipped
            final["finished"] = copied + failed + skipped
            var log = recentLog
            log.append("Recovery record retained at \(url.path). No files were automatically retried or removed.")
            final["log"] = log
        }
        if reauthRequired {
            final["reauth_required"] = true
            if let reason = reauthReason, !reason.isEmpty {
                final["reauth_reason"] = reason
            }
        }
        if legacyReviewOnly {
            final["resumable"] = false
            final["legacy_review_only"] = true
            if let reason = legacyReviewReason {
                final["legacy_review_reason"] = reason
            }
        } else {
            final["resumable"] = true
        }
        final["journal_path"] = url.path
        return final
    }

    // MARK: - Damaged Backup & Exclusive Append / Repair

    private func preserveDamagedOriginal(url: URL, jobID: String, tag: String) throws -> URL {
        if !fileManager.fileExists(atPath: damagedDirectory.path) {
            try fileManager.createDirectory(at: damagedDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try syncDirectory(directory)
        }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let backupURL = damagedDirectory.appendingPathComponent("\(jobID)-\(stamp)-\(tag).jsonl")
        let data = try Data(contentsOf: url)
        let bfd = open(backupURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard bfd >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not preserve damaged journal backup: \(String(cString: strerror(errno)))")
        }
        defer { close(bfd) }
        try writeAll(fd: bfd, data: data)
        if fsync(bfd) != 0 {
            throw NativeEngineError.persistenceFailed("Could not fsync damaged journal backup: \(String(cString: strerror(errno)))")
        }
        try syncDirectory(damagedDirectory)
        return backupURL
    }

    /// Durably appends a schema-versioned, LF-framed event under exclusive in-process + cross-process locks.
    /// Creates new journal files exclusively (O_CREAT|O_EXCL, 0o600) and fsyncs both file and directory.
    /// Repairs ONLY a demonstrably torn suffix (after saving an untouched backup) or missing trailing LF.
    /// Refuses to mutate quarantined/corrupt/newer-schema journals.
    func appendEvent(jobID: String, event: Record) throws {
        guard isValidJobID(jobID) else {
            throw NativeEngineError.persistenceFailed("Invalid journal job ID.")
        }
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectory()
        try processLock.withLock(blocking: false) {
            let url = journalURL(for: jobID)
            let eventName = event.text("event", "unknown")
            var enriched = event
            enriched["schema_version"] = Self.currentSchemaVersion
            enriched["job_id"] = jobID

            let exists = fileManager.fileExists(atPath: url.path)
            if !exists {
                appendCursors.removeValue(forKey: jobID)
                try NativeFaultHooks.beforeJournalCreate?(jobID)
                try NativeFaultHooks.beforeJournalAppend?(jobID, eventName)
                enriched["seq"] = 1
                var payload = try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys])
                payload.append(0x0A)

                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else {
                    throw NativeEngineError.persistenceFailed("Could not create journal file: \(String(cString: strerror(errno)))")
                }
                var wrote = false
                defer {
                    close(fd)
                    if !wrote {
                        _ = unlink(url.path)
                    }
                }
                try writeAll(fd: fd, data: payload)
                try fsyncFD(fd, jobID: jobID, eventName: eventName)
                wrote = true
                try syncDirectory(directory)
                var newSt = stat()
                if fstat(fd, &newSt) == 0 {
                    appendCursors[jobID] = AppendCursor(
                        dev: newSt.st_dev, ino: newSt.st_ino, size: newSt.st_size,
                        mtimeSec: newSt.st_mtimespec.tv_sec, mtimeNsec: newSt.st_mtimespec.tv_nsec,
                        lastSequence: 1, sawStarted: (eventName == "started")
                    )
                }
                return
            }

            // V-08: O(1) stat-verified append fast path when the on-disk file is byte-for-byte unchanged
            // since this process's last fsync'd valid append (eliminates quadratic O(E^2) full-file re-decoding!).
            var liveSt = stat()
            if lstat(url.path, &liveSt) == 0,
               (liveSt.st_mode & S_IFMT) == S_IFREG,
               let cur = appendCursors[jobID],
               cur.dev == liveSt.st_dev, cur.ino == liveSt.st_ino, cur.size == liveSt.st_size,
               cur.mtimeSec == liveSt.st_mtimespec.tv_sec, cur.mtimeNsec == liveSt.st_mtimespec.tv_nsec {
                if eventName == "started" && cur.sawStarted {
                    throw NativeEngineError.persistenceFailed("Refusing duplicate 'started' transition in journal '\(jobID)'.")
                }
                try NativeFaultHooks.beforeJournalAppend?(jobID, eventName)
                let nextSeq = cur.lastSequence + 1
                enriched["seq"] = nextSeq
                var payload = try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys])
                payload.append(0x0A)

                let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
                guard fd >= 0 else {
                    appendCursors.removeValue(forKey: jobID)
                    throw NativeEngineError.persistenceFailed("Could not open journal for append: \(String(cString: strerror(errno)))")
                }
                defer { close(fd) }
                do {
                    try writeAll(fd: fd, data: payload)
                    try fsyncFD(fd, jobID: jobID, eventName: eventName)
                } catch {
                    appendCursors.removeValue(forKey: jobID)
                    throw error
                }
                var afterSt = stat()
                if fstat(fd, &afterSt) == 0 {
                    appendCursors[jobID] = AppendCursor(
                        dev: afterSt.st_dev, ino: afterSt.st_ino, size: afterSt.st_size,
                        mtimeSec: afterSt.st_mtimespec.tv_sec, mtimeNsec: afterSt.st_mtimespec.tv_nsec,
                        lastSequence: nextSeq, sawStarted: cur.sawStarted || (eventName == "started")
                    )
                } else {
                    appendCursors.removeValue(forKey: jobID)
                }
                return
            }

            // Existing journal modified externally, restarted, or first append in this process:
            // full REM-02 decode, repair, and quarantine validation before any mutation.
            appendCursors.removeValue(forKey: jobID)
            let decoded = decodeJournal(at: url)
            let nextSeq = max(decoded.lastSequence, decoded.events.count) + 1
            let hadStarted = decoded.events.contains { $0.text("event") == "started" }
            switch decoded.health {
            case .quarantined:
                throw NativeEngineError.persistenceFailed(
                    "Refusing to append to quarantined journal '\(jobID)': \(decoded.quarantineReason ?? "damaged or incompatible")."
                )
            case .tornTail:
                _ = try preserveDamagedOriginal(url: url, jobID: jobID, tag: "torn")
                try NativeFaultHooks.beforeJournalAppend?(jobID, eventName)
                enriched["seq"] = nextSeq
                var payload = try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys])
                payload.append(0x0A)

                let fd = open(url.path, O_RDWR | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw NativeEngineError.persistenceFailed("Could not open journal for tail repair: \(String(cString: strerror(errno)))")
                }
                defer { close(fd) }
                if ftruncate(fd, off_t(decoded.lastValidByteOffset)) != 0 {
                    throw NativeEngineError.persistenceFailed("Could not truncate torn journal tail: \(String(cString: strerror(errno)))")
                }
                if lseek(fd, off_t(decoded.lastValidByteOffset), SEEK_SET) < 0 {
                    throw NativeEngineError.persistenceFailed("Could not seek repaired journal: \(String(cString: strerror(errno)))")
                }
                try writeAll(fd: fd, data: payload)
                try fsyncFD(fd, jobID: jobID, eventName: eventName)
                var afterSt = stat()
                if fstat(fd, &afterSt) == 0 {
                    appendCursors[jobID] = AppendCursor(
                        dev: afterSt.st_dev, ino: afterSt.st_ino, size: afterSt.st_size,
                        mtimeSec: afterSt.st_mtimespec.tv_sec, mtimeNsec: afterSt.st_mtimespec.tv_nsec,
                        lastSequence: nextSeq, sawStarted: hadStarted || (eventName == "started")
                    )
                }

            case .validMissingTrailingLF:
                _ = try preserveDamagedOriginal(url: url, jobID: jobID, tag: "missing-lf")
                try NativeFaultHooks.beforeJournalAppend?(jobID, eventName)
                enriched["seq"] = nextSeq
                var payload = Data([0x0A]) // Terminate preserved final valid record first
                payload.append(try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys]))
                payload.append(0x0A)

                let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw NativeEngineError.persistenceFailed("Could not open journal for append: \(String(cString: strerror(errno)))")
                }
                defer { close(fd) }
                try writeAll(fd: fd, data: payload)
                try fsyncFD(fd, jobID: jobID, eventName: eventName)
                var afterSt = stat()
                if fstat(fd, &afterSt) == 0 {
                    appendCursors[jobID] = AppendCursor(
                        dev: afterSt.st_dev, ino: afterSt.st_ino, size: afterSt.st_size,
                        mtimeSec: afterSt.st_mtimespec.tv_sec, mtimeNsec: afterSt.st_mtimespec.tv_nsec,
                        lastSequence: nextSeq, sawStarted: hadStarted || (eventName == "started")
                    )
                }

            case .valid:
                try NativeFaultHooks.beforeJournalAppend?(jobID, eventName)
                enriched["seq"] = nextSeq
                var payload = try JSONSerialization.data(withJSONObject: enriched, options: [.sortedKeys])
                payload.append(0x0A)

                let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw NativeEngineError.persistenceFailed("Could not open journal for append: \(String(cString: strerror(errno)))")
                }
                defer { close(fd) }
                try writeAll(fd: fd, data: payload)
                try fsyncFD(fd, jobID: jobID, eventName: eventName)
                var afterSt = stat()
                if fstat(fd, &afterSt) == 0 {
                    appendCursors[jobID] = AppendCursor(
                        dev: afterSt.st_dev, ino: afterSt.st_ino, size: afterSt.st_size,
                        mtimeSec: afterSt.st_mtimespec.tv_sec, mtimeNsec: afterSt.st_mtimespec.tv_nsec,
                        lastSequence: nextSeq, sawStarted: hadStarted || (eventName == "started")
                    )
                }
            }
        }
    }

    // MARK: - Read APIs

    func readDecoded(id: String) -> DecodedJournal {
        lock.lock()
        defer { lock.unlock() }
        return decodeJournal(at: journalURL(for: id))
    }

    func readEvents(id: String) -> [Record] {
        let decoded = readDecoded(id: id)
        guard decoded.health != .quarantined else { return [] }
        return decoded.events
    }

    struct ResumeManifest {
        var names: [String] = []
        var verify: Bool = false
        var sourcePaths: [String]? = nil
        var roots: [[Any]]? = nil
        var boot: String? = nil
        var serverGeneration: String? = nil
        var authorizedSources: [ByteKey: Record] = [:]
        var reauthRequired: Bool = false
        var reauthReason: String? = nil
        var transferPlan: [Record]? = nil
        var published: [ByteKey: Record] = [:]
        var skippedSources: Set<ByteKey> = []
        var pendingPublications: [ByteKey: Record] = [:]
        var stagedSources: [ByteKey: Record] = [:]
        var folders: [ByteKey: Record] = [:]
        var conflictDecisions: [ByteKey: Record] = [:]
        var applyAction: String? = nil
    }

    func readResumeManifest(id: String) throws -> ResumeManifest {
        let decoded = readDecoded(id: id)
        if decoded.health == .quarantined {
            throw NativeEngineError.commandFailed("Recovery record is quarantined for read-only review: \(decoded.quarantineReason ?? "damaged or incompatible").")
        }
        if decoded.legacyReviewOnly {
            throw NativeEngineError.commandFailed(decoded.legacyReviewReason ?? "Legacy recovery record requires manual read-only review and cannot be resumed automatically.")
        }
        var manifest = ResumeManifest()
        var hasStarted = false
        var plannedDirectories = Set<ByteKey>()
        var previouslyFailedDirectories: [String] = []
        for record in decoded.events {
            let event = record.text("event")
            switch event {
            case "started":
                hasStarted = true
                manifest.names = record["names"] as? [String] ?? []
                manifest.verify = record.flag("verify")
                manifest.sourcePaths = record["source_paths"] as? [String]
                if let authList = record["authorized_sources"] as? [Record] {
                    for entry in authList {
                        let p = entry.text("path")
                        let info = entry.record("info")
                        if !p.isEmpty && !info.isEmpty {
                            manifest.authorizedSources[ByteKey(p)] = info
                        }
                    }
                }
            case "reauth_required":
                manifest.reauthRequired = true
                let r = record.text("reason")
                if !r.isEmpty { manifest.reauthReason = r }
            case "roots":
                manifest.roots = record["roots"] as? [[Any]]
                manifest.boot = record["boot"] as? String
                manifest.serverGeneration = record["server_generation"] as? String
            case "transfer_plan":
                manifest.transferPlan = record["entries"] as? [Record]
                plannedDirectories = Set((manifest.transferPlan ?? []).filter { $0.flag("is_dir") }.map { ByteKey($0.text("source")) })
            case "staging":
                let srcKey = ByteKey(record.text("source"))
                if let info = record["source_info"] as? Record {
                    manifest.stagedSources[srcKey] = info
                }
            case "publishing":
                manifest.pendingPublications[ByteKey(record.text("source"))] = record
            case "published":
                let srcKey = ByteKey(record.text("source"))
                manifest.pendingPublications.removeValue(forKey: srcKey)
                manifest.skippedSources.remove(srcKey)
                manifest.published[srcKey] = record
            case "outcome":
                let srcKey = ByteKey(record.text("path"))
                let path = record.text("path")
                let out = record.text("outcome")
                if out == "skipped" {
                    // Build 139 marked descendants of failed directory preparation as skipped.
                    // Such files were never deliberately skipped and must remain retryable.
                    if record.text("reason") == "Parent folder skipped." && previouslyFailedDirectories.contains(where: { path.hasPrefix($0 + "/") }) {
                        manifest.skippedSources.remove(srcKey)
                    } else {
                        manifest.skippedSources.insert(srcKey)
                    }
                } else if out == "failed" {
                    manifest.skippedSources.remove(srcKey)
                    if plannedDirectories.contains(srcKey) { previouslyFailedDirectories.append(path) }
                } else if out == "copied" && plannedDirectories.contains(srcKey) {
                    previouslyFailedDirectories.removeAll { $0 == path }
                }
            case "publication_retry":
                manifest.pendingPublications.removeValue(forKey: ByteKey(record.text("source")))
            case "folder_ready":
                manifest.folders[ByteKey(record.text("source"))] = record
            case "conflict_decision":
                let srcKey = ByteKey(record.text("source"))
                manifest.conflictDecisions[srcKey] = record
                if let apply = record["apply_action"] as? String, !apply.isEmpty {
                    manifest.applyAction = apply
                }
            default:
                break
            }
        }
        guard hasStarted, let roots = manifest.roots, !roots.isEmpty else {
            throw NativeEngineError.commandFailed("Recovery record does not contain validated source and destination identities.")
        }
        return manifest
    }

    struct RecoveryStage {
        var record: Record
        var roots: [[Any]]
        var boot: String?
        var payloadInfo: Record?
        var leafInfo: Record?
        var writerStopped: Bool = false
        var publicationStarted: Bool = false
        var backupPath: String? = nil
        var backupInfo: Record? = nil
    }

    func recoveryStages(id: String) -> [String: RecoveryStage] {
        let decoded = readDecoded(id: id)
        // Even for legacyReviewOnly journals, expose recorded staging for read-only inspection.
        // For quarantined/corrupt journals, do not attempt partial reconstruction.
        guard decoded.health != .quarantined else { return [:] }
        var stages: [String: RecoveryStage] = [:]
        var roots: [[Any]] = []
        var boot: String? = nil
        for record in decoded.events {
            let event = record.text("event")
            switch event {
            case "roots":
                roots = record["roots"] as? [[Any]] ?? []
                boot = record["boot"] as? String
            case "staging", "retiring_source":
                let stagePath = record.text("stage")
                if !stagePath.isEmpty {
                    stages[stagePath] = RecoveryStage(record: record, roots: roots, boot: boot)
                }
            case "byte_partial":
                let stagePath = record.text("stage")
                if !stagePath.isEmpty {
                    var st = stages[stagePath] ?? RecoveryStage(record: record, roots: roots, boot: boot)
                    st.leafInfo = (record["leaf_info"] as? Record) ?? st.leafInfo
                    st.payloadInfo = (record["payload_info"] as? Record) ?? st.payloadInfo
                    st.writerStopped = record.flag("writer_stopped")
                    stages[stagePath] = st
                }
            case "staging_payload":
                let stagePath = record.text("stage")
                if var st = stages[stagePath] {
                    st.payloadInfo = record["payload_info"] as? Record
                    stages[stagePath] = st
                }
            case "staging_leaf":
                let stagePath = record.text("stage")
                if var st = stages[stagePath] {
                    st.leafInfo = record["leaf_info"] as? Record
                    st.writerStopped = record.flag("writer_stopped")
                    stages[stagePath] = st
                }
            case "backup_created":
                let stagePath = record.text("stage")
                if var st = stages[stagePath] {
                    st.backupPath = record.text("backup")
                    st.backupInfo = record["backup_info"] as? Record
                    stages[stagePath] = st
                }
            case "publishing":
                let stagePath = record.text("stage")
                if var st = stages[stagePath] {
                    st.publicationStarted = true
                    stages[stagePath] = st
                }
            case "stage_closed":
                stages.removeValue(forKey: record.text("stage"))
            default:
                break
            }
        }
        return stages
    }

    func readReport(id: String) -> Record? {
        guard isValidJobID(id) else { return nil }
        let url = journalURL(for: id)
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let decoded = decodeJournal(at: url)
        return decoded.report
    }

    /// Lists journal URLs sorted newest-first without holding the writer lock during full parsing.
    func sortedJournalURLs() -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls
            .filter { $0.pathExtension == "jsonl" }
            .sorted {
                let d1 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d2 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if d1 != d2 { return d1 > d2 }
                return $0.lastPathComponent > $1.lastPathComponent
            }
    }

    func recentReports(limit: Int = 50, includeQuarantined: Bool = true) -> [Record] {
        let urls = sortedJournalURLs().prefix(limit)
        var reports: [Record] = []
        for url in urls {
            let decoded = decodeJournal(at: url)
            if decoded.health == .quarantined && !includeQuarantined {
                continue
            }
            if let rep = decoded.report {
                reports.append(rep)
            }
        }
        return reports
    }

    /// Scans journals for `queue_id` values present in `started` events (used for queue deduplication & legacy migration).
    func startedQueueIDs() -> Set<String> {
        var ids = Set<String>()
        for url in sortedJournalURLs() {
            let decoded = decodeJournal(at: url)
            guard decoded.health != .quarantined else { continue }
            for event in decoded.events where event.text("event") == "started" {
                if let job = event["job"] as? Record, let qid = job["queue_id"] as? String, !qid.isEmpty {
                    ids.insert(qid)
                } else if let qid = event["queue_id"] as? String, !qid.isEmpty {
                    ids.insert(qid)
                }
            }
        }
        return ids
    }

    // MARK: - One-Time Versioned Migration (Pre-27f9040 Legacy Queues & Journals)

    /// Migrates pre-27f9040 queue snapshots and audits legacy journals exactly once per config directory.
    /// Preserves untouched backups of migrated files, preserves guards, links already-started queue_ids,
    /// and marks incompatible/unknown legacy records read-only without mutating journals or backups.
    func migrateLegacyStateIfNeeded(configDir: URL, queueURL: URL) throws -> MigrationSummary {
        let markerURL = configDir.appendingPathComponent("journal-migration-v2.json")
        if fileManager.fileExists(atPath: markerURL.path) {
            return MigrationSummary(ran: false, migratedQueueItems: 0, linkedStartedItems: 0, quarantinedLegacyItems: 0, legacyReviewJournals: 0, backupPath: nil)
        }
        lock.lock()
        defer { lock.unlock() }
        try ensureDirectory()

        return try processLock.withLock(blocking: false) {
            if fileManager.fileExists(atPath: markerURL.path) {
                return MigrationSummary(ran: false, migratedQueueItems: 0, linkedStartedItems: 0, quarantinedLegacyItems: 0, legacyReviewJournals: 0, backupPath: nil)
            }

            let startedIDs = startedQueueIDs()
            var legacyReviewJournals = 0
            for url in sortedJournalURLs() {
                let decoded = decodeJournal(at: url)
                if decoded.legacyReviewOnly || decoded.health == .quarantined {
                    legacyReviewJournals += 1
                }
            }

            var migratedCount = 0
            var linkedCount = 0
            var quarantinedCount = 0
            var backupPath: String? = nil

            if fileManager.fileExists(atPath: queueURL.path),
               let rawQueueData = try? Data(contentsOf: queueURL),
               let queueObj = try? JSONSerialization.jsonObject(with: rawQueueData) as? Record {
                let existingSchema = (queueObj["schema_version"] as? NSNumber)?.intValue ?? 1
                if existingSchema < Self.currentSchemaVersion, let legacyItems = queueObj["items"] as? [Record] {
                    // Preserve untouched original legacy queue before rewriting.
                    let backupDir = configDir.appendingPathComponent("legacy-backups", isDirectory: true)
                    try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let stamp = Int64(Date().timeIntervalSince1970 * 1000)
                    let backupFile = backupDir.appendingPathComponent("transfer-queue-v1-\(stamp).json")
                    let bfd = open(backupFile.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                    if bfd >= 0 {
                        defer { close(bfd) }
                        try writeAll(fd: bfd, data: rawQueueData)
                        _ = fsync(bfd)
                        try? syncDirectory(backupDir)
                        backupPath = backupFile.path
                    }

                    var migratedItems: [Record] = []
                    for rawItem in legacyItems {
                        let itemID = rawItem.text("id")
                        if !itemID.isEmpty && startedIDs.contains(itemID) {
                            linkedCount += 1
                            continue // Already started in a durable journal; never duplicate.
                        }
                        var item = rawItem
                        let body = item.record("body")
                        let hasValidBody = ["local", "remote"].contains(body.text("source_side"))
                            && ["local", "remote"].contains(body.text("destination_side"))
                            && !body.text("destination").isEmpty
                            && !(body["names"] as? [String] ?? []).isEmpty

                        if !hasValidBody {
                            item["status"] = "quarantined"
                            item["detail"] = "Legacy queued item is incomplete and preserved for read-only review."
                            quarantinedCount += 1
                        } else if body.flag("move") {
                            item["status"] = "quarantined"
                            item["detail"] = "Legacy queued move is preserved for read-only review; DroidBridge 1.0 supports copy-only transfers."
                            quarantinedCount += 1
                        } else if item.text("status") == "starting" {
                            item["status"] = "waiting"
                            item["detail"] = "Previous launch was interrupted before migration. Review before retrying."
                            migratedCount += 1
                        } else {
                            // Preserve guard metadata and existing status (paused/waiting/queued).
                            migratedCount += 1
                        }
                        item["migrated_from_schema"] = existingSchema
                        migratedItems.append(item)
                    }

                    let newPayload: Record = [
                        "schema_version": Self.currentSchemaVersion,
                        "paused": !migratedItems.isEmpty || queueObj.flag("paused"),
                        "items": migratedItems
                    ]
                    let encoded = try JSONSerialization.data(withJSONObject: newPayload, options: [.sortedKeys])
                    try atomicWritePrivate(data: encoded, to: queueURL)
                }
            }

            let marker: Record = [
                "schema_version": Self.currentSchemaVersion,
                "migrated_at": Date().timeIntervalSince1970,
                "migrated_queue_items": migratedCount,
                "linked_started_items": linkedCount,
                "quarantined_legacy_items": quarantinedCount,
                "legacy_review_journals": legacyReviewJournals,
                "backup_path": backupPath ?? NSNull()
            ]
            let markerData = try JSONSerialization.data(withJSONObject: marker, options: [.sortedKeys])
            try atomicWritePrivate(data: markerData, to: markerURL)

            return MigrationSummary(
                ran: true,
                migratedQueueItems: migratedCount,
                linkedStartedItems: linkedCount,
                quarantinedLegacyItems: quarantinedCount,
                legacyReviewJournals: legacyReviewJournals,
                backupPath: backupPath
            )
        }
    }

    func atomicWritePrivate(data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(dir.path, 0o700)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NativeEngineError.persistenceFailed("Could not create temporary file: \(String(cString: strerror(errno)))")
        }
        _ = fchmod(fd, 0o600)
        var committed = false
        defer {
            close(fd)
            if !committed { _ = unlink(tmp.path) }
        }
        try writeAll(fd: fd, data: data)
        if fsync(fd) != 0 {
            throw NativeEngineError.persistenceFailed("Could not fsync temporary file: \(String(cString: strerror(errno)))")
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            throw NativeEngineError.persistenceFailed("Could not publish file atomically: \(String(cString: strerror(errno)))")
        }
        committed = true
        try syncDirectory(dir)
    }

    @discardableResult
    func clearCompleted(activeID: String? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var cleared = 0
        for url in sortedJournalURLs() {
            let id = url.deletingPathExtension().lastPathComponent
            if let activeID = activeID, id == activeID { continue }
            let decoded = decodeJournal(at: url)
            if decoded.health == .quarantined || decoded.legacyReviewOnly { continue }
            guard let rep = decoded.report else { continue }
            let st = rep.text("status")
            if !["complete", "cancelled", "skipped"].contains(st) || rep.number("failed") > 0 { continue }
            if !recoveryStages(id: id).isEmpty { continue }
            do {
                try fileManager.removeItem(at: url)
                cleared += 1
            } catch {
                continue
            }
        }
        return cleared
    }
}
