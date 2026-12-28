import Cocoa

final class NativeMainController: NSObject {
    let api: NativeAPI
    let window: NSWindow
    let local = NativeFilePane(side: "local")
    let remote = NativeFilePane(side: "remote")
    var onPreview: (([String], String?) -> Void)?
    var onSetup: (() -> Void)?
    var onReady: (() -> Void)?
    var onSheetDismissed: (() -> Void)?
    private let root = NSStackView()
    private let deviceMenu = NSPopUpButton()
    private let connection = NSTextField(labelWithString: "Checking devices…")
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let hiddenCheck = NSButton(checkboxWithTitle: "Show hidden files", target:nil, action:nil)
    private let verifyCheck = NSButton(checkboxWithTitle: "Verify SHA-256", target:nil, action:nil)
    private let internalClipboardCheck = NSButton(checkboxWithTitle: "Internal clipboard", target:nil, action:nil)
    private let appearance = NSPopUpButton()
    private let inspectorCheck = NSButton(checkboxWithTitle: "Details", target:nil, action:nil)
    private let inspector = NSTextField(wrappingLabelWithString: "Select a file or folder.")
    private let inspectorButton = nativeButton("Properties…",target:nil,action:nil)
    private var inspectorRow: NSStackView!
    private let transferTitle = NSTextField(labelWithString: "Transfers · Idle")
    private let transferDetail = NSTextField(labelWithString: "Select files to copy between panes.")
    private let progress = NSProgressIndicator()
    private var transferActions: [String:NSButton] = [:]
    private var progressRow: NSStackView!
    private var queuePanel: NativeRecordsWindow?
    private var historyPanel: NativeRecordsWindow?
    private var activityPanel: NativeTextWindow?
    private var propertyPanel: NativePropertiesWindow?
    private var conflictAlert: NSAlert?
    private var conflictID: String?
    private var resolvingConflict = false
    private var settings: Record = [:]
    private var prefsLoaded = false
    private var saveWork: DispatchWorkItem?
    private var saving = false
    private var savePending = false
    private var saveWaiters: [() -> Void] = []
    private var stateTimer: Timer?
    private var jobTimer: Timer?
    private var stateChecking = false
    private var jobChecking = false
    private var deviceSignature = ""
    private var serial = ""
    private var transport = ""
    private var connected = false
    private var devices: [Record] = []
    private var adbAvailable = false
    private var home = NSHomeDirectory()
    private var downloads = NSHomeDirectory()+"/Downloads"
    private var volumeKey = ""
    private var volumeDate = Date.distantPast
    private struct SelectionMeasurement {
        let key: [String]
        let count: Int
        var bytes: Int64
        var incomplete: Bool
        var calculating: Bool
        var pending: DispatchWorkItem?
        var scanID: String?
    }
    private var measurements: [String: SelectionMeasurement] = [:]
    private var activeSide = "local"
    private var generation = 0
    private var starting = false
    private var editing = false
    private var job: Record = [:]
    private var queue: Record = [:]
    private var lastFinished = ""
    private var lastCompletionSeq: UInt64 = 0
    private var deliveredCompletionKeys: Set<String> = []
    private(set) var deliveredTerminalJobs: [Record] = []
    private var clipboard: Record?
    private var clipboardChange: Int?
    private var clipboardExportJob: String?
    private var clipboardExportPasteboardCount: Int?
    private var previewExportJob: String?
    private var setupOffered = false
    var currentJob: Record { job }
    var currentNoticeText: String { notice.stringValue }
    var currentTransferTitle: String { transferTitle.stringValue }
    var currentTransferDetail: String { transferDetail.stringValue }
    var canResumeCurrentJob: Bool { transferActions["resume"]?.isEnabled == true }
    var busy: Bool { job.text("status") == "running" }
    var recoverable: Bool { ["paused","interrupted"].contains(job.text("status")) }
    var operationPending: Bool { busy || starting || editing }
    var activePane: NativeFilePane { activeSide == "local" ? local : remote }
    var ready: Bool { prefsLoaded }
    var hasADB: Bool { adbAvailable }

