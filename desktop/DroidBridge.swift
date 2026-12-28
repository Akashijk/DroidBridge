import Cocoa
import Quartz

final class DroidBridgeDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var window: NSWindow!
    private var controller: NativeMainController?
    private var api: NativeAPI?
    private var quitting = false
    private var terminationPending = false
    private var startupFailed = false
    private var previewURLs: [URL] = []
    private var previewJob: String?
    private var pendingFinderRequests: [URL] = []
    private var finderRequestInProgress = false
    private var destinationWindow: FinderDestinationWindow?
    private var setupWindow: NativeSetupWindow?
    private var aboutWindow: NSWindow?
    private let forceOnboarding = CommandLine.arguments.contains("--onboarding")
    private let simulateNoADB = CommandLine.arguments.contains("--simulate-no-adb")
    private let simulateNoBrew = CommandLine.arguments.contains("--simulate-no-brew")
    private var servicesOfferPresented = false
    private var checkingForUpdates = false
    private let updateEndpoint = URL(string: "https://api.github.com/repos/Akashijk/DroidBridge/releases/latest")!
    private var automaticUpdates: Bool { UserDefaults.standard.object(forKey: "CheckForUpdatesOnLaunch") as? Bool ?? true }
    private var finderServices: FinderServiceInstallation? {
        guard let archive = Bundle.main.url(forResource: "FinderServices", withExtension: "zip") else { return nil }
        return FinderServiceInstallation(directory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Services", isDirectory: true), archive: archive)
    }

    @objc private func openSupport() {
        if let url = URL(string: "https://ko-fi.com/akashijk") { NSWorkspace.shared.open(url) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "DroidBridge", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) { NSApp.applicationIconImage = icon }
        configureMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1250, height: 850),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "DroidBridge"
        window.minSize = NSSize(width: 760, height: 640)
        window.contentView = makeStartupView()
        window.delegate = self
        window.isReleasedWhenClosed = false
        let restored = window.setFrameUsingName("DroidBridge.MainWindow")
        let visibleScreen = NSScreen.screens.first { screen in
            let overlap = screen.visibleFrame.intersection(window.frame)
            return overlap.width >= 200 && overlap.height >= 100
        }
        if !restored || visibleScreen == nil { window.center() }
        else if let screen = visibleScreen { window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false) }
        window.setFrameAutosaveName("DroidBridge.MainWindow")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self, !self.quitting, self.pendingFinderRequests.isEmpty,
                  !self.finderRequestInProgress, !self.window.isVisible else { return }
            self.window.makeKeyAndOrderFront(nil)
            if self.controller?.ready == true { self.offerFinderServicesIfNeeded() }
        }
        NSApp.activate(ignoringOtherApps: true)
        startBackend()
        if automaticUpdates && !CommandLine.arguments.contains("--skip-update-check") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkUpdates(manual: false) }
        }
    }

    private func makeStartupView() -> NSView {
        let title = NSTextField(labelWithString: "DroidBridge")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let message = NSTextField(labelWithString: "Starting the local file manager…")
        message.textColor = .secondaryLabelColor
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
        let stack = NSStackView(views: [icon, title, message, spinner])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        return view
    }

    private func offerFinderServicesIfNeeded() {
        guard Bundle.main.bundleIdentifier == "com.droidbridge.desktop",
              UserDefaults.standard.object(forKey: "FinderServicesOffered") == nil, !servicesOfferPresented,
              window.isVisible, window.attachedSheet == nil, !finderRequestInProgress else { return }
        NSUpdateDynamicServices()
        if finderServices?.exists == false {
            servicesOfferPresented = true
            offerFinderServices()
        } else { UserDefaults.standard.set(true, forKey: "FinderServicesOffered") }
    }

    private func offerFinderServices() {
        let alert = NSAlert()
        alert.messageText = "Enable Finder Services?"
        alert.informativeText = "Add Copy to Android to Finder’s Services menu. You can install or remove this optional integration anytime from DroidBridge → Finder Services."
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Install")
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.servicesOfferPresented = false
            if response == .alertFirstButtonReturn || response == .alertSecondButtonReturn {
                UserDefaults.standard.set(true, forKey: "FinderServicesOffered")
            }
            if response == .alertSecondButtonReturn { self?.changeFinderServices(install: true) }
            else { self?.processFinderRequests() }
        }
    }

    @objc private func manageFinderServices() {
        guard let service = finderServices else { return }
        let alert = NSAlert()
        alert.messageText = "Finder Services"
        let wasInstalled = service.installed
        let wasPresent = service.exists
        if wasInstalled {
            alert.informativeText = "DroidBridge’s Finder Services are installed. Remove them at any time. Finder may take a moment to refresh its menu."
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Remove")
        } else if wasPresent {
            alert.informativeText = "A service already exists at \(service.destination.path) but could not be verified. Review it in Finder."
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Reveal in Finder")
        } else {
            alert.informativeText = "Install the optional Copy to Android command for Finder. Each transfer requires destination confirmation."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Install")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else {
                self?.processFinderRequests()
                return
            }
            if wasInstalled {
                self?.changeFinderServices(install: false)
            } else if wasPresent {
                NSWorkspace.shared.activateFileViewerSelecting([service.destination])
                self?.processFinderRequests()
            } else {
                self?.changeFinderServices(install: true)
            }
        }
    }

    private func changeFinderServices(install: Bool) {
        guard let service = finderServices else { return }
        let alert = NSAlert()
        do {
            if install { try service.install() } else { try service.remove() }
            alert.messageText = install ? "Finder Services installed" : "Finder Services removed"
            alert.informativeText = install
                ? "If the items aren’t visible, enable them in System Settings → Keyboard → Keyboard Shortcuts → Services."
                : "The optional integration has been removed. Finder may need a moment to refresh."
        } catch {
            alert.messageText = "Could not change Finder Services"
            alert.informativeText = error.localizedDescription
        }
        alert.beginSheetModal(for: window) { [weak self] _ in self?.processFinderRequests() }
    }

    private func configureMenu() {
        let bar = NSMenu()
        let appItem = NSMenuItem()
        bar.addItem(appItem)
        let appMenu = NSMenu()
        let about = appMenu.addItem(withTitle: "About DroidBridge", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        let check = appMenu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdatesFromMenu), keyEquivalent: "")
        check.target = self
        let automatic = appMenu.addItem(withTitle: "Check for Updates on Launch", action: #selector(toggleAutomaticUpdates(_:)), keyEquivalent: "")
        automatic.target = self
        automatic.state = automaticUpdates ? .on : .off
        let finder = appMenu.addItem(withTitle: "Finder Services…", action: #selector(manageFinderServices), keyEquivalent: "")
        finder.target = self
        let support = appMenu.addItem(withTitle: "Buy Me a Beer on Ko-fi…", action: #selector(openSupport), keyEquivalent: "")
        support.target = self
        appMenu.addItem(NSMenuItem.separator())
        let hide = appMenu.addItem(withTitle: "Hide DroidBridge", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hide.target = NSApp
        appMenu.addItem(NSMenuItem.separator())
        let quit = appMenu.addItem(withTitle: "Quit DroidBridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        editItem.title = "Edit"
        bar.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        let cutItem = edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.target = nil
        let entries: [(String, Selector, String)] = [
            ("Copy", #selector(copyFromMenu(_:)), "c"),
            ("Paste", #selector(pasteFromMenu(_:)), "v"),
            ("Select All", #selector(selectAllFromMenu(_:)), "a")
        ]
        for (title, action, shortcut) in entries {
            let item = edit.addItem(withTitle: title, action: action, keyEquivalent: shortcut)
            item.target = self
        }
        editItem.submenu = edit

        let windowItem = NSMenuItem()
        windowItem.title = "Window"
        bar.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(NSMenuItem.separator())
        let activityItem = windowMenu.addItem(withTitle: "Activity Log…", action: #selector(showActivityLog), keyEquivalent: "")
        activityItem.target = self
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        let helpItem = NSMenuItem()
        helpItem.title = "Help"
        let helpMenu = NSMenu(title: "Help")
        let setup = helpMenu.addItem(withTitle: "Setup and ADB…", action: #selector(showSetup), keyEquivalent: "")
        setup.target = self
        let manageADB = helpMenu.addItem(withTitle: "Manage ADB…", action: #selector(showADBManagement), keyEquivalent: "")
        manageADB.target = self
        let downloads = helpMenu.addItem(withTitle: "Reveal Clipboard Downloads…", action: #selector(revealClipboardDownloads), keyEquivalent: "")
        downloads.target = self
        let report = helpMenu.addItem(withTitle: "Report an Issue…", action: #selector(reportIssue), keyEquivalent: "")
        report.target = self
        helpItem.submenu = helpMenu
        bar.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        NSApp.mainMenu = bar
    }

    @objc private func toggleAutomaticUpdates(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!automaticUpdates, forKey: "CheckForUpdatesOnLaunch")
        sender.state = automaticUpdates ? .on : .off
    }

    @objc private func checkUpdatesFromMenu() { checkUpdates(manual: true) }

    private func checkUpdates(manual: Bool) {
        guard !checkingForUpdates, !quitting else { return }
        checkingForUpdates = true
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        var request = URLRequest(url: updateEndpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DroidBridge", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: request) { [weak self] data, response, error in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.checkingForUpdates = false
                guard !self.quitting else { return }
                let http = response as? HTTPURLResponse
                let validEndpoint = http?.url == self.updateEndpoint
                if validEndpoint, http?.statusCode == 404 {
                    if manual { self.showUpdateMessage("No releases published yet", "Check again after DroidBridge’s first public release.") }
                    return
                }
                guard error == nil, validEndpoint, http?.statusCode == 200, let data = data,
                      let release = try? JSONDecoder().decode(PublicDroidBridgeRelease.self, from: data),
                      let latest = ReleaseVersion(release.tagName),
                      let current = ReleaseVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""),
                      !release.draft, !release.prerelease else {
                    if manual { self.showUpdateMessage("Could not check for updates", "Check your internet connection and try again.") }
                    return
                }
                if latest > current {
                    let page = URL(string: "https://github.com/Akashijk/DroidBridge/releases/tag/v" + latest.description)!
                    self.showUpdateMessage("DroidBridge \(latest.description) is available", "You’re running version \(current.description). Open the release page to download the new version.", releaseURL: page)
                } else if manual {
                    self.showUpdateMessage("DroidBridge is up to date", "You’re running version \(current.description).")
                }
            }
        }.resume()
    }

    private func showUpdateMessage(_ title: String, _ message: String, releaseURL: URL? = nil) {
        guard !quitting else { return }
        if window.attachedSheet != nil || !window.isVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, self.window.isVisible else { return }
                self.showUpdateMessage(title, message, releaseURL: releaseURL)
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if releaseURL != nil { alert.addButton(withTitle: "View Release"); alert.addButton(withTitle: "Later") }
        else { alert.addButton(withTitle: "OK") }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn, let url = releaseURL { NSWorkspace.shared.open(url) }
        }
    }

    @objc private func copyFromMenu(_ sender: Any?) { menuAction("copy", fallback: "copy:") }
    @objc private func pasteFromMenu(_ sender: Any?) { menuAction("paste", fallback: "paste:") }
    @objc private func selectAllFromMenu(_ sender: Any?) { menuAction("selectAll", fallback: "selectAll:") }

    private func menuAction(_ name: String, fallback: String) {
        if NSApp.keyWindow === window, controller?.keyAction(name) == true { return }
        NSApp.sendAction(NSSelectorFromString(fallback), to: nil, from: self)
    }

    private struct FinderRequest: Decodable {
        let side: String
        let paths: [String]
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DroidBridge/Finder Requests", isDirectory: true)
        NativeEngine.FinderRequestStore.expireAbandonedRequests(in: directory)
        var overflowCount = 0
        for url in urls where url.scheme == "droidbridge-finder-request" && url.host == "copy" {
            guard UUID(uuidString: url.lastPathComponent) != nil, url.pathComponents.count == 2 else { continue }
            if pendingFinderRequests.contains(url) { continue }
            if pendingFinderRequests.count < NativeEngine.FinderRequestStore.maxPendingRequests {
                pendingFinderRequests.append(url)
            } else {
                overflowCount += 1
                NativeEngine.FinderRequestStore.removeVerifiedRequestFile(id: url.lastPathComponent, in: directory)
            }
        }
        if overflowCount > 0 {
            let alert = NSAlert()
            alert.messageText = "Too many pending Finder requests"
            alert.informativeText = "\(overflowCount) extra Finder request(s) could not be queued because 20 requests are already pending. Finish current sends and try again."
            alert.runModal()
        }
        if !pendingFinderRequests.isEmpty && controller?.ready != true && window != nil {
            window.orderOut(nil)
        }
        processFinderRequests()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window?.makeKeyAndOrderFront(nil) }
        return true
    }

    private func processFinderRequests() {
        guard controller?.ready == true, api != nil, !finderRequestInProgress,
              window.attachedSheet == nil, !pendingFinderRequests.isEmpty else { return }
        let url = pendingFinderRequests.removeFirst()
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DroidBridge/Finder Requests", isDirectory: true)
        let file = directory.appendingPathComponent(url.lastPathComponent + ".json")
        guard finderServices?.installed == true,
              let directoryValues = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true,
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 16 * 1024 * 1024 else { rejectFinderRequest(); return }
        guard let data = try? Data(contentsOf: file),
              let request = try? JSONDecoder().decode(FinderRequest.self, from: data),
              request.side == "remote", !request.paths.isEmpty, request.paths.count <= 10_000,
              request.paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
            rejectFinderRequest()
            return
        }
        try? FileManager.default.removeItem(at: file)
        finderRequestInProgress = true
        chooseFinderDestination(request.paths)
    }

    private func rejectFinderRequest() {
        processFinderRequests()
        if !finderRequestInProgress && pendingFinderRequests.isEmpty && !window.isVisible {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func chooseFinderDestination(_ paths: [String]) {
        guard let api = api else { finderRequestInProgress = false; return }
        let picker = FinderDestinationWindow(count: paths.count, request: { endpoint, completion in
            api.call(endpoint, completion: completion)
        }, mkdir: { body, completion in
            api.call("mkdir", body, completion: completion)
        }, submit: { [weak self] plan, completion in
            guard let self = self, self.finderServices?.installed == true, let controller = self.controller else {
                completion(["error": "Finder Services are no longer installed."]); return
            }
            let dest = plan.text("destination")
            let targetSerial = plan.text("serial")
            let targetTransport = plan.text("transportId")
            controller.submitFinder(paths, side: "remote", destination: dest,
                                    serial: targetSerial, transport: targetTransport) { data in
                if data["error"] == nil {
                    controller.focusFinderTransfer(localPaths: paths, side: "remote", destination: dest,
                                                   serial: targetSerial, transport: targetTransport)
                }
                completion(data)
            }
        }, onSetup: { [weak self] in self?.window.makeKeyAndOrderFront(nil); self?.showSetup() },
           onClose: { [weak self] accepted in
            guard let self = self else { return }
            self.destinationWindow = nil
            self.finderRequestInProgress = false
            if accepted { self.window.makeKeyAndOrderFront(nil) }
            self.processFinderRequests()
            if !accepted && !self.window.isVisible && !self.finderRequestInProgress && self.pendingFinderRequests.isEmpty {
                NSApp.terminate(nil)
            }
        })
        destinationWindow = picker
        picker.show()
    }

    private func showPreview(_ paths: [String], job: String?) {
        releasePreview()
        previewURLs = paths.map { URL(fileURLWithPath: $0) }
        previewJob = job
        if let panel = QLPreviewPanel.shared() {
            panel.dataSource = self
            panel.delegate = self
            panel.reloadData()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURLs.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        guard previewURLs.indices.contains(index) else { return nil }
        return previewURLs[index] as NSURL
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object is QLPreviewPanel { releasePreview() }
    }
    private func releasePreview() {
        if let job = previewJob { api?.call("preview-cleanup", ["id": job]) { [weak self] data in
            if let error = data["error"] as? String { self?.controller?.notify(error) }
        } }
        previewJob = nil
        previewURLs = []
    }

    @objc private func revealClipboardDownloads() {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DroidBridge/clipboard-exports")
        let alert = NSAlert()
        guard FileManager.default.fileExists(atPath: directory.path) else {
            alert.messageText = "No clipboard downloads"
            alert.informativeText = "Android files copied for Finder will appear here."
            alert.runModal()
            return
        }
        let root = directory.resolvingSymlinksInPath().path
        let inUse = finderFilePaths(.general).contains { path in
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return resolved == root || resolved.hasPrefix(root + "/")
        }
        alert.messageText = "Clipboard downloads"
        alert.informativeText = inUse
            ? "The Finder clipboard still references these downloads. Finish pasting and replace the clipboard before removing them."
            : "Downloaded copies are retained so Finder can paste them. After transfers and Finder pastes finish, you can review old export folders and move unneeded copies to Trash."
        alert.addButton(withTitle: "Reveal in Finder")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(directory)
        }
    }

    @objc private func showAbout() {
        if let existing = aboutWindow { existing.makeKeyAndOrderFront(nil); return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let aboutWindow = dialogWindow("About DroidBridge", width: 460, height: 320)
        self.aboutWindow = aboutWindow
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        if let url = Bundle.main.url(forResource: "banner", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            let banner = NSImageView(image: image)
            banner.imageScaling = .scaleProportionallyDown
            banner.translatesAutoresizingMaskIntoConstraints = false
            banner.widthAnchor.constraint(equalToConstant: 410).isActive = true
            banner.heightAnchor.constraint(equalToConstant: 130).isActive = true
            banner.setAccessibilityLabel("Opposite of Serious")
            stack.addArrangedSubview(banner)
        }
        let name = NSTextField(labelWithString: "DroidBridge")
        name.font = .systemFont(ofSize: 20, weight: .semibold)
        let ver = NSTextField(labelWithString: "Version \(version) (\(build))")
        ver.textColor = .secondaryLabelColor
        let credit = NSTextField(wrappingLabelWithString: "Private USB file transfers between macOS and Android.\nMade by Opposite of Serious.")
        credit.alignment = .center
        credit.textColor = .secondaryLabelColor
        stack.addArrangedSubview(name)
        stack.addArrangedSubview(ver)
        stack.addArrangedSubview(credit)
        installStack(stack, in: aboutWindow)
        aboutWindow.center()
        aboutWindow.makeKeyAndOrderFront(nil)
    }

    @objc private func showActivityLog() { controller?.showActivity() }
    @objc private func showSetup() { openSetup(manageOnly:false) }
    @objc private func showADBManagement() { openSetup(manageOnly:true) }
    private func openSetup(manageOnly:Bool) {
        guard let api=api,let controller=controller else {
            let alert=NSAlert();alert.messageText="DroidBridge is starting";alert.informativeText="Setup becomes available when the engine is ready.";alert.runModal();return
        }
        if let setupWindow=setupWindow { setupWindow.bringToFront();return }
        let step = forceOnboarding ? 0 : controller.setupStep
        let canOfferFinder = Bundle.main.bundleIdentifier == "com.droidbridge.desktop"
        let setup=NativeSetupWindow(api:api,step:step,manageOnly:manageOnly,simulateNoADB:simulateNoADB,simulateNoBrew:simulateNoBrew,
            finderServiceInstalled: finderServices?.installed == true,
            onInstallFinderService: canOfferFinder ? { [weak self] in
                guard let self = self else { return false }
                if self.simulateNoADB || self.simulateNoBrew { return true }
                UserDefaults.standard.set(true, forKey: "FinderServicesOffered")
                self.changeFinderServices(install: true)
                return self.finderServices?.installed == true
            } : nil,
            onStep:{[weak self, weak controller] step in
                if !manageOnly && self?.forceOnboarding != true { controller?.setupStepChanged(step) }
             }, onClose:{[weak self,weak controller] step in
                self?.setupWindow=nil
                if !manageOnly && self?.forceOnboarding != true { controller?.dismissSetup(step:step) }
             },
             updated:{[weak controller] in controller?.refreshState(force:true)})
        setupWindow=setup
        setup.show()
    }

    private var issueURL:URL? {
        guard let value=Bundle.main.object(forInfoDictionaryKey:"DroidBridgeIssueURL") as? String,
              let url=URL(string:value),url.scheme=="https",url.host=="github.com",url.pathComponents.count==5,url.path.hasSuffix("/issues/new") else{return nil}
        return url
    }
    @objc private func reportIssue(){
        guard let api=api else{let alert=NSAlert();alert.messageText="DroidBridge diagnostics";alert.informativeText=ProcessInfo.processInfo.operatingSystemVersionString;alert.runModal();return}
        api.call("diagnostics"){[weak self] data in
            guard let self=self else{return}
            var buttons=[("Copy Draft","copy"),("Save Draft","save")]
            if self.issueURL != nil{buttons.append(("Open GitHub Draft","open"))}
            let panel=NativeTextWindow(title:"Report an Issue",editable:true,buttons:buttons,action:{[weak self] action,text in
                switch action{
                case "copy":NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)
                case "save":self?.controller?.saveText(text,filename:"DroidBridge-diagnostics.txt")
                case "open":
                    if let url=self?.issueURL,var components=URLComponents(url:url,resolvingAgainstBaseURL:false){
                        components.queryItems=[URLQueryItem(name:"body",value:text)]
                        if let draft=components.url,draft.absoluteString.count<12000{NSWorkspace.shared.open(draft)}
                        else{self?.controller?.notify("Draft is too long. Copy it and paste into GitHub.")}
                    }
                default:break
                }
            })
            panel.text="## Describe the issue\n\n\n## Steps to reproduce\n\n\n## Diagnostics\n\n"+jsonString(data)
            panel.showRetained()
        }
    }

    private func startBackend() {
        let api = NativeAPI()
        self.api = api
        let controller = NativeMainController(api: api, window: window)
        self.controller = controller
        controller.onPreview = { [weak self] paths, job in self?.showPreview(paths, job: job) }
        controller.onSetup = { [weak self] in self?.showSetup() }
        controller.onSheetDismissed = { [weak self] in
            DispatchQueue.main.async { self?.processFinderRequests() }
        }
        controller.onReady = { [weak self] in
            guard let self = self else { return }
            let directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/DroidBridge/Finder Requests", isDirectory: true)
            NativeEngine.FinderRequestStore.expireAbandonedRequests(in: directory)
            if Bundle.main.bundleIdentifier == "com.droidbridge.desktop" {
                do { try self.finderServices?.upgradeIfNeeded() }
                catch { self.controller?.notify("Could not update the installed Finder service: " + error.localizedDescription) }
            }
            self.processFinderRequests()
            if !self.forceOnboarding { self.offerFinderServicesIfNeeded() }
            if self.forceOnboarding { self.showSetup() }
        }
        controller.begin()
    }
    private func showFailure(_ message: String) {
        if startupFailed || quitting { return }
        startupFailed = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "DroidBridge couldn't start"
        alert.informativeText = message
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        NSApp.terminate(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { NSApp.terminate(nil); return false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateNow }
        if terminationPending { return .terminateLater }
        if setupWindow?.testingWrite == true {
            let alert = NSAlert(); alert.messageText = "Android storage test in progress"
            alert.informativeText = "Wait for the temporary test file to be verified and cleaned up before quitting."
            alert.runModal(); return .terminateCancel
        }
        if setupWindow?.busy == true {
            let alert = NSAlert(); alert.messageText = "ADB setup is still running"
            alert.informativeText = "Finish or cancel the installation in Setup before quitting DroidBridge."
            alert.runModal(); return .terminateCancel
        }
        terminationPending = true
        let finish: (Bool) -> Void = { [weak self] success in
            guard let self = self else { sender.reply(toApplicationShouldTerminate: true); return }
            guard success else { self.terminationPending = false; sender.reply(toApplicationShouldTerminate: false); return }
            self.quitting = true
            self.releasePreview()
            sender.reply(toApplicationShouldTerminate: true)
        }
        if let controller = controller { controller.prepareToQuit(finish) } else { finish(true) }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {}
}
@main
struct DroidBridgeMain {
    static func main(){
        let app=NSApplication.shared
        let delegate=DroidBridgeDelegate()
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
