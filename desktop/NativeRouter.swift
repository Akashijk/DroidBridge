import Cocoa
import Foundation

/// Complete in-process Swift router handling every API endpoint used by the
/// AppKit interface. Zero Python subprocess or loopback HTTP server required.
final class NativeRouter {
    static let shared = NativeRouter()
    private let queue = DispatchQueue(label: "com.droidbridge.native-router", qos: .userInitiated, attributes: .concurrent)
    private let pollQueue = DispatchQueue(label: "com.droidbridge.device-poll", qos: .userInitiated)
    private let pollLock = NSLock()
    private var pollInFlight = false
    private var pollWaiters: [(Record) -> Void] = []

    private func parseEndpoint(_ rawPath: String) -> (endpoint: String, query: [String: String]) {
        guard let components = URLComponents(string: rawPath) else { return (rawPath, [:]) }
        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            params[item.name] = item.value ?? ""
        }
        return (components.path, params)
    }

    private func reply(_ completion: @escaping (Record) -> Void, _ result: Record) {
        DispatchQueue.main.async { completion(result) }
    }

    func handle(_ rawPath: String, body: Record?, completion: @escaping (Record) -> Void) -> Bool {
        let (endpoint, query) = parseEndpoint(rawPath)
        let coordinator = NativeTransferCoordinator.shared
        let adbManager = NativeADBManager.shared

        switch endpoint {
        case "bootstrap":
            queue.async {
                let adb = NativeEngine.findADB()
                self.reply(completion, [
                    "adb": adb ?? NSNull(),
                    "home": NativeEngine.home,
                    "downloads": NativeEngine.downloads,
                    "settings": NativeEngine.readSettings()
                ])
            }
            return true

        case "state":
            let sinceSeq = UInt64(query["since_seq"] ?? "0") ?? 0
            // Coalesce concurrent state polls so overlapping windows cannot reorder device observations (REM-17).
            let waiter: (Record) -> Void = { baseState in
                var payload = baseState
                payload["job"] = coordinator.jobSnapshot() ?? NSNull()
                payload["completions"] = coordinator.completionsSnapshot(since: sinceSeq)
                payload["queue"] = coordinator.queueSnapshot()
                payload["settings"] = NativeEngine.readSettings()
                self.reply(completion, payload)
            }
            pollLock.lock()
            pollWaiters.append(waiter)
            if pollInFlight {
                pollLock.unlock()
                return true
            }
            pollInFlight = true
            pollLock.unlock()

            pollQueue.async {
                let token = coordinator.beginDeviceObservation()
                let adb = NativeEngine.findADB()
                var devices: [ADBDeviceInfo] = []
                var unavailable = false
                if adbManager.isChanging {
                    unavailable = true
                    _ = coordinator.applyDeviceObservation(
                        .unavailable("ADB configuration is changing."),
                        seq: token.seq, startedJobID: token.jobID, startedGeneration: token.jobGeneration
                    )
                    devices = coordinator.confirmedDevicesSnapshot
                } else if let adb = adb {
                    do {
                        let list = try NativeEngine.listDevices(adbPath: adb)
                        _ = coordinator.applyDeviceObservation(
                            .confirmed(list),
                            seq: token.seq, startedJobID: token.jobID, startedGeneration: token.jobGeneration
                        )
                        devices = list
                    } catch {
                        unavailable = true
                        _ = coordinator.applyDeviceObservation(
                            .unavailable(error.localizedDescription),
                            seq: token.seq, startedJobID: token.jobID, startedGeneration: token.jobGeneration
                        )
                        devices = coordinator.confirmedDevicesSnapshot
                    }
                } else {
                    unavailable = true
                    _ = coordinator.applyDeviceObservation(
                        .unavailable("ADB is unavailable."),
                        seq: token.seq, startedJobID: token.jobID, startedGeneration: token.jobGeneration
                    )
                    devices = []
                }
                let baseState: Record = [
                    "adb": adb ?? NSNull(),
                    "home": NativeEngine.home,
                    "downloads": NativeEngine.downloads,
                    "devices": devices.map { $0.asRecord() },
                    "devices_unavailable": unavailable
                ]
                self.pollLock.lock()
                let waiters = self.pollWaiters
                self.pollWaiters.removeAll()
                self.pollInFlight = false
                self.pollLock.unlock()
                for w in waiters { w(baseState) }
            }
            return true

        case "settings":
            queue.async {
                do {
                    guard let settings = body?["settings"] as? Record else {
                        throw NativeEngineError.commandFailed("Invalid settings.")
                    }
                    let saved = try NativeEngine.saveSettings(settings)
                    self.reply(completion, ["settings": saved])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "list":
            queue.async {
                let side = query["side"] ?? "local"
                let rawPath = query["path"] ?? (side == "local" ? NativeEngine.home : "/sdcard")
                do {
                    let path = try NativeEngine.normalizePath(side: side, path: rawPath)
                    if side == "local" {
                        let listed = try NativeEngine.listLocal(path: path, capacity: true)
                        let parentInfo = try? NativeEngine.getInfo(side: "local", path: path)
                        self.reply(completion, [
                            "path": path,
                            "entries": listed.entries,
                            "parent_info": parentInfo ?? NSNull(),
                            "parent_identity": parentInfo?["identity"] ?? NSNull(),
                            "free": listed.free.map { NSNumber(value: $0) } ?? NSNull(),
                            "capacity": listed.capacity ?? NSNull()
                        ])
                    } else {
                        let serial = query["serial"] ?? ""
                        guard !serial.isEmpty else {
                            self.reply(completion, ["error": "Select a connected Android device."])
                            return
                        }
                        let transport = query["transport_id"].flatMap { $0.isEmpty ? nil : $0 }
                        let entries = try NativeEngine.listRemote(serial: serial, path: path, transportID: transport)
                        let parentInfo = try? NativeEngine.getInfo(side: "remote", serial: serial, transportID: transport, path: path)
                        self.reply(completion, [
                            "path": path,
                            "entries": entries,
                            "parent_info": parentInfo ?? NSNull(),
                            "parent_identity": parentInfo?["identity"] ?? NSNull(),
                            "free": NSNull()
                        ])
                    }
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "volumes":
            queue.async {
                let serial = query["serial"] ?? ""
                let transport = query["transport_id"].flatMap { $0.isEmpty ? nil : $0 }
                guard !serial.isEmpty else {
                    self.reply(completion, ["volumes": [] as [Record]])
                    return
                }
                do {
                    let volumes = try NativeEngine.listVolumes(serial: serial, transportID: transport)
                    self.reply(completion, ["volumes": volumes])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "mkdir":
            guard let body = body else { return false }
            queue.async {
                do {
                    try coordinator.withEditLock {
                        let side = body.text("side", "remote")
                        let base = try NativeEngine.normalizePath(side: side, path: body.text("base"))
                        var serial: String? = nil
                        var transport: String? = nil
                        var adbPath: String? = nil
                        if side == "remote" {
                            let s = body.text("serial")
                            guard !s.isEmpty else { throw NativeEngineError.commandFailed("Select a connected Android device.") }
                            let bound = try NativeEngine.bindDeviceStrict(
                                serial: s,
                                expectedTransport: (body["transport_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                expectedBootID: (body["boot_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                            )
                            serial = bound.serial
                            transport = bound.transportID
                            adbPath = bound.adbPath
                        }
                        if let expectedParent = body["parent_identity"] as? Record {
                            let curParent = try NativeEngine.getInfo(side: side, serial: serial, transportID: transport, path: base)
                            guard let cur = curParent, cur.flag("directory"), !cur.flag("link"),
                                  NativeEngine.sameObject(expectedParent, cur) else {
                                throw NativeEngineError.storageChanged("Target folder changed before creating subfolder. Refresh and try again.")
                            }
                        }
                        try NativeEngine.makeDirectory(
                            side: side, base: base, name: body.text("name"),
                            serial: serial, transportID: transport, adbPath: adbPath
                        )
                    }
                    NativeEngine.logActivity("Folder created", details: ["side": body.text("side", "remote")])
                    self.reply(completion, ["ok": true])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "rename":
            guard let body = body else { return false }
            queue.async {
                do {
                    try coordinator.withEditLock {
                        let side = body.text("side", "remote")
                        let base = try NativeEngine.normalizePath(side: side, path: body.text("base"))
                        var serial: String? = nil
                        var transport: String? = nil
                        var adbPath: String? = nil
                        var serverGeneration: String? = nil
                        if side == "remote" {
                            let s = body.text("serial")
                            guard !s.isEmpty else { throw NativeEngineError.commandFailed("Select a connected Android device.") }
                            let bound = try NativeEngine.bindDeviceStrict(
                                serial: s,
                                expectedTransport: (body["transport_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                expectedBootID: (body["boot_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                            )
                            serial = bound.serial
                            transport = bound.transportID
                            adbPath = bound.adbPath
                            serverGeneration = bound.serverGeneration
                        }
                        if let expectedParent = body["parent_identity"] as? Record {
                            let curParent = try NativeEngine.getInfo(side: side, serial: serial, transportID: transport, path: base)
                            guard let cur = curParent, cur.flag("directory"), !cur.flag("link"),
                                  NativeEngine.sameObject(expectedParent, cur) else {
                                throw NativeEngineError.storageChanged("Parent folder changed before rename. Refresh and try again.")
                            }
                        }
                        try NativeEngine.renameItem(
                            side: side, base: base,
                            oldName: body.text("oldName"), newName: body.text("name"),
                            serial: serial, transportID: transport, adbPath: adbPath,
                            expectedServerGeneration: serverGeneration, expectedSourceInfo: body["source_identity"] as? Record
                        )
                    }
                    NativeEngine.logActivity("Item renamed", details: ["side": body.text("side", "remote")])
                    self.reply(completion, ["ok": true])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "delete":
            guard let body = body else { return false }
            queue.async {
                do {
                    let job = try coordinator.startDelete(body: body)
                    self.reply(completion, ["job": job])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "transfer":
            guard let body = body else { return false }
            queue.async {
                do {
                    let job = try coordinator.startJob(body: body)
                    self.reply(completion, ["job": job])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "job":
            queue.async {
                let sinceSeq = UInt64(query["since_seq"] ?? "0") ?? 0
                self.reply(completion, [
                    "job": coordinator.jobSnapshot() ?? NSNull(),
                    "completions": coordinator.completionsSnapshot(since: sinceSeq)
                ])
            }
            return true

        case "pause":
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.pauseJob()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "resume":
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.resumeJob()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "discard":
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.discardJob()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "cancel":
            queue.async {
                self.reply(completion, ["job": coordinator.cancelJob() ?? NSNull()])
            }
            return true

        case "conflict":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.resolveConflict(body: body)])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "queue":
            if let body = body {
                queue.async {
                    do {
                        self.reply(completion, try coordinator.enqueue(body))
                    } catch {
                        self.reply(completion, ["error": error.localizedDescription])
                    }
                }
            } else {
                queue.async {
                    self.reply(completion, coordinator.queueSnapshot())
                }
            }
            return true

        case "queue-action":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, try coordinator.queueAction(body))
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "history":
            queue.async {
                let limit = Int(query["limit"] ?? "50") ?? 50
                let offset = Int(query["offset"] ?? "0") ?? 0
                self.reply(completion, coordinator.transferHistory(limit: limit, offset: offset))
            }
            return true

        case "quit-begin":
            queue.async {
                self.reply(completion, coordinator.beginQuitDrain())
            }
            return true

        case "quit-cancel":
            queue.async {
                coordinator.cancelQuitDrain()
                self.reply(completion, ["ok": true])
            }
            return true

        case "quit-drain":
            queue.async {
                let timeout = Double(query["timeout"] ?? "30") ?? 30.0
                let settled = coordinator.waitForDrain(timeout: timeout)
                self.reply(completion, ["settled": settled, "job": coordinator.jobSnapshot() ?? NSNull()])
            }
            return true

        case "history-clear":
            queue.async {
                do {
                    let confirmed = body?.flag("confirmed") ?? false
                    self.reply(completion, try coordinator.clearHistory(confirmed: confirmed))
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "history-select":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.selectReport(id: body.text("id"))])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "history-log":
            queue.async {
                let id = query["id"] ?? ""
                if let active = coordinator.jobSnapshot(), active.text("id") == id {
                    self.reply(completion, ["log": active["log"] as? [String] ?? []])
                } else if let report = coordinator.journal.readReport(id: id) {
                    self.reply(completion, ["log": report["log"] as? [String] ?? []])
                } else {
                    self.reply(completion, ["error": "Transfer log is unavailable."])
                }
            }
            return true

        case "recovery-stages":
            queue.async {
                self.reply(completion, coordinator.listRecoveryStaging(id: query["id"] ?? ""))
            }
            return true

        case "recovery-cleanup":
            guard let body = body else { return false }
            queue.async {
                do {
                    let result = try coordinator.cleanupRecoveryStaging(
                        jobID: body.text("id"),
                        stageID: body.text("stage_id"),
                        confirmed: body.flag("confirmed")
                    )
                    self.reply(completion, result)
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "export-clipboard":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.exportFiles(body: body, kind: "clipboard")])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "preview":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, ["job": try coordinator.exportFiles(body: body, kind: "preview")])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "preview-cleanup":
            queue.async {
                if let id = body?["id"] as? String {
                    let result = coordinator.cleanupPreview(id: id)
                    self.reply(completion, result)
                } else {
                    self.reply(completion, ["ok": false, "retained": false, "reason": "Missing preview id."])
                }
            }
            return true

        case "retained-previews":
            queue.async {
                self.reply(completion, ["items": coordinator.retainedPreviews()])
            }
            return true

        case "properties":
            if query["recursive"] == "1", let scanID = query["scan_id"], !scanID.isEmpty {
                coordinator.registerScanToken(scanID)
            }
            queue.async {
                do {
                    self.reply(completion, try coordinator.properties(query: query))
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "properties-cancel":
            if let id = body?["id"] as? String { coordinator.cancelPropertyScan(id: id) }
            self.reply(completion, ["ok": true])
            return true

        case "selection-size":
            guard let body = body else { return false }
            let side = body.text("side", "local")
            if let scanID = body["scan_id"] as? String, !scanID.isEmpty {
                coordinator.registerScanToken(scanID, pane: side)
            }
            queue.async {
                do {
                    self.reply(completion, try coordinator.selectionSize(body: body))
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "checksum":
            guard let body = body else { return false }
            let scanID = (body["scan_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let scanID = scanID { coordinator.registerScanToken(scanID) }
            queue.async {
                defer { if let scanID = scanID { coordinator.retireScanToken(scanID) } }
                let side = body.text("side", "local")
                let path = body.text("path")
                do {
                    let hash: String
                    if side == "local" {
                        hash = try NativeTransfer.sha256Local(path: path, shouldCancel: { coordinator.isScanCancelled(scanID) })
                    } else {
                        let serial = body.text("serial")
                        let transport = (body["transport_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        hash = try NativeTransfer.sha256Remote(
                            serial: serial, transportID: transport, path: path,
                            shouldCancel: { coordinator.isScanCancelled(scanID) },
                            onProcess: { coordinator.attachScanProcess(scanID, process: $0) },
                            onProcessExited: { coordinator.detachScanProcess(scanID) }
                        )
                    }
                    self.reply(completion, ["sha256": hash, "path": path])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "activity":
            queue.async {
                self.reply(completion, ["entries": NativeEngine.readActivity()])
            }
            return true

        case "activity-clear":
            queue.async {
                NativeEngine.writeActivity([])
                self.reply(completion, ["ok": true])
            }
            return true

        case "diagnostics":
            queue.async {
                self.reply(completion, NativeEngine.diagnostics())
            }
            return true

        case "adb-info":
            queue.async {
                let details: Record?
                if let adbPath = NativeEngine.findADB(),
                   let inspected = try? NativeEngine.inspectADB(adbPath) {
                    details = inspected
                } else {
                    details = nil
                }
                self.reply(completion, [
                    "adb": details ?? NSNull(),
                    "available": details != nil,
                    "brew": NativeEngine.findHomebrew() ?? NSNull(),
                    "architecture": NativeEngine.currentArch,
                    "runtime": "native-swift"
                ])
            }
            return true

        case "adb-discover":
            queue.async {
                do {
                    let details = try adbManager.rediscoverADB()
                    self.reply(completion, ["adb": details ?? NSNull()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "adb-progress":
            self.reply(completion, adbManager.progressSnapshot())
            return true

        case "adb-cancel":
            adbManager.requestCancel()
            self.reply(completion, ["ok": true])
            return true

        case "adb-select":
            guard let body = body else { return false }
            queue.async {
                do {
                    let details = try adbManager.selectADB(path: body.text("path"))
                    self.reply(completion, ["adb": details ?? NSNull()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "adb-import":
            guard let body = body else { return false }
            queue.async {
                do {
                    let details = try adbManager.importPlatformTools(source: body.text("path"))
                    self.reply(completion, ["adb": details ?? NSNull()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "adb-brew-install":
            guard let body = body else { return false }
            queue.async {
                do {
                    let details = try adbManager.installWithHomebrew(confirmed: body.flag("confirmed"))
                    self.reply(completion, ["adb": details ?? NSNull()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "adb-remove":
            guard let body = body else { return false }
            queue.async {
                do {
                    let details = try adbManager.removeManagedADB(confirmed: body.flag("confirmed"))
                    self.reply(completion, ["adb": details ?? NSNull()])
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "setup-write-test":
            guard let body = body else { return false }
            queue.async {
                do {
                    self.reply(completion, try coordinator.testAndroidWrite(body: body))
                } catch {
                    self.reply(completion, ["error": error.localizedDescription])
                }
            }
            return true

        case "reveal":
            if let path = body?["path"] as? String {
                DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            }
            self.reply(completion, ["ok": true])
            return true

        default:
            return false
        }
    }
}
