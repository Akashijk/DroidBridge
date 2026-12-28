import Cocoa

func dialogWindow(_ title:String,width:CGFloat=660,height:CGFloat=440)->NSWindow{
    let window=NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),
                        styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
    window.title=title;window.isReleasedWhenClosed=false
    window.minSize=NSSize(width:400,height:280)
    return window
}
func installStack(_ stack:NSStackView,in window:NSWindow){
    let view=NSView();stack.translatesAutoresizingMaskIntoConstraints=false
    view.addSubview(stack);window.contentView=view
    NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:view.leadingAnchor,constant:14),
                                 stack.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-14),
                                 stack.topAnchor.constraint(equalTo:view.topAnchor,constant:14),
                                 stack.bottomAnchor.constraint(equalTo:view.bottomAnchor,constant:-14)])
}
final class NativeRecordsWindow:NSObject,NSWindowDelegate,NSTableViewDataSource,NSTableViewDelegate{
    private static var retained:[ObjectIdentifier:NativeRecordsWindow]=[:]
    private let window:NSWindow
    private let table=NSTableView()
    private let status=NSTextField(wrappingLabelWithString:"")
    private let handler:(String,Record?)->Void
    private var records:[Record]=[]
    private var buttons:[(NSButton,Bool)]=[]
    init(title:String,columns:[(String,String)],actions:[(String,String,Bool)],handler:@escaping(String,Record?)->Void){
        window=dialogWindow(title,width:760,height:390);self.handler=handler;super.init()
        window.delegate=self
        for (key,label) in columns{
            let column=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(key))
            column.title=label;column.width=key=="destination" || key=="path" ? 320:120
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource=self;table.delegate=self;table.usesAlternatingRowBackgroundColors=true
        let scroll=NSScrollView();scroll.documentView=table;scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=true
        for (label,key,requiresSelection) in actions{
            let b=nativeButton(label,target:self,action:#selector(performAction(_:)));b.identifier=NSUserInterfaceItemIdentifier(key)
            buttons.append((b,requiresSelection))
        }
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines=3
        let row=horizontalStack(buttons.map{$0.0}+[flexibleSpace()])
        let stack=NSStackView(views:[status,scroll,row]);stack.orientation = .vertical;stack.alignment = .leading
        for view in [status,scroll,row]{view.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true}
        installStack(stack,in:window);updateButtons()
    }
    func update(_ items:[Record],status message:String){
        if jsonString(items)==jsonString(records){status.stringValue=message;return}
        let id=selected?.text("id")
        records=items;table.reloadData()
        if let id=id,let index=items.firstIndex(where:{$0.text("id")==id}){table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false)}
        status.stringValue=message;updateButtons()
    }
    private var selected:Record?{records.indices.contains(table.selectedRow) ? records[table.selectedRow]:nil}
    private func updateButtons(){for (button,requires) in buttons{button.isEnabled = !requires || selected != nil}}
    @objc private func performAction(_ sender:NSButton){handler(sender.identifier?.rawValue ?? "",selected)}
    func numberOfRows(in tableView:NSTableView)->Int{records.count}
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView?{
        let record=records[row],key=tableColumn?.identifier.rawValue ?? ""
        let raw=record[key];let text=raw as? String ?? (raw as? NSNumber)?.stringValue ?? ""
        let field=NSTextField(labelWithString:text);field.lineBreakMode = .byTruncatingMiddle;field.toolTip=text;return field
    }
    func tableViewSelectionDidChange(_ notification:Notification){updateButtons()}
    func show(){if !window.isVisible{window.center()};window.makeKeyAndOrderFront(nil)}
    func showRetained(){Self.retained[ObjectIdentifier(self)]=self;show()}
    func windowWillClose(_ notification:Notification){Self.retained.removeValue(forKey:ObjectIdentifier(self))}
}