    init(api: NativeAPI, window: NSWindow) {
        self.api = api; self.window = window
        super.init()
        build()
    }
    deinit { stateTimer?.invalidate();jobTimer?.invalidate() }
    func begin() {
        api.call("bootstrap") { [weak self] data in
            guard let self=self else{return}
            if let error=data["error"] as? String{self.notify(error);self.onReady?();return}
            self.home=data.text("home",self.home);self.downloads=data.text("downloads",self.downloads)
            self.adbAvailable=data["adb"] is String
            self.loadSettings(data.record("settings"))
            self.navigate(self.local,self.settings.text("localPath",self.home),fallback:true)
            self.onReady?()
            self.refreshState()
            self.stateTimer=Timer.scheduledTimer(withTimeInterval:3,repeats:true){[weak self] _ in self?.refreshState()}
            self.jobTimer=Timer.scheduledTimer(withTimeInterval:0.5,repeats:true){[weak self] _ in
                guard let self=self,self.busy || !self.queue.records("items").isEmpty else{return}
                self.refreshJob()
            }
        }
    }
    private func build() {
        let name=NSTextField(labelWithString:"DroidBridge")
        name.font = .systemFont(ofSize:22,weight:.semibold)
        let version=NSTextField(labelWithString:Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "1.0.0")
        version.textColor = .secondaryLabelColor
        deviceMenu.target=self;deviceMenu.action=#selector(selectDevice)
        deviceMenu.addItem(withTitle:"Checking Android devices…")
        deviceMenu.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let header=horizontalStack([name,version,flexibleSpace(),connection,deviceMenu,nativeButton("↻",target:self,action:#selector(refresh))])
        for control in [hiddenCheck,verifyCheck,internalClipboardCheck,inspectorCheck] {control.target=self;control.action=#selector(changePreferences)}
        for mode in ["System","Light","Dark"]{appearance.addItem(withTitle:mode)}
        appearance.target=self;appearance.action=#selector(changePreferences)
        let prefs=horizontalStack([hiddenCheck,verifyCheck,internalClipboardCheck,flexibleSpace(),appearance,inspectorCheck])
        notice.textColor = .systemOrange
        notice.maximumNumberOfLines = 2
        notice.isHidden=true
        let split=NSSplitView()
        split.isVertical=true
        split.dividerStyle = .thin
        split.addArrangedSubview(local);split.addArrangedSubview(remote)
        split.setHoldingPriority(.defaultLow,forSubviewAt:0)
        split.setHoldingPriority(.defaultLow,forSubviewAt:1)
        local.widthAnchor.constraint(greaterThanOrEqualToConstant:350).isActive=true
        remote.widthAnchor.constraint(greaterThanOrEqualToConstant:350).isActive=true
        local.action={ [weak self] key,pane,value in self?.paneAction(key,pane,value) }
        remote.action=local.action
        local.selectionChanged={ [weak self] pane in
            self?.updateSelectionMeasurement(pane);self?.updateInspector();self?.updateControls()
        }
        remote.selectionChanged=local.selectionChanged
        for pane in [local,remote] {
            pane.loadChildren = { [weak self, weak pane] path, completion in
                guard let self=self,let pane=pane,pane.ready else { completion(["error":"Folder unavailable."]); return }
                let identity=self.transport
                self.api.call(queryPath("list",["side":pane.side,"path":path,"serial":self.serial,"transport_id":identity])) { data in
                    guard pane.side=="local" || self.transport==identity else { completion(["error":"Android connection changed."]);return }
                    completion(data)
                }
            }
        }
        local.capacityChanged={ [weak self] in self?.refreshSelectionSummaries() }
        remote.capacityChanged=local.capacityChanged
        local.dragRecord={ [weak self] pane,name in self?.sourceRecord(pane,names:[name]) ?? [:] }
        remote.dragRecord=local.dragRecord
        local.drop={ [weak self] pasteboard,pane,path in self?.handleDrop(pasteboard,pane,path) ?? false }
        remote.drop=local.drop
        inspector.maximumNumberOfLines=2
        inspector.font = .systemFont(ofSize:12)
        inspector.lineBreakMode = .byTruncatingTail
        inspectorButton.target=self;inspectorButton.action=#selector(inspectorProperties)
        inspectorRow=horizontalStack([inspector,flexibleSpace(),inspectorButton])
        inspectorRow.isHidden=true
        transferTitle.font = .systemFont(ofSize:14,weight:.semibold)
        transferDetail.lineBreakMode = .byTruncatingTail
        transferDetail.font = .systemFont(ofSize:12)
        progress.minValue=0;progress.maxValue=100;progress.isIndeterminate=false
        progress.style = .bar
        let labels=[("Queue","queue"),("History","history"),("Pause","pause"),("Resume","resume"),("Dismiss Recovery","discard"),("Cancel","cancel")]
        for (label,key) in labels {
            let button=nativeButton(label,target:self,action:#selector(transferAction(_:)))
            button.identifier=NSUserInterfaceItemIdentifier(key)
            transferActions[key]=button
        }
        let transferHeader=horizontalStack([transferTitle,flexibleSpace()]+labels.compactMap{transferActions[$0.1]})
        progressRow=NSStackView(views:[transferDetail,progress])
        progressRow.orientation = .vertical;progressRow.alignment = .leading;progressRow.spacing=4
        progress.widthAnchor.constraint(equalTo:progressRow.widthAnchor).isActive=true
        transferDetail.widthAnchor.constraint(equalTo:progressRow.widthAnchor).isActive=true
        let footer = NSView()
        let shortcuts = NSTextField(labelWithString: "Space: Quick Look · ⌘C / ⌘V: Copy / Paste")
        shortcuts.font = .systemFont(ofSize: 12)
        shortcuts.textColor = .secondaryLabelColor
        shortcuts.lineBreakMode = .byTruncatingTail
        shortcuts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let supportLink = NSButton(title: "Buy me a beer", target: self, action: #selector(support))
        supportLink.identifier = NSUserInterfaceItemIdentifier("footerSupportLink")
        supportLink.isBordered = false
        supportLink.attributedTitle = NSAttributedString(string: "Buy me a beer", attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ])
        supportLink.setAccessibilityRole(.link)
        supportLink.setAccessibilityLabel("Buy me a beer")
        supportLink.toolTip = "Open Ko-fi in your browser"
        for view in [shortcuts, supportLink] {
            footer.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            shortcuts.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            shortcuts.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            shortcuts.trailingAnchor.constraint(lessThanOrEqualTo: supportLink.leadingAnchor, constant: -12),
            shortcuts.topAnchor.constraint(greaterThanOrEqualTo: footer.topAnchor),
            shortcuts.bottomAnchor.constraint(lessThanOrEqualTo: footer.bottomAnchor),
            supportLink.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            supportLink.topAnchor.constraint(equalTo: footer.topAnchor),
            supportLink.bottomAnchor.constraint(equalTo: footer.bottomAnchor)
        ])
        root.orientation = .vertical;root.alignment = .leading;root.spacing=8
        for view in [header,prefs,notice,split,inspectorRow!,transferHeader,progressRow!,footer] {
            root.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo:root.widthAnchor).isActive=true
        }
        let content=NSView()
        content.addSubview(root);root.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([root.topAnchor.constraint(equalTo:content.topAnchor,constant:12),
                                     root.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-10),
                                     root.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:12),
                                     root.trailingAnchor.constraint(equalTo:content.trailingAnchor,constant:-12),
                                     split.heightAnchor.constraint(greaterThanOrEqualToConstant:350)])
        window.contentView=content
        DispatchQueue.main.async{split.setPosition(split.bounds.width/2,ofDividerAt:0)}
        activate(local);updateControls()
    }
    func notify(_ message:String) {
        notice.stringValue=message;notice.isHidden=message.isEmpty
    }
    @objc private func support(){NSWorkspace.shared.open(URL(string:"https://ko-fi.com/akashijk")!)}
    @objc private func refresh(){refreshState(force:true)}
    @objc private func inspectorProperties(){showProperties(activePane)}
    func activate(_ pane:NativeFilePane){activeSide=pane.side;local.updateActive(pane===local);remote.updateActive(pane===remote);updateInspector()}
    private func loadSettings(_ data:Record) {
        settings=data;prefsLoaded=true
        hiddenCheck.state=data.flag("showHidden") ? .on:.off
        verifyCheck.state=data.flag("verify") ? .on:.off
        internalClipboardCheck.state=((data["internalClipboard"] as? Bool) ?? true) ? .on:.off
        inspectorCheck.state=data.flag("inspector") ? .on:.off
        inspectorRow.isHidden = inspectorCheck.state != .on
        appearance.selectItem(at:["system","light","dark"].firstIndex(of:data.text("appearance","system")) ?? 0)
        for pane in [local,remote]{
            pane.showHidden=data.flag("showHidden")
            pane.applyPreferences(data.record("paneViews").record(pane.side))
        }
        settings["paneViews"] = ["local":local.preferences,"remote":remote.preferences]
        applyAppearance();updateBookmarks(local)
        if data.flag("activity"){showActivity()}
    }
    @objc private func changePreferences(){
        settings["showHidden"]=hiddenCheck.state == .on;settings["verify"]=verifyCheck.state == .on
        settings["internalClipboard"]=internalClipboardCheck.state == .on
        settings["inspector"]=inspectorCheck.state == .on
        settings["appearance"]=["system","light","dark"][max(0,appearance.indexOfSelectedItem)]
        inspectorRow.isHidden=inspectorCheck.state != .on
        for pane in [local,remote]{pane.showHidden=hiddenCheck.state == .on;pane.render()}
        applyAppearance();saveSettings()
    }
    private func applyAppearance(){
        switch settings.text("appearance"){
        case "light":NSApp.appearance=NSAppearance(named:.aqua)
        case "dark":NSApp.appearance=NSAppearance(named:.darkAqua)
        default:NSApp.appearance=nil
        }
    }
    func saveSettings(){
        guard prefsLoaded else{return}
        saveWork?.cancel()
        let work=DispatchWorkItem{[weak self] in self?.flushPreferences()}
        saveWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+0.15,execute:work)
    }
    private func flushPreferences(completion: (() -> Void)? = nil){
        if let completion=completion{saveWaiters.append(completion)}
        if saving{savePending=true;return}
        saving=true
        api.call("settings",["settings":settings]){[weak self] data in
            guard let self=self else{return}
            self.saving=false
            if let error=data["error"] as? String{self.notify(error)}
            if self.savePending{self.savePending=false;self.flushPreferences()}
            else{let waiters=self.saveWaiters;self.saveWaiters=[];waiters.forEach{$0()}}
        }
    }
    private func updateBookmarks(_ pane:NativeFilePane){
        let all=settings.record("bookmarks")
        let paths=pane.side=="local" ? all["local"] as? [String] : all.record("remote")[serial] as? [String]
        pane.setBookmarks(paths ?? [])
    }
    private func toggleBookmark(_ pane:NativeFilePane){
        guard pane.ready else{return}
        var all=settings.record("bookmarks")
        if pane.side=="local"{
            var paths=all["local"] as? [String] ?? [];toggle(&paths,pane.path);all["local"]=paths
        }else{
            var remoteBookmarks=all.record("remote")
            var paths=remoteBookmarks[serial] as? [String] ?? [];toggle(&paths,pane.path)
            remoteBookmarks[serial]=paths;all["remote"]=remoteBookmarks
        }
        settings["bookmarks"]=all;updateBookmarks(pane);saveSettings()
    }
    private func toggle(_ list:inout [String],_ path:String){if let index=list.firstIndex(of:path){list.remove(at:index)}else{list.append(path)}}
    func refreshState(force:Bool=false){
        guard !stateChecking else{return}
        stateChecking=true
        let expected=generation
        let endpoint = lastCompletionSeq > 0 ? queryPath("state", ["since_seq": String(lastCompletionSeq)]) : "state"
        api.call(endpoint){[weak self] data in
            guard let self=self else{return}
            self.stateChecking=false
            if let error=data["error"] as? String{
                self.notify(error);self.connected=false;self.transport="";self.remote.available=false;self.remote.invalidate("Android connection unavailable.")
                self.updateControls();return
            }
            self.adbAvailable=data["adb"] is String
            self.devices=data.records("devices")
            if expected==self.generation && !self.starting{
                self.consumeCompletions(data.records("completions"))
                if let j=data["job"] as? Record{self.applyJob(j)}
                self.applyQueue(data.record("queue"))
            }
            let oldSerial=self.serial,oldTransport=self.transport,oldConnected=self.connected
            if !self.devices.contains(where:{$0.text("serial")==self.serial}) && !self.operationPending && !self.recoverable{
                self.serial=(self.devices.first(where:{$0.text("state")=="device"}) ?? self.devices.first)?.text("serial") ?? ""
            }
            let selected=self.devices.first(where:{$0.text("serial")==self.serial})
            self.transport=selected?.text("transport_id") ?? ""
            self.connected=selected?.text("state")=="device" && !self.transport.isEmpty
            self.remote.available=self.connected
            self.rebuildDeviceMenu()
            self.remote.title.stringValue=selected?.text("model","Android device") ?? "Android device"
            self.connection.stringValue=self.connected ? "Connected" : (!self.adbAvailable ? "ADB unavailable" : selected?.text("state")=="unauthorized" ? "Authorize USB debugging" : selected?.text("state")=="offline" ? "Device offline" : "No device connected")
            self.remote.caption.stringValue=self.connection.stringValue
            if !self.connected {
                if oldConnected || self.remote.ready || self.remote.loading || oldTransport != self.transport || oldSerial != self.serial {
                    self.remote.invalidate(self.adbAvailable ? "Connect an authorized Android device." : "Choose Help → Setup and ADB… to configure ADB.")
                }
                self.remote.setVolumes([])
            }else if force || !oldConnected || oldSerial != self.serial || oldTransport != self.transport{
                self.remote.invalidate("Reading Android storage…")
                let saved=self.settings.record("remotePaths").text(self.serial,"/sdcard")
                self.navigate(self.remote,saved,fallback:true)
            }
            if let clip=self.clipboard,clip.text("source_side")=="remote",clip.text("serial") != self.serial || clip.text("transport_id") != self.transport {
                self.clipboard=nil
            }
            self.updateBookmarks(self.remote);self.refreshVolumes()
            self.updateControls()
            if !self.setupOffered && !self.settings.flag("setupDismissed") && !self.connected && self.window.isVisible && self.window.attachedSheet==nil {
                self.setupOffered=true;self.onSetup?()
            }
            if self.activityPanel != nil {self.refreshActivity()}
        }
    }
    private func rebuildDeviceMenu(){
        let signature=jsonString(devices)+String(adbAvailable)
        if signature != deviceSignature {
            deviceSignature=signature;deviceMenu.removeAllItems()
            if devices.isEmpty{deviceMenu.addItem(withTitle:adbAvailable ? "No Android device":"ADB unavailable")}
            for d in devices{
                deviceMenu.addItem(withTitle:d.text("model","Android")+" · "+(d.text("state")=="device" ? d.text("serial"):d.text("state")))
                deviceMenu.lastItem?.representedObject=d.text("serial")
            }
        }
        if let index=deviceMenu.itemArray.firstIndex(where:{($0.representedObject as? String)==serial}){deviceMenu.selectItem(at:index)}
        deviceMenu.isEnabled = !operationPending && !devices.isEmpty
    }
    @objc private func selectDevice(){
        guard !operationPending,let selected=deviceMenu.selectedItem?.representedObject as? String else{return}
        serial=selected;transport="";connected=false;remote.available=false;remote.invalidate("Connecting…");refreshState()
    }
    private func cancelSelectionMeasurement(_ side: String) {
        if let previous = measurements.removeValue(forKey: side) {
            previous.pending?.cancel()
            if previous.pending == nil, let identifier = previous.scanID { api.call("properties-cancel", ["id":identifier]) { _ in } }
        }
    }
    private func updateSelectionMeasurement(_ pane: NativeFilePane) {
        let side = pane.side
        let selected = pane.ready ? pane.selected : []
        let names = pane.selectedPaths.sorted()
        let key = [pane.path, String(pane.generation), side == "remote" ? transport : ""] + names
        if measurements[side]?.key == key { refreshSelectionSummaries(); return }
        cancelSelectionMeasurement(side)
        guard !selected.isEmpty else { refreshSelectionSummaries(); return }
        var bytes: Int64 = 0
        var incomplete = false
        var folders: [String] = []
        for entry in selected {
            if entry.flag("link") || entry.flag("special") { incomplete = true }
            else if entry.flag("directory") { folders.append(entry.text("detailPath",joinedPath(pane.path,entry.text("name")))) }
            else if let size = (entry["size"] as? NSNumber)?.int64Value, size >= 0 {
                let sum = bytes.addingReportingOverflow(size)
                bytes = sum.overflow ? Int64.max : sum.partialValue
            } else { incomplete = true }
        }
        var state = SelectionMeasurement(key:key,count:selected.count,bytes:bytes,incomplete:incomplete,calculating:!folders.isEmpty)
        if !folders.isEmpty {
            let request: Record = ["side":side,"path":pane.path,"paths":folders,"serial":serial,"transport_id":transport,
                                   "scan_id":UUID().uuidString.lowercased()]
            let identifier = request.text("scan_id")
            let work = DispatchWorkItem { [weak self] in
                guard let self = self,self.measurements[side]?.scanID == identifier else { return }
                self.measurements[side]?.pending = nil
                self.api.call("selection-size",request) { [weak self] result in
                    guard let self = self,self.measurements[side]?.scanID == identifier,
                          var current = self.measurements[side] else { return }
                    current.scanID = nil;current.calculating = false
                    if let folderBytes = (result["size"] as? NSNumber)?.int64Value, folderBytes >= 0 {
                        let sum = current.bytes.addingReportingOverflow(folderBytes)
                        current.bytes = sum.overflow ? Int64.max : sum.partialValue
                        current.incomplete = current.incomplete || result.number("unreadable") > 0
                    } else { current.incomplete = true }
                    self.measurements[side] = current
                    self.refreshSelectionSummaries()
                }
            }
            state.pending = work
            state.scanID = identifier
            DispatchQueue.main.asyncAfter(deadline:.now()+0.25,execute:work)
        }
        measurements[side] = state
        refreshSelectionSummaries()
    }
    private func refreshSelectionSummaries() {
        for pane in [local,remote] {
            guard pane.ready else { pane.setSelectionSummary(""); continue }
            guard let state = measurements[pane.side] else { pane.setSelectionSummary("0 selected"); continue }
            let destination = pane === local ? remote : local
            let count = "\(state.count) selected"
            let size = formatBytes(NSNumber(value:state.bytes))
            var summary = count + " · " + (state.calculating ? "Calculating…" : state.incomplete ? "≥ "+size+" (partial)" : size)
            var tooltip = summary
            let free = destination.ready ? destination.availableBytes : nil
            let shortage = free.map { state.bytes > $0 } ?? false
            if shortage, let free = free {
                summary += " · Insufficient space"
                tooltip = count + " · " + size + " · " + formatBytes(NSNumber(value:free)) + " free on " + destination.title.stringValue
            }
            pane.setSelectionSummary(summary,exceedsSpace:shortage,tooltip:tooltip)
        }
    }
    private func refreshVolumes(){
        let key=connected ? serial+":"+transport:""
        if key != volumeKey{volumeKey=key;volumeDate = .distantPast;remote.setVolumes([])}
        guard !key.isEmpty,Date().timeIntervalSince(volumeDate)>25 else{return}
        volumeDate=Date()
        api.call(queryPath("volumes",["serial":serial,"transport_id":transport])){[weak self] result in
            guard let self=self,self.volumeKey==key else{return};self.remote.setVolumes(result.records("volumes"))
        }
    }
    func navigate(_ pane:NativeFilePane,_ target:String,history:Bool=true,fallback:Bool=false,preserve:Bool=false){
        guard !target.isEmpty, !pane.loading, pane.side=="local" || connected else{return}
        pane.generation += 1;let ticket=pane.generation,oldPath=pane.path,oldReady=pane.ready
        let identity=transport
        pane.ready=false;pane.setStatus("Loading…",loading:true);updateSelectionMeasurement(pane)
        let params=["side":pane.side,"path":target,"serial":serial,"transport_id":transport]
        api.call(queryPath("list",params)){[weak self,weak pane] data in
            guard let self=self,let pane=pane,pane.generation==ticket,pane.side=="local" || self.transport==identity else{return}
            pane.loading=false
            if let error=data["error"] as? String{
                if fallback && target != (pane.side=="local" ? self.home:"/sdcard"){
                    self.navigate(pane,pane.side=="local" ? self.home:"/sdcard",history:false);return
                }
                pane.ready=oldReady;pane.setStatus(error);pane.pathField.stringValue=oldPath;self.updateSelectionMeasurement(pane);self.notify(error)
                self.updateControls();return
            }
            let path=data.text("path",target)
            if history && oldReady && !oldPath.isEmpty && oldPath != path {pane.history.append(oldPath)}
            if !preserve{pane.filter.stringValue=""}
            pane.setEntries(
                data.records("entries"),
                path: path,
                free: data["free"],
                capacity: data.record("capacity"),
                preserveSelection: preserve,
                parentInfo: data["parent_info"] as? Record,
                parentIdentity: data["parent_identity"] as? [Any]
            )
            if pane.side=="local"{self.settings["localPath"]=path}
            else{var remotePaths=self.settings.record("remotePaths");remotePaths[self.serial]=path;self.settings["remotePaths"]=remotePaths}
            self.updateBookmarks(pane);self.saveSettings();self.updateControls()
        }
    }
    func paneAction(_ key:String,_ pane:NativeFilePane,_ value:String?){
        activate(pane)
        if pane.nestedSelection && ["rename","delete","properties","preview","export"].contains(key) { notify("Open the containing folder for this action.");return }
        switch key{
        case "activate":break
        case "navigate":if let value=value{navigate(pane,value)}
        case "home":navigate(pane,home)
        case "downloads":navigate(pane,downloads)
        case "volumes":navigate(pane,"/Volumes")
        case "internal":navigate(pane,"/sdcard")
        case "remoteDownloads":navigate(pane,"/sdcard/Download")
        case "up":navigate(pane,parentPath(pane.path))
        case "back":if let path=pane.history.popLast(){navigate(pane,path,history:false)}
        case "refresh":navigate(pane,pane.path,history:false,preserve:true)
        case "reveal":if pane.ready{NSWorkspace.shared.open(URL(fileURLWithPath:pane.path))}
        case "bookmark":toggleBookmark(pane)
        case "preferences":var p=settings.record("paneViews");p[pane.side]=pane.preferences;settings["paneViews"]=p;saveSettings()
        case "mkdir","rename":editItem(pane,key)
        case "delete":deleteItems(pane)
        case "properties":showProperties(pane)
        case "preview":preview(pane)
        case "export":exportClipboard(pane)
        case "copy":setClipboard(pane)
        case "paste":paste(pane)
        case "transfer":
            let other=pane===local ? remote:local
            guard other.ready else{notify("Choose an available destination.");return}
            submitSource(selectionSource(pane),destinationSide:other.side,destination:other.path)
        default:break
        }
    }
    func sourceRecord(_ pane:NativeFilePane,names:[String])->Record{
        ["source_side":pane.side,"source":pane.path,"names":names,"serial":serial,"transport_id":transport,"move":false]
    }
    private func selectionSource(_ pane: NativeFilePane) -> Record {
        let snap = pane.selectionSnapshot
        var record = sourceRecord(pane, names: snap.names)
        if pane.viewMode == "details" {
            // `snap.paths` is already parent-deduplicated in O(N * depth) (REM-34).
            record["source_paths"] = snap.paths
        }
        return record
    }
    private func updateControls(){
        for pane in [local,remote]{pane.updateEnabled();pane.setMutationEnabled(!operationPending && !recoverable)}
        deviceMenu.isEnabled = !operationPending && !devices.isEmpty
        let canPause = busy && job.text("operation") == "copy" && !job.flag("cancel_requested")
        let canCancel = busy && !job.flag("cancel_requested")
        let st = job.text("status")
        let hasFailedItems = ["error", "failed", "partial"].contains(st) || job.number("failed") > 0
        let retryableStatus = recoverable || hasFailedItems
        let canResume = !starting && job.flag("journal") && !job.flag("quarantined") && !job.flag("legacy_review_only") && !job.flag("reauth_required")
            && job.text("operation") == "copy" && retryableStatus
        transferActions["resume"]?.title = hasFailedItems ? "Retry Failed Files" : "Resume"
        let canDiscard = recoverable && !starting
        for (key, enabled) in [("pause", canPause), ("cancel", canCancel), ("resume", canResume), ("discard", canDiscard)] {
            transferActions[key]?.isEnabled = enabled
            transferActions[key]?.isHidden = !enabled
        }
    }
    private func updateInspector(){
        let snap = activePane.selectionSnapshot
        let entries = snap.entries
        inspectorButton.isEnabled=entries.count==1
        if let item=entries.first,entries.count==1{
            inspector.stringValue=item.text("name")+"  ·  "+(item.flag("directory") ? "Folder":formatBytes(item["size"]))+"  ·  "+formatDate(item["modified"])+"\n"+snap.paths[0]
        }else{inspector.stringValue=entries.isEmpty ? "Select a file or folder.":"\(entries.count) items selected"}
    }
    func keyAction(_ action:String)->Bool{
        guard activePane.isFileResponder else{return false}
        switch action{
        case "selectAll":activePane.selectAllFiles()
        case "copy":setClipboard(activePane)
        case "paste":paste(activePane)
        default:return false
        }
        return true
    }
    private func writeClipboard(_ paths:[String]){
        let board=NSPasteboard.general;board.clearContents()
        board.writeObjects(paths.map{NSURL(fileURLWithPath:$0)})
    }
    var useInternalClipboard: Bool { (settings["internalClipboard"] as? Bool) ?? true }

