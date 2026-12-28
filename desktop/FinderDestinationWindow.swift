import Cocoa

/// A separate, read-only Android browser for an explicit Finder destination.
final class FinderDestinationWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
    typealias Response = ([String: Any]) -> Void
    typealias Request = (String, @escaping Response) -> Void
    typealias Mkdir = ([String: Any], @escaping Response) -> Void
    typealias Submit = ([String: Any], @escaping Response) -> Void

    private let request: Request
    private let mkdir: Mkdir?
    private let submit: Submit
    private let onClose: (Bool) -> Void
    private let onSetup: () -> Void
    let window: NSWindow
    private let deviceMenu = NSPopUpButton()
    private let volumeMenu = NSPopUpButton()
    private let volumeSpaceLabel = NSTextField(labelWithString: "")
    private let pathField = NSTextField()
    private let upButton = NSButton(title: "↑", target: nil, action: nil)
    private let newFolderButton = NSButton(title: "New Folder…", target: nil, action: nil)
    private let filterField = NSSearchField()
    private let showHiddenButton = NSButton(checkboxWithTitle: "Show hidden", target: nil, action: nil)
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "Checking Android devices…")
    private let table = NSTableView()
    private let openButton = NSButton(title: "Open Folder", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Here", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var timer: Timer?
    private var devices: [[String: Any]] = []
    private var volumes: [[String: Any]] = []
    private var deviceSignature = ""
    private var entries: [[String: Any]] = []
    private var filteredEntries: [[String: Any]] = []
    private var serial: String?
    private var transport: String?
    private var path = "/sdcard"
    private var generation = 0
    private var loading = false
    private var checking = false
    private var ready = false
    private var submitting = false
    private var accepted = false
    private var closed = false

    init(count: Int, request: @escaping Request, mkdir: Mkdir? = nil, submit: @escaping Submit,
         onSetup: @escaping () -> Void, onClose: @escaping (Bool) -> Void) {
        self.request = request
        self.mkdir = mkdir
        self.submit = submit
        self.onSetup = onSetup
        self.onClose = onClose
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 500),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Copy to Android"
        window.minSize = NSSize(width: 475, height: 360)
        window.isReleasedWhenClosed = false
        window.delegate = self
        configure(count: count)
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        refreshDevices()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshDevices()
        }
    }

    private func configure(count: Int) {
        let heading = NSTextField(labelWithString: "Choose a destination for \(count) \(count == 1 ? "item" : "items")")
        heading.font = .systemFont(ofSize: 16, weight: .semibold)

        deviceMenu.target = self
        deviceMenu.action = #selector(selectDevice)
        deviceMenu.addItem(withTitle: "Checking Android devices…")
        volumeMenu.target = self
        volumeMenu.action = #selector(selectVolume)
        volumeMenu.addItem(withTitle: "Storage volumes")
        volumeMenu.menu?.autoenablesItems = false
        let setupButton = NSButton(title: "Setup…", target: self, action: #selector(showSetup))
        refreshButton.target = self
        refreshButton.action = #selector(refresh)
        let deviceRow = NSStackView(views: [NSTextField(labelWithString: "Device"), deviceMenu, refreshButton, setupButton])
        volumeSpaceLabel.textColor = .secondaryLabelColor
        volumeSpaceLabel.setContentHuggingPriority(.required, for: .horizontal)
        let storageRow = NSStackView(views: [NSTextField(labelWithString: "Storage"), volumeMenu, volumeSpaceLabel])
        deviceMenu.setContentHuggingPriority(.defaultLow, for: .horizontal)
        volumeMenu.setContentHuggingPriority(.defaultLow, for: .horizontal)
        upButton.target = self
        upButton.action = #selector(goUp)
        upButton.toolTip = "Parent folder (⌘↑)"
        upButton.keyEquivalent = "\u{F700}"
        upButton.keyEquivalentModifierMask = [.command]
        upButton.setAccessibilityLabel("Parent folder")
        pathField.stringValue = path
        pathField.target = self
        pathField.delegate = self
        pathField.action = #selector(goToPath)
        pathField.setAccessibilityLabel("Android destination folder")
        pathField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        newFolderButton.target = self
        newFolderButton.action = #selector(createNewFolder)
        newFolderButton.toolTip = "New Folder (⌘⇧N)"
        newFolderButton.keyEquivalent = "n"
        newFolderButton.keyEquivalentModifierMask = [.command, .shift]
        let pathRow = NSStackView(views: [upButton, pathField, newFolderButton])
        filterField.placeholderString = "Filter folders and files…"
        filterField.sendsSearchStringImmediately = true
        filterField.sendsWholeSearchString = false
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        showHiddenButton.target = self
        showHiddenButton.action = #selector(filterChanged)
        let filterRow = NSStackView(views: [filterField, showHiddenButton])
        for row in [deviceRow, storageRow, pathRow, filterRow] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
        }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.title = "Android files and folders"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelectedFolder)
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 26
        table.setAccessibilityLabel("Android files and folders. Double-click a folder to open it.")
        let contextMenu = NSMenu()
        contextMenu.delegate = self
        contextMenu.addItem(NSMenuItem(title: "New Folder…", action: #selector(createNewFolder), keyEquivalent: ""))
        contextMenu.addItem(NSMenuItem(title: "Open Folder", action: #selector(openSelectedFolder), keyEquivalent: ""))
        table.menu = contextMenu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 3
        status.setContentCompressionResistancePriority(.required, for: .vertical)
        cancelButton.target = self
        cancelButton.action = #selector(cancel)
        cancelButton.keyEquivalent = "\u{1b}"
        copyButton.target = self
        copyButton.action = #selector(copyHere)
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        openButton.target = self
        openButton.action = #selector(openSelectedFolder)
        openButton.keyEquivalent = "\u{F701}"
        openButton.keyEquivalentModifierMask = [.command]
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [openButton, spacer, cancelButton, copyButton])
        actions.orientation = .horizontal
        actions.spacing = 8

        let stack = NSStackView(views: [heading, deviceRow, storageRow, pathRow, filterRow, scroll, status, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        window.contentView = view
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)
        ])
        for item in [deviceRow, storageRow, pathRow, filterRow, scroll, status, actions] {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        updateControls()
    }

    private func updateControls() {
        let connected = transport != nil
        deviceMenu.isEnabled = !submitting && !devices.isEmpty
        refreshButton.isEnabled = !submitting && (!checking || ready)
        volumeMenu.isEnabled = connected && !submitting && volumeMenu.numberOfItems > 1
        pathField.isEnabled = connected && !loading && !submitting
        upButton.isEnabled = connected && !loading && !submitting && path != "/"
        newFolderButton.isEnabled = connected && ready && !loading && !submitting && mkdir != nil
        filterField.isEnabled = connected && !submitting
        showHiddenButton.isEnabled = connected && !submitting
        table.isEnabled = connected && !loading && !submitting
        copyButton.isEnabled = connected && ready && pathField.stringValue == path && !loading && !submitting
        let row = table.selectedRow
        openButton.isEnabled = connected && ready && !loading && !submitting && filteredEntries.indices.contains(row) &&
            filteredEntries[row]["directory"] as? Bool == true
        cancelButton.isEnabled = !submitting
    }

    @objc private func showSetup() { onSetup() }
    @objc private func refresh() {
        if checking && ready && !loading { loadVolumes(); loadFolder(path) }
        else { refreshDevices(forceFolder: true) }
    }

    func refreshDevices(forceFolder: Bool = false) {
        guard !closed, !checking, !submitting else { return }
        checking = true
        updateControls()
        request("state") { [weak self] result in
            guard let self = self, !self.closed else { return }
            self.checking = false
            guard let available = result["devices"] as? [[String: Any]] else {
                self.devices = []
                self.rebuildDeviceMenu()
                self.disconnect(message: result["error"] as? String ?? "Could not check Android devices. Try Refresh.")
                return
            }
            self.devices = available
            // Select a single available device initially. Retain an explicit
            // selection across disconnects; never silently switch devices.
            if self.serial == nil && available.count == 1 {
                self.serial = available[0]["serial"] as? String
            }
            self.rebuildDeviceMenu()
            guard let adb = result["adb"] as? String, !adb.isEmpty else {
                self.disconnect(message: "Android platform-tools (ADB) are unavailable. Choose Setup to configure them.")
                return
            }
            guard let selected = available.first(where: { ($0["serial"] as? String) == self.serial }) else {
                self.disconnect(message: available.isEmpty
                    ? "No Android device connected. Connect an unlocked device with a USB data cable and enable USB debugging."
                    : "Choose the Android device you want to copy to.")
                return
            }
            let state = selected["state"] as? String
            guard state == "device", let id = selected["transport_id"] as? String,
                  !id.isEmpty, id.allSatisfy(\.isNumber) else {
                self.disconnect(message: state == "unauthorized"
                    ? "Unlock your Android device and allow USB debugging. DroidBridge will retry automatically."
                    : "The selected Android device is offline or unavailable. Reconnect it and try Refresh.")
                return
            }
            let changed = self.transport != id
            self.transport = id
            if changed {
                if let saved = UserDefaults.standard.string(forKey: self.lastDestinationKey), !saved.isEmpty {
                    self.path = saved
                    self.pathField.stringValue = saved
                }
                self.loadVolumes()
                self.loadFolder(self.path, fallback: true)
            } else if forceFolder && !self.loading {
                self.loadVolumes()
                self.loadFolder(self.path)
            }
            self.updateControls()
        }
    }

    private func rebuildDeviceMenu() {
        let signature = devices.map { "\($0["serial"] ?? "")|\($0["model"] ?? "")|\($0["state"] ?? "")|\($0["transport_id"] ?? "")" }.joined(separator: "\n")
        guard signature != deviceSignature || deviceMenu.numberOfItems == 1 else { return }
        deviceSignature = signature
        deviceMenu.removeAllItems()
        deviceMenu.addItem(withTitle: devices.isEmpty ? "No device connected" : "Choose a device")
        for device in devices {
            let name = device["model"] as? String ?? "Android device"
            let state = device["state"] as? String ?? ""
            let identifier = device["serial"] as? String ?? ""
            let label = state == "device" ? name + " · " + identifier : name + " · " + state
            deviceMenu.addItem(withTitle: label)
            deviceMenu.lastItem?.representedObject = identifier
        }
        if let selected = serial, let index = deviceMenu.itemArray.firstIndex(where: { ($0.representedObject as? String) == selected }) {
            deviceMenu.selectItem(at: index)
        } else {
            deviceMenu.selectItem(at: 0)
        }
    }

    private func disconnect(message: String) {
        generation += 1
        transport = nil
        ready = false
        loading = false
        entries = []
        filteredEntries = []
        volumes = []
        volumeSpaceLabel.stringValue = ""
        table.reloadData()
        volumeMenu.removeAllItems()
        volumeMenu.addItem(withTitle: "Storage volumes")
        status.stringValue = message
        updateControls()
    }

    @objc private func selectDevice() {
        serial = deviceMenu.selectedItem?.representedObject as? String
        path = "/sdcard"
        pathField.stringValue = path
        disconnect(message: "Checking selected Android device…")
        refreshDevices()
    }

    private func query(_ endpoint: String, folder: String? = nil) -> String? {
        guard let serial = serial, let transport = transport else { return nil }
        var components = URLComponents()
        components.path = endpoint
        components.queryItems = [URLQueryItem(name: "serial", value: serial), URLQueryItem(name: "transport_id", value: transport)]
        if let folder = folder {
            components.queryItems?.append(URLQueryItem(name: "side", value: "remote"))
            components.queryItems?.append(URLQueryItem(name: "path", value: folder))
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.string
    }

    private func loadVolumes() {
        guard let url = query("volumes") else { return }
        let expectedSerial = serial, expectedTransport = transport
        request(url) { [weak self] result in
            guard let self = self, !self.closed,
                  self.serial == expectedSerial, self.transport == expectedTransport else { return }
            self.volumes = result["volumes"] as? [[String: Any]] ?? []
            self.volumeMenu.removeAllItems()
            self.volumeMenu.addItem(withTitle: "Storage volumes")
            for volume in self.volumes {
                guard let volumePath = volume["path"] as? String else { continue }
                let name = volume["name"] as? String ?? volumePath
                self.volumeMenu.addItem(withTitle: name)
                self.volumeMenu.lastItem?.representedObject = volumePath
                self.volumeMenu.lastItem?.isEnabled = volume["accessible"] as? Bool == true
            }
            self.volumeMenu.selectItem(at: 0)
            self.updateControls()
        }
    }

    @objc private func selectVolume() {
        if let destination = volumeMenu.selectedItem?.representedObject as? String { loadFolder(destination) }
    }

    func loadFolder(_ destination: String, fallback: Bool = false) {
        guard !submitting, let url = query("list", folder: destination) else { return }
        generation += 1
        let expected = generation
        loading = true
        ready = false
        entries = []
        filteredEntries = []
        table.reloadData()
        pathField.stringValue = destination
        status.stringValue = "Reading Android folder…"
        updateControls()
        request(url) { [weak self] result in
            guard let self = self, !self.closed, self.generation == expected else { return }
            self.loading = false
            if let folder = result["path"] as? String, let items = result["entries"] as? [[String: Any]] {
                self.path = folder
                self.pathField.stringValue = folder
                self.entries = items.sorted {
                    let a = $0["directory"] as? Bool == true, b = $1["directory"] as? Bool == true
                    if a != b { return a }
                    return ($0["name"] as? String ?? "").localizedStandardCompare($1["name"] as? String ?? "") == .orderedAscending
                }
                self.ready = true
                UserDefaults.standard.set(self.path, forKey: self.lastDestinationKey)
                self.status.stringValue = "Copy Here sends files to \(folder). Double-click a folder to open it."
                self.updateVolumeSpace()
            } else {
                if fallback && destination != "/sdcard" {
                    self.loadFolder("/sdcard")
                    return
                }
                self.status.stringValue = result["error"] as? String ?? "Could not open this Android folder."
            }
            self.applyFilter()
            self.updateControls()
        }
    }

    @objc private func goToPath() { loadFolder(pathField.stringValue) }
    @objc private func goUp() {
        let components = path.split(separator: "/").dropLast()
        loadFolder("/" + components.joined(separator: "/"))
    }
    @objc private func openSelectedFolder() {
        let index = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard ready, filteredEntries.indices.contains(index), filteredEntries[index]["directory"] as? Bool == true,
              let name = filteredEntries[index]["name"] as? String else { return }
        loadFolder((path == "/" ? "" : path) + "/" + name)
    }

    @objc private func filterChanged() {
        applyFilter()
        updateControls()
    }

    private func applyFilter() {
        let query = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let showHidden = showHiddenButton.state == .on
        filteredEntries = entries.filter { entry in
            let name = (entry["name"] as? String) ?? ""
            if !showHidden && name.hasPrefix(".") { return false }
            if !query.isEmpty && !name.lowercased().contains(query) { return false }
            return true
        }
        table.reloadData()
    }

    private var lastDestinationKey: String {
        "FinderLastDestination.\(serial ?? "default")"
    }

    private func updateVolumeSpace() {
        let current = path
        if let match = volumes.first(where: {
            let bases = [$0["path"] as? String, $0["canonical"] as? String].compactMap { $0 }
            return bases.contains { current == $0 || current.hasPrefix($0 + "/") }
        }), let free = match["free"] {
            volumeSpaceLabel.stringValue = "\(formatBytes(free)) free"
        } else {
            volumeSpaceLabel.stringValue = ""
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let connected = transport != nil && ready && !loading && !submitting
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        let canOpen = connected && filteredEntries.indices.contains(row) && filteredEntries[row]["directory"] as? Bool == true
        for item in menu.items {
            if item.action == #selector(createNewFolder) { item.isEnabled = connected && mkdir != nil }
            else if item.action == #selector(openSelectedFolder) { item.isEnabled = canOpen }
        }
    }

    @objc private func createNewFolder() {
        guard let mkdir = mkdir, let transport = transport, let serial = serial, ready, !loading, !submitting else { return }
        let base = path
        let alert = NSAlert()
        alert.messageText = "New Folder"
        alert.informativeText = "Create a folder inside \(path)"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "Folder name"
        alert.accessoryView = input
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn,
                  self.transport == transport, self.serial == serial, self.path == base, self.ready, !self.loading else { return }
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                self.status.stringValue = "Enter a valid folder name."
                return
            }
            self.submitting = true
            self.updateControls()
            mkdir(["side": "remote", "base": base, "name": name, "serial": serial, "transport_id": transport]) { [weak self] result in
                guard let self = self, !self.closed else { return }
                self.submitting = false
                if let error = result["error"] as? String { self.status.stringValue = error }
                else if self.path == base && self.serial == serial && self.transport == transport { self.loadFolder(base) }
                self.updateControls()
            }
        }
    }

    @objc private func copyHere() {
        guard ready, pathField.stringValue == path, !loading, !submitting,
              let serial = serial, let transport = transport else { return }
        submitting = true
        status.stringValue = "Starting copy…"
        updateControls()
        submit(["serial": serial, "transportId": transport, "destination": path]) { [weak self] result in
            guard let self = self, !self.closed else { return }
            self.submitting = false
            if result["ok"] as? Bool == true {
                self.accepted = true
                self.window.close()
            } else {
                self.status.stringValue = result["error"] as? String ?? "Could not start the transfer."
                self.updateControls()
            }
        }
    }

    @objc private func cancel() { if !submitting { window.close() } }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !submitting }
    func windowWillClose(_ notification: Notification) {
        closed = true
        timer?.invalidate()
        timer = nil
        onClose(accepted)
    }

    func controlTextDidChange(_ obj: Notification) { updateControls() }
    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }
    func numberOfRows(in tableView: NSTableView) -> Int { filteredEntries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = filteredEntries[row]
        let isFolder = entry["directory"] as? Bool == true
        let image = NSImageView(image: NSImage(systemSymbolName: isFolder ? "folder" : "doc", accessibilityDescription: isFolder ? "Folder" : "File") ?? NSImage())
        image.contentTintColor = isFolder ? .controlAccentColor : .secondaryLabelColor
        let label = NSTextField(labelWithString: entry["name"] as? String ?? "")
        label.lineBreakMode = .byTruncatingMiddle
        let cell = NSStackView(views: [image, label])
        cell.orientation = .horizontal
        cell.alignment = .centerY
        cell.spacing = 6
        image.widthAnchor.constraint(equalToConstant: 20).isActive = true
        return cell
    }
}