final class NativeTextWindow:NSObject,NSWindowDelegate{
    private static var retained:[ObjectIdentifier:NativeTextWindow]=[:]
    private let window:NSWindow
    private let editor=NSTextView()
    private let action:(String,String)->Void
    private let onClose:()->Void
    var text:String{get{editor.string}set{if editor.string != newValue{editor.string=newValue}}}
    init(title:String,editable:Bool,buttons:[(String,String)],action:@escaping(String,String)->Void,onClose:@escaping()->Void={}){
        window=dialogWindow(title);self.action=action;self.onClose=onClose;super.init()
        window.delegate=self
        editor.isEditable=editable;editor.isRichText=false;editor.isAutomaticQuoteSubstitutionEnabled=false
        editor.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        editor.isVerticallyResizable=true;editor.isHorizontallyResizable=false
        editor.autoresizingMask=[.width];editor.textContainer?.widthTracksTextView=true
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.documentView=editor;scroll.borderType = .bezelBorder
        let row=horizontalStack(buttons.map{label,key in let b=nativeButton(label,target:self,action:#selector(performAction(_:)));b.identifier=NSUserInterfaceItemIdentifier(key);return b}+[flexibleSpace(),nativeButton("Close",target:self,action:#selector(close))])
        let stack=NSStackView(views:[scroll,row]);stack.orientation = .vertical;stack.alignment = .leading
        scroll.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true;row.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        installStack(stack,in:window)
    }
    @objc private func performAction(_ sender:NSButton){action(sender.identifier?.rawValue ?? "",editor.string)}
    @objc private func close(){window.close()}
    func show(){if !window.isVisible{window.center()};window.makeKeyAndOrderFront(nil)}
    func showRetained(){Self.retained[ObjectIdentifier(self)]=self;show()}
    static func present(title:String,text:String,editable:Bool){
        let panel=NativeTextWindow(title:title,editable:editable,buttons:[("Copy","copy")],action:{_,text in NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)})
        panel.text=text;panel.showRetained()
    }
    func windowWillClose(_ notification:Notification){onClose();Self.retained.removeValue(forKey:ObjectIdentifier(self))}
}

final class NativePropertiesWindow:NSObject,NSWindowDelegate{
    private let api:NativeAPI
    private let params:[String:String]
    private let entry:Record
    private let window:NSWindow
    private let detail=NSTextField(wrappingLabelWithString:"Loading properties…")
    private let scan=nativeButton("Calculate Folder Size",target:nil,action:nil)
    private let hashButton=nativeButton("Calculate SHA-256",target:nil,action:nil)
    private let cancel=nativeButton("Cancel Scan",target:nil,action:nil)
    private var scanID:String?
    private var closed=false
    init(api:NativeAPI,params:[String:String],entry:Record){
        self.api=api;self.params=params;self.entry=entry;window=dialogWindow("Properties",width:570,height:330);super.init()
        window.delegate=self
        scan.target=self;scan.action=#selector(scanFolder)
        hashButton.target=self;hashButton.action=#selector(checksum)
        cancel.target=self;cancel.action=#selector(cancelScan)
        scan.isHidden = !entry.flag("directory") || entry.flag("link");hashButton.isHidden=entry.flag("directory") || entry.flag("link") || entry.flag("special");cancel.isHidden=true
        let row=horizontalStack([scan,hashButton,cancel,flexibleSpace(),nativeButton("Close",target:self,action:#selector(close))])
        detail.isSelectable=true
        let stack=NSStackView(views:[detail,NSView(),row]);stack.orientation = .vertical;stack.alignment = .leading
        detail.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true;row.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        installStack(stack,in:window)
    }
    func show(){
        window.center();window.makeKeyAndOrderFront(nil)
        api.call(queryPath("properties",params)){[weak self] data in self?.display(data)}
    }
    private func display(_ data:Record){
        guard !closed else{return}
        if let error=data["error"] as? String{detail.stringValue=error;return}
        detail.stringValue=[data.text("name"),data.text("path",params["path"] ?? ""),
                            data.flag("directory") ? "Folder":"File",
                            "Size: "+formatBytes(data["size"]),
                            "Modified: "+formatDate(data["modified"]),
                            "Permissions: "+data.text("mode","—"),
                            data["files"] != nil ? "Files: \(data.number("files")) · Folders: \(data.number("folders")) · Unreadable: \(data.number("unreadable"))":"",
                            data["sha256"] != nil ? "SHA-256: "+data.text("sha256"):""].filter{!$0.isEmpty}.joined(separator:"\n")
    }
    @objc private func scanFolder(){
        let id=UUID().uuidString.lowercased();scanID=id;scan.isEnabled=false;cancel.isHidden=false
        var request=params;request["recursive"]="1";request["scan_id"]=id
        api.call(queryPath("properties",request)){[weak self] result in
            guard let self=self,self.scanID==id else{return};self.scanID=nil;self.scan.isEnabled=true;self.cancel.isHidden=true;self.display(result)
        }
    }
    @objc private func cancelScan(){if let id=scanID{scanID=nil;api.call("properties-cancel",["id":id]){_ in}};scan.isEnabled=true;cancel.isHidden=true}
    @objc private func checksum(){
        let id = UUID().uuidString.lowercased()
        scanID = id
        hashButton.isEnabled = false
        cancel.isHidden = false
        detail.stringValue += "\nCalculating SHA-256…"
        var req: Record = params
        req["scan_id"] = id
        api.call("checksum", req){[weak self] result in
            guard let self=self,!self.closed,self.scanID==id else{return}
            self.scanID = nil
            self.hashButton.isEnabled = true
            self.cancel.isHidden = true
            self.detail.stringValue += "\n"+(result["error"] as? String ?? result.text("sha256"))
        }
    }
    @objc func close(){window.close()}
    func windowWillClose(_ notification:Notification){closed=true;cancelScan()}
}

/// Logical step numbers remain stable across versions, while the displayed
/// route excludes the dependency step whenever usable ADB is available.
struct SetupFlow {
    var step: Int
    private(set) var adbAvailable: Bool?
    init(step: Int) { self.step = max(0, min(5, step)) }
    var steps: [Int] { adbAvailable == true ? [0, 2, 3, 4, 5] : [0, 1, 2, 3, 4, 5] }
    var position: Int { (steps.firstIndex(of: step) ?? 0) + 1 }
    mutating func updateADB(_ available: Bool) {
        adbAvailable = available
        if available && step == 1 { step = 2 }
        if !available && step > 1 { step = 1 }
    }
    mutating func advance() {
        guard let index = steps.firstIndex(of: step), index + 1 < steps.count else { return }
        step = steps[index + 1]
    }
    mutating func previous() {
        guard let index = steps.firstIndex(of: step), index > 0 else { return }
        step = steps[index - 1]
    }
}

final class NativeSetupWindow:NSObject,NSWindowDelegate {
    private let api: NativeAPI
    private let window: NSWindow
    private let title = NSTextField(labelWithString: "")
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let mascotView = NSImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let controls = NSStackView()
    private let back = nativeButton("Back", target:nil, action:nil)
    private let next = nativeButton("Continue", target:nil, action:nil)
    private let skip = nativeButton("Skip for now", target:nil, action:nil)
    private var flow: SetupFlow
    private let manageOnly: Bool
    private let simulateNoADB: Bool
    private let simulateNoBrew: Bool
    private var finderServiceInstalled: Bool
    private let onInstallFinderService: (() -> Bool)?
    private var timer: Timer?
    private(set) var busy = false
    private var checking = false
    private var adbReady: Bool?
    private var brewPath: String?
    private var waitingForTerminal = false
    private var deviceReady = false
    private var setupDevice: Record?
    private var writeTestResult: String?
    private(set) var testingWrite = false
    private var closed = false
    private var renderKey = ""
    private var installerMessage: String?
    private var simulatedInstallComplete = false
    private var simulating: Bool { simulateNoADB || simulateNoBrew }
    private let onStep: (Int) -> Void
    private let onClose: (Int) -> Void
    private let updated: () -> Void
    private let titles = ["Welcome to DroidBridge","Prepare this Mac","Prepare Android","Connect via USB","Authorize this Mac","Ready to transfer"]
    private let descriptions = [
        "DroidBridge transfers files privately over USB using Android Debug Bridge (ADB). USB debugging grants access to device storage. Only authorize a Mac you trust.",
        "Choose how to install Android platform-tools. Homebrew can install ADB for you, or you can download the official tools and keep them anywhere you choose.",
        "On Android, open Settings → About phone/tablet, locate Build number (sometimes under Software information), tap it seven times, then open Developer options and enable USB debugging. Menu names vary by device.",
        "Connect your unlocked Android with a USB data cable. Use a direct USB port if the device does not appear. Approve any macOS accessory prompt only if you trust the device.",
        "Unlock the Android device and approve its USB debugging authorization prompt. You can revoke trust or disable USB debugging in Developer options later.",
        "Browse the Android storage volumes and send files between panes or from Finder. Wait for transfers to finish before unplugging. Read-only access does not establish write permission."
    ]
    private var step: Int { manageOnly ? 1 : flow.step }

    init(api: NativeAPI, step: Int, manageOnly: Bool = false, simulateNoADB: Bool = false, simulateNoBrew: Bool = false,
         finderServiceInstalled: Bool = false, onInstallFinderService: (() -> Bool)? = nil,
         onStep: @escaping (Int)->Void, onClose: @escaping (Int)->Void, updated: @escaping ()->Void) {
        self.api=api;self.flow=SetupFlow(step:step);self.manageOnly=manageOnly
        self.simulateNoADB=simulateNoADB;self.simulateNoBrew=simulateNoBrew
        self.finderServiceInstalled=finderServiceInstalled;self.onInstallFinderService=onInstallFinderService
        self.onStep=onStep;self.onClose=onClose;self.updated=updated
        window=dialogWindow(manageOnly ? "Manage ADB" : "DroidBridge Setup",width:680,height:440)
        super.init()
        window.delegate=self
        title.font = .systemFont(ofSize:18,weight:.semibold)
        explanation.maximumNumberOfLines=0;status.maximumNumberOfLines=5;status.textColor = .secondaryLabelColor
        if let url=Bundle.main.url(forResource:"mascot",withExtension:"png"), let image=NSImage(contentsOf:url) {
            mascotView.image=image
            mascotView.imageScaling = .scaleProportionallyUpOrDown
            mascotView.setAccessibilityLabel("Opposite of Serious mascot")
        }
        mascotView.translatesAutoresizingMaskIntoConstraints=false
        mascotView.widthAnchor.constraint(equalToConstant:96).isActive=true
        mascotView.heightAnchor.constraint(equalToConstant:96).isActive=true
        mascotView.isHidden=true
        let headerText=NSStackView(views:[title,explanation]);headerText.orientation = .vertical;headerText.alignment = .leading;headerText.spacing=8
        let header=NSStackView(views:[headerText,mascotView]);header.orientation = .horizontal;header.alignment = .top;header.spacing=16
        controls.orientation = .vertical;controls.alignment = .leading;controls.spacing=8
        back.target=self;back.action=#selector(previous);next.target=self;next.action=#selector(advance);skip.target=self;skip.action=#selector(close)
        let row=horizontalStack([skip,flexibleSpace(),back,next])
        let stack=NSStackView(views:[header,status,controls,NSView(),row]);stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=12
        for view in [header,status,controls,row]{view.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true}
        installStack(stack,in:window)
    }

    func show() {
        status.stringValue="Checking for compatible ADB and Homebrew…"
        render();window.center();window.makeKeyAndOrderFront(nil);refresh()
        timer=Timer.scheduledTimer(withTimeInterval:2,repeats:true){[weak self] _ in self?.refresh()}
    }
    func bringToFront(){window.makeKeyAndOrderFront(nil)}

    private func render() {
        title.stringValue=manageOnly ? "Manage Android platform-tools" : adbReady == nil ? "Checking setup…" : "\(flow.position) of \(flow.steps.count)   ·   "+titles[step]
        explanation.stringValue=adbReady == nil ? "Checking this Mac for the tools DroidBridge needs." : descriptions[step]
        mascotView.isHidden = manageOnly || step != 0 || mascotView.image == nil
        back.isHidden=manageOnly;skip.isHidden=manageOnly
        back.isEnabled=flow.position>1 && !busy && !testingWrite && adbReady != nil
        skip.isEnabled = !busy && !testingWrite
        next.title=manageOnly ? "Done" : step==5 ? "Finish":"Continue"
        next.isEnabled = !busy && !testingWrite && adbReady != nil && (manageOnly || ((step != 1 || adbReady == true) && (step != 5 || deviceReady)))
        let key="\(step)|\(String(describing:adbReady))|\(brewPath ?? "")|\(busy)|\(waitingForTerminal)|\(finderServiceInstalled)|\(deviceReady)|\(setupDevice?.text("serial") ?? "")|\(testingWrite)"
        guard key != renderKey else{return}
        renderKey=key
        for view in controls.arrangedSubviews{controls.removeArrangedSubview(view);view.removeFromSuperview()}
        guard adbReady != nil else{return}
        if step==1 {
            if busy {
                controls.addArrangedSubview(nativeButton("Cancel Installation",target:self,action:#selector(cancelImport)))
                return
            }
            if adbReady != true {
                if let path=brewPath {
                    let label=NSTextField(wrappingLabelWithString:"Homebrew found at "+path)
                    label.textColor = .secondaryLabelColor
                    controls.addArrangedSubview(label)
                    controls.addArrangedSubview(nativeButton("Install ADB with Homebrew…",target:self,action:#selector(installBrewADB)))
                } else {
                    let label=NSTextField(wrappingLabelWithString:"Homebrew was not found in its standard location. Install it along with ADB, use another Homebrew installation, or download platform-tools manually.")
                    label.textColor = .secondaryLabelColor
                    controls.addArrangedSubview(label)
                    controls.addArrangedSubview(horizontalStack([nativeButton("Install Homebrew and ADB…",target:self,action:#selector(installHomebrew)),
                        nativeButton("I Have Homebrew Elsewhere…",target:self,action:#selector(customHomebrew))]))
                }
            }
            controls.addArrangedSubview(horizontalStack([nativeButton("Download Platform-Tools ↗",target:self,action:#selector(download)),
                nativeButton("Import ZIP or Folder…",target:self,action:#selector(importADB)),nativeButton("Locate ADB…",target:self,action:#selector(locateADB))]))
            if manageOnly {
                controls.addArrangedSubview(horizontalStack([nativeButton("Check Again",target:self,action:#selector(discoverNow)),
                    nativeButton("Manage Imported Copies",target:self,action:#selector(manage)),nativeButton("Remove Managed ADB…",target:self,action:#selector(removeADB))]))
            } else {
                controls.addArrangedSubview(nativeButton("Check Again",target:self,action:#selector(discoverNow)))
            }
            if waitingForTerminal{controls.addArrangedSubview(nativeButton("Stop Waiting",target:self,action:#selector(stopWaiting)))}
        } else if step==2 {
            controls.addArrangedSubview(nativeButton("Android Developer Options ↗",target:self,action:#selector(developer)))
        } else if step>=3 {
            let refreshButton=nativeButton("Refresh Devices",target:self,action:#selector(refreshNow))
            refreshButton.isEnabled = !testingWrite
            var rowButtons = [refreshButton,nativeButton("Connection Guidance ↗",target:self,action:#selector(guide))]
            if step == 5, onInstallFinderService != nil {
                let finderBtn = nativeButton(finderServiceInstalled ? "Finder Service Installed ✓" : "Install Finder Service",target:self,action:#selector(installFinderService))
                finderBtn.isEnabled = !finderServiceInstalled && !testingWrite
                rowButtons.append(finderBtn)
            }
            controls.addArrangedSubview(horizontalStack(rowButtons))
            if step == 5, deviceReady, setupDevice != nil, !simulating {
                let writeTest=nativeButton(testingWrite ? "Testing Android storage…" : "Test Write Access…",target:self,action:#selector(testWriteAccess))
                writeTest.isEnabled = !testingWrite
                controls.addArrangedSubview(writeTest)
            }
        }
    }

    @objc private func previous(){flow.previous();onStep(step);render();refresh()}
    @objc private func advance(){if manageOnly || step==5{close()}else{flow.advance();onStep(step);render();refresh()}}
    @objc private func refreshNow(){refresh()}
    @objc private func close(){if !busy && !testingWrite{window.close()}}
    func windowShouldClose(_ sender:NSWindow)->Bool{!busy && !testingWrite}
    func windowWillClose(_ notification:Notification){closed=true;timer?.invalidate();onClose(step)}
    @objc private func testWriteAccess(){
        guard !busy,!testingWrite,!simulating,deviceReady,let device=setupDevice else{return}
        let alert=NSAlert()
        alert.messageText="Test write access on "+device.text("model","Android")+"?"
        alert.informativeText="DroidBridge will copy a 4 KB test file into a unique temporary folder in shared storage, verify its SHA-256 checksum, and remove the verified file and folder."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Test Write Access")
        alert.beginSheetModal(for:window){[weak self] response in
            guard let self=self,response == .alertSecondButtonReturn,self.deviceReady,
                  self.setupDevice?.text("serial")==device.text("serial"),
                  self.setupDevice?.text("transport_id")==device.text("transport_id") else{return}
            self.testingWrite=true
            self.status.stringValue="Testing shared-storage write access…"
            self.render()
            self.api.call("setup-write-test",["serial":device.text("serial"),"transport_id":device.text("transport_id"),"confirmed":true]){[weak self] result in
                guard let self=self,!self.closed else{return}
                self.testingWrite=false
                if let err = result["error"] as? String {
                    self.writeTestResult = err
                } else if result.flag("read_back_verified") && result.flag("cleaned") {
                    self.writeTestResult = "Write & read-back SHA-256 verified. Temporary test file removed."
                } else if result.flag("ok") {
                    self.writeTestResult = "Write test completed; check temporary folder cleanup status."
                } else {
                    self.writeTestResult = "Write test status could not be confirmed."
                }
                self.status.stringValue=self.writeTestResult ?? ""
                self.render()
            }
        }
    }
    @objc private func download(){NSWorkspace.shared.open(URL(string:"https://developer.android.com/tools/releases/platform-tools")!)}
    @objc private func developer(){NSWorkspace.shared.open(URL(string:"https://developer.android.com/studio/debug/dev-options")!)}
    @objc private func guide(){NSWorkspace.shared.open(URL(string:"https://developer.android.com/studio/run/device")!)}
    @objc private func installFinderService(){
        if onInstallFinderService?() == true {
            finderServiceInstalled = true
            status.stringValue = "Finder service installed. Right-click files in Finder → Services → Copy to Android."
            render()
        }
    }
    @objc private func manage(){let url=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DroidBridge/managed-adb");if FileManager.default.fileExists(atPath:url.path){NSWorkspace.shared.open(url)}else{status.stringValue="No imported copies."}}
    @objc private func importADB(){selectADB(importing:true)}
    @objc private func locateADB(){selectADB(importing:false)}
    private func selectADB(importing:Bool){
        guard !busy else{return}
        let panel=NSOpenPanel();panel.canChooseDirectories=importing;panel.canChooseFiles=true;panel.allowsMultipleSelection=false
        panel.prompt=importing ? "Import":"Use ADB"
        panel.message=importing ? "Choose the official platform-tools ZIP or extracted folder.":"Locate the adb executable wherever you downloaded or installed it."
        panel.beginSheetModal(for:window){[weak self] response in
            guard let self=self,response == .OK,let url=panel.url else{return}
            self.changeADB(importing ? "adb-import":"adb-select",["path":url.path])
        }
    }

    @objc private func installBrewADB() {
        guard !busy,brewPath != nil,adbReady != true else{return}
        let alert=NSAlert()
        alert.messageText="Install ADB with Homebrew?"
        alert.informativeText="Run brew install --cask android-platform-tools using your existing native Homebrew installation. Homebrew downloads the official Google platform-tools and manages that external installation. DroidBridge will validate ADB when the installation finishes."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Install ADB")
        alert.beginSheetModal(for:window){[weak self] response in
            if response == .alertSecondButtonReturn{self?.changeADB("adb-brew-install",["confirmed":true])}
        }
    }
    @objc private func installHomebrew() {
        guard !busy,adbReady != true else{return}
        let alert=NSAlert()
        alert.messageText="Install Homebrew and ADB?"
        alert.informativeText="Open Terminal to run Homebrew’s official interactive installer, then install Android platform-tools. Homebrew may ask for administrator authorization and developer tools. Cancel at any prompt. Check Homebrew’s system requirements before continuing, especially on older macOS or Intel Macs."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Open Terminal & Install")
        alert.beginSheetModal(for:window){[weak self] response in
            guard let self=self,response == .alertSecondButtonReturn else{return}
            if self.simulating { self.finishSimulatedInstall(); return }
            guard let script=Bundle.main.url(forResource:"InstallHomebrewAndADB",withExtension:"command"),
                  let terminal=NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.Terminal") else{
                self.status.stringValue="Could not open the interactive installer. Visit brew.sh or download platform-tools manually.";return
            }
            self.waitingForTerminal=true;self.status.stringValue="Follow the authorization prompts in Terminal. DroidBridge will check for ADB automatically."
            self.render()
            NSWorkspace.shared.open([script],withApplicationAt:terminal,configuration:NSWorkspace.OpenConfiguration()){_,error in
                if let error=error{DispatchQueue.main.async{self.waitingForTerminal=false;self.status.stringValue=error.localizedDescription;self.render()}}
            }
        }
    }
    @objc private func customHomebrew() {
        let alert=NSAlert()
        alert.messageText="Using another Homebrew installation?"
        alert.informativeText="If you have Homebrew in a custom location, run brew install --cask android-platform-tools in your own Terminal, then return here. Choose Check Again or Locate ADB if DroidBridge cannot find it."
        alert.addButton(withTitle:"Done");alert.addButton(withTitle:"Copy Command");alert.addButton(withTitle:"Homebrew Website")
        let response=alert.runModal()
        if response == .alertSecondButtonReturn{NSPasteboard.general.clearContents();NSPasteboard.general.setString("brew install --cask android-platform-tools",forType:.string)}
        else if response == .alertThirdButtonReturn{NSWorkspace.shared.open(URL(string:"https://brew.sh/")!)}
    }
    @objc private func stopWaiting(){waitingForTerminal=false;status.stringValue="Automatic checks stopped. You can use Check Again when Terminal finishes.";render()}
    @objc private func discoverNow(){discover(manual:true)}
    private func discover(manual:Bool){
        guard !closed,!checking,!busy else{return}
        if simulating {
            status.stringValue=simulatedInstallComplete ? "Simulated ADB is ready.":"Simulation: no changes have been made to the installed tools."
            render()
            return
        }
        checking=true
        if manual{installerMessage=nil;status.stringValue="Checking for compatible ADB…"}
        api.call("adb-discover",[:]){[weak self] result in
            guard let self=self,!self.closed else{return}
            self.checking=false
            if let error=result["error"] as? String{self.status.stringValue=error}
            else if !result.record("adb").isEmpty{
                self.waitingForTerminal=false;self.installerMessage=nil;self.updated();self.setReadiness(true)
                self.status.stringValue="Compatible native ADB found."
                self.refresh()
            }else if manual{self.status.stringValue="Compatible ADB was not found. Locate or import platform-tools, or try Homebrew."}
            else if self.waitingForTerminal{self.status.stringValue="Waiting for the Terminal installation to finish…"}
            self.render()
        }
    }
    @objc private func removeADB(){
        guard !busy else{return}
        let alert=NSAlert();alert.messageText="Remove managed ADB?"
        alert.informativeText="Only the DroidBridge-managed copy is removed. The shared ADB server must be stopped first."
        alert.addButton(withTitle:"Cancel");alert.addButton(withTitle:"Remove")
        if alert.runModal() == .alertSecondButtonReturn{changeADB("adb-remove",["confirmed":true])}
    }
    @objc private func cancelImport(){api.call("adb-cancel",[:]){_ in}}
    private func finishSimulatedInstall(){
        simulatedInstallComplete=true
        installerMessage=nil
        waitingForTerminal=false
        setReadiness(true)
        status.stringValue="Simulated installation complete. No software was installed."
        render()
    }
    private func changeADB(_ endpoint:String,_ body:Record){
        guard !busy else{return}
        if simulating {
            if endpoint=="adb-remove"{simulatedInstallComplete=false;setReadiness(false);status.stringValue="Simulated removal. No software was removed.";render()}
            else{finishSimulatedInstall()}
            return
        }
        installerMessage=nil;busy=true;render();status.stringValue="Checking platform-tools…"
        api.call(endpoint,body){[weak self] result in
            guard let self=self,!self.closed else{return}
            self.busy=false
            if let error=result["error"] as? String{self.installerMessage=error;self.status.stringValue=error;self.render();return}
            self.updated()
            self.setReadiness(!result.record("adb").isEmpty)
            self.status.stringValue="ADB configuration updated."
            self.render();self.refresh()
        }
    }
    private func setReadiness(_ ready:Bool) {
        adbReady=ready
        if !manageOnly {
            let old=flow.step
            flow.updateADB(ready)
            if old != flow.step { onStep(flow.step); deviceReady=false }
        }
    }
    private func refresh(){
        guard !closed,!checking,!testingWrite else{return}
        if waitingForTerminal && !busy && adbReady != true{discover(manual:false);return}
        checking=true
        if busy{
            api.call("adb-progress"){[weak self] result in
                guard let self=self,!self.closed else{return};self.checking=false
                let p=result.record("progress");self.status.stringValue=p.text("phase","Checking…")+(p["total"] is NSNumber ? " · "+formatBytes(p["bytes"])+" / "+formatBytes(p["total"]):"")
            };return
        }
        api.call("adb-info"){[weak self] result in
            guard let self=self,!self.closed else{return};self.checking=false
            if let error=result["error"] as? String{self.status.stringValue=error;return}
            self.brewPath=self.simulateNoBrew ? nil : (result["brew"] as? String)
            let adb=result.record("adb")
            self.setReadiness(self.simulatedInstallComplete || (!self.simulateNoADB && (result.flag("available") || !adb.isEmpty)))
            if self.step==1 || self.step==0{
                self.status.stringValue=self.installerMessage ?? (self.adbReady == true ? "Compatible native ADB is ready. "+adb.text("version")+" "+adb.text("path") :
                    "ADB is not available yet. Native Swift engine ("+result.text("architecture")+") is ready.")
                self.render()
            }else if self.step==2{
                self.status.stringValue="Compatible native ADB is ready."
                self.render()
            }else{
                self.refreshDeviceStatus()
            }
        }
    }
    private func refreshDeviceStatus(){
        let requestedStep=step
        checking=true
        api.call("state"){[weak self] result in
            guard let self=self,!self.closed else{return};self.checking=false
            guard self.step==requestedStep else{self.refresh();return}
            if let error=result["error"] as? String{self.status.stringValue=error;return}
            self.setReadiness(self.simulatedInstallComplete || (!self.simulateNoADB && result["adb"] is String))
            let devices=result.records("devices"),authorized=devices.filter{$0.text("state")=="device"}
            let selected=authorized.first
            let single=authorized.count == 1 ? selected : nil
            if self.setupDevice?.text("serial") != single?.text("serial") || self.setupDevice?.text("transport_id") != single?.text("transport_id"){
                self.writeTestResult=nil
            }
            self.setupDevice=single
            self.deviceReady=false
            self.status.stringValue=selected != nil ? "Connected: "+selected!.text("model"):
                (self.adbReady != true ? "ADB is not configured." : devices.contains{$0.text("state")=="unauthorized"} ? "Allow USB debugging on Android." : devices.contains{$0.text("state")=="offline"} ? "Device offline." : "No authorized Android device.")
            if self.step==5,let device=selected{
                self.checking=true
                let serialVal = device.text("serial")
                let tidVal = device.text("transport_id")
                self.api.call(queryPath("list",["side":"remote","path":"/sdcard","serial":serialVal,"transport_id":tidVal])){[weak self] data in
                    guard let self=self,!self.closed else{return}
                    guard self.step==5,!self.testingWrite else{self.checking=false;return}
                    let readOK = data["error"] == nil
                    self.deviceReady = readOK
                    let multiple = authorized.count > 1 ? "\nMultiple devices connected. Choose a device in the main window." : ""
                    let write = self.writeTestResult.map { "\n" + $0 } ?? ""
                    if !readOK {
                        self.checking = false
                        self.status.stringValue = data["error"] as? String ?? "Shared storage is unreadable."
                        self.render()
                        return
                    }
                    // Query authoritative volume capacity separately instead of relying on list's null free field (REM-27).
                    self.api.call(queryPath("volumes",["serial":serialVal,"transport_id":tidVal])){[weak self] vdata in
                        guard let self=self,!self.closed else{return};self.checking=false
                        guard self.step==5,!self.testingWrite else{return}
                        let vols = vdata.records("volumes")
                        let sdVol = vols.first { $0.text("path") == "/sdcard" } ?? vols.first
                        let freeText: String
                        if let freeNum = sdVol?["free"] as? NSNumber {
                            freeText = " · " + formatBytes(freeNum) + " available"
                        } else {
                            freeText = " · Capacity unavailable"
                        }
                        self.status.stringValue = "Read access verified for " + device.text("model") + freeText + multiple + write
                        self.render()
                    }
                }
            }else{
                self.render()
            }
        }
    }
}