    func setClipboard(_ pane:NativeFilePane){
        guard pane.ready,!pane.selectedNames.isEmpty,!starting else{return}
        // Optional internal clipboard preference (REM-28): local Copy writes directly to Finder pasteboard when disabled,
        // while preserving Android copy workflows.
        if !useInternalClipboard && pane.side == "local" {
            clipboard = nil; clipboardChange = nil
            writeClipboard(pane.selectedPaths)
            notify("Copied \(pane.selectedNames.count) item(s) to Finder clipboard.")
            return
        }
        var record = selectionSource(pane)
        record["move"] = false
        clipboard = record
        if pane.side=="local" { writeClipboard(pane.selectedPaths) }
        clipboardChange = NSPasteboard.general.changeCount
        notify("Copied \(pane.selectedNames.count) item(s).")
    }
    func paste(_ pane:NativeFilePane){
        guard pane.ready else{return}
        let destination=pane.selectedFolder ?? pane.path
        if let source=clipboard,clipboardChange==NSPasteboard.general.changeCount{
            submitSource(source,destinationSide:pane.side,destination:destination)
        }else{
            let paths=finderFilePaths(.general)
            guard !paths.isEmpty else{notify("The Finder clipboard does not contain files.");return}
            submitFinder(paths,side:pane.side,destination:destination,serial:serial,transport:transport){[weak self] data in
                if let error=data["error"] as? String{self?.notify(error)}
            }
        }
    }
    func handleDrop(_ pasteboard:NSPasteboard,_ pane:NativeFilePane,_ destination:String)->Bool{
        guard pane.ready,!starting else{return false}
        let records = NativeFilePane.internalRecords(pasteboard)
        let finderPaths = records.isEmpty ? finderFilePaths(pasteboard) : []
        guard var body = NativeEngine.DragDropPolicy.buildValidatedDropRequest(
            internalRecords: records,
            finderPaths: finderPaths,
            destinationSide: pane.side,
            destination: destination,
            connected: connected,
            activeSerial: serial,
            activeTransport: transport
        ) else {
            return false
        }
        body["verify"] = verifyCheck.state == .on
        body["move"] = false
        submit(body){[weak self] result in
            if let error = result["error"] as? String { self?.notify(error) }
        }
        return true
    }
    private func submitSource(_ source:Record,destinationSide:String,destination:String){
        guard !starting,let names=source["names"] as? [String],!names.isEmpty else{return}
        if source.text("source_side")=="remote" && (!connected || source.text("serial") != serial || source.text("transport_id") != transport){
            notify("Original Android source is no longer connected. Select the files again.");return
        }
        if destinationSide=="remote" && !connected{notify("Choose an available Android device.");return}
        var body=source;body["destination_side"]=destinationSide;body["destination"]=destination
        body["serial"]=serial;body["transport_id"]=transport;body["verify"]=verifyCheck.state == .on
        body["move"] = false
        submit(body){[weak self] data in
            guard let self=self else{return}
            if let error=data["error"] as? String{self.notify(error)}
        }
    }
    func submitFinder(_ paths:[String],side:String,destination:String,serial:String,transport:String,completion:@escaping(Record)->Void){
        guard !paths.isEmpty,paths.allSatisfy({$0.hasPrefix("/")}) else{completion(["error":"Select Finder files."]);return}
        let body:Record=["source_side":"local","source_paths":paths,"destination_side":side,"destination":destination,
                         "serial":serial,"transport_id":transport,"verify":verifyCheck.state == .on]
        submit(body,completion:completion)
    }
    func focusFinderTransfer(localPaths: [String], side: String, destination: String, serial targetSerial: String, transport targetTransport: String) {
        if let first = localPaths.first {
            var common = URL(fileURLWithPath: first).deletingLastPathComponent().standardizedFileURL.path
            for p in localPaths.dropFirst() {
                let parent = URL(fileURLWithPath: p).deletingLastPathComponent().standardizedFileURL.path
                while common != "/" && parent != common && !parent.hasPrefix(common + "/") {
                    common = (common as NSString).deletingLastPathComponent
                }
            }
            if !common.isEmpty && common != local.path {
                navigate(local, common, history: true)
            }
        }
        if side == "remote" && !targetSerial.isEmpty && !destination.isEmpty {
            var remotePaths = settings.record("remotePaths")
            remotePaths[targetSerial] = destination
            settings["remotePaths"] = remotePaths
            saveSettings()
            if serial != targetSerial || (!targetTransport.isEmpty && transport != targetTransport) {
                serial = targetSerial
                transport = targetTransport
                connected = true
                if let idx = deviceMenu.itemArray.firstIndex(where: { ($0.representedObject as? String) == targetSerial }) {
                    deviceMenu.selectItem(at: idx)
                }
                remote.available = true
            }
            navigate(remote, destination, history: true)
        }
    }
    private func submit(_ body:Record,completion:@escaping(Record)->Void){
        guard !starting,!editing else{completion(["error":"Another operation is being prepared."]);return}
        starting=true;generation+=1;updateControls()
        api.call("job"){[weak self] data in
            guard let self=self else{return}
            if let error=data["error"] as? String{self.starting=false;self.updateControls();completion(["error":error]);return}
            let status=data.record("job").text("status")
            let queued=["running","paused","interrupted"].contains(status)
            self.api.call(queued ? "queue":"transfer",body){[weak self] result in
                guard let self=self else{return}
                self.starting=false
                if result["error"]==nil {
                    if queued{self.applyQueue(result);self.showQueue()}
                    else{self.applyJob(result.record("job"))
                        if body.text("destination_side")=="remote" && body.text("serial") != self.serial{
                            self.serial=body.text("serial");self.connected=false;self.transport="";self.remote.available=false;self.remote.invalidate("Connecting…");self.refreshState()
                        }
                    }
                    var accepted=result;accepted["ok"]=true;completion(accepted)
                }else{completion(result)}
                self.updateControls()
            }
        }
    }
    private func editItem(_ pane:NativeFilePane,_ operation:String){
        guard pane.ready,!operationPending,!recoverable,operation=="mkdir" || pane.selected.count==1 else{return}
        let name=pane.selected.first?.text("name") ?? ""
        let capturedSourceInfo = pane.selected.first
        let field=NSTextField(string:operation=="rename" ? name:"")
        field.frame=NSRect(x:0,y:0,width:300,height:26)
        let alert=NSAlert();alert.messageText=operation=="rename" ? "Rename item":"New folder"
        alert.accessoryView=field;alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Cancel")
        let base=pane.path,selectedSerial=serial,selectedTransport=transport,capturedParentInfo=pane.parentInfo
        alert.window.initialFirstResponder=field
        alert.beginSheetModal(for:window){[weak self,weak pane] response in
            defer { self?.onSheetDismissed?() }
            guard let self=self,let pane=pane,response == .alertFirstButtonReturn,pane.ready,pane.path==base,
                  pane.side=="local" || (self.serial==selectedSerial && self.transport==selectedTransport) else{return}
            let value=field.stringValue
            guard !value.isEmpty else{return}
            self.editing=true;self.updateControls()
            var req: Record = ["side":pane.side,"base":base,"oldName":name,"name":value,"serial":selectedSerial,"transport_id":selectedTransport]
            if let pInfo = capturedParentInfo { req["parent_identity"] = pInfo }
            if operation == "rename", let srcInfo = capturedSourceInfo, srcInfo["identity"] != nil { req["source_identity"] = srcInfo }
            self.api.call(operation,req){[weak self] data in
                guard let self=self else{return};self.editing=false
                if let error=data["error"] as? String{self.notify(error)}else{self.navigate(pane,base,history:false)}
                self.updateControls()
            }
        }
    }
    private func deleteItems(_ pane:NativeFilePane){
        let selectedItems = pane.selected
        let names = pane.selectedNames
        guard pane.ready,!operationPending,!recoverable,!names.isEmpty else{return}
        let confirmedItems: [Record] = selectedItems.map { item in
            var rec: Record = [
                "name": item.text("name"),
                "directory": item.flag("directory"),
                "link": item.flag("link"),
                "special": item.flag("special"),
                "size": item["size"] ?? NSNull(),
                "modified": item["modified"] ?? NSNull()
            ]
            if let mtimeNs = item["mtime_ns"] { rec["mtime_ns"] = mtimeNs }
            if let identity = item["identity"] as? [Any], !identity.isEmpty { rec["identity"] = identity }
            return rec
        }
        let capturedParentID = pane.parentIdentity
        let alert=NSAlert();alert.alertStyle = .warning;alert.messageText="Permanently delete \(names.count) item(s)?"
        alert.informativeText="This cannot be undone.\n"+names.prefix(15).joined(separator:"\n")
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Delete Permanently")
        let base=pane.path,s=serial,t=transport
        alert.beginSheetModal(for:window){[weak self,weak pane] response in
            defer { self?.onSheetDismissed?() }
            guard let self=self,let pane=pane,response == .alertSecondButtonReturn,pane.path==base,
                  pane.side=="local" || (self.serial==s && self.transport==t),!self.operationPending else{return}
            var req: Record = ["confirmed":true,"side":pane.side,"base":base,"names":names,"confirmed_items":confirmedItems,"serial":s,"transport_id":t]
            if let pid = capturedParentID { req["parent_identity"] = pid }
            self.mutation("delete",req)
        }
    }
    private func mutation(_ endpoint:String,_ body:Record=[:]){
        generation+=1
        api.call(endpoint,body){[weak self] data in
            guard let self=self else{return}
            if let error=data["error"] as? String{self.notify(error)}
            else if let job=data["job"] as? Record{self.applyJob(job)}
            self.refreshState()
        }
    }
    private func preview(_ pane:NativeFilePane){
        guard pane.selected.count==1,let entry=pane.selected.first,!entry.flag("directory"),!entry.flag("link"),!entry.flag("special") else{return}
        if pane.side=="local"{onPreview?([joinedPath(pane.path,entry.text("name"))],nil);return}
        guard !operationPending,!recoverable,connected else{notify("Finish the current operation before previewing Android files.");return}
        guard let size=entry["size"] as? NSNumber,size.int64Value <= 64*1024*1024 else{notify("Android preview supports regular files up to 64 MiB.");return}
        startExport("preview",pane)
    }
    private func exportClipboard(_ pane:NativeFilePane){
        guard pane.side=="remote",connected,!operationPending,!recoverable,!pane.selectedNames.isEmpty else{return}
        startExport("export-clipboard",pane)
    }
    private func startExport(_ endpoint:String,_ pane:NativeFilePane){
        starting=true;generation+=1;updateControls()
        let capturedPasteboardCount = NSPasteboard.general.changeCount
        api.call(endpoint,["source":pane.path,"names":pane.selectedNames,"serial":serial,"transport_id":transport]){[weak self] data in
            guard let self=self else{return};self.starting=false
            if let error=data["error"] as? String{self.notify(error)}
            else {
                let job=data.record("job"),id=job.text("id")
                if endpoint=="preview"{self.previewExportJob=id}
                else{self.clipboardExportJob=id;self.clipboardExportPasteboardCount=capturedPasteboardCount}
                self.applyJob(job)
            }
            self.updateControls()
        }
    }
    private func refreshJob(){
        guard !jobChecking,!starting else{return}
        jobChecking=true;let expected=generation
        let endpoint = lastCompletionSeq > 0 ? queryPath("job", ["since_seq": String(lastCompletionSeq)]) : "job"
        api.call(endpoint){[weak self] data in
            guard let self=self else{return};self.jobChecking=false
            if expected==self.generation && !self.starting {
                self.consumeCompletions(data.records("completions"))
                if let job=data["job"] as? Record{self.applyJob(job)}
            }
        }
    }
    private func consumeCompletions(_ completions: [Record]) {
        guard !completions.isEmpty else { return }
        let ordered = completions.sorted {
            let s1 = ($0["completion_seq"] as? NSNumber)?.uint64Value ?? 0
            let s2 = ($1["completion_seq"] as? NSNumber)?.uint64Value ?? 0
            return s1 < s2
        }
        for finishedJob in ordered {
            applyJob(finishedJob)
        }
    }
    private func resetTransferBar(){
        transferTitle.stringValue="Transfers"
        transferDetail.stringValue="No active transfers."
        progress.stopAnimation(nil);progress.isIndeterminate=false;progress.doubleValue=0
    }
    private func normalizedStatusLabel(_ raw: String) -> String {
        switch raw {
        case "complete": return "Complete"
        case "partial": return "Partially Completed"
        case "failed", "error": return "Failed"
        case "interrupted": return "Interrupted"
        case "skipped": return "Skipped"
        case "cancelled": return "Cancelled"
        case "paused": return "Paused"
        case "quarantined": return "Quarantined"
        case "running": return "Running"
        default: return raw.capitalized
        }
    }
    private func formatTerminalNotice(for next: Record) -> String? {
        let state = next.text("status")
        if let spaceErr = next["space_error"] as? String, !spaceErr.isEmpty {
            return spaceErr
        }
        guard ["partial", "failed", "error", "interrupted", "quarantined"].contains(state) else {
            return nil
        }
        var parts: [String] = []
        let detail = next.text("detail")
        if !detail.isEmpty { parts.append(detail) }
        let failedPaths = next["failed_paths"] as? [String] ?? []
        if !failedPaths.isEmpty {
            let preview = failedPaths.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            let more = failedPaths.count > 3 ? " (+\(failedPaths.count - 3) more)" : ""
            parts.append("Failed items: \(preview)\(more).")
        }
        let recoveryStage = next.text("recovery_stage")
        if !recoveryStage.isEmpty {
            parts.append("Recovery staging retained at \(recoveryStage).")
        }
        if next.flag("can_retry") {
            parts.append("Use Resume to retry or History to review details.")
        }
        return parts.joined(separator: " ")
    }
    func applyJob(_ next:Record){
        guard !next.isEmpty else{return}
        func epoch(_ item:Record)->Double{max((item["started"] as? NSNumber)?.doubleValue ?? 0,(item["view_epoch"] as? NSNumber)?.doubleValue ?? 0)}
        let nextSeq = (next["completion_seq"] as? NSNumber)?.uint64Value ?? 0
        let curSeq = (job["completion_seq"] as? NSNumber)?.uint64Value ?? 0
        let state = next.text("status")
        let id = next.text("id")
        let isUnseenSessionCompletion = nextSeq > 0 && !deliveredCompletionKeys.contains("\(id)|\(nextSeq)")

        if !isUnseenSessionCompletion {
            if nextSeq > 0 && curSeq > 0 && nextSeq < curSeq { return }
            if !job.isEmpty && id == job.text("id") && nextSeq == curSeq && epoch(next) < epoch(job) { return }
            if !job.isEmpty && id != job.text("id") && state != "running" && nextSeq == 0 && epoch(next) < epoch(job) { return }
            if job.text("id")==id, job.text("status") != "running", state=="running", epoch(next)==epoch(job), nextSeq==curSeq { return }
        }
        // Only suppress restored historical terminal jobs from previous sessions on cold boot;
        // NEVER suppress unseen fast jobs completed in this session!
        if job.isEmpty && next.flag("historical") && !recoverable && ["complete", "cancelled", "skipped"].contains(state) && next.number("failed") == 0 {
            lastFinished=id;resetTransferBar();return
        }
        job=next
        transferTitle.stringValue="Transfers · "+normalizedStatusLabel(state)
        let detail=next.text("detail")
        let count="\(next.number("finished"))/\(next.number("total")) · \(next.number("copied")) completed · \(next.number("skipped")) skipped · \(next.number("failed")) failed"
        let speed=next["speed"] is NSNumber ? " · "+formatBytes(next["speed"])+"/s":""
        let failedPaths = next["failed_paths"] as? [String] ?? []
        let failedSummary = failedPaths.isEmpty ? "" : "Failed: " + failedPaths.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") + (failedPaths.count > 2 ? " (+\(failedPaths.count - 2))" : "")
        let stageSummary = next.text("recovery_stage").isEmpty ? "" : "Recovery: \(next.text("recovery_stage"))"
        transferDetail.stringValue=[detail,next.text("current"),count+speed,failedSummary,stageSummary,next.text("destination")].filter{!$0.isEmpty}.joined(separator:"  ·  ")
        let terminalStates: Set<String> = ["complete", "partial", "failed", "error", "cancelled", "skipped", "interrupted", "quarantined"]
        if state=="running", next["percent"] == nil || next["percent"] is NSNull {
            progress.isIndeterminate=true;progress.startAnimation(nil)
        }else if terminalStates.contains(state) {
            progress.stopAnimation(nil);progress.isIndeterminate=false
            progress.doubleValue = (state == "complete" || state == "skipped") ? 100 : 0
        }else{
            progress.stopAnimation(nil);progress.isIndeterminate=false
            progress.doubleValue=(next["percent"] as? NSNumber)?.doubleValue ?? (next.number("total")>0 ? 100*Double(next.number("finished"))/Double(next.number("total")):0)
        }
        updateControls();showConflict(next.record("conflict"))
        if state=="running"{lastFinished="";return}

        let deliveryKey = nextSeq > 0 ? "\(id)|\(nextSeq)" : "\(id)|\(state)|\(epoch(next))"
        let alreadyDelivered = deliveredCompletionKeys.contains(deliveryKey)
        if nextSeq > lastCompletionSeq { lastCompletionSeq = nextSeq }

        if recoverable {
            if !alreadyDelivered {
                deliveredCompletionKeys.insert(deliveryKey)
                deliveredTerminalJobs.append(next)
                if let msg = formatTerminalNotice(for: next) { notify(msg) }
            }
            return
        }
        if previewExportJob==id {
            previewExportJob=nil
            if state=="complete",next.number("failed")==0,next.number("skipped")==0,let paths=next["export_paths"] as? [String]{onPreview?(paths,id)}
            else{api.call("preview-cleanup",["id":id]){_ in}}
        }
        if clipboardExportJob==id {
            let expectedPasteboard = clipboardExportPasteboardCount
            clipboardExportJob=nil
            clipboardExportPasteboardCount=nil
            if state=="complete",next.number("failed")==0,next.number("skipped")==0,let paths=next["export_paths"] as? [String]{
                if expectedPasteboard != nil && NSPasteboard.general.changeCount != expectedPasteboard {
                    // Intervening pasteboard change: do NOT overwrite user's clipboard silently (REM-28).
                    let alert = NSAlert()
                    alert.messageText = "Clipboard changed during export"
                    alert.informativeText = "Your macOS clipboard changed while downloading files from Android. The downloaded files were retained. Replace the clipboard with the exported files?"
                    alert.addButton(withTitle: "Keep Current Clipboard")
                    alert.addButton(withTitle: "Use Exported Files")
                    if alert.runModal() == .alertSecondButtonReturn {
                        clipboard = nil; clipboardChange = nil; writeClipboard(paths)
                        notify("Exported files placed on Finder clipboard.")
                    } else {
                        notify("Exported files retained without overwriting your clipboard (Help → Reveal Clipboard Downloads).")
                    }
                } else {
                    clipboard=nil;clipboardChange=nil;writeClipboard(paths);notify("Files copied to Finder clipboard. Paste them into Finder.")
                }
            }
        }
        if !alreadyDelivered && lastFinished != deliveryKey {
            deliveredCompletionKeys.insert(deliveryKey)
            deliveredTerminalJobs.append(next)
            lastFinished=deliveryKey
            if let msg = formatTerminalNotice(for: next) { notify(msg) }
            for pane in [local,remote] where pane.ready && !pane.loading && (pane.side=="local" || serial==next.text("serial")){
                if pane.side==next.text("destination_side") || (next.text("operation") == "delete" && pane.side==next.text("source_side")){
                    navigate(pane,pane.path,history:false,preserve:true)
                }
            }
        }
    }
    private func showConflict(_ conflict:Record){
        let id=conflict.text("id")
        if id.isEmpty || job.flag("cancel_requested"){
            if let alert=conflictAlert,alert.window.sheetParent != nil{window.endSheet(alert.window,returnCode:.abort)}
            conflictAlert=nil;conflictID=nil;return
        }
        guard conflictID != id,!resolvingConflict,window.attachedSheet==nil else{return}
        let src=conflict.record("source"),dst=conflict.record("destination")
        let alert=NSAlert();alert.messageText="An item with this name already exists."
        alert.informativeText="Existing: \(dst.text("path"))\n\(formatBytes(dst["size"])) · \(formatDate(dst["modified"]))\n\nIncoming: \(src.text("path"))\n\(formatBytes(src["size"])) · \(formatDate(src["modified"]))"
        let apply=NSButton(checkboxWithTitle:"Apply to remaining compatible conflicts",target:nil,action:nil)
        apply.frame=NSRect(x:0,y:0,width:340,height:24);alert.accessoryView=apply
        let allowed=conflict["options"] as? [String] ?? ["cancel"]
        let choices=[("Skip","skip"),("Cancel Transfer","cancel"),("Keep Both","keep"),("Replace","replace")].filter{allowed.contains($0.1)}
        for choice in choices{alert.addButton(withTitle:choice.0)}
        conflictID=id;conflictAlert=alert
        alert.beginSheetModal(for:window){[weak self] response in
            defer { self?.onSheetDismissed?() }
            guard let self=self,self.conflictID==id else{return}
            self.conflictAlert=nil
            let index=response.rawValue-NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard choices.indices.contains(index) else{self.conflictID=nil;return}
            self.resolvingConflict=true
            self.api.call("conflict",["id":id,"action":choices[index].1,"apply":apply.state == .on]){[weak self] data in
                guard let self=self else{return};self.resolvingConflict=false
                if let error=data["error"] as? String{
                    self.conflictID=nil
                    self.notify(error)
                }else if let job=data["job"] as? Record{
                    // The worker may still report this conflict while it consumes the decision.
                    // Keep its ID until the backend advances to the next conflict.
                    self.applyJob(job)
                }
            }
        }
    }
    @objc private func transferAction(_ sender:NSButton){
        switch sender.identifier?.rawValue{
        case "queue":showQueue()
        case "history":showHistory()
        case "activity":showActivity()
        case "log":NativeTextWindow.present(title:"Transfer log",text:(job["log"] as? [String] ?? []).joined(separator:"\n"),editable:false)
        case "discard":mutation("discard")
        case "resume":mutation("resume")
        case "pause":mutation("pause")
        case "cancel":mutation("cancel")
        default:break
        }
    }
    private func applyQueue(_ data:Record){
        queue=data;transferActions["queue"]?.title="Queue (\(data.records("items").count))"
        queuePanel?.update(data.records("items"),status:data.flag("paused") ? "Queue paused":"Queue ready")
    }
    private func showQueue(){
        if queuePanel==nil{
            queuePanel=NativeRecordsWindow(title:"Transfer Queue",columns:[("operation","Type"),("destination","Destination"),("status","Status"),("detail","Detail")],
                actions:[("Pause All","pause_all",false),("Resume All","resume_all",false),("Pause","pause",true),("Resume","resume",true),("Remove","remove",true)],
                handler:{[weak self] action,item in
                    guard let self=self else{return};var body:Record=["action":action];if let item=item{body["id"]=item.text("id")}
                    self.api.call("queue-action",body){[weak self] result in if let error=result["error"] as? String{self?.notify(error)}else{self?.applyQueue(result)}}
                })
        }
        queuePanel?.update(queue.records("items"),status:queue.flag("paused") ? "Queue paused":"Queue ready")
        queuePanel?.show()
    }
    private func showHistory(){
        api.call("history"){[weak self] result in
            guard let self=self else{return}
            if let error=result["error"] as? String{self.notify(error);return}
            let items=result.records("items").map{item->Record in var x=item;x["date"]=formatDate(item["started"]);return x}
            if self.historyPanel==nil{
                self.historyPanel=NativeRecordsWindow(title:"Transfer History",columns:[("operation","Operation"),("destination","Destination"),("status","Status"),("date","Date")],
                    actions:[("View Log","log",true),("Select Report","select",true),("Review Staging","staging",true),("Clear History","clear",false)],
                    handler:{[weak self] action,item in
                        guard let self=self else{return}
                        if action=="clear"{
                            let alert=NSAlert();alert.messageText="Clear transfer history?"
                            alert.informativeText="Completed reports without recoverable staging will be removed. The current report and recovery records will be kept."
                            alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Clear History")
                            guard alert.runModal() == .alertSecondButtonReturn else{return}
                            self.api.call("history-clear",["confirmed":true]){[weak self] data in
                                guard let self=self else{return}
                                if let error=data["error"] as? String{self.notify(error)}else{
                                    self.notify("Cleared \(data.number("cleared")) reports; retained \(data.number("retained")) current or recoverable reports.")
                                    self.showHistory()
                                }
                            }
                            return
                        }
                        guard let item=item else{return}
                        if action=="log"{
                            self.api.call(queryPath("history-log",["id":item.text("id")])){[weak self] data in
                                if let error=data["error"] as? String{self?.notify(error)}
                                else{
                                    let lines = data["log"] as? [String] ?? []
                                    let text = lines.isEmpty ? "No log entries recorded for this transfer." : lines.joined(separator:"\n")
                                    NativeTextWindow.present(title:"Transfer Log",text:text,editable:false)
                                }
                            }
                        }else if action=="select"{self.api.call("history-select",["id":item.text("id")]){[weak self] data in
                            if let error=data["error"] as? String{self?.notify(error)}else if let job=data["job"] as? Record{self?.applyJob(job);self?.refreshState()}
                        }}else{self.showStaging(item.text("id"))}
                    })
            }
            self.historyPanel?.update(items,status:"Selecting a previous report pauses the queue.")
            self.historyPanel?.show()
        }
    }
    private func showStaging(_ id:String){
        api.call(queryPath("recovery-stages",["id":id])){[weak self] result in
            guard let self=self else{return}
            if let error=result["error"] as? String{self.notify(error);return}
            let panel=NativeRecordsWindow(title:"Recovery Staging",columns:[("path","Recorded path"),("reason","Review")],
                actions:[("Remove Disposable Partial","remove",true)],handler:{[weak self] _,item in
                    guard let self=self,let item=item else{return}
                    guard item.flag("removable") else{
                        let alert=NSAlert();alert.messageText="Staging cannot be removed";alert.informativeText=item.text("reason","Inspect this staging manually.");alert.runModal();return
                    }
                    let alert=NSAlert();alert.messageText="Remove this disposable partial?"
                    alert.informativeText=item.text("path");alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Remove")
                    guard alert.runModal() == .alertSecondButtonReturn else{return}
                    self.api.call("recovery-cleanup",["id":id,"stage_id":item.text("id"),"confirmed":true]){[weak self] result in
                        if let error=result["error"] as? String{self?.notify(error)}else{self?.showStaging(id)}
                    }
                })
            panel.update(result.records("items"),status:"Only verified disposable partials can be removed. Android recovery requires the original connected device.")
            panel.showRetained()
        }
    }
    func showActivity(){
        settings["activity"]=true;saveSettings()
        if activityPanel==nil{
            activityPanel=NativeTextWindow(title:"Activity",editable:false,buttons:[("Export","export"),("Clear…","clear")],action:{[weak self] action,text in
                guard let self=self else{return}
                if action=="export"{self.api.call("activity"){[weak self] result in self?.saveText(jsonString(result.records("entries")),filename:"DroidBridge-activity.json")}}
                else{
                    let alert=NSAlert();alert.messageText="Clear activity log?";alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Clear")
                    if alert.runModal() == .alertSecondButtonReturn{self.api.call("activity-clear",[:]){[weak self] _ in self?.refreshActivity()}}
                }
            },onClose:{[weak self] in self?.activityPanel=nil;self?.settings["activity"]=false;self?.saveSettings()})
        }
        activityPanel?.show();refreshActivity()
    }
    private func refreshActivity(){
        api.call("activity"){[weak self] data in
            self?.activityPanel?.text=data.records("entries").map{entry in
                let details=entry.filter{!["event","time"].contains($0.key)}.sorted{$0.key<$1.key}.map{"\($0.key): \($0.value)"}.joined(separator:" · ")
                return formatDate(entry["time"])+"  "+entry.text("event")+(details.isEmpty ? "":"  ·  "+details)
            }.joined(separator:"\n")
        }
    }
    func saveText(_ text:String,filename:String){
        let panel=NSSavePanel();panel.nameFieldStringValue=filename
        panel.begin{[weak self] response in
            if response == .OK,let url=panel.url{do{try text.write(to:url,atomically:true,encoding:.utf8)}catch{self?.notify(error.localizedDescription)}}
        }
    }
    func showProperties(_ pane:NativeFilePane){
        guard !pane.nestedSelection else {notify("Open the containing folder for properties.");return}
        guard pane.selected.count==1,let entry=pane.selected.first else{return}
        let params=["side":pane.side,"serial":serial,"transport_id":transport,"path":joinedPath(pane.path,entry.text("name"))]
        propertyPanel?.close()
        let panel=NativePropertiesWindow(api:api,params:params,entry:entry)
        propertyPanel=panel;panel.show()
    }
    func dismissSetup(step:Int){settings["setupDismissed"]=true;settings["setupStep"]=step;saveSettings()}
    func setupStepChanged(_ step:Int){settings["setupStep"]=step;saveSettings()}
    var setupStep:Int{settings.number("setupStep")}
    func prepareToQuit(_ completion:@escaping(Bool)->Void){
        guard prefsLoaded else{completion(true);return}
        saveWork?.cancel()
        // Close engine admission FIRST and inspect authoritative engine-owned snapshot (REM-25).
        api.call("quit-begin",[:]){[weak self] snap in
            guard let self=self else{completion(true);return}
            let isBusyNow = snap.flag("busy")
            let isPausable = snap.flag("pausable")
            if !isBusyNow {
                self.flushPreferences(completion:{completion(true)})
                return
            }
            let alert=NSAlert()
            alert.messageText="A file operation is still running"
            alert.addButton(withTitle:"Keep DroidBridge Open")
            if isPausable { alert.addButton(withTitle:"Pause and Quit") }
            guard alert.runModal() == .alertSecondButtonReturn && isPausable else {
                self.api.call("quit-cancel",[:]){_ in completion(false)}
                return
            }
            self.api.call("pause",[:]){[weak self] result in
                guard let self=self else{completion(false);return}
                if result["error"] != nil {
                    self.api.call("quit-cancel",[:]){_ in completion(false)}
                    return
                }
                self.api.call("quit-drain",[:]){[weak self] drained in
                    guard let self=self else{completion(false);return}
                    if let job=drained["job"] as? Record { self.applyJob(job) }
                    guard drained.flag("settled") else {
                        self.api.call("quit-cancel",[:]){_ in completion(false)}
                        return
                    }
                    self.flushPreferences(completion:{completion(true)})
                }
            }
        }
    }
}
