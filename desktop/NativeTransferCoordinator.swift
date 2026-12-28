import CryptoKit
import Foundation

/// Full native Swift transfer, queue, conflict, delete, preview, and properties
/// coordinator replacing the worker & scheduler half of `droidbridge.py`.
final class NativeTransferCoordinator {
    static let shared = NativeTransferCoordinator()

    static let previewLimit: Int64 = 64 * 1024 * 1024
    static let maxQueuedJobs = 100
    static let maxQueuedAggregateItems = 10_000
    let journal = NativeJournal(directory: NativeEngine.configDir.appendingPathComponent("transfer-journals", isDirectory: true))

    enum OwnerKind: String {
        case none
        case reservingJob
        case runningJob
        case editing
        case cleanup
        case setup
    }

    private let lock = NSRecursiveLock()
    private let conflictCond = NSCondition()
    private var conflictSignalVersion: UInt64 = 0
    private let workerQueue = DispatchQueue(label: "com.droidbridge.transfer-worker", qos: .userInitiated, attributes: .concurrent)
    private let schedulerQueue = DispatchQueue(label: "com.droidbridge.queue-scheduler", qos: .utility)
    private var queueTimer: DispatchSourceTimer?
    private let storeLock = NativeProcessLock(url: NativeEngine.configDir.appendingPathComponent(".droidbridge-owner.lock"))
    private let queueFileLock = NativeProcessLock(url: NativeEngine.configDir.appendingPathComponent(".transfer-queue.lock"))
    private struct QueueFileStat: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }
    private var lastQueueStat: QueueFileStat?
    private var activeClaimToken: UInt64 = 0
    private var activeClaimQueueID: String? = nil

    private var job: Record?
    private var activeProcess: Process?
    private var activeProcessGracefulCancel: Bool = false
    private var activeOwnerKind: OwnerKind = .none
    private var nextGeneration: UInt64 = 1
    private var activeGeneration: UInt64 = 0
    private var reservedJobID: String?
    private var activeWorkersCount: Int = 0
    private var maxConcurrentWorkersObserved: Int = 0
    private var admissionClosed = false
    private var queue: [Record] = []
    private var queuePaused = false
    private var nextCompletionSeq: UInt64 = 1
    private var completedEvents: [Record] = []
    private struct PreviewRecord {
        let dir: String
        let parentPath: String
        let parentInfo: Record
        let dirInfo: Record
        let expectedNames: [String]
        var expectedFiles: [ByteKey: (name: String, info: Record, sha256: String)]
    }

    private var previewDirectories: [String: PreviewRecord] = [:]
    private var retainedPreviewPaths: [String: Record] = [:]
    private var retainedSetupPaths: [Record] = []
    private struct ScanToken {
        var cancelled: Bool = false
        var process: Process? = nil
    }
    private var scanTokens: [String: ScanToken] = [:]
    private var earlyScanCancels: [String: Date] = [:]
    private var retiredScanIDs: Set<String> = []
    private var retiredScanOrder: [String] = []
    private var activePaneScans: [String: String] = [:]
    private let propertyLock = NSLock()

    var activeScanTokenCount: Int {
        propertyLock.lock(); defer { propertyLock.unlock() }; return scanTokens.count
    }
    var earlyScanCancelCount: Int {
        propertyLock.lock(); defer { propertyLock.unlock() }; return earlyScanCancels.count
    }
    enum DeviceObservationResult {
        case confirmed([ADBDeviceInfo])
        case unavailable(String)
    }

    private var deviceObservation: String?
    private var nextObservationSeq: UInt64 = 1
    private var lastAppliedObservationSeq: UInt64 = 0
    private var jobObservationFloorSeq: UInt64 = 0
    private var lastConfirmedDevices: [ADBDeviceInfo] = []
    private var deviceProbeUncertain: Bool = false
    private var boundBootID: String?
    private var boundServerEndpoint: String?
    private var boundServerGeneration: String?

    var isDeviceProbeUncertain: Bool {
        lock.lock(); defer { lock.unlock() }; return deviceProbeUncertain
    }
    var confirmedDevicesSnapshot: [ADBDeviceInfo] {
        lock.lock(); defer { lock.unlock() }; return lastConfirmedDevices
    }

    var currentGeneration: UInt64 {
        lock.lock(); defer { lock.unlock() }; return activeGeneration
    }
    var maxObservedWorkers: Int {
        lock.lock(); defer { lock.unlock() }; return maxConcurrentWorkersObserved
    }
    var currentActiveWorkerCount: Int {
        lock.lock(); defer { lock.unlock() }; return activeWorkersCount
    }

    /// Signals waiting conflict threads. MUST NEVER be called while holding `self.lock`.
    private func signalConflictWaiters() {
        conflictCond.lock()
        conflictSignalVersion &+= 1
        conflictCond.broadcast()
        conflictCond.unlock()
    }

    private func allocateGenerationLocked() -> UInt64 {
        let g = nextGeneration
        nextGeneration &+= 1
        return g
    }

    private func isOwnerLocked(jobID: String, generation: UInt64) -> Bool {
        job?.text("id") == jobID && activeGeneration == generation && activeOwnerKind == .runningJob
    }

    /// Serializes exclusive non-transfer operations (edit, cleanup, setup) under the unified ownership policy.
    func withOperationGate<T>(kind: OwnerKind, _ work: () throws -> T) throws -> T {
        lock.lock()
        guard !admissionClosed else {
            lock.unlock()
            throw NativeEngineError.commandFailed("DroidBridge is shutting down.")
        }
        let adbBusy = (kind != .setup) && NativeADBManager.shared.isChanging
        guard activeOwnerKind == .none && !adbBusy && !isBusy() else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Finish or dismiss the current operation before starting another.")
        }
        let gen = allocateGenerationLocked()
        activeOwnerKind = kind
        activeGeneration = gen
        reservedJobID = nil
        lock.unlock()

        do {
            try storeLock.acquire(blocking: false)
        } catch {
            lock.lock()
            if activeGeneration == gen && activeOwnerKind == kind {
                activeOwnerKind = .none
            }
            lock.unlock()
            throw error
        }

        defer {
            storeLock.release()
            lock.lock()
            if activeGeneration == gen && activeOwnerKind == kind {
                activeOwnerKind = .none
            }
            lock.unlock()
        }
        return try work()
    }

    private var queueURL: URL { NativeEngine.configDir.appendingPathComponent("transfer-queue.json") }
    private var previewBaseURL: URL { NativeEngine.configDir.appendingPathComponent("preview-exports", isDirectory: true) }
    private var clipboardBaseURL: URL { NativeEngine.configDir.appendingPathComponent("clipboard-exports", isDirectory: true) }

    init() {
        NativeEngine.hardenPrivateStatePermissions()
        _ = try? journal.migrateLegacyStateIfNeeded(configDir: NativeEngine.configDir, queueURL: queueURL)
        NativeEngine.hardenPrivateStatePermissions()
        restoreInterruptedJob()
        loadQueue()
        startQueueMonitor()
    }

    // MARK: - Quit drain & admission gate (REM-25)

    /// Closes admission first (preventing new transfers, deletes, queue claims, or setup work)
    /// and returns an authoritative engine-owned snapshot for AppKit quit decisions.
    func beginQuitDrain() -> Record {
        lock.lock()
        admissionClosed = true
        let activeJob = job
        let st = activeJob?.text("status") ?? ""
        let op = activeJob?.text("operation") ?? ""
        let owner = activeOwnerKind
        let workers = activeWorkersCount
        let adbChanging = NativeADBManager.shared.isChanging
        let running = (owner == .runningJob || owner == .reservingJob || workers > 0 || st == "running")
        let pausable = running && ["copy", "move"].contains(op) && owner == .runningJob && activeJob?.flag("cancel_requested") != true
        let busyNow = running || owner != .none || adbChanging
        lock.unlock()
        return [
            "busy": busyNow,
            "running": running,
            "pausable": pausable,
            "operation": op,
            "active_owner": owner.rawValue,
            "adb_changing": adbChanging
        ]
    }

    func cancelQuitDrain() {
        lock.lock()
        admissionClosed = false
        lock.unlock()
    }

    /// Waits off-main until all owned workers, locks, and terminal journal writes settle, or returns false on timeout.
    func waitForDrain(timeout: TimeInterval = 30.0) -> Bool {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while Date() < deadline {
            lock.lock()
            let settled = (activeOwnerKind == .none
                && activeWorkersCount == 0
                && !NativeADBManager.shared.isChanging
                && (job?.text("status") != "running"))
            lock.unlock()
            if settled { return true }
            usleep(25_000)
        }
        lock.lock()
        let settled = (activeOwnerKind == .none
            && activeWorkersCount == 0
            && !NativeADBManager.shared.isChanging
            && (job?.text("status") != "running"))
        lock.unlock()
        return settled
    }

    // MARK: - Snapshots & state

    func isBusy() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeOwnerKind != .none || ["running", "paused", "interrupted"].contains(job?.text("status") ?? "")
    }

    func jobSnapshot() -> Record? {
        lock.lock()
        defer { lock.unlock() }
        return job
    }

    func queueSnapshot() -> Record {
        lock.lock()
        defer { lock.unlock() }
        let items: [Record] = queue.map { item in
            let body = item.record("body")
            let names = body["names"] as? [String] ?? []
            return [
                "id": item.text("id"),
                "status": item.text("status"),
                "detail": item.text("detail"),
                "source_side": body.text("source_side"),
                "destination_side": body.text("destination_side"),
                "destination": body.text("destination"),
                "count": names.count,
                "operation": body.flag("move") ? "move" : "copy"
            ]
        }
        return ["paused": queuePaused, "items": items]
    }

    private func hexID(_ bytes: Int = 8) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    func completionsSnapshot(since seq: UInt64 = 0) -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return completedEvents.filter { ($0["completion_seq"] as? NSNumber)?.uint64Value ?? 0 > seq }
    }

    /// Canonical terminal outcome derivation shared across transfer and delete workers (REM-05).
    private func deriveTerminalOutcome(for current: Record, operation: String) -> (status: String, detail: String, percent: Any) {
        let copied = current.number("copied")
        let skipped = current.number("skipped")
        let failed = current.number("failed")
        let failedPaths = current["failed_paths"] as? [String] ?? []
        let firstReason = current.text("last_failure_reason")

        if failed > 0 && (copied > 0 || skipped > 0) {
            let detail = "Completed with \(failed) failure(s): \(copied) completed, \(skipped) skipped, \(failed) failed."
                + (firstReason.isEmpty ? "" : " \(firstReason)")
            return ("partial", detail, NSNull())
        }
        if failed > 0 {
            let suffix = firstReason.isEmpty ? "" : ": \(firstReason)"
            let detail = "\(operation.capitalized) failed (\(failed) item(s))\(suffix)"
            return ("failed", detail, NSNull())
        }
        if copied == 0 && skipped > 0 {
            let detail = "Skipped \(skipped) item(s); no files were changed."
            return ("skipped", detail, 100)
        }
        if failedPaths.isEmpty && skipped > 0 {
            return ("complete", "Completed \(copied) item(s); \(skipped) skipped.", 100)
        }
        return ("complete", operation == "delete" ? "Deletion finished." : "Transfer finished.", 100)
    }

    private func isTerminalFailureStatus(_ status: String) -> Bool {
        ["failed", "error", "partial", "interrupted", "cancelled", "quarantined"].contains(status)
    }

    /// Updates the current job snapshot. Rejects stale callbacks when expectedJobID/expectedGeneration do not match.
    /// Persists terminal `finished` events durably BEFORE releasing ownership, notifying observers, or advancing the queue.
    private func patchJob(_ updates: Record, expectedJobID: String? = nil, expectedGeneration: UInt64? = nil, releaseOwnerOnTerminal: Bool = true) {
        lock.lock()
        guard var current = job else { lock.unlock(); return }
        if let expID = expectedJobID, current.text("id") != expID {
            lock.unlock()
            return
        }
        if let expGen = expectedGeneration, activeGeneration != expGen {
            lock.unlock()
            return
        }
        var effective = updates
        let isInterrupted = (updates["interrupted"] as? Bool) ?? current.flag("interrupted")
        if isInterrupted, let st = updates["status"] as? String, ["complete", "cancelled", "error", "failed", "partial", "skipped", "paused"].contains(st) {
            effective["status"] = "interrupted"
            if (updates["detail"] as? String ?? "").isEmpty {
                effective["detail"] = "Android connection lost. Completed copies retained; inspect the transfer log before retrying."
            }
            effective["percent"] = NSNull()
        }
        for (k, v) in effective { current[k] = v }
        let shouldRecordFinish = (effective["status"] as? String).map { $0 != "running" } ?? false
        if !shouldRecordFinish {
            job = current
            lock.unlock()
            return
        }
        // Normalize legacy "error" status to canonical "failed".
        if current.text("status") == "error" {
            current["status"] = "failed"
        }
        let op = current.text("operation")
        let stNow = current.text("status")
        let canRetry = ["copy", "move"].contains(op)
            && !current.flag("quarantined")
            && !current.flag("legacy_review_only")
            && ["paused", "interrupted", "partial", "failed"].contains(stNow)
        current["can_retry"] = canRetry
        current["finished_at"] = Date().timeIntervalSince1970
        let seq = nextCompletionSeq
        nextCompletionSeq &+= 1
        current["completion_seq"] = NSNumber(value: seq)

        let jobID = current.text("id")
        let hasJournal = current.flag("journal")
        let ownerGen = expectedGeneration ?? activeGeneration
        var snap = current
        lock.unlock()

        // Persist terminal completion BEFORE publishing final state to observers, recording completion, or advancing the queue (REM-03 / REM-04 / REM-05).
        if hasJournal && !jobID.isEmpty {
            do {
                try journal.appendEvent(jobID: jobID, event: [
                    "event": "finished",
                    "time": Date().timeIntervalSince1970,
                    "job": snap
                ])
            } catch {
                let errMsg = "Failed to persist transfer completion record: \(error.localizedDescription)"
                snap["persistence_error"] = error.localizedDescription
                if snap.text("status") == "complete" || snap.text("status") == "skipped" {
                    snap["status"] = "interrupted"
                }
                snap["can_retry"] = ["copy", "move"].contains(op)
                let priorDetail = snap.text("detail")
                snap["detail"] = priorDetail.isEmpty ? errMsg : "\(priorDetail) (\(errMsg))"
                var logs = snap["log"] as? [String] ?? []
                logs.append(String(errMsg.prefix(1000)))
                if logs.count > 100 { logs = Array(logs.suffix(100)) }
                snap["log"] = logs
            }
        }
        var releasedStoreLock = false
        let finalStatus = snap.text("status")
        lock.lock()
        if job?.text("id") == jobID && (expectedGeneration == nil || activeGeneration == ownerGen) {
            job = snap
            // Record completion in delivery queue so fast jobs finishing between polls are never suppressed.
            completedEvents.append(snap)
            if completedEvents.count > 100 {
                completedEvents = Array(completedEvents.suffix(100))
            }
            // Pause queue automatically after failed, partial, interrupted, or cancelled outcomes.
            if isTerminalFailureStatus(finalStatus) && !queue.isEmpty {
                queuePaused = true
                saveQueue()
            }
            if releaseOwnerOnTerminal && (activeOwnerKind == .runningJob || activeOwnerKind == .reservingJob) && activeGeneration == ownerGen {
                activeOwnerKind = .none
                reservedJobID = nil
                boundBootID = nil
                boundServerEndpoint = nil
                boundServerGeneration = nil
                activeWorkersCount = max(0, activeWorkersCount - 1)
                releasedStoreLock = true
            }
        }
        lock.unlock()
        if releasedStoreLock {
            storeLock.release()
        }

        // Sanitized public summary ONLY: counts, status, operation, duration, flags (no raw paths/serials).
        let startedAt = (snap["started"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970
        let durationMs = max(0, Int((Date().timeIntervalSince1970 - startedAt) * 1000))
        NativeEngine.logActivity("Operation finished", details: [
            "operation": snap.text("operation"),
            "status": finalStatus,
            "copied": snap.number("copied"),
            "skipped": snap.number("skipped"),
            "failed": snap.number("failed"),
            "duration_ms": durationMs,
            "has_recovery_stage": !snap.text("recovery_stage").isEmpty,
            "has_persistence_error": !snap.text("persistence_error").isEmpty
        ])
    }

    /// Testable entry point verifying stale-generation callback rejection (REM-04).
    func applyScopedJobPatch(jobID: String, generation: UInt64, updates: Record) -> Bool {
        lock.lock()
        let matches = (job?.text("id") == jobID && activeGeneration == generation)
        lock.unlock()
        guard matches else { return false }
        patchJob(updates, expectedJobID: jobID, expectedGeneration: generation, releaseOwnerOnTerminal: false)
        return true
    }

    private func logEvent(_ message: String) {
        lock.lock()
        guard var current = job else { lock.unlock(); return }
        var logs = current["log"] as? [String] ?? []
        logs.append(String(message.prefix(1000)))
        if logs.count > 100 { logs = Array(logs.suffix(100)) }
        current["log"] = logs
        job = current
        lock.unlock()
    }

    private func checkCancel() throws {
        lock.lock()
        let cancelled = job?.flag("cancel_requested") == true
        lock.unlock()
        if cancelled {
            throw NativeEngineError.cancelled("Transfer cancelled.")
        }
    }

    private func finishItem(outcome: String, path: String, reason: String = "") throws {
        lock.lock()
        guard let current = job else { lock.unlock(); return }
        let id = current.text("id")
        let hasJournal = current.flag("journal")
        lock.unlock()
        if hasJournal {
            try journal.appendEvent(jobID: id, event: [
                "event": "outcome",
                "time": Date().timeIntervalSince1970,
                "outcome": outcome,
                "path": path,
                "reason": reason
            ])
        }
        lock.lock()
        if var updated = job, updated.text("id") == id {
            let count = updated.number(outcome) + 1
            updated[outcome] = count
            let finished = updated.number("finished") + 1
            updated["finished"] = finished
            if finished > updated.number("total") { updated["total"] = finished }
            if outcome == "failed" {
                var failedPaths = updated["failed_paths"] as? [String] ?? []
                if failedPaths.count < 200 { failedPaths.append(path) }
                updated["failed_paths"] = failedPaths
                if !reason.isEmpty { updated["last_failure_reason"] = reason }
            }
            job = updated
        }
        lock.unlock()
        let label = reason == "Deleted." ? "Deleted" : (reason.hasPrefix("Moved") ? "Moved" : outcome.capitalized)
        logEvent("\(label) • \(path)" + (reason.isEmpty ? "" : ": \(reason)"))
    }

    // MARK: - Device observation (REM-17)

    func beginDeviceObservation() -> (seq: UInt64, jobID: String?, jobGeneration: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let seq = nextObservationSeq
        nextObservationSeq &+= 1
        return (seq, job?.text("id"), activeGeneration)
    }

    @discardableResult
    func applyDeviceObservation(
        _ result: DeviceObservationResult,
        seq: UInt64,
        startedJobID: String?,
        startedGeneration: UInt64
    ) -> Bool {
        var activityPayload: Record? = nil
        var interruptedNow = false
        var procToTerminate: Process? = nil

        lock.lock()
        if seq < lastAppliedObservationSeq {
            lock.unlock()
            return false
        }
        lastAppliedObservationSeq = seq

        switch result {
        case .unavailable:
            deviceProbeUncertain = true
            lock.unlock()
            return true

        case .confirmed(let devices):
            deviceProbeUncertain = false
            lastConfirmedDevices = devices
            let sig = devices.map { "\($0.serial)|\($0.state)|\($0.transportID)" }.sorted().joined(separator: ",")
            if sig != deviceObservation {
                deviceObservation = sig
                activityPayload = [
                    "connected": devices.filter { $0.state == "device" }.count,
                    "unauthorized": devices.filter { $0.state == "unauthorized" }.count,
                    "offline": devices.filter { $0.state == "offline" }.count
                ]
            }
            if var current = job, current.text("status") == "running",
               let tid = current["transport_id"] as? String, !tid.isEmpty,
               !current.flag("interrupted") {
                // Only an observation applicable to the current running job may interrupt it (REM-17).
                let sameJob = (startedJobID == current.text("id") && startedGeneration == activeGeneration)
                let startedAfterJob = (seq >= jobObservationFloorSeq)
                if sameJob || startedAfterJob {
                    let serial = current.text("serial")
                    let exactMatches = devices.filter { $0.serial == serial && $0.transportID == tid && $0.state == "device" }
                    if exactMatches.count != 1 {
                        current["interrupted"] = true
                        current["cancel_requested"] = true
                        current["detail"] = "Original Android connection lost. Stopping safely…"
                        job = current
                        procToTerminate = activeProcess
                        interruptedNow = true
                    }
                }
            }
            lock.unlock()
        }

        if let details = activityPayload {
            NativeEngine.logActivity("Android connection changed", details: details)
        }
        if interruptedNow {
            logEvent("Original Android connection lost; completed copies retained.")
            NativeEngine.logActivity("Transfer interrupted", details: ["reason": "Connection lost"])
            if let proc = procToTerminate, proc.isRunning { proc.terminate() }
            signalConflictWaiters()
        }
        return true
    }

    func observeDevices(_ devices: [ADBDeviceInfo]) {
        let token = beginDeviceObservation()
        _ = applyDeviceObservation(.confirmed(devices), seq: token.seq, startedJobID: token.jobID, startedGeneration: token.jobGeneration)
    }

    // MARK: - History & recovery

    private func restoreInterruptedJob() {
        var firstQuarantined: Record? = nil
        for url in journal.sortedJournalURLs() {
            let decoded = journal.decodeJournal(at: url)
            if decoded.health == .quarantined {
                if firstQuarantined == nil { firstQuarantined = decoded.report }
                continue
            }
            if var state = decoded.report {
                if state.text("status") == "running" {
                    state["status"] = "interrupted"
                    state["detail"] = "Previous operation was interrupted. Review the transfer journal before retrying."
                    state["cancel_requested"] = false
                    state["conflict"] = NSNull()
                    state["percent"] = NSNull()
                    state["speed"] = NSNull()
                    state["eta"] = NSNull()
                }
                state["historical"] = true
                job = state
                return
            }
        }
        if var q = firstQuarantined {
            q["historical"] = true
            job = q
        }
    }

    private func sha256String(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func journalEvent(_ event: String, details: Record = [:]) throws {
        lock.lock()
        guard let current = job, current.flag("journal") else { lock.unlock(); return }
        let id = current.text("id")
        lock.unlock()
        var record = details
        record["event"] = event
        record["time"] = Date().timeIntervalSince1970
        try journal.appendEvent(jobID: id, event: record)
    }

    private func captureRoots(serial: String?, transportID: String?, locations: [(String, String)]) throws -> (roots: [[Any]], boot: String?) {
        var roots: [[Any]] = []
        for (side, path) in locations {
            let resolved = try NativeEngine.canonicalPath(side: side, serial: serial, transportID: transportID, path: path)
            guard let info = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: resolved),
                  info.flag("directory"), !info.flag("link"),
                  let id = info["identity"] as? [Any], id.count >= 2 else {
                throw NativeEngineError.commandFailed("Original transfer folder is unavailable.")
            }
            roots.append([side, path, resolved, [String(describing: id[0]), String(describing: id[1])]])
        }
        let boot = serial.flatMap { NativeEngine.androidBootID(serial: $0, transportID: transportID) }
        return (roots, boot)
    }

    private func rootsEqual(_ a: [[Any]], _ b: [[Any]]) -> Bool {
        guard a.count == b.count else { return false }
        for (ra, rb) in zip(a, b) {
            guard ra.count == 4, rb.count == 4,
                  (ra[0] as? String) == (rb[0] as? String),
                  (ra[1] as? String) == (rb[1] as? String),
                  (ra[2] as? String) == (rb[2] as? String),
                  let idA = ra[3] as? [Any], let idB = rb[3] as? [Any],
                  idA.count == 2, idB.count == 2,
                  String(describing: idA[0]) == String(describing: idB[0]),
                  String(describing: idA[1]) == String(describing: idB[1]) else {
                return false
            }
        }
        return true
    }

    private func checkRoots(serial: String?, transportID: String?, roots: [[Any]]) throws {
        // Revalidate bound Android device, server session, transport, and kernel boot continuity at every mutation boundary (REM-18).
        if let serial = serial, !serial.isEmpty {
            lock.lock()
            let expBoot = boundBootID
            let expEndpoint = boundServerEndpoint
            let expGeneration = boundServerGeneration
            lock.unlock()
            _ = try NativeEngine.bindDeviceStrict(
                serial: serial,
                expectedTransport: transportID,
                expectedBootID: expBoot,
                expectedServerEndpoint: expEndpoint,
                expectedServerGeneration: expGeneration
            )
        }
        for root in roots {
            guard root.count == 4,
                  let side = root[0] as? String,
                  let path = root[1] as? String,
                  let resolved = root[2] as? String,
                  let expectedID = root[3] as? [Any], expectedID.count == 2 else { continue }
            let info: Record?
            let currentPath: String
            do {
                let rawInfo = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: path)
                if rawInfo?.flag("link") == true {
                    currentPath = try NativeEngine.canonicalPath(side: side, serial: serial, transportID: transportID, path: path)
                    info = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: currentPath)
                } else {
                    currentPath = resolved
                    info = rawInfo
                }
            } catch {
                throw NativeEngineError.storageChanged("Original transfer folder or storage volume is unavailable.")
            }
            guard currentPath == resolved,
                  let info = info, info.flag("directory"),
                  let id = info["identity"] as? [Any], id.count >= 2,
                  String(describing: id[0]) == String(describing: expectedID[0]),
                  String(describing: id[1]) == String(describing: expectedID[1]) else {
                throw NativeEngineError.storageChanged("Original transfer folder or storage volume changed. Operation stopped.")
            }
        }
    }

    private func isCancelRequested() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return job?.flag("cancel_requested") == true
    }

    private func registerActiveProcess(_ proc: Process, gracefulCancel: Bool = false) {
        lock.lock()
        activeProcess = proc
        activeProcessGracefulCancel = gracefulCancel
        let stop = job?.flag("cancel_requested") == true
        lock.unlock()
        if stop && !gracefulCancel && proc.isRunning {
            proc.terminate()
        }
    }

    private func clearActiveProcess() {
        lock.lock()
        activeProcess = nil
        activeProcessGracefulCancel = false
        lock.unlock()
    }

    private func fileChecksum(side: String, serial: String?, transportID: String?, path: String) throws -> String {
        if side == "local" {
            return try NativeTransfer.sha256Local(path: path, shouldCancel: { [weak self] in self?.isCancelRequested() == true })
        }
        return try NativeTransfer.sha256Remote(
            serial: serial ?? "", transportID: transportID, path: path,
            shouldCancel: { [weak self] in self?.isCancelRequested() == true },
            onProcess: { [weak self] p in self?.registerActiveProcess(p) },
            onProcessExited: { [weak self] in self?.clearActiveProcess() }
        )
    }

    private func isReportUnresolved(_ report: Record, id: String, previewIDs: Set<String>, currentJobID: String?) -> Bool {
        if id == currentJobID || previewIDs.contains(id) { return true }
        if report.flag("quarantined") || report.flag("legacy_review_only") { return true }
        let st = report.text("status")
        if (st != "complete" && st != "cancelled" && st != "skipped") || report.number("failed") > 0 {
            return true
        }
        let staging = listRecoveryStaging(id: id)
        if !staging.records("items").isEmpty || staging.number("remaining") > 0 {
            return true
        }
        return false
    }

    func transferHistory(limit: Int = 50, offset: Int = 0) -> Record {
        lock.lock()
        let activeID = job?.text("id")
        let activeSnap = job
        let previewIDs = Set(previewDirectories.keys).union(retainedPreviewPaths.keys)
        lock.unlock()

        // Paginate outside the journal writer lock and retain unresolved recovery records independently of display limits (REM-26).
        let allURLs = journal.sortedJournalURLs()
        let clampedLimit = max(1, min(200, limit))
        let clampedOffset = max(0, offset)
        var pageItems: [Record] = []
        var unresolvedItems: [Record] = []
        var seenPageIDs = Set<String>()

        func summarize(_ report: Record) -> Record {
            let id = report.text("id")
            let current = (activeID != nil && id == activeID) ? (activeSnap ?? report) : report
            var summary: Record = [:]
            for key in ["id", "status", "operation", "source", "destination", "started", "copied", "failed", "skipped", "detail", "quarantined", "legacy_review_only"] {
                summary[key] = current[key] ?? NSNull()
            }
            return summary
        }

        for (index, url) in allURLs.enumerated() {
            let decoded = journal.decodeJournal(at: url)
            guard let report = decoded.report else { continue }
            let id = report.text("id")
            if index >= clampedOffset && pageItems.count < clampedLimit {
                pageItems.append(summarize(report))
                seenPageIDs.insert(id)
            }
            if isReportUnresolved(report, id: id, previewIDs: previewIDs, currentJobID: activeID) {
                unresolvedItems.append(summarize(report))
            }
        }
        // Surface any unresolved recovery record from beyond the display page so >500 completed reports never bury recovery!
        if clampedOffset == 0 {
            for u in unresolvedItems where !seenPageIDs.contains(u.text("id")) {
                pageItems.append(u)
                seenPageIDs.insert(u.text("id"))
            }
        }
        return [
            "items": pageItems,
            "unresolved": unresolvedItems,
            "total": allURLs.count,
            "offset": clampedOffset,
            "limit": clampedLimit,
            "has_more": (clampedOffset + clampedLimit) < allURLs.count,
            "active": activeID ?? NSNull()
        ]
    }

    func clearHistory(confirmed: Bool) throws -> Record {
        guard confirmed else {
            throw NativeEngineError.commandFailed("Confirm clearing completed transfer reports first.")
        }
        lock.lock()
        let currentJobID = job?.text("id")
        let previewIDs = Set(previewDirectories.keys).union(retainedPreviewPaths.keys)
        lock.unlock()
        var cleared = 0
        var retained = 0
        // Scan ALL journals without any 500-report cap, preserving the current report AND every unresolved recovery record (REM-26).
        for url in journal.sortedJournalURLs() {
            let decoded = journal.decodeJournal(at: url)
            guard let report = decoded.report else { retained += 1; continue }
            let id = report.text("id")
            if isReportUnresolved(report, id: id, previewIDs: previewIDs, currentJobID: currentJobID) {
                retained += 1
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
                cleared += 1
            } catch {
                retained += 1
            }
        }
        NativeEngine.logActivity("Transfer history cleared", details: ["cleared": cleared, "retained": retained])
        return ["ok": true, "cleared": cleared, "retained": retained, "active": currentJobID ?? NSNull()]
    }

    func selectReport(id: String) throws -> Record {
        lock.lock()
        guard activeOwnerKind == .none && !NativeADBManager.shared.isChanging && !isBusy() else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Finish or dismiss the current operation before selecting another report.")
        }
        let gen = allocateGenerationLocked()
        activeOwnerKind = .reservingJob
        activeGeneration = gen
        reservedJobID = id
        lock.unlock()
        defer {
            lock.lock()
            if activeGeneration == gen && activeOwnerKind == .reservingJob {
                activeOwnerKind = .none
                reservedJobID = nil
            }
            lock.unlock()
        }

        guard var report = journal.readReport(id: id) else {
            throw NativeEngineError.commandFailed("Transfer record is unavailable.")
        }
        // Normalize any inactive running snapshot to interrupted review (never active without a worker).
        if report.text("status") == "running" {
            report["status"] = "interrupted"
            report["detail"] = "Previous operation was interrupted. Review the transfer journal before retrying."
            report["cancel_requested"] = false
            report["conflict"] = NSNull()
            report["percent"] = NSNull()
            report["speed"] = NSNull()
            report["eta"] = NSNull()
        }
        report["view_epoch"] = Date().timeIntervalSince1970

        lock.lock()
        queuePaused = true
        saveQueue()
        job = report
        lock.unlock()
        return report
    }

    private func partialCleanupEligibility(report: Record, stage: NativeJournal.RecoveryStage) -> String? {
        let record = stage.record
        let eventName = record.text("event")
        if eventName != "staging" && eventName != "byte_partial" {
            return "May contain an original move source; inspect manually."
        }
        if ["running", "paused", "interrupted"].contains(report.text("status")) {
            return "Finish or dismiss this operation before removing a partial."
        }
        if stage.publicationStarted {
            return "Publication started before interruption; inspect manually."
        }
        guard stage.writerStopped else {
            return "Writer state cannot be proven stopped; inspect manually."
        }
        let srcSide = report.text("source_side")
        let dstSide = report.text("destination_side")
        guard ["local", "remote"].contains(srcSide), ["local", "remote"].contains(dstSide) else {
            return "Staging side cannot be verified; inspect manually."
        }
        guard let stageInfo = record["stage_info"] as? Record,
              let sourceInfo = record["source_info"] as? Record else {
            return "Older record lacks staging identity; inspect manually."
        }
        let stagePath = record.text("stage")
        let destParent = (record.text("destination") as NSString).deletingLastPathComponent
        let stageParent = (stagePath as NSString).deletingLastPathComponent
        let leaf = (stagePath as NSString).lastPathComponent
        guard stagePath.hasPrefix("/"), stageParent == destParent,
              leaf.hasPrefix(".droidbridge-"), leaf.count >= 16 else {
            return "Staging path does not match an app-owned transfer directory."
        }
        guard !stage.roots.isEmpty else {
            return "Original folder or volume identity is unavailable."
        }
        let hasDestParentRoot = stage.roots.contains { entry in
            entry.count >= 2 && String(describing: entry[0]) == dstSide && String(describing: entry[1]) == destParent
        }
        guard hasDestParentRoot else {
            return "Original parent folder identity is unavailable."
        }

        // Bind original Android device + boot continuity when either side is remote (REM-26).
        var boundSerial: String? = nil
        var boundTransport: String? = nil
        if srcSide == "remote" || dstSide == "remote" {
            let serial = report.text("serial")
            guard !serial.isEmpty else {
                return "Original Android device serial is unavailable; inspect manually."
            }
            guard let expectedBoot = stage.boot, !expectedBoot.isEmpty else {
                return "Original Android device boot identity is unavailable; inspect manually."
            }
            do {
                let bound = try NativeEngine.bindDeviceStrict(serial: serial, expectedBootID: expectedBoot)
                boundSerial = bound.serial
                boundTransport = bound.transportID
            } catch {
                return "Original Android device is unavailable or changed (\(error.localizedDescription))."
            }
        }

        if (try? checkRoots(serial: boundSerial, transportID: boundTransport, roots: stage.roots)) == nil {
            return "Original folder or volume identity changed."
        }
        guard let current = try? NativeEngine.getInfo(side: dstSide, serial: boundSerial, transportID: boundTransport, path: stagePath),
              NativeEngine.sameObject(stageInfo, current), !current.flag("link"), current.flag("directory") else {
            return "Staging identity changed or storage is inaccessible; inspect manually."
        }
        let stageEntries: [String]
        if dstSide == "local" {
            guard let list = try? FileManager.default.contentsOfDirectory(atPath: stagePath) else {
                return "Staging is inaccessible."
            }
            stageEntries = list
        } else {
            guard let list = try? NativeEngine.listRemote(serial: boundSerial ?? "", path: stagePath, transportID: boundTransport) else {
                return "Remote staging is inaccessible."
            }
            stageEntries = list.map { $0.text("name") }
        }
        let extra = Set(stageEntries).subtracting(["payload"])
        if !extra.isEmpty {
            return "May contain an original backup or unknown data; inspect manually."
        }
        if stageEntries.contains("payload") {
            let payloadPath = joinedPath(stagePath, "payload")
            guard let payloadInfo = try? NativeEngine.getInfo(side: dstSide, serial: boundSerial, transportID: boundTransport, path: payloadPath),
                  NativeEngine.sameObject(stage.payloadInfo, payloadInfo),
                  payloadInfo.flag("directory"), !payloadInfo.flag("link") else {
                return "Payload identity cannot be verified."
            }
            let names: [String]
            if dstSide == "local" {
                guard let list = try? FileManager.default.contentsOfDirectory(atPath: payloadPath) else {
                    return "Payload is inaccessible."
                }
                names = list
            } else {
                guard let list = try? NativeEngine.listRemote(serial: boundSerial ?? "", path: payloadPath, transportID: boundTransport) else {
                    return "Remote payload is inaccessible."
                }
                names = list.map { $0.text("name") }
            }
            let expectedName = (record.text("source") as NSString).lastPathComponent
            if !names.isEmpty {
                guard names.count == 1, ByteKey(names[0]) == ByteKey(expectedName),
                      let expectedLeafInfo = stage.leafInfo,
                      let stagedInfo = try? NativeEngine.getInfo(side: dstSide, serial: boundSerial, transportID: boundTransport, path: joinedPath(payloadPath, expectedName)),
                      !stagedInfo.flag("directory"), !stagedInfo.flag("link"), !stagedInfo.flag("special"),
                      NativeEngine.sameIdentity(expectedLeafInfo, stagedInfo) else {
                    return "Staged file identity cannot be verified; inspect manually."
                }
            }
        }
        guard let currentSrc = try? NativeEngine.getInfo(side: srcSide, serial: boundSerial, transportID: boundTransport, path: record.text("source")),
              NativeEngine.sameIdentity(sourceInfo, currentSrc) else {
            return "Original source cannot be verified."
        }
        return nil
    }

    /// Distinguishes proven absence (`ENOENT` under an accessible parent) from inaccessible/unmounted storage (REM-26).
    private func localStagePresence(_ stagePath: String) -> (provenAbsent: Bool, inaccessibleReason: String?) {
        var st = stat()
        if lstat(stagePath, &st) == 0 {
            return (false, nil)
        }
        let err = errno
        if err == ENOENT {
            let parent = (stagePath as NSString).deletingLastPathComponent
            var pst = stat()
            if lstat(parent, &pst) == 0 && access(parent, R_OK | X_OK) == 0 {
                return (true, nil)
            }
            return (false, "Parent storage is disconnected or inaccessible; recovery record retained.")
        }
        return (false, "Staging storage is inaccessible (\(String(cString: strerror(err)))); recovery record retained.")
    }

    func listRecoveryStaging(id: String) -> Record {
        lock.lock()
        let report = (job?.text("id") == id ? job : nil) ?? journal.readReport(id: id)
        lock.unlock()
        guard let report = report else { return ["items": [] as [Record], "remaining": 0] }
        let stages = journal.recoveryStages(id: id)
        var items: [Record] = []
        for (stagePath, stage) in stages.sorted(by: { $0.key < $1.key }) {
            let side = stage.record.text("event") == "retiring_source" ? report.text("source_side") : report.text("destination_side")
            if side == "local" {
                let presence = localStagePresence(stagePath)
                if presence.provenAbsent { continue }
                if let inaccessible = presence.inaccessibleReason {
                    items.append([
                        "id": sha256String(stagePath),
                        "path": stagePath,
                        "side": side,
                        "removable": false,
                        "inaccessible": true,
                        "reason": inaccessible
                    ])
                    continue
                }
            }
            let reason = partialCleanupEligibility(report: report, stage: stage)
            items.append([
                "id": sha256String(stagePath),
                "path": stagePath,
                "side": side,
                "removable": reason == nil,
                "reason": reason ?? "Verified disposable partial"
            ])
        }
        return ["items": Array(items.prefix(100)), "remaining": max(0, items.count - 100)]
    }

    func cleanupRecoveryStaging(jobID: String, stageID: String, confirmed: Bool) throws -> Record {
        guard confirmed else {
            throw NativeEngineError.commandFailed("Confirm removal of this disposable partial first.")
        }
        return try withOperationGate(kind: .cleanup) {
            guard let report = journal.readReport(id: jobID) else {
                throw NativeEngineError.commandFailed("Transfer record is unavailable.")
            }
            let stages = journal.recoveryStages(id: jobID)
            guard let (stagePath, stage) = stages.first(where: { sha256String($0.key) == stageID }) else {
                throw NativeEngineError.commandFailed("Recorded staging is unavailable.")
            }
            if let reason = partialCleanupEligibility(report: report, stage: stage) {
                throw NativeEngineError.commandFailed(reason)
            }
            let dstSide = report.text("destination_side")
            let srcSide = report.text("source_side")
            var boundSerial: String? = nil
            var boundTransport: String? = nil
            if srcSide == "remote" || dstSide == "remote" {
                let bound = try NativeEngine.bindDeviceStrict(serial: report.text("serial"), expectedBootID: stage.boot)
                boundSerial = bound.serial
                boundTransport = bound.transportID
            }

            let payloadPath = joinedPath(stagePath, "payload")
            if let curPayload = try NativeEngine.getInfo(side: dstSide, serial: boundSerial, transportID: boundTransport, path: payloadPath) {
                guard curPayload.flag("directory"), !curPayload.flag("link"),
                      NativeEngine.sameObject(stage.payloadInfo, curPayload) else {
                    throw NativeEngineError.storageChanged("Payload identity changed before cleanup; staging retained at \(stagePath).")
                }
                let expectedName = (stage.record.text("source") as NSString).lastPathComponent
                let stagedFile = joinedPath(payloadPath, expectedName)
                if let curLeaf = try NativeEngine.getInfo(side: dstSide, serial: boundSerial, transportID: boundTransport, path: stagedFile) {
                    guard !curLeaf.flag("directory"), !curLeaf.flag("link"), !curLeaf.flag("special"),
                          let expectedLeaf = stage.leafInfo,
                          NativeEngine.sameIdentity(expectedLeaf, curLeaf) else {
                        throw NativeEngineError.storageChanged("Staged file changed before cleanup; staging retained at \(stagePath).")
                    }
                    try NativeEngine.deleteItem(side: dstSide, path: stagedFile, directory: false, recursive: false, serial: boundSerial, transportID: boundTransport)
                }
                try NativeEngine.deleteItem(side: dstSide, path: payloadPath, directory: true, recursive: false, serial: boundSerial, transportID: boundTransport)
            }
            try NativeEngine.deleteItem(side: dstSide, path: stagePath, directory: true, recursive: false, serial: boundSerial, transportID: boundTransport)
            try NativeEngine.flushPath(side: dstSide, serial: boundSerial, transportID: boundTransport, path: (stagePath as NSString).deletingLastPathComponent)
            try journal.appendEvent(jobID: jobID, event: [
                "event": "stage_closed",
                "time": Date().timeIntervalSince1970,
                "stage": stagePath
            ])
            NativeEngine.logActivity("Disposable partial removed", details: ["side": dstSide])
            return listRecoveryStaging(id: jobID)
        }
    }

    /// Strict non-recursive transfer stage disposal (REM-11). Never falls back to recursive deletion.
    /// Verifies stage directory, payload directory, expected leaf (if any), and expected backup (only when `allowBackupDisposal == true`).
    private func disposeVerifiedTransferStage(
        side: String,
        serial: String?,
        transportID: String?,
        stage: String,
        expectedStageInfo: Record?,
        expectedPayloadInfo: Record?,
        expectedLeafName: String?,
        expectedLeafInfo: Record?,
        allowBackupDisposal: Bool,
        expectedBackupInfo: Record?
    ) throws {
        try NativeFaultHooks.beforeStageCleanup?(side, stage)
        guard let curStage = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: stage) else {
            return
        }
        guard let expectedStageInfo = expectedStageInfo,
              curStage.flag("directory"), !curStage.flag("link"),
              NativeEngine.sameObject(expectedStageInfo, curStage) else {
            throw NativeEngineError.storageChanged("Staging directory identity could not be verified at \(stage); retained for review.")
        }
        let stageEntries: [Record]
        if side == "local" {
            stageEntries = try NativeEngine.listLocal(path: stage, capacity: false).entries
        } else {
            stageEntries = try NativeEngine.listRemote(serial: serial ?? "", path: stage, transportID: transportID)
        }
        var hasPayload = false
        var hasBackup = false
        for entry in stageEntries {
            let name = entry.text("name")
            if name == "payload" {
                hasPayload = true
            } else if name == "original" && allowBackupDisposal {
                hasBackup = true
            } else {
                throw NativeEngineError.storageChanged("Unexpected item '\(name)' in staging directory \(stage); retained for review.")
            }
        }
        if hasBackup {
            let backupPath = joinedPath(stage, "original")
            guard let expectedBackup = expectedBackupInfo,
                  let curBackup = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: backupPath),
                  !curBackup.flag("directory"), !curBackup.flag("link"), !curBackup.flag("special"),
                  NativeEngine.sameIdentity(expectedBackup, curBackup) else {
                throw NativeEngineError.storageChanged("Backup identity could not be verified at \(backupPath); retained for review.")
            }
            try NativeEngine.deleteItem(side: side, path: backupPath, directory: false, recursive: false, serial: serial, transportID: transportID)
        }
        if hasPayload {
            let payloadPath = joinedPath(stage, "payload")
            guard let expectedPayload = expectedPayloadInfo,
                  let curPayload = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: payloadPath),
                  curPayload.flag("directory"), !curPayload.flag("link"),
                  NativeEngine.sameObject(expectedPayload, curPayload) else {
                throw NativeEngineError.storageChanged("Staging payload directory identity could not be verified at \(payloadPath); retained for review.")
            }
            let payloadEntries: [Record]
            if side == "local" {
                payloadEntries = try NativeEngine.listLocal(path: payloadPath, capacity: false).entries
            } else {
                payloadEntries = try NativeEngine.listRemote(serial: serial ?? "", path: payloadPath, transportID: transportID)
            }
            if !payloadEntries.isEmpty {
                guard payloadEntries.count == 1,
                      let expectedName = expectedLeafName,
                      ByteKey(payloadEntries[0].text("name")) == ByteKey(expectedName),
                      let expectedLeaf = expectedLeafInfo else {
                    throw NativeEngineError.storageChanged("Unexpected or unverified file in staging payload \(payloadPath); retained for review.")
                }
                let leafPath = joinedPath(payloadPath, expectedName)
                guard let curLeaf = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: leafPath),
                      !curLeaf.flag("directory"), !curLeaf.flag("link"), !curLeaf.flag("special"),
                      NativeEngine.sameIdentity(expectedLeaf, curLeaf) else {
                    throw NativeEngineError.storageChanged("Staged file identity changed at \(leafPath); retained for review.")
                }
                try NativeEngine.deleteItem(side: side, path: leafPath, directory: false, recursive: false, serial: serial, transportID: transportID)
            }
            try NativeEngine.deleteItem(side: side, path: payloadPath, directory: true, recursive: false, serial: serial, transportID: transportID)
        }
        try NativeEngine.deleteItem(side: side, path: stage, directory: true, recursive: false, serial: serial, transportID: transportID)
        try NativeEngine.flushPath(side: side, serial: serial, transportID: transportID, path: (stage as NSString).deletingLastPathComponent)
    }

    // MARK: - Edit lock

    func withEditLock<T>(_ work: () throws -> T) throws -> T {
        try withOperationGate(kind: .editing, work)
    }

    // MARK: - Conflicts

    /// Deadlock-free conflict wait: NEVER holds `conflictCond` while acquiring `lock`.
    private func waitConflict(source: Record, destination: Record, allowReplace: Bool) throws -> String {
        var options = ["skip", "keep", "cancel"]
        if allowReplace { options.insert("replace", at: 0) }
        lock.lock()
        let existingApply = job?.text("apply_action") ?? ""
        let ownerJobID = job?.text("id") ?? ""
        let ownerGen = activeGeneration
        lock.unlock()
        if options.contains(existingApply), existingApply != "cancel" {
            return existingApply
        }
        let conflict: Record = [
            "id": hexID(8),
            "source": source,
            "destination": destination,
            "options": options
        ]
        patchJob([
            "conflict": conflict,
            "decision": NSNull(),
            "detail": "Waiting for conflict resolution…",
            "percent": NSNull(),
            "speed": NSNull(),
            "eta": NSNull()
        ], expectedJobID: ownerJobID, expectedGeneration: ownerGen)

        while true {
            conflictCond.lock()
            let seenSignal = conflictSignalVersion
            conflictCond.unlock()

            lock.lock()
            let stillOwner = isOwnerLocked(jobID: ownerJobID, generation: ownerGen)
            let decided = job?["decision"] as? String
            let cancelled = job?.flag("cancel_requested") == true
            lock.unlock()

            if !stillOwner || cancelled {
                patchJob(["conflict": NSNull(), "decision": NSNull()], expectedJobID: ownerJobID, expectedGeneration: ownerGen)
                throw NativeEngineError.cancelled("Transfer cancelled.")
            }
            if let decided = decided {
                patchJob(["conflict": NSNull(), "decision": NSNull()], expectedJobID: ownerJobID, expectedGeneration: ownerGen)
                if decided == "cancel" {
                    throw NativeEngineError.cancelled("Transfer cancelled.")
                }
                return decided
            }

            conflictCond.lock()
            if conflictSignalVersion == seenSignal {
                conflictCond.wait(until: Date().addingTimeInterval(0.25))
            }
            conflictCond.unlock()
        }
    }

    func resolveConflict(body: Record) throws -> Record {
        lock.lock()
        guard var current = job,
              current.text("status") == "running",
              activeOwnerKind == .runningJob,
              let conflict = current["conflict"] as? Record,
              current["decision"] == nil || current["decision"] is NSNull,
              body.text("id") == conflict.text("id") else {
            lock.unlock()
            throw NativeEngineError.commandFailed("This conflict was already resolved.")
        }
        let options = conflict["options"] as? [String] ?? []
        let action = body.text("action")
        guard options.contains(action) else {
            lock.unlock()
            throw NativeEngineError.commandFailed("That action is not safe for these items.")
        }
        if body.flag("apply") && action != "cancel" {
            current["apply_action"] = action
        }
        current["decision"] = action
        if action == "cancel" { current["cancel_requested"] = true }
        job = current
        lock.unlock()
        NativeEngine.logActivity("Conflict resolved", details: [
            "action": action,
            "reason": body.flag("apply") ? "apply_all" : "single"
        ])
        signalConflictWaiters()
        return current
    }

    // MARK: - Transfer planning & execution

    private struct TransferPlan {
        let side1: String
        let side2: String
        let src: String
        let dst: String
        let serial: String?
        let names: [String]
        let sourcePaths: [String]?
        let move: Bool
        let verify: Bool
    }

    private func validateNoDestinationCollisions(names: [String], destinationSide: String, destination: String) throws {
        let caseInsensitive = NativeEngine.isCaseInsensitiveDestination(side: destinationSide, path: destination)
        var seenExact = Set<ByteKey>()
        var seenCanonical: [String: String] = [:]
        var seenFolded: [String: String] = [:]

        for name in names {
            let bk = ByteKey(name)
            if !seenExact.insert(bk).inserted {
                throw NativeEngineError.conflict("Ambiguous transfer plan: multiple selected items target the same destination name '\(name)'.")
            }
            let nfc = name.precomposedStringWithCanonicalMapping
            if let prior = seenCanonical[nfc], ByteKey(prior) != bk {
                throw NativeEngineError.conflict("Ambiguous transfer plan: canonically equivalent Unicode names collide at destination ('\(prior)' vs '\(name)').")
            }
            seenCanonical[nfc] = name

            if caseInsensitive {
                let folded = nfc.lowercased()
                if let prior = seenFolded[folded], ByteKey(prior) != bk {
                    throw NativeEngineError.conflict("Ambiguous transfer plan: case-folding destination cannot hold both '\(prior)' and '\(name)'.")
                }
                seenFolded[folded] = name
            }
        }
    }

    private func buildPlan(_ body: Record) throws -> TransferPlan {
        let side1 = body.text("source_side")
        let side2 = body.text("destination_side")
        guard ["local", "remote"].contains(side1), ["local", "remote"].contains(side2) else {
            throw NativeEngineError.invalidPath("Invalid pane.")
        }
        if body.flag("move") || body.text("operation") == "move" {
            throw NativeEngineError.commandFailed("Move/Cut transfers are not supported in DroidBridge 1.0. Copy files instead, then delete explicitly if needed.")
        }
        let verify = body.flag("verify")
        let dst = try NativeEngine.normalizePath(side: side2, path: body.text("destination"))
        let serial: String? = (side1 == "remote" || side2 == "remote") ? body.text("serial") : nil
        if let serial = serial, serial.isEmpty {
            throw NativeEngineError.commandFailed("Select a connected Android device.")
        }

        if let rawPaths = body["source_paths"] as? [String] {
            guard !rawPaths.isEmpty, rawPaths.count <= 10_000 else {
                throw NativeEngineError.commandFailed("Select files to copy from the expanded folders.")
            }
            var deduped: [String] = []
            var seen = Set<ByteKey>()
            for p in rawPaths {
                guard p.hasPrefix("/") else { throw NativeEngineError.invalidPath("File paths must be absolute.") }
                let norm = try NativeEngine.normalizePath(side: side1, path: p)
                if seen.insert(ByteKey(norm)).inserted { deduped.append(norm) }
            }
            let names = try deduped.map { try NativeEngine.validateItemName(($0 as NSString).lastPathComponent) }
            try validateNoDestinationCollisions(names: names, destinationSide: side2, destination: dst)
            let src = (deduped[0] as NSString).deletingLastPathComponent
            return TransferPlan(side1: side1, side2: side2, src: src, dst: dst, serial: serial,
                                names: names, sourcePaths: deduped, move: false, verify: verify)
        }

        let src = try NativeEngine.normalizePath(side: side1, path: body.text("source"))
        guard let rawNames = body["names"] as? [String], !rawNames.isEmpty, rawNames.count <= 10_000 else {
            throw NativeEngineError.commandFailed("Select between 1 and 10,000 files or folders.")
        }
        var names: [String] = []
        var seen = Set<ByteKey>()
        for n in rawNames {
            let valid = try NativeEngine.validateItemName(n)
            if seen.insert(ByteKey(valid)).inserted { names.append(valid) }
        }
        try validateNoDestinationCollisions(names: names, destinationSide: side2, destination: dst)
        return TransferPlan(side1: side1, side2: side2, src: src, dst: dst, serial: serial,
                            names: names, sourcePaths: nil, move: false, verify: verify)
    }

    /// Extracts top-level source identities from a persisted queue guard.
    private func extractAuthorizedSources(from guardRec: Record) -> [ByteKey: Record] {
        var map: [ByteKey: Record] = [:]
        for sg in guardRec.records("sources") {
            let srcPath = sg.text("path")
            let info = sg.record("info")
            if !srcPath.isEmpty && !info.isEmpty {
                map[ByteKey(srcPath)] = info
            }
        }
        return map
    }

    /// Captures top-level source identities for a direct transfer admission.
    private func captureDirectAuthorizedSources(plan: TransferPlan, transportID: String?) -> [ByteKey: Record] {
        var map: [ByteKey: Record] = [:]
        let sources = plan.sourcePaths ?? plan.names.map { joinedPath(plan.src, $0) }
        for source in sources {
            if let info = try? NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: source) {
                map[ByteKey(source)] = info
            }
        }
        return map
    }

    private func encodeAuthorizedSources(_ map: [ByteKey: Record]) -> [Record] {
        var out: [Record] = []
        out.reserveCapacity(map.count)
        for (k, info) in map {
            if let path = String(data: k.bytes, encoding: .utf8) {
                out.append(["path": path, "info": info])
            }
        }
        out.sort { Data($0.text("path").utf8).lexicographicallyPrecedes(Data($1.text("path").utf8)) }
        return out
    }

    private func recordReauthRequired(source: String, reason: String) {
        patchJob(["reauth_required": true, "reauth_reason": reason])
        try? journalEvent("reauth_required", details: ["source": source, "reason": reason])
    }

    func startJob(body: Record, exportKind: String? = nil, forcedJobID: String? = nil, expectedClaimToken: UInt64? = nil, authorizedGuard: Record? = nil) throws -> Record {
        let plan = try buildPlan(body)
        let id = (forcedJobID.flatMap { journal.isValidJobID($0) ? $0 : nil }) ?? hexID(8)
        lock.lock()
        guard !admissionClosed else {
            lock.unlock()
            throw NativeEngineError.commandFailed("DroidBridge is shutting down.")
        }
        if let expTok = expectedClaimToken, let qid = forcedJobID {
            let stillClaimed = !queuePaused
                && activeClaimToken == expTok
                && activeClaimQueueID == qid
                && queue.contains(where: { $0.text("id") == qid && $0.text("status") == "claimed" })
            guard stillClaimed else {
                lock.unlock()
                throw NativeEngineError.cancelled("Queued operation was paused, removed, or superseded before start.")
            }
        }
        guard activeOwnerKind == .none && !NativeADBManager.shared.isChanging && !isBusy() else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Finish or dismiss the current operation before starting another.")
        }
        let gen = allocateGenerationLocked()
        activeOwnerKind = .reservingJob
        activeGeneration = gen
        reservedJobID = id
        lock.unlock()

        var acquiredStoreLock = false
        var activated = false
        defer {
            if !activated {
                if acquiredStoreLock { storeLock.release() }
                lock.lock()
                if activeGeneration == gen && activeOwnerKind == .reservingJob {
                    activeOwnerKind = .none
                    reservedJobID = nil
                }
                lock.unlock()
            }
        }

        try storeLock.acquire(blocking: false)
        acquiredStoreLock = true

        var transportID: String?
        var strictBootID: String?
        var strictServerEP: String?
        var strictServerGen: String?
        if let serial = plan.serial {
            let bound = try NativeEngine.bindDeviceStrict(
                serial: serial,
                expectedTransport: body["transport_id"] as? String,
                expectedBootID: body["boot_id"] as? String,
                expectedServerEndpoint: authorizedGuard?["server_endpoint"] as? String,
                expectedServerGeneration: authorizedGuard?["server_generation"] as? String
            )
            transportID = bound.transportID
            strictBootID = bound.bootID
            strictServerEP = bound.serverEndpoint
            strictServerGen = bound.serverGeneration
        }

        var newJob: Record = [
            "id": id,
            "generation": NSNumber(value: gen),
            "status": "running",
            "direction": (plan.side1 == "local" && plan.side2 == "remote") ? "push" : (plan.side1 == "remote" && plan.side2 == "local") ? "pull" : plan.side1,
            "source_side": plan.side1,
            "destination_side": plan.side2,
            "source": plan.src,
            "destination": plan.dst,
            "serial": plan.serial ?? NSNull(),
            "transport_id": transportID ?? NSNull(),
            "operation": plan.move ? "move" : "copy",
            "total": plan.names.count,
            "finished": 0, "copied": 0, "skipped": 0, "failed": 0, "verified": 0, "resumed_bytes": 0,
            "current": "", "current_path": "", "current_size": NSNull(),
            "detail": "Preparing…", "percent": NSNull(), "speed": NSNull(), "eta": NSNull(),
            "cancel_requested": false, "pause_requested": false, "interrupted": false,
            "conflict": NSNull(), "decision": NSNull(), "apply_action": NSNull(),
            "log": [] as [String],
            "started": Date().timeIntervalSince1970,
            "journal": true
        ]
        if let qid = body["queue_id"] as? String, !qid.isEmpty {
            newJob["queue_id"] = qid
        } else if let forced = forcedJobID, !forced.isEmpty {
            newJob["queue_id"] = forced
        }
        if let exportKind = exportKind {
            newJob["export_kind"] = exportKind
            newJob["export_paths"] = plan.names.map { joinedPath(plan.dst, $0) }
            if exportKind == "preview" {
                newJob["max_file_bytes"] = NSNumber(value: Self.previewLimit)
            }
        }

        // Build or inherit end-to-end persisted authorization manifest BEFORE persisting `started` (F-01 / F-02 / V-03).
        // Preview exports use `max_file_bytes` growth enforcement (REM-28) and are strictly copy-only.
        let authorizedMap: [ByteKey: Record]
        if let g = authorizedGuard {
            authorizedMap = extractAuthorizedSources(from: g)
        } else if exportKind == "preview" {
            authorizedMap = [:]
        } else {
            authorizedMap = captureDirectAuthorizedSources(plan: plan, transportID: transportID)
        }

        // Persist initial `started` record (including authorized source/descendant identities) BEFORE activating the job in memory (REM-04 / F-01 / F-02).
        try journal.appendEvent(jobID: id, event: [
            "event": "started",
            "time": Date().timeIntervalSince1970,
            "job": newJob,
            "names": plan.names,
            "verify": plan.verify,
            "source_paths": plan.sourcePaths ?? NSNull(),
            "authorized_sources": encodeAuthorizedSources(authorizedMap)
        ])

        let previewParentPath = (plan.dst as NSString).deletingLastPathComponent
        let previewDirInfo: Record? = (exportKind == "preview") ? (try? NativeEngine.getInfo(side: "local", path: plan.dst)) : nil
        let previewParentInfo: Record? = (exportKind == "preview") ? (try? NativeEngine.getInfo(side: "local", path: previewParentPath)) : nil

        lock.lock()
        guard activeGeneration == gen && activeOwnerKind == .reservingJob && reservedJobID == id else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Operation reservation was superseded.")
        }
        if exportKind == "preview", let dirInfo = previewDirInfo, let parentInfo = previewParentInfo {
            previewDirectories[id] = PreviewRecord(
                dir: plan.dst,
                parentPath: previewParentPath,
                parentInfo: parentInfo,
                dirInfo: dirInfo,
                expectedNames: plan.names,
                expectedFiles: [:]
            )
        }
        job = newJob
        activeOwnerKind = .runningJob
        boundBootID = strictBootID
        boundServerEndpoint = strictServerEP
        boundServerGeneration = strictServerGen
        jobObservationFloorSeq = nextObservationSeq
        activeWorkersCount += 1
        if activeWorkersCount > maxConcurrentWorkersObserved { maxConcurrentWorkersObserved = activeWorkersCount }
        activated = true
        lock.unlock()

        NativeEngine.logActivity("Operation started", details: ["operation": plan.move ? "move" : "copy", "items": plan.names.count])

        workerQueue.async {
            self.runTransferWorker(plan: plan, transportID: transportID, resume: nil, jobID: id, generation: gen, authorizedSources: authorizedMap)
        }
        return newJob
    }

    private func establishTransferPlan(plan: TransferPlan, transportID: String?, roots: [[Any]]) throws -> [Record] {
        let sources = plan.sourcePaths ?? plan.names.map { joinedPath(plan.src, $0) }
        var entries: [Record] = []

        func enumerateDir(srcDir: String, dstDir: String, relPrefix: String) throws {
            try checkCancel()
            try checkRoots(serial: plan.serial, transportID: transportID, roots: roots)
            let kids: [Record]
            if plan.side1 == "local" {
                kids = try NativeEngine.listLocal(path: srcDir, capacity: false).entries
            } else {
                kids = try NativeEngine.listRemote(serial: plan.serial ?? "", path: srcDir, transportID: transportID)
            }
            let sorted = kids.sorted { Data($0.text("name").utf8).lexicographicallyPrecedes(Data($1.text("name").utf8)) }
            for kid in sorted {
                try checkCancel()
                let cname = kid.text("name")
                let childSrc = joinedPath(srcDir, cname)
                let childDst = joinedPath(dstDir, cname)
                let relPath = relPrefix.isEmpty ? cname : "\(relPrefix)/\(cname)"
                let info: Record
                if let idArr = kid["identity"] as? [Any], idArr.count >= 4 {
                    info = kid
                } else if let fetched = try NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: childSrc) {
                    info = fetched
                } else {
                    entries.append([
                        "source": childSrc,
                        "destination": childDst,
                        "relative_path": relPath,
                        "is_dir": false,
                        "missing": true
                    ])
                    continue
                }
                if info.flag("link") || info.flag("special") {
                    entries.append([
                        "source": childSrc,
                        "destination": childDst,
                        "relative_path": relPath,
                        "is_dir": false,
                        "is_special": true,
                        "source_info": info
                    ])
                } else if info.flag("directory") {
                    entries.append([
                        "source": childSrc,
                        "destination": childDst,
                        "relative_path": relPath,
                        "is_dir": true,
                        "source_info": info
                    ])
                    try enumerateDir(srcDir: childSrc, dstDir: childDst, relPrefix: relPath)
                } else {
                    entries.append([
                        "source": childSrc,
                        "destination": childDst,
                        "relative_path": relPath,
                        "is_dir": false,
                        "size": info["size"] ?? NSNumber(value: 0),
                        "source_info": info
                    ])
                }
            }
        }

        for source in sources {
            try checkCancel()
            try checkRoots(serial: plan.serial, transportID: transportID, roots: roots)
            let name = (source as NSString).lastPathComponent
            let dest = joinedPath(plan.dst, name)
            guard let info = try NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: source) else {
                entries.append([
                    "source": source,
                    "destination": dest,
                    "relative_path": name,
                    "is_dir": false,
                    "missing": true
                ])
                continue
            }
            if info.flag("link") || info.flag("special") {
                entries.append([
                    "source": source,
                    "destination": dest,
                    "relative_path": name,
                    "is_dir": false,
                    "is_special": true,
                    "source_info": info
                ])
            } else if info.flag("directory") {
                entries.append([
                    "source": source,
                    "destination": dest,
                    "relative_path": name,
                    "is_dir": true,
                    "source_info": info
                ])
                try enumerateDir(srcDir: source, dstDir: dest, relPrefix: name)
            } else {
                entries.append([
                    "source": source,
                    "destination": dest,
                    "relative_path": name,
                    "is_dir": false,
                    "size": info["size"] ?? NSNumber(value: 0),
                    "source_info": info
                ])
            }
        }

        let totalFiles = entries.filter { !$0.flag("is_dir") }.count
        try journalEvent("transfer_plan", details: [
            "entries": entries,
            "total_files": totalFiles
        ])
        return entries
    }

    private func remapDestination(_ dest: String, remaps: [(oldPrefix: String, newPrefix: String)]) -> String {
        var result = dest
        for (oldP, newP) in remaps {
            if result == oldP {
                result = newP
            } else if result.hasPrefix(oldP + "/") {
                result = newP + String(result.dropFirst(oldP.count))
            }
        }
        return result
    }

    private func isUnderSkippedPrefix(_ source: String, prefixes: [String]) -> Bool {
        for p in prefixes {
            if source == p || source.hasPrefix(p + "/") { return true }
        }
        return false
    }

    private func runTransferWorker(plan: TransferPlan, transportID: String?, resume: NativeJournal.ResumeManifest?, jobID: String, generation: UInt64, authorizedSources: [ByteKey: Record] = [:]) {
        var resumeState = resume
        defer {
            // Failsafe: guarantee ownership and store lock are released even on an unexpected exit path.
            var releaseLock = false
            lock.lock()
            if activeGeneration == generation && activeOwnerKind == .runningJob && reservedJobID == jobID {
                activeOwnerKind = .none
                reservedJobID = nil
                activeWorkersCount = max(0, activeWorkersCount - 1)
                releaseLock = true
            }
            lock.unlock()
            if releaseLock { storeLock.release() }
        }
        do {
            let sources = plan.sourcePaths ?? plan.names.map { joinedPath(plan.src, $0) }
            var rootPairs: [(String, String)] = []
            var seenRoots = Set<String>()
            for source in sources {
                let dir = (source as NSString).deletingLastPathComponent
                let key = "\(plan.side1)|\(dir)"
                if seenRoots.insert(key).inserted { rootPairs.append((plan.side1, dir)) }
            }
            let destKey = "\(plan.side2)|\(plan.dst)"
            if seenRoots.insert(destKey).inserted { rootPairs.append((plan.side2, plan.dst)) }

            let (roots, boot) = try captureRoots(serial: plan.serial, transportID: transportID, locations: rootPairs)
            if let old = resumeState, let oldRoots = old.roots {
                let bootMismatch = (plan.serial != nil) && (old.boot != nil) && (boot == nil || boot != old.boot)
                if !rootsEqual(oldRoots, roots) || bootMismatch {
                    throw NativeEngineError.storageChanged("Original device or storage identity cannot be verified. Recovery stopped.")
                }
            }
            lock.lock()
            let curServerGen = boundServerGeneration
            lock.unlock()
            try journalEvent("roots", details: ["roots": roots, "boot": boot ?? NSNull(), "server_generation": curServerGen ?? NSNull()])

            if plan.side1 == plan.side2 {
                let dstCanon = try NativeEngine.canonicalPath(side: plan.side2, serial: plan.serial, transportID: transportID, path: plan.dst)
                for source in sources {
                    try checkCancel()
                    if let info = try NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: source),
                       info.flag("directory"), !info.flag("link") {
                        let realSrc = try NativeEngine.canonicalPath(side: plan.side1, serial: plan.serial, transportID: transportID, path: source)
                        let trimmed = realSrc == "/" ? "/" : realSrc.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        let prefix = trimmed == "/" ? "/" : "/" + trimmed
                        if dstCanon == prefix || dstCanon.hasPrefix(prefix + "/") {
                            throw NativeEngineError.commandFailed("Cannot copy a folder into itself or one of its descendants.")
                        }
                    }
                }
            }

            if let savedApply = resumeState?.applyAction, !savedApply.isEmpty {
                patchJob(["apply_action": savedApply], expectedJobID: jobID, expectedGeneration: generation)
            }

            // Establish persisted file-based transfer plan at execution (1.0 Scope 2B / C-01),
            // or reuse the persisted plan on resume without silently adopting newly added files.
            let planEntries: [Record]
            if let persistedPlan = resumeState?.transferPlan, !persistedPlan.isEmpty {
                planEntries = persistedPlan
            } else {
                planEntries = try establishTransferPlan(plan: plan, transportID: transportID, roots: roots)
            }

            let totalFiles = planEntries.filter { !$0.flag("is_dir") }.count
            let totalDisplay = totalFiles > 0 ? totalFiles : planEntries.count
            patchJob(["total": totalDisplay], expectedJobID: jobID, expectedGeneration: generation)

            var folderRemaps: [(oldPrefix: String, newPrefix: String)] = []
            var skippedDirPrefixes: [String] = []
            var failedDirPrefixes: [String] = []
            var fileIndex = 0

            for entry in planEntries {
                try checkCancel()
                try checkRoots(serial: plan.serial, transportID: transportID, roots: roots)
                let source = entry.text("source")
                let rawDest = entry.text("destination")
                let isDir = entry.flag("is_dir")

                if isUnderSkippedPrefix(source, prefixes: failedDirPrefixes) {
                    if !isDir || totalFiles == 0 {
                        if !isDir { fileIndex += 1 }
                        try finishItem(outcome: "failed", path: source, reason: "Parent folder preparation failed.")
                    }
                    continue
                }
                if isUnderSkippedPrefix(source, prefixes: skippedDirPrefixes) {
                    if !isDir {
                        fileIndex += 1
                        try finishItem(outcome: "skipped", path: source, reason: "Parent folder skipped.")
                    }
                    continue
                }

                let dest = remapDestination(rawDest, remaps: folderRemaps)

                if isDir {
                    do {
                        try ensurePlannedDirectory(
                            plan: plan, transportID: transportID,
                            source: source, dest: dest, entry: entry,
                            roots: roots, resume: resumeState,
                            folderRemaps: &folderRemaps,
                            skippedDirPrefixes: &skippedDirPrefixes
                        )
                        if totalFiles == 0 && !isUnderSkippedPrefix(source, prefixes: skippedDirPrefixes) {
                            try finishItem(outcome: "copied", path: source)
                        }
                    } catch NativeEngineError.cancelled {
                        throw NativeEngineError.cancelled("Transfer cancelled.")
                    } catch NativeEngineError.storageChanged(let msg) {
                        throw NativeEngineError.storageChanged(msg)
                    } catch NativeEngineError.persistenceFailed(let msg) {
                        throw NativeEngineError.persistenceFailed(msg)
                    } catch NativeEngineError.lockHeld(let msg) {
                        throw NativeEngineError.lockHeld(msg)
                    } catch NativeEngineError.spaceExhausted(let msg) {
                        throw NativeEngineError.spaceExhausted(msg)
                    } catch {
                        failedDirPrefixes.append(source)
                        let hasFiles = planEntries.contains { !$0.flag("is_dir") && self.isUnderSkippedPrefix($0.text("source"), prefixes: [source]) }
                        if !hasFiles {
                            try finishItem(outcome: "failed", path: source, reason: error.localizedDescription)
                        }
                    }
                    continue
                }

                fileIndex += 1
                let progressLabel = "Copying file \(fileIndex) of \(totalFiles)"
                let srcKey = ByteKey(source)

                do {
                    // File-level resume: validate recorded completion evidence before skipping completed files (1.0 Scope 2C).
                    if try recoverPublishedFile(
                        side1: plan.side1, side2: plan.side2, serial: plan.serial, transportID: transportID,
                        source: source, dest: dest, roots: roots, resume: &resumeState
                    ) {
                        continue
                    }

                    // Previously skipped cleanly (e.g., user chose Skip or symlink); do not re-prompt on resume/retry.
                    if resumeState?.skippedSources.contains(srcKey) == true {
                        try finishItem(outcome: "skipped", path: source, reason: "Previously skipped.")
                        continue
                    }

                    let fileName = (source as NSString).lastPathComponent
                    patchJob([
                        "current": fileName,
                        "current_path": source,
                        "current_size": entry["size"] ?? NSNull(),
                        "detail": progressLabel,
                        "percent": totalFiles > 0 ? NSNumber(value: Int((Double(fileIndex - 1) / Double(totalFiles)) * 100.0)) : NSNull(),
                        "speed": NSNull(), "eta": NSNull()
                    ], expectedJobID: jobID, expectedGeneration: generation)

                    try journalEvent("file_state", details: [
                        "source": source,
                        "relative_path": entry.text("relative_path"),
                        "destination": dest,
                        "state": "transferring",
                        "index": fileIndex,
                        "total": totalFiles
                    ])

                    try copyPlannedFile(
                        plan: plan, transportID: transportID,
                        source: source, destRaw: dest, entry: entry,
                        progressLabel: progressLabel, fileIndex: fileIndex, totalFiles: totalFiles,
                        roots: roots, resume: resumeState
                    )
                } catch NativeEngineError.cancelled {
                    try? journalEvent("file_state", details: ["source": source, "state": "interrupted"])
                    throw NativeEngineError.cancelled("Transfer cancelled.")
                } catch NativeEngineError.storageChanged(let msg) {
                    try? journalEvent("file_state", details: ["source": source, "state": "interrupted", "reason": msg])
                    throw NativeEngineError.storageChanged(msg)
                } catch NativeEngineError.persistenceFailed(let msg) {
                    throw NativeEngineError.persistenceFailed(msg)
                } catch NativeEngineError.lockHeld(let msg) {
                    throw NativeEngineError.lockHeld(msg)
                } catch NativeEngineError.spaceExhausted(let msg) {
                    try? journalEvent("file_state", details: ["source": source, "state": "interrupted", "reason": msg])
                    throw NativeEngineError.spaceExhausted(msg)
                } catch {
                    try? journalEvent("file_state", details: ["source": source, "state": "failed", "reason": error.localizedDescription])
                    try finishItem(outcome: "failed", path: source, reason: error.localizedDescription)
                }
            }

            lock.lock()
            let curSnap = job ?? [:]
            lock.unlock()
            let terminal = deriveTerminalOutcome(for: curSnap, operation: "copy")
            patchJob(["status": terminal.status, "current": "", "detail": terminal.detail, "percent": terminal.percent, "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        } catch NativeEngineError.spaceExhausted(let msg) {
            logEvent(msg)
            lock.lock()
            let curCopied = job?.number("copied") ?? 0
            lock.unlock()
            let st = curCopied > 0 ? "partial" : "failed"
            patchJob(["status": st, "detail": msg, "space_error": msg, "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        } catch NativeEngineError.persistenceFailed(let msg) {
            logEvent(msg)
            patchJob(["status": "interrupted", "detail": msg, "persistence_error": msg, "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        } catch NativeEngineError.lockHeld(let msg) {
            logEvent(msg)
            patchJob(["status": "interrupted", "detail": msg, "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        } catch NativeEngineError.storageChanged(let msg) {
            logEvent(msg)
            patchJob(["status": "interrupted", "detail": msg, "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        } catch NativeEngineError.cancelled {
            lock.lock()
            let paused = job?.flag("pause_requested") == true
            lock.unlock()
            patchJob([
                "status": paused ? "paused" : "cancelled",
                "detail": paused ? "Paused. Completed copies retained; resume will validate them." : "Transfer cancelled. Completed copies were retained.",
                "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()
            ], expectedJobID: jobID, expectedGeneration: generation)
        } catch {
            logEvent(error.localizedDescription)
            patchJob(["status": "failed", "detail": error.localizedDescription, "percent": NSNull(), "speed": NSNull(), "eta": NSNull(), "conflict": NSNull(), "transition_state": NSNull()], expectedJobID: jobID, expectedGeneration: generation)
        }
    }

    private func uniqueName(side: String, serial: String?, transportID: String?, parent: String, name: String, isDir: Bool) throws -> String {
        let ns = name as NSString
        let ext = (isDir && !name.lowercased().hasSuffix(".m3u")) ? "" : ns.pathExtension
        let stem = ext.isEmpty ? name : ns.deletingPathExtension
        for i in 1...10_000 {
            let suffix = i == 1 ? " (copy)" : " (copy \(i))"
            let candidate = ext.isEmpty ? "\(stem)\(suffix)" : "\(stem)\(suffix).\(ext)"
            let path = joinedPath(parent, candidate)
            if try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: path) == nil {
                return path
            }
        }
        throw NativeEngineError.commandFailed("Unable to find a free copy name.")
    }

    private func reconcilePendingPublication(side1: String, side2: String, serial: String?, transportID: String?,
                                             source: String, info: Record?, record: Record, roots: [[Any]]) throws -> Record? {
        guard NativeEngine.sameIdentity(record["source_info"] as? Record, info) else {
            throw NativeEngineError.storageChanged("Source changed during interruption. Recovery stopped for review.")
        }
        let dest = record.text("destination")
        let stage = record.text("stage")
        var current = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: dest)
        if NativeEngine.sameIdentity(record["staged_info"] as? Record, current) {
            patchJob(["detail": "Checking interrupted publication…", "percent": NSNull()])
            let srcHash = try fileChecksum(side: side1, serial: serial, transportID: transportID, path: source)
            let dstHash = try fileChecksum(side: side2, serial: serial, transportID: transportID, path: dest)
            let recordedHash = record["sha256"] as? String
            if (recordedHash != nil && srcHash != recordedHash) || srcHash != dstHash {
                throw NativeEngineError.storageChanged("Interrupted publication failed verification. Original staging retained at \(stage).")
            }
            try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: dest)
            try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: (dest as NSString).deletingLastPathComponent)
            try NativeFaultHooks.afterPublicationBeforeAck?(source, dest, stage)
            let published: Record = [
                "source": source, "destination": dest, "stage": stage,
                "source_info": info ?? NSNull(), "destination_info": current ?? NSNull(), "sha256": srcHash
            ]
            try journalEvent("published", details: published)
            logEvent("Recovered completed publication; inspect any remaining staging at \(stage).")
            return published
        }
        let expected = record["expected"] as? Record
        if let exp = expected, current == nil {
            let backup = joinedPath(stage, "original")
            let original = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: backup)
            if NativeEngine.sameIdentity(exp, original) {
                try checkRoots(serial: serial, transportID: transportID, roots: roots)
                try journalEvent("restoring_backup", details: ["source": source, "destination": dest, "backup": backup])
                try NativeFaultHooks.beforeRollbackRename?(side2, backup, dest)
                try NativeEngine.safeRename(side: side2, serial: serial, transportID: transportID, src: backup, dst: dest)
                try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: (dest as NSString).deletingLastPathComponent)
                current = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: dest)
            }
        }
        if (expected == nil && current == nil) || NativeEngine.sameIdentity(expected, current) {
            try journalEvent("publication_retry", details: ["source": source, "destination": dest, "stage": stage])
            logEvent("Original destination retained; retrying interrupted file.")
            return nil
        }
        throw NativeEngineError.storageChanged("Destination changed during interrupted publication. Recovery stopped for review (staging at \(stage)).")
    }

    /// Exclusively relocates a verified move source into same-volume retirement staging, validates the retired
    /// regular file (identity + SHA-256 + stability) and destination, and unlinks ONLY the proven object (REM-09).
    /// Restores without overwrite or retains visibly on any mismatch.
    private func ensurePlannedDirectory(
        plan: TransferPlan, transportID: String?,
        source: String, dest: String, entry: Record,
        roots: [[Any]], resume: NativeJournal.ResumeManifest?,
        folderRemaps: inout [(oldPrefix: String, newPrefix: String)],
        skippedDirPrefixes: inout [String]
    ) throws {
        let srcKey = ByteKey(source)
        let srcInfo = entry["source_info"] as? Record
        if resume?.conflictDecisions[srcKey]?.text("action") == "skip" {
            skippedDirPrefixes.append(source)
            return
        }
        let existing = try NativeEngine.getInfo(side: plan.side2, serial: plan.serial, transportID: transportID, path: dest)
        let same = (plan.side1 == plan.side2) && NativeEngine.sameObject(srcInfo, existing)

        var targetDest = dest
        if let exp = existing {
            if !same && exp.flag("directory") && !exp.flag("link") {
                // Existing destination directory: merge cleanly.
                return
            }
            // Conflict (destination is a regular file/symlink, or copying folder onto itself).
            let decision: String
            var chosenFromManifest: String? = nil
            if let prior = resume?.conflictDecisions[srcKey] {
                decision = prior.text("action")
                chosenFromManifest = prior["chosen_destination"] as? String
            } else {
                let fallbackSrc: Record = srcInfo ?? ["name": (source as NSString).lastPathComponent, "path": source, "directory": true]
                decision = try waitConflict(source: fallbackSrc, destination: exp, allowReplace: false)
            }
            lock.lock()
            let currentApply = job?["apply_action"] as? String
            lock.unlock()
            if decision == "skip" {
                try journalEvent("conflict_decision", details: ["source": source, "action": "skip", "apply_action": currentApply ?? NSNull()])
                skippedDirPrefixes.append(source)
                return
            }
            if decision == "keep" {
                let uniqueDest = try chosenFromManifest ?? uniqueName(
                    side: plan.side2, serial: plan.serial, transportID: transportID,
                    parent: (dest as NSString).deletingLastPathComponent,
                    name: (source as NSString).lastPathComponent,
                    isDir: true
                )
                try journalEvent("conflict_decision", details: ["source": source, "action": "keep", "chosen_destination": uniqueDest, "apply_action": currentApply ?? NSNull()])
                folderRemaps.append((oldPrefix: dest, newPrefix: uniqueDest))
                targetDest = uniqueDest
            }
        }

        if (try NativeEngine.getInfo(side: plan.side2, serial: plan.serial, transportID: transportID, path: targetDest)) == nil {
            let parent = (targetDest as NSString).deletingLastPathComponent
            let name = (targetDest as NSString).lastPathComponent
            try NativeEngine.makeDirectory(side: plan.side2, base: parent, name: name, serial: plan.serial, transportID: transportID)
            try NativeEngine.flushPath(side: plan.side2, serial: plan.serial, transportID: transportID, path: parent)
        }
    }

    private func recoverPublishedFile(side1: String, side2: String, serial: String?, transportID: String?,
                                      source: String, dest: String, roots: [[Any]],
                                      resume: inout NativeJournal.ResumeManifest?) throws -> Bool {
        guard var manifest = resume else { return false }
        let srcKey = ByteKey(source)
        let curSrcInfo = try NativeEngine.getInfo(side: side1, serial: serial, transportID: transportID, path: source)

        var record = manifest.published[srcKey]
        if let pending = manifest.pendingPublications.removeValue(forKey: srcKey) {
            resume = manifest
            record = try reconcilePendingPublication(side1: side1, side2: side2, serial: serial, transportID: transportID,
                                                     source: source, info: curSrcInfo, record: pending, roots: roots)
        }
        guard let published = record else {
            return false
        }

        let publishedDest = published.text("destination").isEmpty ? dest : published.text("destination")
        let stage = published.text("stage")
        guard let currentDest = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: publishedDest),
              !currentDest.flag("directory"), !currentDest.flag("link"),
              NativeEngine.sameIdentity(published["destination_info"] as? Record, currentDest) else {
            // Destination missing or altered since publication: restart ONLY this file in a fresh staging location.
            logEvent("Previously published destination for \((source as NSString).lastPathComponent) could not be validated; restarting this file.")
            return false
        }

        if let recordedHash = published["sha256"] as? String, !recordedHash.isEmpty {
            patchJob(["detail": "Validating completed file…", "percent": NSNull()])
            let dstHash = try fileChecksum(side: side2, serial: serial, transportID: transportID, path: publishedDest)
            guard dstHash == recordedHash else {
                logEvent("Previously published destination SHA-256 mismatch for \((source as NSString).lastPathComponent); restarting this file.")
                return false
            }
        }

        if !stage.isEmpty, (try? NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: stage)) != nil {
            do {
                lock.lock()
                let curJobID = job?.text("id") ?? ""
                lock.unlock()
                let recordedStage = curJobID.isEmpty ? nil : journal.recoveryStages(id: curJobID)[stage]
                try disposeVerifiedTransferStage(
                    side: side2, serial: serial, transportID: transportID,
                    stage: stage,
                    expectedStageInfo: recordedStage?.record["stage_info"] as? Record,
                    expectedPayloadInfo: recordedStage?.payloadInfo,
                    expectedLeafName: (source as NSString).lastPathComponent,
                    expectedLeafInfo: recordedStage?.leafInfo,
                    allowBackupDisposal: true,
                    expectedBackupInfo: recordedStage?.backupInfo
                )
                try journalEvent("stage_closed", details: ["stage": stage])
            } catch {
                try? journalEvent("cleanup_failed", details: ["stage": stage, "error": error.localizedDescription])
                patchJob(["recovery_stage": stage])
                logEvent("Recovery staging retained at \(stage): \(error.localizedDescription)")
            }
        }
        try finishItem(outcome: "copied", path: source, reason: "Previously completed; verified without copying again.")
        return true
    }

    private func copyPlannedFile(
        plan: TransferPlan, transportID: String?,
        source: String, destRaw: String, entry: Record,
        progressLabel: String, fileIndex: Int, totalFiles: Int,
        roots: [[Any]], resume: NativeJournal.ResumeManifest?
    ) throws {
        let side1 = plan.side1
        let side2 = plan.side2
        let serial = plan.serial
        let verify = plan.verify

        if entry.flag("is_special") {
            try finishItem(outcome: "skipped", path: source, reason: "Symbolic links and special files are not copied.")
            return
        }
        guard let info = try NativeEngine.getInfo(side: side1, serial: serial, transportID: transportID, path: source) else {
            throw NativeEngineError.commandFailed("Source file no longer exists: \((source as NSString).lastPathComponent)")
        }
        if info.flag("link") || info.flag("special") {
            try finishItem(outcome: "skipped", path: source, reason: "Symbolic links and special files are not copied.")
            return
        }
        if info.flag("directory") {
            throw NativeEngineError.commandFailed("Expected regular file but found directory at \((source as NSString).lastPathComponent).")
        }

        // Enforce preview single-file max byte limit against growth (REM-28).
        lock.lock()
        let maxFileBytes = (job?["max_file_bytes"] as? NSNumber)?.int64Value
        let curServerGen = boundServerGeneration
        lock.unlock()
        if let maxBytes = maxFileBytes {
            let liveSize = (info["size"] as? NSNumber)?.int64Value ?? 0
            if liveSize > maxBytes {
                throw NativeEngineError.commandFailed("Preview file exceeds the 64 MiB limit (\(liveSize) bytes).")
            }
        }

        var dest = destRaw
        var expected = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: dest)
        let same = (side1 == side2) && NativeEngine.sameObject(info, expected)
        if let exp = expected {
            let allowReplace = !same && !exp.flag("directory") && !exp.flag("link") && !exp.flag("special")
            let decision = try waitConflict(source: info, destination: exp, allowReplace: allowReplace)
            lock.lock()
            let currentApply = job?["apply_action"] as? String
            lock.unlock()
            if decision == "skip" {
                try journalEvent("conflict_decision", details: ["source": source, "action": "skip", "apply_action": currentApply ?? NSNull()])
                try finishItem(outcome: "skipped", path: source, reason: "Conflict skipped.")
                return
            }
            if decision == "keep" {
                dest = try uniqueName(side: side2, serial: serial, transportID: transportID,
                                      parent: (dest as NSString).deletingLastPathComponent,
                                      name: info.text("name"), isDir: false)
                expected = nil
                try journalEvent("conflict_decision", details: ["source": source, "action": "keep", "chosen_destination": dest, "apply_action": currentApply ?? NSNull()])
            } else if decision == "replace" {
                try journalEvent("conflict_decision", details: ["source": source, "action": "replace", "apply_action": currentApply ?? NSNull()])
            }
        }

        let parent = (dest as NSString).deletingLastPathComponent
        let expectedSize = (info["size"] as? NSNumber)?.int64Value ?? 0

        // Authoritative destination & journal space preflight BEFORE staging (REM-22).
        try NativeEngine.checkJournalSpace()
        let stagingOverheadBytes: UInt64 = 64 * 1024
        let requiredBytes = UInt64(max(0, expectedSize)) &+ stagingOverheadBytes
        if let avail = NativeEngine.availableDestinationBytes(side: side2, serial: serial, transportID: transportID, path: parent) {
            if avail < requiredBytes {
                let targetLabel = side2 == "remote" ? "Android destination" : "Mac destination"
                let replaceNote = expected != nil ? " (replacement requires space for both the staged copy and temporary backup)" : ""
                let msg = "Not enough free space on \(targetLabel) for '\(info.text("name"))'\(replaceNote): need \(requiredBytes) bytes, \(avail) bytes available."
                patchJob(["space_error": msg, "detail": msg])
                throw NativeEngineError.spaceExhausted(msg)
            }
        } else {
            patchJob(["capacity_unknown": true])
            logEvent("Destination free space could not be verified for \(parent); proceeding cautiously.")
        }

        // Always use a fresh uniquely named staging directory (1.0 Scope 2H: never overwrite potentially active partials).
        let stageName = ".droidbridge-\(hexID(6))"
        let stage = joinedPath(parent, stageName)
        let payloadDir = joinedPath(stage, "payload")
        let staged = joinedPath(payloadDir, info.text("name"))
        try NativeEngine.makeDirectory(side: side2, base: parent, name: stageName, serial: serial, transportID: transportID, privateMode: true)
        try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: parent)
        let stageInfo = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: stage)
        try journalEvent("staging", details: [
            "source": source, "destination": dest, "stage": stage,
            "source_info": info, "expected": expected ?? NSNull(), "stage_info": stageInfo ?? NSNull()
        ])
        try NativeEngine.makeDirectory(side: side2, base: stage, name: "payload", serial: serial, transportID: transportID, privateMode: true)
        try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: stage)
        let payloadInfo = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: payloadDir)
        try journalEvent("staging_payload", details: ["stage": stage, "payload_info": payloadInfo ?? NSNull()])

        var stageAlreadyClosed = false
        var publicationReached = false
        var preserveStageForReview = false
        var recordedLeafInfo: Record? = nil
        var recordedBackupInfo: Record? = nil
        defer {
            if !stageAlreadyClosed {
                if publicationReached || preserveStageForReview {
                    lock.lock()
                    let existingStage = job?.text("recovery_stage") ?? ""
                    lock.unlock()
                    if existingStage.isEmpty {
                        patchJob(["recovery_stage": stage])
                    }
                    logEvent("IMPORTANT: recovery staging retained at \(stage). Inspect before removing it.")
                } else {
                    do {
                        try disposeVerifiedTransferStage(
                            side: side2, serial: serial, transportID: transportID,
                            stage: stage,
                            expectedStageInfo: stageInfo,
                            expectedPayloadInfo: payloadInfo,
                            expectedLeafName: info.text("name"),
                            expectedLeafInfo: recordedLeafInfo,
                            allowBackupDisposal: false,
                            expectedBackupInfo: nil
                        )
                        try journalEvent("stage_closed", details: ["stage": stage])
                    } catch {
                        try? journalEvent("cleanup_failed", details: ["stage": stage, "error": error.localizedDescription])
                        patchJob(["recovery_stage": stage])
                        logEvent("Temporary folder retained for review at \(stage): \(error.localizedDescription)")
                    }
                }
            }
        }

        try NativeFaultHooks.beforeStagedCopy?(side2, stage, staged)
        let copyStart = Date()
        patchJob(["detail": progressLabel, "percent": NSNull(), "speed": NSNull(), "eta": NSNull()])
        if side1 == "local" && side2 == "remote", let serial = serial {
            try NativeTransfer.pushFile(
                localPath: source, remotePath: staged, serial: serial, transportID: transportID, verify: false,
                shouldCancel: { [weak self] in self?.isCancelRequested() == true },
                onProcess: { [weak self] p in self?.registerActiveProcess(p) },
                onProcessExited: { [weak self] in self?.clearActiveProcess() }
            )
        } else if side1 == "remote" && side2 == "local", let serial = serial {
            try NativeTransfer.pullFile(
                remotePath: source, localPath: staged, serial: serial, transportID: transportID, verify: false,
                shouldCancel: { [weak self] in self?.isCancelRequested() == true },
                onProcess: { [weak self] p in self?.registerActiveProcess(p) },
                onProcessExited: { [weak self] in self?.clearActiveProcess() }
            )
        } else if side1 == "local" && side2 == "local" {
            try NativeTransfer.copyLocalFile(
                source: source, destination: staged, verify: false, maxBytes: maxFileBytes,
                shouldCancel: { [weak self] in self?.isCancelRequested() == true },
                onProgress: { [weak self] written in
                    guard let self = self, expectedSize > 0 else { return }
                    let pct = min(100, Int((Double(written) / Double(expectedSize)) * 100.0))
                    let elapsed = max(0.05, Date().timeIntervalSince(copyStart))
                    let speed = Double(written) / elapsed
                    let eta = speed > 0 ? max(0.0, Double(expectedSize - written) / speed) : nil
                    self.patchJob([
                        "percent": NSNumber(value: pct),
                        "speed": NSNumber(value: speed),
                        "eta": eta.map { NSNumber(value: $0) } ?? NSNull()
                    ])
                }
            )
        } else if let serial = serial {
            _ = try NativeEngine.adbShell(
                serial: serial, transportID: transportID,
                command: "cp -p -- \(NativeEngine.shellQuote(source)) \(NativeEngine.shellQuote(staged))",
                timeout: 86400,
                expectedServerGeneration: curServerGen,
                shouldCancel: { [weak self] in self?.isCancelRequested() == true },
                onProcess: { [weak self] p in self?.registerActiveProcess(p) },
                onProcessExited: { [weak self] in self?.clearActiveProcess() }
            )
        }

        // Writer stopped cleanly; record leaf identity and writer_stopped proof before verification/cleanup.
        if let leafSnapshot = try? NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: staged),
           !leafSnapshot.flag("directory"), !leafSnapshot.flag("link"), !leafSnapshot.flag("special") {
            recordedLeafInfo = leafSnapshot
            try? journalEvent("staging_leaf", details: [
                "stage": stage,
                "leaf": staged,
                "leaf_info": leafSnapshot,
                "writer_stopped": true
            ])
        }

        try checkCancel()
        try checkRoots(serial: serial, transportID: transportID, roots: roots)
        guard let actual = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: staged),
              !actual.flag("directory"), !actual.flag("link"),
              (actual["size"] as? NSNumber)?.int64Value == (info["size"] as? NSNumber)?.int64Value else {
            throw NativeEngineError.commandFailed("Staged file size differs from source; original retained.")
        }
        if let maxBytes = maxFileBytes, ((actual["size"] as? NSNumber)?.int64Value ?? 0) > maxBytes {
            throw NativeEngineError.commandFailed("Staged preview file exceeded the 64 MiB limit; original retained.")
        }

        // Balanced verification (1.0 Scope 2D):
        // - Ordinary copies: size match required; SHA-256 when user full-verification preference is enabled.
        // - Replacements: mandatory SHA-256 verification BEFORE touching the existing destination.
        let requireFinalSHA = verify || (expected != nil)
        let verificationLevel = requireFinalSHA ? "sha256" : "size"
        var digest: String? = nil
        if requireFinalSHA {
            patchJob(["detail": "\(progressLabel) · Verifying SHA-256…", "percent": NSNull()])
            let srcHash = try fileChecksum(side: side1, serial: serial, transportID: transportID, path: source)
            let dstHash = try fileChecksum(side: side2, serial: serial, transportID: transportID, path: staged)
            guard srcHash == dstHash else {
                throw NativeEngineError.commandFailed("SHA-256 mismatch; destination was not published.")
            }
            digest = srcHash
            lock.lock()
            if var cur = job { cur["verified"] = cur.number("verified") + 1; job = cur }
            lock.unlock()
        }

        guard NativeEngine.sameIdentity(info, try NativeEngine.getInfo(side: side1, serial: serial, transportID: transportID, path: source)) else {
            throw NativeEngineError.commandFailed("Source changed during transfer; destination was not published.")
        }

        try checkCancel()
        try checkRoots(serial: serial, transportID: transportID, roots: roots)
        if let expected = expected,
           !NativeEngine.sameIdentity(expected, try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: dest)) {
            throw NativeEngineError.conflict("Destination changed before replacement; original retained.")
        }
        do {
            try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: staged)
            try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: payloadDir)
            try journalEvent("publishing", details: [
                "source": source, "destination": dest, "stage": stage, "staged": staged,
                "source_info": info, "staged_info": actual, "expected": expected ?? NSNull(),
                "sha256": digest ?? NSNull(), "verification_level": verificationLevel
            ])
        } catch {
            preserveStageForReview = true
            throw error
        }

        publicationReached = true

        if let expected = expected {
            let backup = joinedPath(stage, "original")
            try NativeEngine.safeRename(side: side2, serial: serial, transportID: transportID, src: dest, dst: backup,
                                        expectedSrcInfo: expected, expectedServerGeneration: curServerGen)
            do {
                try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: stage)
                try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: parent)
                guard let backupInfo = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: backup),
                      NativeEngine.sameIdentity(expected, backupInfo) else {
                    throw NativeEngineError.conflict("Destination changed before replacement; original retained.")
                }
                recordedBackupInfo = backupInfo
                try journalEvent("backup_created", details: [
                    "source": source, "destination": dest, "stage": stage,
                    "backup": backup, "backup_info": backupInfo
                ])
                try checkRoots(serial: serial, transportID: transportID, roots: roots)
                try NativeEngine.safeRename(side: side2, serial: serial, transportID: transportID, src: staged, dst: dest,
                                            expectedSrcInfo: actual, expectedServerGeneration: curServerGen)
            } catch {
                do {
                    if (try? NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: backup)) != nil {
                        try NativeFaultHooks.beforeRollbackRename?(side2, backup, dest)
                        try NativeEngine.safeRename(side: side2, serial: serial, transportID: transportID, src: backup, dst: dest,
                                                    expectedSrcInfo: recordedBackupInfo, expectedServerGeneration: curServerGen)
                        try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: parent)
                    }
                } catch let rollbackError {
                    throw NativeEngineError.storageChanged(
                        "Publication failed (\(error.localizedDescription)) and restoring original failed (\(rollbackError.localizedDescription)). Original destination backup is retained at \(backup)."
                    )
                }
                throw error
            }
        } else {
            try NativeEngine.safeRename(side: side2, serial: serial, transportID: transportID, src: staged, dst: dest,
                                        expectedSrcInfo: actual, expectedServerGeneration: curServerGen)
        }

        // Flush published destination and parent directory, then verify identity & required digest.
        try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: dest)
        try NativeEngine.flushPath(side: side2, serial: serial, transportID: transportID, path: parent)
        try checkRoots(serial: serial, transportID: transportID, roots: roots)
        guard let publishedInfo = try NativeEngine.getInfo(side: side2, serial: serial, transportID: transportID, path: dest),
              NativeEngine.sameIdentity(actual, publishedInfo) else {
            throw NativeEngineError.storageChanged("Published destination identity changed. Recovery staging retained at \(stage).")
        }
        if requireFinalSHA {
            let publishedHash = try fileChecksum(side: side2, serial: serial, transportID: transportID, path: dest)
            guard let expectedDigest = digest, publishedHash == expectedDigest else {
                throw NativeEngineError.storageChanged("Published destination SHA-256 verification failed. Original and recovery staging retained at \(stage).")
            }
        }
        try NativeFaultHooks.afterPublicationBeforeAck?(source, dest, stage)

        try journalEvent("published", details: [
            "source": source, "destination": dest, "stage": stage,
            "source_info": info, "destination_info": publishedInfo,
            "sha256": digest ?? NSNull(), "verification_level": verificationLevel
        ])

        // If preview export, record published file identity and SHA-256 for verified cleanup (REM-11).
        if side2 == "local" {
            lock.lock()
            let curJobID = job?.text("id") ?? ""
            let isTrackedPreview = !curJobID.isEmpty && previewDirectories[curJobID] != nil
            let previewDir = previewDirectories[curJobID]?.dir
            lock.unlock()
            if isTrackedPreview, let previewDir = previewDir,
               (dest as NSString).deletingLastPathComponent == previewDir {
                let previewDigest = try digest ?? NativeTransfer.sha256Local(path: dest)
                let leafName = (dest as NSString).lastPathComponent
                lock.lock()
                if var pRec = previewDirectories[curJobID] {
                    pRec.expectedFiles[ByteKey(leafName)] = (name: leafName, info: publishedInfo, sha256: previewDigest)
                    previewDirectories[curJobID] = pRec
                }
                lock.unlock()
            }
        }

        // Dispose staging/backup only after durable publication, using verified non-recursive removal (REM-11).
        do {
            try disposeVerifiedTransferStage(
                side: side2, serial: serial, transportID: transportID,
                stage: stage,
                expectedStageInfo: stageInfo,
                expectedPayloadInfo: payloadInfo,
                expectedLeafName: info.text("name"),
                expectedLeafInfo: recordedLeafInfo,
                allowBackupDisposal: true,
                expectedBackupInfo: recordedBackupInfo
            )
            try journalEvent("stage_closed", details: ["stage": stage])
            stageAlreadyClosed = true
        } catch {
            try? journalEvent("cleanup_failed", details: ["stage": stage, "error": error.localizedDescription])
            patchJob(["recovery_stage": stage])
            logEvent("Published successfully, but staging cleanup requires review at \(stage): \(error.localizedDescription)")
            stageAlreadyClosed = true
        }
        try journalEvent("file_state", details: ["source": source, "state": "completed", "verification_level": verificationLevel])
        try finishItem(outcome: "copied", path: source, reason: "")
    }

    // MARK: - Delete

    func startDelete(body: Record) throws -> Record {
        guard body.flag("confirmed") else {
            throw NativeEngineError.commandFailed("Deletion must be explicitly confirmed.")
        }
        let side = body.text("side")
        let base = try NativeEngine.normalizePath(side: side, path: body.text("base"))
        let serial: String? = (side == "remote") ? body.text("serial") : nil
        guard let rawNames = body["names"] as? [String], !rawNames.isEmpty else {
            throw NativeEngineError.commandFailed("Select items to delete.")
        }
        let names = try rawNames.map { try NativeEngine.validateItemName($0) }
        let id = hexID(8)

        lock.lock()
        guard !admissionClosed else {
            lock.unlock()
            throw NativeEngineError.commandFailed("DroidBridge is shutting down.")
        }
        guard activeOwnerKind == .none && !NativeADBManager.shared.isChanging && !isBusy() else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Finish or dismiss the current operation before starting another.")
        }
        let gen = allocateGenerationLocked()
        activeOwnerKind = .reservingJob
        activeGeneration = gen
        reservedJobID = id
        lock.unlock()

        var acquiredStoreLock = false
        var activated = false
        defer {
            if !activated {
                if acquiredStoreLock { storeLock.release() }
                lock.lock()
                if activeGeneration == gen && activeOwnerKind == .reservingJob {
                    activeOwnerKind = .none
                    reservedJobID = nil
                }
                lock.unlock()
            }
        }

        try storeLock.acquire(blocking: false)
        acquiredStoreLock = true

        var transportID: String?
        var strictBootID: String?
        var strictServerEP: String?
        var strictServerGen: String?
        if let serial = serial {
            let bound = try NativeEngine.bindDeviceStrict(
                serial: serial,
                expectedTransport: body["transport_id"] as? String,
                expectedBootID: body["boot_id"] as? String
            )
            transportID = bound.transportID
            strictBootID = bound.bootID
            strictServerEP = bound.serverEndpoint
            strictServerGen = bound.serverGeneration
        }

        // Bind parent root, canonical path, device/mount, and every confirmed item BEFORE activation (REM-07).
        let (roots, boot) = try captureRoots(serial: serial, transportID: transportID, locations: [(side, base)])
        if let expectedParentID = body["parent_identity"] as? [Any], expectedParentID.count >= 2,
           let rootID = roots.first?[3] as? [Any], rootID.count >= 2 {
            if String(describing: expectedParentID[0]) != String(describing: rootID[0])
                || String(describing: expectedParentID[1]) != String(describing: rootID[1]) {
                throw NativeEngineError.storageChanged("Parent folder changed after delete confirmation. Deletion aborted.")
            }
        }
        let confirmedMap: [String: Record] = {
            var map: [String: Record] = [:]
            for item in body.records("confirmed_items") {
                let n = item.text("name")
                if !n.isEmpty { map[n] = item }
            }
            return map
        }()
        var boundItems: [(name: String, path: String, info: Record?)] = []
        var intentRecords: [Record] = []
        for name in names {
            let path = joinedPath(base, name)
            let maybeInfo = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: path)
            if maybeInfo == nil {
                if confirmedMap[name] != nil {
                    throw NativeEngineError.storageChanged("Selected item '\(name)' is no longer available after confirmation. Deletion aborted.")
                }
                boundItems.append((name, path, nil))
                intentRecords.append(["name": name, "path": path, "info": NSNull()])
                continue
            }
            let info = try NativeEngine.protectDelete(side: side, serial: serial, transportID: transportID, path: path)
            if let confirmed = confirmedMap[name] {
                if let expID = confirmed["identity"] as? [Any], !expID.isEmpty {
                    guard NativeEngine.sameIdentity(confirmed, info) else {
                        throw NativeEngineError.storageChanged("Selected item '\(name)' changed after confirmation. Deletion aborted.")
                    }
                } else {
                    if confirmed.flag("directory") != info.flag("directory") || confirmed.flag("link") != info.flag("link") {
                        throw NativeEngineError.storageChanged("Selected item '\(name)' type changed after confirmation. Deletion aborted.")
                    }
                    if !info.flag("directory"),
                       let cSize = (confirmed["size"] as? NSNumber)?.int64Value,
                       let iSize = (info["size"] as? NSNumber)?.int64Value, cSize != iSize {
                        throw NativeEngineError.storageChanged("Selected item '\(name)' size changed after confirmation. Deletion aborted.")
                    }
                    if let cMod = (confirmed["modified"] as? NSNumber)?.int64Value,
                       let iMod = (info["modified"] as? NSNumber)?.int64Value, cMod != iMod {
                        throw NativeEngineError.storageChanged("Selected item '\(name)' modification time changed after confirmation. Deletion aborted.")
                    }
                }
            }
            boundItems.append((name, path, info))
            intentRecords.append(["name": name, "path": path, "info": info])
        }

        let newJob: Record = [
            "id": id, "generation": NSNumber(value: gen), "status": "running", "direction": side,
            "source_side": side, "destination_side": side, "source": base, "destination": base,
            "serial": serial ?? NSNull(), "transport_id": transportID ?? NSNull(),
            "operation": "delete", "total": names.count, "finished": 0, "copied": 0, "skipped": 0, "failed": 0,
            "current": "", "current_path": "", "detail": "Permanently deleting…",
            "percent": NSNull(), "cancel_requested": false, "log": [] as [String],
            "started": Date().timeIntervalSince1970, "journal": true
        ]

        // Persist `started`, `roots`, and `delete_intent` BEFORE activating delete worker (REM-07).
        try journal.appendEvent(jobID: id, event: [
            "event": "started",
            "time": Date().timeIntervalSince1970,
            "job": newJob,
            "names": names,
            "verify": false
        ])
        try journal.appendEvent(jobID: id, event: [
            "event": "roots",
            "time": Date().timeIntervalSince1970,
            "roots": roots,
            "boot": boot ?? NSNull()
        ])
        try journal.appendEvent(jobID: id, event: [
            "event": "delete_intent",
            "time": Date().timeIntervalSince1970,
            "items": intentRecords
        ])

        lock.lock()
        guard activeGeneration == gen && activeOwnerKind == .reservingJob && reservedJobID == id else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Operation reservation was superseded.")
        }
        job = newJob
        activeOwnerKind = .runningJob
        boundBootID = strictBootID
        boundServerEndpoint = strictServerEP
        boundServerGeneration = strictServerGen
        jobObservationFloorSeq = nextObservationSeq
        activeWorkersCount += 1
        if activeWorkersCount > maxConcurrentWorkersObserved { maxConcurrentWorkersObserved = activeWorkersCount }
        activated = true
        lock.unlock()

        workerQueue.async {
            defer {
                var releaseLock = false
                self.lock.lock()
                if self.activeGeneration == gen && self.activeOwnerKind == .runningJob && self.reservedJobID == id {
                    self.activeOwnerKind = .none
                    self.reservedJobID = nil
                    self.boundBootID = nil
                    self.boundServerEndpoint = nil
                    self.boundServerGeneration = nil
                    self.activeWorkersCount = max(0, self.activeWorkersCount - 1)
                    releaseLock = true
                }
                self.lock.unlock()
                if releaseLock { self.storeLock.release() }
            }
            do {
                for bound in boundItems {
                    // Preserve documented stop-between-items contract.
                    try self.checkCancel()
                    try self.checkRoots(serial: serial, transportID: transportID, roots: roots)
                    if let serial = serial, let expectedBoot = boot {
                        let currentBoot = NativeEngine.androidBootID(serial: serial, transportID: transportID)
                        if currentBoot != expectedBoot {
                            throw NativeEngineError.storageChanged("Original Android device rebooted or changed. Deletion stopped.")
                        }
                    }
                    self.patchJob(["current": bound.name, "current_path": bound.path, "detail": "Permanently deleting…"], expectedJobID: id, expectedGeneration: gen)
                    // V-02: NEVER delete a path that had no admitted object identity at confirmation/admission time!
                    guard let expectedInfo = bound.info else {
                        try self.finishItem(outcome: "failed", path: bound.path, reason: "Item no longer existed when deletion was confirmed.")
                        continue
                    }
                    do {
                        try NativeFaultHooks.beforeDeleteItem?(side, bound.path)
                        // Re-verify protected root, mount boundary, and exact item identity immediately before mutation.
                        let currentInfo = try NativeEngine.protectDelete(side: side, serial: serial, transportID: transportID, path: bound.path)
                        guard NativeEngine.sameIdentity(expectedInfo, currentInfo) else {
                            throw NativeEngineError.storageChanged("Item '\(bound.name)' changed or was replaced after confirmation; deletion stopped.")
                        }
                        try self.journalEvent("deleting", details: ["path": bound.path, "info": currentInfo])
                        self.lock.lock()
                        let delServerGen = self.boundServerGeneration
                        self.lock.unlock()
                        try NativeEngine.deleteItem(side: side, path: bound.path, directory: currentInfo.flag("directory"), recursive: true, serial: serial, transportID: transportID, expectedInfo: currentInfo, expectedServerGeneration: delServerGen)
                        try NativeEngine.flushPath(side: side, serial: serial, transportID: transportID, path: base)
                        try self.finishItem(outcome: "copied", path: bound.path, reason: "Deleted.")
                    } catch NativeEngineError.cancelled {
                        throw NativeEngineError.cancelled("Stopped before the next item.")
                    } catch NativeEngineError.storageChanged(let msg) {
                        throw NativeEngineError.storageChanged(msg)
                    } catch NativeEngineError.persistenceFailed(let msg) {
                        throw NativeEngineError.persistenceFailed(msg)
                    } catch NativeEngineError.lockHeld(let msg) {
                        throw NativeEngineError.lockHeld(msg)
                    } catch {
                        try self.finishItem(outcome: "failed", path: bound.path, reason: error.localizedDescription)
                    }
                }
                self.lock.lock()
                let curSnap = self.job ?? [:]
                self.lock.unlock()
                let terminal = self.deriveTerminalOutcome(for: curSnap, operation: "delete")
                self.patchJob(["status": terminal.status, "current": "", "detail": terminal.detail, "percent": terminal.percent], expectedJobID: id, expectedGeneration: gen)
            } catch NativeEngineError.storageChanged(let msg) {
                self.logEvent(msg)
                self.patchJob(["status": "interrupted", "detail": msg, "percent": NSNull()], expectedJobID: id, expectedGeneration: gen)
            } catch NativeEngineError.persistenceFailed(let msg) {
                self.logEvent(msg)
                self.patchJob(["status": "interrupted", "detail": msg, "persistence_error": msg, "percent": NSNull()], expectedJobID: id, expectedGeneration: gen)
            } catch NativeEngineError.cancelled {
                self.patchJob(["status": "cancelled", "detail": "Stopped before the next item. Deleted items cannot be restored.", "percent": NSNull()], expectedJobID: id, expectedGeneration: gen)
            } catch {
                self.patchJob(["status": "failed", "detail": error.localizedDescription, "percent": NSNull()], expectedJobID: id, expectedGeneration: gen)
            }
        }
        return newJob
    }

    // MARK: - Job controls

    func pauseJob() throws -> Record {
        lock.lock()
        guard var current = job, current.text("status") == "running",
              activeOwnerKind == .runningJob,
              ["copy", "move"].contains(current.text("operation")) else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Only a running transfer can be paused.")
        }
        current["pause_requested"] = true
        current["cancel_requested"] = true
        current["transition_state"] = "pausing"
        current["detail"] = "Pausing safely…"
        job = current
        let proc = activeProcessGracefulCancel ? nil : activeProcess
        lock.unlock()
        if let proc = proc, proc.isRunning { proc.terminate() }
        signalConflictWaiters()
        return current
    }

    func cancelJob() -> Record? {
        lock.lock()
        if var current = job, current.text("status") == "running", activeOwnerKind == .runningJob {
            current["cancel_requested"] = true
            current["transition_state"] = "stopping"
            current["detail"] = "Stopping safely…"
            job = current
            let proc = activeProcessGracefulCancel ? nil : activeProcess
            lock.unlock()
            if let proc = proc, proc.isRunning { proc.terminate() }
            signalConflictWaiters()
            return current
        }
        let snap = job
        lock.unlock()
        return snap
    }

    func discardJob() throws -> Record {
        lock.lock()
        guard activeOwnerKind == .none && !NativeADBManager.shared.isChanging else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Another transition is already in progress.")
        }
        guard let current = job, ["paused", "interrupted"].contains(current.text("status")) else {
            lock.unlock()
            throw NativeEngineError.commandFailed("No interrupted operation to dismiss.")
        }
        let id = current.text("id")
        let gen = allocateGenerationLocked()
        activeOwnerKind = .reservingJob
        activeGeneration = gen
        reservedJobID = id
        lock.unlock()

        var acquiredStoreLock = false
        defer {
            if acquiredStoreLock { storeLock.release() }
            lock.lock()
            if activeGeneration == gen && activeOwnerKind == .reservingJob {
                activeOwnerKind = .none
                reservedJobID = nil
            }
            lock.unlock()
        }
        try storeLock.acquire(blocking: false)
        acquiredStoreLock = true

        lock.lock()
        guard var updated = job, updated.text("id") == id else {
            lock.unlock()
            throw NativeEngineError.commandFailed("No interrupted operation to dismiss.")
        }
        updated["status"] = "cancelled"
        updated["interrupted"] = false
        updated["can_retry"] = false
        updated["detail"] = "Recovery dismissed. Completed files and recoverable staging were retained."
        let hasJournal = updated.flag("journal")
        let snap = updated
        lock.unlock()

        if hasJournal && !id.isEmpty {
            try journal.appendEvent(jobID: id, event: [
                "event": "discarded",
                "time": Date().timeIntervalSince1970,
                "job": snap
            ])
        }
        lock.lock()
        if job?.text("id") == id && activeGeneration == gen {
            job = snap
        }
        lock.unlock()
        NativeEngine.logActivity("Recovery dismissed")
        return jobSnapshot() ?? [:]
    }

    func resumeJob() throws -> Record {
        lock.lock()
        guard !admissionClosed else {
            lock.unlock()
            throw NativeEngineError.commandFailed("DroidBridge is shutting down.")
        }
        guard activeOwnerKind == .none && !NativeADBManager.shared.isChanging else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Wait until the current operation or transition finishes before resuming.")
        }
        guard var current = job,
              current.flag("journal"),
              !current.flag("quarantined"),
              !current.flag("legacy_review_only"),
              current.text("operation") == "copy",
              (["paused", "interrupted", "error", "failed", "partial"].contains(current.text("status"))
               || (current.text("status") == "complete" && current.number("failed") > 0)) else {
            lock.unlock()
            throw NativeEngineError.commandFailed("No recoverable copy transfer job is selected.")
        }
        let id = current.text("id")
        let side1 = current.text("source_side")
        let side2 = current.text("destination_side")
        let src = current.text("source")
        let dst = current.text("destination")
        let serial = current["serial"] as? String
        let gen = allocateGenerationLocked()
        activeOwnerKind = .reservingJob
        activeGeneration = gen
        reservedJobID = id
        let oldSnapshot = current
        lock.unlock()

        var acquiredStoreLock = false
        var activated = false
        defer {
            if !activated {
                if acquiredStoreLock { storeLock.release() }
                lock.lock()
                if activeGeneration == gen && activeOwnerKind == .reservingJob {
                    job = oldSnapshot
                    activeOwnerKind = .none
                    reservedJobID = nil
                }
                lock.unlock()
            }
        }

        try storeLock.acquire(blocking: false)
        acquiredStoreLock = true

        let manifest = try journal.readResumeManifest(id: id)
        // F-01: Refuse resuming any operation whose authorized object mismatched or was restored; require fresh authorization!
        if manifest.reauthRequired {
            throw NativeEngineError.storageChanged(
                manifest.reauthReason ?? "Original item identity mismatch requires a new explicit authorization; this interrupted operation is review-only."
            )
        }
        var transportID: String? = nil
        var strictBootID: String? = nil
        var strictServerEP: String? = nil
        var strictServerGen: String? = nil
        if let serial = serial, !serial.isEmpty {
            let bound = try NativeEngine.bindDeviceStrict(serial: serial, expectedBootID: manifest.boot)
            transportID = bound.transportID
            strictBootID = bound.bootID
            strictServerEP = bound.serverEndpoint
            strictServerGen = bound.serverGeneration
        }
        let plan = TransferPlan(side1: side1, side2: side2, src: src, dst: dst,
                                serial: serial, names: manifest.names,
                                sourcePaths: manifest.sourcePaths, move: false, verify: manifest.verify)

        current["generation"] = NSNumber(value: gen)
        current["status"] = "running"
        current["transport_id"] = transportID ?? NSNull()
        current["started"] = Date().timeIntervalSince1970
        current["total"] = manifest.names.count
        current["finished"] = 0
        current["copied"] = 0
        current["failed"] = 0
        current["skipped"] = 0
        current["verified"] = 0
        current["resumed_bytes"] = 0
        current["cancel_requested"] = false
        current["interrupted"] = false
        current["pause_requested"] = false
        current["failed_paths"] = [] as [String]
        current["last_failure_reason"] = ""
        current["historical"] = false
        current["conflict"] = NSNull()
        current["decision"] = NSNull()
        current["apply_action"] = NSNull()
        current["detail"] = "Checking recovery information…"
        current["percent"] = NSNull()
        current["speed"] = NSNull()
        current["eta"] = NSNull()
        current["persistence_error"] = NSNull()

        // Persist `resumed` durably BEFORE activating worker in memory (REM-04).
        try journal.appendEvent(jobID: id, event: [
            "event": "resumed",
            "time": Date().timeIntervalSince1970,
            "job": current
        ])

        lock.lock()
        guard activeGeneration == gen && activeOwnerKind == .reservingJob && reservedJobID == id && job?.text("id") == id else {
            lock.unlock()
            throw NativeEngineError.commandFailed("Resume reservation was superseded.")
        }
        job = current
        activeOwnerKind = .runningJob
        boundBootID = strictBootID
        boundServerEndpoint = strictServerEP
        boundServerGeneration = strictServerGen
        jobObservationFloorSeq = nextObservationSeq
        activeWorkersCount += 1
        if activeWorkersCount > maxConcurrentWorkersObserved { maxConcurrentWorkersObserved = activeWorkersCount }
        activated = true
        lock.unlock()

        NativeEngine.logActivity("Recovery resumed")

        workerQueue.async {
            self.runTransferWorker(plan: plan, transportID: transportID, resume: manifest, jobID: id, generation: gen, authorizedSources: manifest.authorizedSources)
        }
        return current
    }

    // MARK: - Queue (REM-21)

    private func readCurrentQueueStat() -> QueueFileStat? {
        var st = stat()
        guard lstat(queueURL.path, &st) == 0 else { return nil }
        return QueueFileStat(dev: st.st_dev, ino: st.st_ino, size: st.st_size,
                             mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
    }

    private func saveQueueThrowing() throws {
        try NativeFaultHooks.beforeQueueSave?(queueURL.path)
        let payload: Record = [
            "schema_version": NativeJournal.currentSchemaVersion,
            "items": queue,
            "paused": queuePaused
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        // V-04: Serialize queue writes across processes and reject stale-snapshot overwrites!
        try queueFileLock.withLock(blocking: false) {
            let diskStat = readCurrentQueueStat()
            if let expected = lastQueueStat, let actual = diskStat, expected != actual {
                throw NativeEngineError.lockHeld("Queue file was modified by another DroidBridge instance; refusing stale overwrite.")
            }
            if lastQueueStat == nil, diskStat != nil {
                // Disk file appeared externally after startup when this instance saw no queue file.
                throw NativeEngineError.lockHeld("Queue file appeared from another DroidBridge instance; refusing stale overwrite.")
            }
            try journal.atomicWritePrivate(data: data, to: queueURL)
            lastQueueStat = readCurrentQueueStat()
        }
    }

    private func saveQueue() {
        do {
            try saveQueueThrowing()
        } catch {
            NativeEngine.logActivity("Queue persistence failed", details: ["reason": error.localizedDescription])
        }
    }

    private func loadQueue() {
        lastQueueStat = readCurrentQueueStat()
        guard let data = try? Data(contentsOf: queueURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? Record,
              let items = obj["items"] as? [Record] else { return }
        if let ver = (obj["schema_version"] as? NSNumber)?.intValue, ver > NativeJournal.currentSchemaVersion {
            queue = items.map { item in
                var q = item
                q["status"] = "quarantined"
                q["detail"] = "Queue uses newer schema_version \(ver); preserved for read-only review."
                return q
            }
            queuePaused = true
            return
        }
        let startedIDs = journal.startedQueueIDs()
        var reconciled: [Record] = []
        var changed = false
        for var item in items {
            let qid = item.text("id")
            if !qid.isEmpty && (startedIDs.contains(qid) || FileManager.default.fileExists(atPath: journal.journalURL(for: qid).path)) {
                changed = true
                continue
            }
            let st = item.text("status")
            let body = item.record("body")
            if body.flag("move") && st != "quarantined" {
                item["status"] = "quarantined"
                item["detail"] = "Legacy queued move is preserved for read-only review; DroidBridge 1.0 supports copy-only transfers."
                changed = true
            } else if st == "claimed" || st == "starting" {
                item["status"] = "waiting"
                item["detail"] = "Interrupted while claiming queued operation; review and resume explicitly."
                changed = true
            }
            reconciled.append(item)
        }
        queue = reconciled
        queuePaused = !queue.isEmpty
        if changed {
            try? saveQueueThrowing()
        }
    }

    /// Records selected top-level source(s) and device/storage context at enqueue.
    /// Folder contents are intentionally enumerated at execution time (1.0 Scope 2B / C-01).
    private func captureQueueGuard(plan: TransferPlan, transportID: String?, bootID: String?, serverEndpoint: String?, serverGeneration: String?) throws -> Record {
        let sources = plan.sourcePaths ?? plan.names.map { joinedPath(plan.src, $0) }
        var rootPairs: [(String, String)] = []
        var seenRoots = Set<String>()
        for source in sources {
            let dir = (source as NSString).deletingLastPathComponent
            let key = "\(plan.side1)|\(dir)"
            if seenRoots.insert(key).inserted { rootPairs.append((plan.side1, dir)) }
        }
        let destKey = "\(plan.side2)|\(plan.dst)"
        if seenRoots.insert(destKey).inserted { rootPairs.append((plan.side2, plan.dst)) }
        let (roots, capturedBoot) = try captureRoots(serial: plan.serial, transportID: transportID, locations: rootPairs)

        var sourceGuards: [Record] = []
        for source in sources {
            guard let info = try NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: source) else {
                throw NativeEngineError.commandFailed("Queued source no longer exists: \((source as NSString).lastPathComponent)")
            }
            sourceGuards.append(["path": source, "info": info])
        }

        return [
            "roots": roots,
            "boot": (bootID ?? capturedBoot) ?? NSNull(),
            "server_endpoint": serverEndpoint ?? NSNull(),
            "server_generation": serverGeneration ?? NSNull(),
            "sources": sourceGuards,
            "destination_side": plan.side2,
            "destination": plan.dst,
            "operation": "copy",
            "verify": plan.verify
        ]
    }

    private func revalidateQueueGuard(item: Record) throws {
        let body = item.record("body")
        let plan = try buildPlan(body)
        guard let guardRec = item["guard"] as? Record,
              let savedRoots = guardRec["roots"] as? [[Any]], !savedRoots.isEmpty,
              let sourceGuards = guardRec["sources"] as? [Record], !sourceGuards.isEmpty else {
            throw NativeEngineError.storageChanged("Queued operation lacks persisted authorization metadata; reauthorization required.")
        }
        var transportID: String? = nil
        if let serial = plan.serial {
            let expectedBoot = (guardRec["boot"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let expectedEP = (guardRec["server_endpoint"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let expectedGen = (guardRec["server_generation"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let bound = try NativeEngine.bindDeviceStrict(
                serial: serial,
                expectedTransport: body["transport_id"] as? String,
                expectedBootID: expectedBoot,
                expectedServerEndpoint: expectedEP,
                expectedServerGeneration: expectedGen
            )
            transportID = bound.transportID
        }
        let sources = plan.sourcePaths ?? plan.names.map { joinedPath(plan.src, $0) }
        var rootPairs: [(String, String)] = []
        var seenRoots = Set<String>()
        for source in sources {
            let dir = (source as NSString).deletingLastPathComponent
            let key = "\(plan.side1)|\(dir)"
            if seenRoots.insert(key).inserted { rootPairs.append((plan.side1, dir)) }
        }
        let destKey = "\(plan.side2)|\(plan.dst)"
        if seenRoots.insert(destKey).inserted { rootPairs.append((plan.side2, plan.dst)) }
        let (freshRoots, _) = try captureRoots(serial: plan.serial, transportID: transportID, locations: rootPairs)
        guard rootsEqual(savedRoots, freshRoots) else {
            throw NativeEngineError.storageChanged("Original folder or storage volume changed while queued; reauthorization required.")
        }
        for sg in sourceGuards {
            let srcPath = sg.text("path")
            let expectedInfo = sg.record("info")
            guard let curInfo = try NativeEngine.getInfo(side: plan.side1, serial: plan.serial, transportID: transportID, path: srcPath) else {
                throw NativeEngineError.storageChanged("Queued source no longer exists; reauthorization required.")
            }
            if expectedInfo.flag("directory") {
                // Validate the selected folder itself is intact (same directory object);
                // files added inside the folder before execution begins are intentionally included (1.0 Scope 2B / C-01).
                guard curInfo.flag("directory"), !curInfo.flag("link"),
                      NativeEngine.sameObject(expectedInfo, curInfo) else {
                    throw NativeEngineError.storageChanged("Queued source folder was replaced; reauthorization required.")
                }
            } else {
                guard NativeEngine.sameIdentity(expectedInfo, curInfo) else {
                    throw NativeEngineError.storageChanged("Queued source file changed or was replaced after enqueue; reauthorization required.")
                }
            }
        }
    }

    func enqueue(_ body: Record) throws -> Record {
        lock.lock()
        let closed = admissionClosed
        lock.unlock()
        guard !closed else {
            throw NativeEngineError.commandFailed("DroidBridge is shutting down.")
        }
        let plan = try buildPlan(body)
        var transportID: String?
        var bootID: String?
        var serverEP: String?
        var serverGen: String?
        if let serial = plan.serial {
            let bound = try NativeEngine.bindDeviceStrict(serial: serial, expectedTransport: body["transport_id"] as? String)
            transportID = bound.transportID
            bootID = bound.bootID
            serverEP = bound.serverEndpoint
            serverGen = bound.serverGeneration
        }
        let guardRec = try captureQueueGuard(plan: plan, transportID: transportID, bootID: bootID, serverEndpoint: serverEP, serverGeneration: serverGen)

        let qid = hexID(8)
        var request = body
        request["source_side"] = plan.side1
        request["destination_side"] = plan.side2
        request["source"] = plan.src
        request["destination"] = plan.dst
        request["names"] = plan.names
        request["transport_id"] = transportID ?? NSNull()
        request["boot_id"] = bootID ?? NSNull()
        request["queue_id"] = qid
        let item: Record = [
            "id": qid,
            "status": "queued",
            "body": request,
            "guard": guardRec,
            "enqueued_at": Date().timeIntervalSince1970
        ]

        lock.lock()
        defer { lock.unlock() }
        guard queue.count < Self.maxQueuedJobs else {
            throw NativeEngineError.commandFailed("Queue limit reached (\(Self.maxQueuedJobs) pending operations).")
        }
        let existingItems = queue.reduce(0) { acc, q in
            acc + ((q.record("body")["names"] as? [String])?.count ?? 0)
        }
        guard existingItems + plan.names.count <= Self.maxQueuedAggregateItems else {
            throw NativeEngineError.commandFailed("Aggregate queue item limit exceeded (\(Self.maxQueuedAggregateItems) total items).")
        }
        queue.append(item)
        do {
            try saveQueueThrowing()
        } catch {
            queue.removeLast()
            throw NativeEngineError.persistenceFailed("Could not persist queued operation: \(error.localizedDescription)")
        }
        return queueSnapshot()
    }

    func queueAction(_ body: Record) throws -> Record {
        let action = body.text("action")
        switch action {
        case "pause_all":
            lock.lock()
            let prevPaused = queuePaused
            queuePaused = true
            // Invalidate any in-flight claim immediately so it cannot start after Pause All (V-04).
            activeClaimToken &+= 1
            activeClaimQueueID = nil
            do {
                try saveQueueThrowing()
            } catch {
                queuePaused = prevPaused
                lock.unlock()
                throw error
            }
            lock.unlock()
            _ = try? pauseJob()
            return queueSnapshot()

        case "resume_all":
            var shouldResumePausedJob = false
            var confirmationReason: String? = nil
            lock.lock()
            if let current = job {
                let st = current.text("status")
                let op = current.text("operation")
                let uncertain = current.flag("quarantined") || current.flag("legacy_review_only")
                    || !current.text("persistence_error").isEmpty
                    || ["interrupted", "quarantined", "error", "failed", "partial"].contains(st)
                    || (st == "complete" && current.number("failed") > 0)
                if uncertain {
                    confirmationReason = "Review and explicitly resume or dismiss the interrupted or uncertain operation before resuming the queue."
                } else if st == "paused" && op == "copy" && activeOwnerKind == .none {
                    shouldResumePausedJob = true
                }
            }
            if let reason = confirmationReason {
                queuePaused = true
                try? saveQueueThrowing()
                var snap = queueSnapshot()
                snap["confirmation_required"] = true
                snap["reason"] = reason
                lock.unlock()
                return snap
            }
            let prevPaused = queuePaused
            queuePaused = false
            do {
                try saveQueueThrowing()
            } catch {
                queuePaused = prevPaused
                lock.unlock()
                throw error
            }
            lock.unlock()

            if shouldResumePausedJob {
                do {
                    _ = try resumeJob()
                } catch NativeEngineError.commandFailed(let msg) where msg.contains("transition finishes") {
                    // Repeated Resume All while first resume is already in flight: idempotent no-op.
                }
            }
            return queueSnapshot()

        case "remove":
            lock.lock()
            defer { lock.unlock() }
            let targetID = body.text("id")
            let prev = queue
            let prevClaimID = activeClaimQueueID
            if activeClaimQueueID == targetID {
                activeClaimToken &+= 1
                activeClaimQueueID = nil
            }
            queue.removeAll { $0.text("id") == targetID }
            do {
                try saveQueueThrowing()
            } catch {
                queue = prev
                activeClaimQueueID = prevClaimID
                throw error
            }
            return queueSnapshot()

        case "pause":
            lock.lock()
            defer { lock.unlock() }
            let targetID = body.text("id")
            let prev = queue
            let prevClaimID = activeClaimQueueID
            if activeClaimQueueID == targetID {
                activeClaimToken &+= 1
                activeClaimQueueID = nil
            }
            if let idx = queue.firstIndex(where: { $0.text("id") == targetID }) {
                if queue[idx].text("status") != "quarantined" {
                    queue[idx]["status"] = "paused"
                }
            }
            do {
                try saveQueueThrowing()
            } catch {
                queue = prev
                activeClaimQueueID = prevClaimID
                throw error
            }
            return queueSnapshot()

        case "resume":
            lock.lock()
            defer { lock.unlock() }
            let prev = queue
            if let idx = queue.firstIndex(where: { $0.text("id") == body.text("id") }) {
                guard queue[idx].text("status") != "quarantined" else {
                    throw NativeEngineError.commandFailed("Quarantined queue entry requires manual review.")
                }
                queue[idx]["status"] = "queued"
                queue[idx]["detail"] = ""
            }
            do {
                try saveQueueThrowing()
            } catch {
                queue = prev
                throw error
            }
            return queueSnapshot()

        default:
            throw NativeEngineError.commandFailed("Invalid queue operation.")
        }
    }

    @discardableResult
    func dispatchNextQueuedIfReady() -> Bool {
        lock.lock()
        guard !admissionClosed, !queue.isEmpty, !queuePaused,
              activeOwnerKind == .none, activeClaimQueueID == nil,
              !NativeADBManager.shared.isChanging, !isBusy(),
              let idx = queue.firstIndex(where: { $0.text("status") == "queued" }) else {
            lock.unlock()
            return false
        }
        let qid = queue[idx].text("id")
        if !qid.isEmpty && (journal.startedQueueIDs().contains(qid) || FileManager.default.fileExists(atPath: journal.journalURL(for: qid).path)) {
            queue.remove(at: idx)
            try? saveQueueThrowing()
            lock.unlock()
            return false
        }
        activeClaimToken &+= 1
        let claimTok = activeClaimToken
        activeClaimQueueID = qid
        queue[idx]["status"] = "claimed"
        queue[idx]["detail"] = "Validating original authorization…"
        let claimedItem = queue[idx]
        do {
            try saveQueueThrowing()
        } catch {
            queue[idx]["status"] = "queued"
            queue[idx]["detail"] = "Queue persistence error: \(error.localizedDescription)"
            queuePaused = true
            if activeClaimToken == claimTok { activeClaimQueueID = nil }
            lock.unlock()
            return false
        }
        lock.unlock()

        defer {
            lock.lock()
            if activeClaimToken == claimTok && activeClaimQueueID == qid {
                activeClaimQueueID = nil
            }
            lock.unlock()
        }

        do {
            try NativeFaultHooks.afterQueueClaimBeforeStart?(qid)
            try revalidateQueueGuard(item: claimedItem)
            var body = claimedItem.record("body")
            body["queue_id"] = qid
            // F-02: Carry the exact persisted queue authorization guard directly into startJob -> journal -> worker!
            _ = try startJob(body: body, forcedJobID: qid, expectedClaimToken: claimTok, authorizedGuard: claimedItem["guard"] as? Record)
            try NativeFaultHooks.afterQueueStartBeforeRemove?(qid)

            lock.lock()
            queue.removeAll { $0.text("id") == qid }
            try? saveQueueThrowing()
            lock.unlock()
            return true
        } catch {
            lock.lock()
            if let curIdx = queue.firstIndex(where: { $0.text("id") == qid }) {
                if journal.startedQueueIDs().contains(qid) || FileManager.default.fileExists(atPath: journal.journalURL(for: qid).path) {
                    queue.remove(at: curIdx)
                } else if queue[curIdx].text("status") == "claimed" {
                    if case NativeEngineError.cancelled = error {
                        // Paused/superseded while validating: return to queued without losing user intent.
                        queue[curIdx]["status"] = "queued"
                        queue[curIdx]["detail"] = ""
                    } else {
                        queue[curIdx]["status"] = "waiting"
                        queue[curIdx]["detail"] = error.localizedDescription
                        queuePaused = true
                    }
                }
                try? saveQueueThrowing()
            }
            lock.unlock()
            return false
        }
    }

    private func startQueueMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: schedulerQueue)
        timer.schedule(deadline: .now() + .milliseconds(400), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            _ = self?.dispatchNextQueuedIfReady()
        }
        queueTimer = timer
        timer.resume()
    }

    // MARK: - Preview & clipboard export

    func exportFiles(body: Record, kind: String) throws -> Record {
        let base = kind == "preview" ? previewBaseURL : clipboardBaseURL
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(base.path, 0o700)

        var jobBody = body
        jobBody["source_side"] = (body["source_side"] as? String).flatMap { ["local", "remote"].contains($0) ? $0 : nil } ?? "remote"
        jobBody["destination_side"] = "local"
        jobBody["verify"] = true
        // Strictly enforce copy-only exports (REM-28).
        jobBody["move"] = false

        // For Quick Look preview, bind and revalidate a single regular file <= 64 MiB AT DISPATCH before creating export staging!
        if kind == "preview" {
            let names = body["names"] as? [String] ?? []
            guard names.count == 1 else {
                throw NativeEngineError.commandFailed("Preview supports a single regular file at a time.")
            }
            let validName = try NativeEngine.validateItemName(names[0])
            let srcSide = jobBody.text("source_side", "remote")
            let srcDir = try NativeEngine.normalizePath(side: srcSide, path: body.text("source"))
            let srcPath = joinedPath(srcDir, validName)
            var serial: String? = nil
            var transport: String? = nil
            if srcSide == "remote" {
                let s = body.text("serial")
                guard !s.isEmpty else { throw NativeEngineError.commandFailed("Select a connected Android device.") }
                let bound = try NativeEngine.bindDeviceStrict(
                    serial: s,
                    expectedTransport: (body["transport_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                )
                serial = bound.serial
                transport = bound.transportID
                jobBody["transport_id"] = bound.transportID
                jobBody["boot_id"] = bound.bootID
            }
            guard let info = try NativeEngine.getInfo(side: srcSide, serial: serial, transportID: transport, path: srcPath) else {
                throw NativeEngineError.commandFailed("Selected preview file no longer exists.")
            }
            guard !info.flag("directory"), !info.flag("link"), !info.flag("special") else {
                throw NativeEngineError.commandFailed("Preview supports regular files only.")
            }
            let size = (info["size"] as? NSNumber)?.int64Value ?? 0
            guard size <= Self.previewLimit else {
                throw NativeEngineError.commandFailed("Android preview supports regular files up to 64 MiB.")
            }
        }

        let dest = base.appendingPathComponent("export-\(hexID(6))", isDirectory: true)
        // Exclusive directory creation (REM-11): fails if target already exists.
        try fm.createDirectory(at: dest, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = chmod(dest.path, 0o700)
        jobBody["destination"] = dest.path
        do {
            return try startJob(body: jobBody, exportKind: kind)
        } catch {
            // Remove empty newly-created export dir non-recursively if startJob failed before launch.
            _ = rmdir(dest.path)
            throw error
        }
    }

    func retainedPreviews() -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return retainedPreviewPaths.values.sorted { $0.text("id") < $1.text("id") }
    }

    func retainedSetupStages() -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return retainedSetupPaths
    }

    /// Strict non-recursive verified preview cleanup (REM-11).
    /// Verifies writer stopped, terminal job completion, parent/dir/leaf identity + SHA-256, and zero extra files.
    /// Isolates each file via exclusive rename and re-verifies before unlinking; retains and records any surprises visibly.
    @discardableResult
    func cleanupPreview(id: String) -> Record {
        lock.lock()
        guard let entry = previewDirectories[id] else {
            let existingRetained = retainedPreviewPaths[id]
            lock.unlock()
            if let existing = existingRetained {
                return ["ok": false, "retained": true, "path": existing.text("path"), "reason": existing.text("reason")]
            }
            return ["ok": false, "retained": false, "reason": "Preview record not found."]
        }
        let isActiveWriter = (job?.text("id") == id && ["running", "paused"].contains(job?.text("status") ?? ""))
            || (activeOwnerKind == .runningJob && reservedJobID == id)
        let currentReport = (job?.text("id") == id ? job : nil) ?? journal.readReport(id: id)
        lock.unlock()

        func retainPreview(_ reason: String) -> Record {
            let rec: Record = [
                "id": id,
                "path": entry.dir,
                "reason": reason,
                "time": Date().timeIntervalSince1970
            ]
            lock.lock()
            retainedPreviewPaths[id] = rec
            lock.unlock()
            NativeEngine.logActivity("Preview cleanup retained for review", details: ["path": entry.dir, "reason": reason])
            return ["ok": false, "retained": true, "path": entry.dir, "reason": reason]
        }

        if isActiveWriter {
            return retainPreview("Preview export is still active; cleanup deferred.")
        }
        guard let report = currentReport,
              report.text("status") == "complete",
              report.number("failed") == 0,
              report.number("skipped") == 0 else {
            return retainPreview("Preview export did not finish cleanly; retained at \(entry.dir) for review.")
        }
        guard let curParent = try? NativeEngine.getInfo(side: "local", path: entry.parentPath),
              curParent.flag("directory"), !curParent.flag("link"),
              NativeEngine.sameObject(entry.parentInfo, curParent) else {
            return retainPreview("Preview parent directory identity changed; retained at \(entry.dir) for review.")
        }
        guard let curDir = try? NativeEngine.getInfo(side: "local", path: entry.dir) else {
            lock.lock()
            previewDirectories.removeValue(forKey: id)
            retainedPreviewPaths.removeValue(forKey: id)
            lock.unlock()
            return ["ok": true, "retained": false, "path": entry.dir]
        }
        guard curDir.flag("directory"), !curDir.flag("link"),
              NativeEngine.sameObject(entry.dirInfo, curDir) else {
            return retainPreview("Preview directory identity changed; retained at \(entry.dir) for review.")
        }
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: entry.dir) else {
            return retainPreview("Preview directory is inaccessible; retained at \(entry.dir) for review.")
        }

        // Reject any extra or unexpected file BEFORE mutating anything.
        for itemName in contents {
            let key = ByteKey(itemName)
            guard let expected = entry.expectedFiles[key] else {
                return retainPreview("Unexpected file '\(itemName)' found in preview folder; retained at \(entry.dir) for review.")
            }
            let itemPath = joinedPath(entry.dir, itemName)
            guard let curInfo = try? NativeEngine.getInfo(side: "local", path: itemPath),
                  !curInfo.flag("directory"), !curInfo.flag("link"), !curInfo.flag("special"),
                  NativeEngine.sameIdentity(expected.info, curInfo) else {
                return retainPreview("Preview file '\(itemName)' changed or was replaced; retained at \(entry.dir) for review.")
            }
            guard let curHash = try? NativeTransfer.sha256Local(path: itemPath),
                  curHash == expected.sha256 else {
                return retainPreview("Preview file '\(itemName)' was modified; retained at \(entry.dir) for review.")
            }
        }

        // Exclusively isolate each verified file, re-verify identity + SHA-256, and unlink only proven unchanged bytes.
        for itemName in contents {
            let key = ByteKey(itemName)
            guard let expected = entry.expectedFiles[key] else {
                return retainPreview("Unexpected file '\(itemName)' appeared in preview folder; retained at \(entry.dir).")
            }
            let itemPath = joinedPath(entry.dir, itemName)
            let isolatedPath = joinedPath(entry.dir, ".droidbridge-preview-unlink-\(hexID(6))")
            do {
                try NativeFaultHooks.beforePreviewUnlink?(entry.dir, itemPath)
                try NativeEngine.safeRename(side: "local", src: itemPath, dst: isolatedPath)
            } catch {
                return retainPreview("Could not isolate preview file '\(itemName)' (\(error.localizedDescription)); retained at \(entry.dir).")
            }
            let isolatedInfo = try? NativeEngine.getInfo(side: "local", path: isolatedPath)
            let isolatedHash = try? NativeTransfer.sha256Local(path: isolatedPath)
            guard let isoInfo = isolatedInfo,
                  !isoInfo.flag("directory"), !isoInfo.flag("link"), !isoInfo.flag("special"),
                  NativeEngine.sameIdentity(expected.info, isoInfo),
                  isolatedHash == expected.sha256 else {
                // Restore without overwrite if file changed during isolation!
                _ = try? NativeEngine.safeRename(side: "local", src: isolatedPath, dst: itemPath)
                return retainPreview("Preview file '\(itemName)' changed during cleanup; restored and retained at \(entry.dir).")
            }
            do {
                try NativeEngine.deleteItem(side: "local", path: isolatedPath, directory: false, recursive: false)
            } catch {
                _ = try? NativeEngine.safeRename(side: "local", src: isolatedPath, dst: itemPath)
                return retainPreview("Could not remove preview file '\(itemName)' (\(error.localizedDescription)); retained at \(entry.dir).")
            }
        }

        // Remove empty preview directory only (rmdir; NEVER recursive delete).
        do {
            try NativeEngine.deleteItem(side: "local", path: entry.dir, directory: true, recursive: false)
            try? NativeEngine.flushPath(side: "local", path: entry.parentPath)
        } catch {
            return retainPreview("Preview folder was not empty or could not be removed (\(error.localizedDescription)); retained at \(entry.dir).")
        }

        lock.lock()
        previewDirectories.removeValue(forKey: id)
        retainedPreviewPaths.removeValue(forKey: id)
        lock.unlock()
        return ["ok": true, "retained": false, "path": entry.dir]
    }

    // MARK: - Properties & selection size (REM-31)

    /// Registers a scan/checksum token BEFORE async dispatch so early cancellations are honored and per-pane scans are capped.
    func registerScanToken(_ id: String, pane: String? = nil) {
        var supersededProcess: Process? = nil
        propertyLock.lock()
        let now = Date()
        // Prune stale early-cancel records (bounded cap <= 256).
        if earlyScanCancels.count > 128 {
            earlyScanCancels = earlyScanCancels.filter { now.timeIntervalSince($0.value) < 30.0 }
            if earlyScanCancels.count > 256 { earlyScanCancels.removeAll() }
        }
        if let pane = pane, let prevID = activePaneScans[pane], prevID != id {
            if var prev = scanTokens[prevID] {
                prev.cancelled = true
                supersededProcess = prev.process
                scanTokens[prevID] = prev
            }
        }
        if let pane = pane {
            activePaneScans[pane] = id
        }
        let alreadyCancelled = (earlyScanCancels.removeValue(forKey: id) != nil)
        if var existing = scanTokens[id] {
            if alreadyCancelled { existing.cancelled = true }
            scanTokens[id] = existing
        } else {
            scanTokens[id] = ScanToken(cancelled: alreadyCancelled, process: nil)
        }
        propertyLock.unlock()
        if let proc = supersededProcess, proc.isRunning { proc.terminate() }
    }

    func retireScanToken(_ id: String) {
        propertyLock.lock()
        scanTokens.removeValue(forKey: id)
        earlyScanCancels.removeValue(forKey: id)
        for (pane, active) in activePaneScans where active == id {
            activePaneScans.removeValue(forKey: pane)
        }
        if retiredScanIDs.insert(id).inserted {
            retiredScanOrder.append(id)
            if retiredScanOrder.count > 256 {
                let evicted = retiredScanOrder.removeFirst()
                retiredScanIDs.remove(evicted)
            }
        }
        propertyLock.unlock()
    }

    func attachScanProcess(_ id: String?, process: Process) {
        guard let id = id, !id.isEmpty else { return }
        propertyLock.lock()
        let stop: Bool
        if var tok = scanTokens[id] {
            tok.process = process
            stop = tok.cancelled
            scanTokens[id] = tok
        } else {
            stop = true
        }
        propertyLock.unlock()
        if stop && process.isRunning { process.terminate() }
    }

    func detachScanProcess(_ id: String?) {
        guard let id = id, !id.isEmpty else { return }
        propertyLock.lock()
        if var tok = scanTokens[id] {
            tok.process = nil
            scanTokens[id] = tok
        }
        propertyLock.unlock()
    }

    func cancelPropertyScan(id: String) {
        guard !id.isEmpty else { return }
        var proc: Process? = nil
        propertyLock.lock()
        if var tok = scanTokens[id] {
            tok.cancelled = true
            proc = tok.process
            scanTokens[id] = tok
        } else if retiredScanIDs.contains(id) {
            // Late cancel for an already-retired scan: ignore without retaining state (REM-31).
        } else {
            // Cancel arrived before worker started: record bounded early cancel so registerScanToken honors it.
            if earlyScanCancels.count < 256 {
                earlyScanCancels[id] = Date()
            }
        }
        propertyLock.unlock()
        if let proc = proc, proc.isRunning { proc.terminate() }
    }

    func isScanCancelled(_ id: String?) -> Bool {
        guard let id = id, !id.isEmpty else { return false }
        propertyLock.lock()
        defer { propertyLock.unlock() }
        if let tok = scanTokens[id] { return tok.cancelled }
        return earlyScanCancels[id] != nil
    }

    func scanFolder(side: String, serial: String?, transportID: String?, path: String, scanID: String?) throws -> Record {
        var size: Int64 = 0
        var files = 0
        var folders = 0
        var unreadable = 0
        var links = 0
        var stack = [path]
        while let current = stack.popLast() {
            if isScanCancelled(scanID) { throw NativeEngineError.cancelled("Folder scan cancelled.") }
            do {
                let entries: [Record]
                if side == "local" {
                    entries = try NativeEngine.listLocal(path: current, capacity: false).entries
                } else {
                    entries = try NativeEngine.listRemote(serial: serial ?? "", path: current, transportID: transportID)
                }
                for entry in entries {
                    if isScanCancelled(scanID) { throw NativeEngineError.cancelled("Folder scan cancelled.") }
                    if entry.flag("link") || entry.flag("special") {
                        links += 1
                    } else if entry.flag("directory") {
                        folders += 1
                        stack.append(joinedPath(current, entry.text("name")))
                    } else {
                        files += 1
                        if let s = (entry["size"] as? NSNumber)?.int64Value { size += s }
                        else { unreadable += 1 }
                    }
                }
            } catch NativeEngineError.cancelled {
                throw NativeEngineError.cancelled("Folder scan cancelled.")
            } catch {
                unreadable += 1
            }
        }
        return ["size": NSNumber(value: size), "files": files, "folders": folders, "unreadable": unreadable, "links": links]
    }

    func properties(query: [String: String]) throws -> Record {
        let side = query["side"] ?? "local"
        let path = try NativeEngine.normalizePath(side: side, path: query["path"] ?? "")
        let serial = query["serial"]
        let transportID = query["transport_id"]
        guard var info = try NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: path) else {
            throw NativeEngineError.commandFailed("Item no longer exists.")
        }
        if info.flag("directory"), !info.flag("link"), query["recursive"] == "1" {
            let scanID = query["scan_id"]
            if let scanID = scanID, !scanID.isEmpty { registerScanToken(scanID) }
            defer { if let scanID = scanID, !scanID.isEmpty { retireScanToken(scanID) } }
            let scanned = try scanFolder(side: side, serial: serial, transportID: transportID, path: path, scanID: scanID)
            for (k, v) in scanned { info[k] = v }
        }
        return info
    }

    func selectionSize(body: Record) throws -> Record {
        let side = body.text("side", "local")
        let scanID = body["scan_id"] as? String
        if let scanID = scanID, !scanID.isEmpty { registerScanToken(scanID, pane: side) }
        defer { if let scanID = scanID, !scanID.isEmpty { retireScanToken(scanID) } }
        let paths = body["paths"] as? [String] ?? []
        let serial = body["serial"] as? String
        let transportID = body["transport_id"] as? String
        var total: Int64 = 0
        var unreadable = 0
        for p in paths {
            if isScanCancelled(scanID) { throw NativeEngineError.cancelled("Folder scan cancelled.") }
            guard let info = try? NativeEngine.getInfo(side: side, serial: serial, transportID: transportID, path: p),
                  info.flag("directory"), !info.flag("link") else {
                unreadable += 1
                continue
            }
            let res = try scanFolder(side: side, serial: serial, transportID: transportID, path: p, scanID: scanID)
            total += (res["size"] as? NSNumber)?.int64Value ?? 0
            unreadable += res.number("unreadable")
        }
        return ["size": NSNumber(value: total), "unreadable": unreadable]
    }

    // MARK: - Setup write test

    func testAndroidWrite(body: Record) throws -> Record {
        guard body.flag("confirmed") else {
            throw NativeEngineError.commandFailed("Confirm the temporary Android test transfer first.")
        }
        return try withOperationGate(kind: .setup) {
            let serial = body.text("serial")
            let bound = try NativeEngine.bindDeviceStrict(
                serial: serial,
                expectedTransport: body["transport_id"] as? String,
                expectedBootID: body["boot_id"] as? String
            )
            let stageName = ".droidbridge-setup-\(hexID(6))"
            let stage = joinedPath("/sdcard", stageName)
            let target = joinedPath(stage, "test.bin")
            try NativeEngine.makeDirectory(side: "remote", base: "/sdcard", name: stageName, serial: serial, transportID: bound.transportID, adbPath: bound.adbPath)
            guard let stageInfo = try NativeEngine.getInfo(side: "remote", serial: serial, transportID: bound.transportID, path: stage),
                  stageInfo.flag("directory"), !stageInfo.flag("link") else {
                throw NativeEngineError.storageChanged("Could not verify newly created Android setup test folder at \(stage).")
            }

            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("droidbridge-test-\(UUID().uuidString).bin")
            var bytes = [UInt8](repeating: 0, count: 4096)
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
            let payload = Data(bytes)
            let expectedDigest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

            let localFD = open(tempFile.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard localFD >= 0 else {
                throw NativeEngineError.commandFailed("Could not create temporary test file: \(String(cString: strerror(errno)))")
            }
            var writeErr: Int32 = 0
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let w = Darwin.write(localFD, base.advanced(by: written), raw.count - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        writeErr = errno
                        break
                    }
                    written += w
                }
            }
            if writeErr == 0 && fsync(localFD) != 0 { writeErr = errno }
            _ = close(localFD)
            if writeErr != 0 {
                _ = unlink(tempFile.path)
                throw NativeEngineError.commandFailed("Could not write temporary test file: \(String(cString: strerror(writeErr)))")
            }
            let localTempInfo = try? NativeEngine.getInfo(side: "local", path: tempFile.path)
            defer {
                if let expected = localTempInfo,
                   let cur = try? NativeEngine.getInfo(side: "local", path: tempFile.path),
                   !cur.flag("directory"), !cur.flag("link"),
                   NativeEngine.sameIdentity(expected, cur) {
                    _ = unlink(tempFile.path)
                }
            }

            func cleanupSetupStage(expectedTargetInfo: Record?, requireDigestMatch: Bool) throws {
                try NativeFaultHooks.beforeSetupCleanup?(stage, target)
                // Revalidate bound device & boot continuity before touching remote setup stage (REM-18).
                _ = try NativeEngine.bindDeviceStrict(
                    serial: serial,
                    expectedTransport: bound.transportID,
                    expectedBootID: bound.bootID,
                    expectedServerEndpoint: bound.serverEndpoint,
                    expectedServerGeneration: bound.serverGeneration,
                    adbPath: bound.adbPath
                )
                guard let curStage = try NativeEngine.getInfo(side: "remote", serial: serial, transportID: bound.transportID, path: stage) else {
                    return
                }
                guard curStage.flag("directory"), !curStage.flag("link"),
                      NativeEngine.sameObject(stageInfo, curStage) else {
                    throw NativeEngineError.storageChanged("Android setup folder identity changed at \(stage); retained for review.")
                }
                let entries = try NativeEngine.listRemote(serial: serial, path: stage, transportID: bound.transportID)
                for entry in entries {
                    guard entry.text("name") == "test.bin" else {
                        throw NativeEngineError.storageChanged("Unexpected file '\(entry.text("name"))' in Android setup folder \(stage); retained for review.")
                    }
                }
                if entries.contains(where: { $0.text("name") == "test.bin" }) {
                    guard let curTarget = try NativeEngine.getInfo(side: "remote", serial: serial, transportID: bound.transportID, path: target),
                          !curTarget.flag("directory"), !curTarget.flag("link"), !curTarget.flag("special") else {
                        throw NativeEngineError.storageChanged("Setup test file at \(target) is not a regular file; retained for review.")
                    }
                    if let expectedTarget = expectedTargetInfo, !NativeEngine.sameIdentity(expectedTarget, curTarget) {
                        throw NativeEngineError.storageChanged("Setup test file changed at \(target); retained for review.")
                    }
                    if requireDigestMatch {
                        let actualDigest = try NativeTransfer.sha256Remote(serial: serial, transportID: bound.transportID, path: target)
                        guard actualDigest == expectedDigest else {
                            throw NativeEngineError.storageChanged("Setup test file content changed at \(target); retained for review.")
                        }
                    }
                    try NativeEngine.deleteItem(side: "remote", path: target, directory: false, recursive: false, serial: serial, transportID: bound.transportID)
                }
                try NativeEngine.deleteItem(side: "remote", path: stage, directory: true, recursive: false, serial: serial, transportID: bound.transportID)
            }

            let targetInfo: Record?
            var readBackVerified = false
            do {
                try NativeTransfer.pushFile(localPath: tempFile.path, remotePath: target, serial: serial, transportID: bound.transportID, verify: true)
                targetInfo = try NativeEngine.getInfo(side: "remote", serial: serial, transportID: bound.transportID, path: target)
                // Perform actual round-trip read-back and SHA-256 comparison (REM-27).
                let readbackFile = FileManager.default.temporaryDirectory.appendingPathComponent("droidbridge-readback-\(UUID().uuidString).bin")
                defer {
                    var rbSt = stat()
                    if lstat(readbackFile.path, &rbSt) == 0, (rbSt.st_mode & S_IFMT) == S_IFREG {
                        _ = unlink(readbackFile.path)
                    }
                }
                try NativeTransfer.pullFile(remotePath: target, localPath: readbackFile.path, serial: serial, transportID: bound.transportID, verify: false)
                let readbackDigest = try NativeTransfer.sha256Local(path: readbackFile.path)
                guard readbackDigest == expectedDigest else {
                    throw NativeEngineError.storageChanged("Android write test read-back SHA-256 mismatch; temporary folder retained for review.")
                }
                readBackVerified = true
            } catch let pushErr {
                do {
                    try cleanupSetupStage(expectedTargetInfo: nil, requireDigestMatch: true)
                } catch let cleanupErr {
                    lock.lock()
                    retainedSetupPaths.append(["path": stage, "reason": cleanupErr.localizedDescription, "time": Date().timeIntervalSince1970])
                    lock.unlock()
                    throw NativeEngineError.storageChanged(
                        "Android write test failed (\(pushErr.localizedDescription)) and temporary folder could not be cleaned (\(cleanupErr.localizedDescription)). Retained at \(stage)."
                    )
                }
                throw pushErr
            }

            do {
                try cleanupSetupStage(expectedTargetInfo: targetInfo, requireDigestMatch: true)
            } catch let cleanupErr {
                lock.lock()
                retainedSetupPaths.append(["path": stage, "reason": cleanupErr.localizedDescription, "time": Date().timeIntervalSince1970])
                lock.unlock()
                NativeEngine.logActivity("Android setup test cleanup retained for review", details: ["path": stage, "reason": cleanupErr.localizedDescription])
                throw NativeEngineError.storageChanged(
                    "Android write test wrote data, but cleanup failed (\(cleanupErr.localizedDescription)). Retained at \(stage) for review."
                )
            }

            NativeEngine.logActivity("Android shared-storage write test passed", details: ["status": "complete"])
            return ["ok": true, "read_back_verified": readBackVerified, "sha256_matched": true, "cleaned": true]
        }
    }
}
