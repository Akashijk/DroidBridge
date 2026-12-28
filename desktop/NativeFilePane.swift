import Cocoa

private let internalFileType = NSPasteboard.PasteboardType("com.droidbridge.internal-files")

final class NativeFileTable: NSTableView {
    var activate: (() -> Void)?
    var keyAction: ((NSEvent) -> Bool)?
    override func becomeFirstResponder() -> Bool { activate?(); return super.becomeFirstResponder() }
    override func mouseDown(with event: NSEvent) { activate?(); super.mouseDown(with: event) }
    override func keyDown(with event: NSEvent) { if keyAction?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        activate?()
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 && !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else if row < 0 { deselectAll(nil) }
        return menu
    }
}

final class NativeFileGrid: NSCollectionView {
    var activate: (() -> Void)?
    var keyAction: ((NSEvent) -> Bool)?
    override func becomeFirstResponder() -> Bool { activate?(); return super.becomeFirstResponder() }
    override func mouseDown(with event: NSEvent) { activate?(); super.mouseDown(with: event) }
    override func keyDown(with event: NSEvent) { if keyAction?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        activate?()
        if let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if !selectionIndexPaths.contains(index) { selectionIndexPaths = [index] }
        } else { selectionIndexPaths = [] }
        return menu
    }
}

final class NativeIconItem: NSCollectionViewItem {
    private let icon = NSImageView()
    private let name = NSTextField(wrappingLabelWithString: "")
    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 7
        icon.imageScaling = .scaleProportionallyUpOrDown
        name.alignment = .center
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 12)
        let stack = NSStackView(views: [icon, name])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            name.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            icon.widthAnchor.constraint(equalTo: icon.heightAnchor),
            icon.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.58)
        ])
    }
    override var isSelected: Bool { didSet { updateSelection() } }
    private func updateSelection() {
        view.layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.3).cgColor : NSColor.clear.cgColor
    }
    func configure(_ entry: Record, large: Bool) {
        _ = view
        let symbol = entry.flag("directory") ? "folder.fill" : "doc"
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = entry.flag("directory") ? .controlAccentColor : .secondaryLabelColor
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: large ? 53 : 35, weight: .regular)
        name.stringValue = entry.text("name")
        view.toolTip = entry.text("name")
        updateSelection()
    }
}

final class StorageUsageBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var label = "" { didSet { needsDisplay = true; setAccessibilityLabel(label) } }
    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 0, dy: 1)
        guard track.width > 0, track.height > 0 else { return }
        let outline = NSBezierPath(roundedRect: track, xRadius: 6, yRadius: 6)
        NSColor.quaternaryLabelColor.setFill()
        outline.fill()
        let color: NSColor = fraction >= 0.95 ? .systemRed : fraction >= 0.80 ? .systemOrange : .systemGreen
        let fill = NSRect(x: track.minX, y: track.minY,
                          width: track.width * fraction, height: track.height)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        color.setFill()
        NSBezierPath(rect: fill).fill()

        let style = NSMutableParagraphStyle()
        style.alignment = .left
        style.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let height = ceil(font.ascender - font.descender + font.leading)
        let textRect = NSRect(x: track.minX + 10, y: track.midY - height / 2,
                              width: max(0, track.width - 20), height: height + 1)
        // Paint the same left-aligned label on each region using its own
        // contrast colour, including when the fill boundary crosses the text.
        func drawLabel(color: NSColor, in region: NSRect) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: region).addClip()
            NSAttributedString(string: label, attributes: [.font: font, .foregroundColor: color,
                                                             .paragraphStyle: style]).draw(in: textRect)
            NSGraphicsContext.restoreGraphicsState()
        }
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        func linear(_ component: CGFloat) -> CGFloat {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        drawLabel(color: luminance > 0.179 ? .black : .white, in: fill)
        let empty = NSRect(x: fill.maxX, y: track.minY, width: max(0, track.maxX - fill.maxX), height: track.height)
        drawLabel(color: .labelColor, in: empty)
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class DetailNode: NSObject {
    let entry: Record
    let path: String
    weak var parent: DetailNode?
    var rawChildren: [Record]?
    var children: [DetailNode]?
    var loading = false
    init(_ entry: Record, parent parentPath: String, parentNode: DetailNode? = nil) {
        self.entry = entry
        self.path = joinedPath(parentPath, entry.text("name"))
        self.parent = parentNode
    }
    var expandable: Bool { entry.flag("directory") && !entry.flag("link") }
}

/// Cached immutable selection snapshot computed once per selection/hierarchy change in O(N * depth) (REM-34).
struct PaneSelectionSnapshot {
    let entries: [Record]
    let names: [String]
    let paths: [String]
    let nestedSelection: Bool
    let knownFileBytes: Int64
    let selectedFolder: String?
}

final class NativeDetailOutline: NSOutlineView {
    var activate: (() -> Void)?
    var keyAction: ((NSEvent) -> Bool)?
    override func becomeFirstResponder() -> Bool { activate?(); return super.becomeFirstResponder() }
    override func mouseDown(with event: NSEvent) { activate?(); super.mouseDown(with: event) }
    override func keyDown(with event: NSEvent) { if keyAction?(event) != true { super.keyDown(with: event) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        activate?()
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 && !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else if row < 0 { deselectAll(nil) }
        return menu
    }
}

final class NativeFilePane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout, NSSearchFieldDelegate, NSMenuDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let side: String
    var path: String
    var parentInfo: Record?
    var parentIdentity: [Any]?
    var entries: [Record] = []
    var visible: [Record] = []
    var history: [String] = []
    var ready = false
    var available = true
    var loading = false
    var generation = 0
    var viewMode = "details"
    var sortMode = "name"
    var descending = false
    var showHidden = false
    var action: ((String, NativeFilePane, String?) -> Void)?
    var drop: ((NSPasteboard, NativeFilePane, String) -> Bool)?
    var dragRecord: ((NativeFilePane, String) -> Record)?
    var selectionChanged: ((NativeFilePane) -> Void)?
    var capacityChanged: (() -> Void)?
    let title = NSTextField(labelWithString: "")
    let caption = NSTextField(labelWithString: "")
    let pathField = NSTextField()
    let filter = NSSearchField()
    let bookmarks = NSPopUpButton()
    let volumes = NSPopUpButton()
    let table = NativeFileTable()
    let grid = NativeFileGrid()
    let outline = NativeDetailOutline()
    private var detailRoots: [DetailNode] = []
    private var detailEpoch = 0
    private var renderEpoch = 0
    private var pendingExpandedPaths: Set<String> = []
    private var pendingSelectionPaths: Set<String> = []
    private var cachedSnapshot: PaneSelectionSnapshot?
    private var cachedSnapViewMode = ""
    private var cachedSnapRenderEpoch = -1
    private var cachedSnapOutlineRows = IndexSet()
    private var cachedSnapTableRows = IndexSet()
    private var cachedSnapGridPaths: Set<IndexPath> = []
    var loadChildren: ((String, @escaping (Record) -> Void) -> Void)?
    var nestedSelection: Bool { selectionSnapshot.nestedSelection }
    var selectedPaths: [String] { selectionSnapshot.paths }
    private let flow = NSCollectionViewFlowLayout()
    private let scroll = NSScrollView()
    private let footer = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    let viewMenu = NSPopUpButton()
    let sortMenu = NSPopUpButton()
    private var actions: [String: NSButton] = [:]
    private var localCapacity: Record = [:]
    private(set) var availableBytes: Int64?
    private let storageName = NSTextField(labelWithString: "")
    private let usageBar = StorageUsageBar()
    private var storageVolumes: [Record] = []
    private var updating = false

    init(side: String) {
        self.side = side
        available = side == "local"
        path = side == "local" ? "" : "/sdcard"
        super.init(frame: .zero)
        build()
    }
    required init?(coder: NSCoder) { fatalError("Use init(side:)") }
    private func invalidateSelectionCache() {
        cachedSnapshot = nil
    }

    /// Derives and caches one immutable selection snapshot per selection/hierarchy change in O(N * depth) (REM-34).
    var selectionSnapshot: PaneSelectionSnapshot {
        if let cached = cachedSnapshot,
           cachedSnapViewMode == viewMode,
           cachedSnapRenderEpoch == renderEpoch {
            if viewMode == "details", outline.selectedRowIndexes == cachedSnapOutlineRows { return cached }
            if viewMode == "list", table.selectedRowIndexes == cachedSnapTableRows { return cached }
            if (viewMode == "grid" || viewMode == "large"), grid.selectionIndexPaths == cachedSnapGridPaths { return cached }
        }

        let snap: PaneSelectionSnapshot
        if viewMode == "details" {
            let rowIndexes = outline.selectedRowIndexes
            var nodes: [DetailNode] = []
            nodes.reserveCapacity(rowIndexes.count)
            var expandableSelectedIDs = Set<ObjectIdentifier>()
            expandableSelectedIDs.reserveCapacity(rowIndexes.count)
            for row in rowIndexes {
                if let node = outline.item(atRow: row) as? DetailNode {
                    nodes.append(node)
                    if node.expandable {
                        expandableSelectedIDs.insert(ObjectIdentifier(node))
                    }
                }
            }
            var entriesOut: [Record] = []
            var namesOut: [String] = []
            var pathsOut: [String] = []
            entriesOut.reserveCapacity(nodes.count)
            namesOut.reserveCapacity(nodes.count)
            pathsOut.reserveCapacity(nodes.count)
            var isNested = false
            var fileBytes: Int64 = 0
            for node in nodes {
                var subsumed = false
                var ancestor = node.parent
                while let p = ancestor {
                    if expandableSelectedIDs.contains(ObjectIdentifier(p)) {
                        subsumed = true
                        break
                    }
                    ancestor = p.parent
                }
                if subsumed { continue }
                var entry = node.entry
                entry["detailPath"] = node.path
                entriesOut.append(entry)
                namesOut.append(node.entry.text("name"))
                pathsOut.append(node.path)
                if node.parent != nil { isNested = true }
                if !node.entry.flag("directory"), !node.entry.flag("link"), !node.entry.flag("special"),
                   let sz = (node.entry["size"] as? NSNumber)?.int64Value {
                    fileBytes &+= sz
                }
            }
            let singleFolder: String? = (entriesOut.count == 1 && entriesOut[0].flag("directory") && !entriesOut[0].flag("link"))
                ? pathsOut[0] : nil
            snap = PaneSelectionSnapshot(entries: entriesOut, names: namesOut, paths: pathsOut,
                                         nestedSelection: isNested, knownFileBytes: fileBytes, selectedFolder: singleFolder)
            cachedSnapOutlineRows = rowIndexes
            cachedSnapTableRows = IndexSet()
            cachedSnapGridPaths = []
        } else {
            let indexes: [Int]
            if viewMode == "list" {
                let rowIndexes = table.selectedRowIndexes
                indexes = Array(rowIndexes)
                cachedSnapTableRows = rowIndexes
                cachedSnapOutlineRows = IndexSet()
                cachedSnapGridPaths = []
            } else {
                let gridPaths = grid.selectionIndexPaths
                indexes = gridPaths.map(\.item).sorted()
                cachedSnapGridPaths = gridPaths
                cachedSnapOutlineRows = IndexSet()
                cachedSnapTableRows = IndexSet()
            }
            var entriesOut: [Record] = []
            var namesOut: [String] = []
            var pathsOut: [String] = []
            entriesOut.reserveCapacity(indexes.count)
            namesOut.reserveCapacity(indexes.count)
            pathsOut.reserveCapacity(indexes.count)
            var fileBytes: Int64 = 0
            for idx in indexes where visible.indices.contains(idx) {
                let entry = visible[idx]
                let name = entry.text("name")
                entriesOut.append(entry)
                namesOut.append(name)
                pathsOut.append(joinedPath(path, name))
                if !entry.flag("directory"), !entry.flag("link"), !entry.flag("special"),
                   let sz = (entry["size"] as? NSNumber)?.int64Value {
                    fileBytes &+= sz
                }
            }
            let singleFolder: String? = (entriesOut.count == 1 && entriesOut[0].flag("directory") && !entriesOut[0].flag("link"))
                ? pathsOut[0] : nil
            snap = PaneSelectionSnapshot(entries: entriesOut, names: namesOut, paths: pathsOut,
                                         nestedSelection: false, knownFileBytes: fileBytes, selectedFolder: singleFolder)
        }
        cachedSnapshot = snap
        cachedSnapViewMode = viewMode
        cachedSnapRenderEpoch = renderEpoch
        return snap
    }

    var selected: [Record] { selectionSnapshot.entries }
    var selectedNames: [String] { selectionSnapshot.names }
    private var rootSelectedNames: [String] {
        let snap = selectionSnapshot
        return zip(snap.names, snap.paths).compactMap { parentPath($0.1) == path ? $0.0 : nil }
    }
    var selectedFolder: String? { selectionSnapshot.selectedFolder }
    var isFileResponder: Bool { window?.firstResponder === table || window?.firstResponder === grid || window?.firstResponder === outline }

    private func button(_ title: String, _ key: String) -> NSButton {
        let button = nativeButton(title, target: self, action: #selector(buttonAction(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(key)
        actions[key] = button
        return button
    }
    private func build() {
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        title.stringValue = side == "local" ? "This Mac" : "Android device"
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        caption.stringValue = side == "local" ? "Local storage" : "Not connected"
        caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingTail
        let head = horizontalStack([title, flexibleSpace(), caption])
        let shortcuts = side == "local"
          ? horizontalStack([button("Home", "home"), button("Downloads", "downloads"), button("Volumes", "volumes"), button("Reveal", "reveal")])
          : horizontalStack([button("Internal", "internal"), button("Downloads", "remoteDownloads"), volumes])
        volumes.addItem(withTitle: "Storage volumes")
        volumes.target = self
        volumes.action = #selector(selectVolume)
        volumes.menu?.autoenablesItems = false
        volumes.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bookmarks.addItem(withTitle: "Bookmarks")
        bookmarks.target = self
        bookmarks.action = #selector(selectBookmark)
        viewMenu.addItems(withTitles: ["Details", "List", "Grid", "Large Icons"])
        viewMenu.target = self
        viewMenu.action = #selector(changeView)
        viewMenu.setAccessibilityLabel(side == "local" ? "Mac view mode" : "Android view mode")
        sortMenu.addItems(withTitles: ["Name", "Size", "Type", "Modified"])
        sortMenu.target = self
        sortMenu.action = #selector(changeSort)
        sortMenu.setAccessibilityLabel(side == "local" ? "Mac sort order" : "Android sort order")
        let colsButton = button("Cols", "columns")
        colsButton.toolTip = "Configure visible List columns"
        let sortOrderButton = button("↑", "sortOrder")
        sortOrderButton.toolTip = "Toggle ascending or descending sort"
        let bookmarkRow = horizontalStack([button("☆", "bookmark"), bookmarks, viewMenu, sortMenu, sortOrderButton, colsButton])
        bookmarks.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bookmarks.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.placeholderString = "Folder path"
        pathField.target = self; pathField.action = #selector(goPath)
        pathField.setAccessibilityLabel(side == "local" ? "Mac folder path" : "Android folder path")
        pathField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let nav = horizontalStack([button("‹", "back"), button("↑", "up"), pathField, button("↻", "refresh")])
        filter.placeholderString = "Filter files"
        filter.delegate = self
        let edit = horizontalStack([filter, button("+ Folder", "mkdir"), button("Rename", "rename")])
        filter.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let commands = horizontalStack([button("Copy", "copy"), button("Paste", "paste"), button("Info", "properties"), flexibleSpace(), button("Delete…", "delete")])
        for (id, label, width) in [("name","Name",240.0),("size","Size",85),("modified","Modified",110)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = label; column.width = width; column.minWidth = id == "name" ? 100 : 60
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
        }
        for (id, label, width) in [("name","Name",240.0),("size","Size",85),("type","Type",95),("modified","Modified",110)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = label; column.width = width; column.minWidth = 55
            outline.addTableColumn(column)
            if id == "name" { outline.outlineTableColumn = column }
        }
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.rowHeight = 26
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.dataSource = self; outline.delegate = self
        outline.target = self; outline.doubleAction = #selector(openSelection)
        outline.activate = { [weak self] in self?.send("activate") }
        outline.keyAction = { [weak self] event in self?.keyAction(event) ?? false }
        outline.registerForDraggedTypes([internalFileType, .fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: true)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        updateSortIndicators()
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 26
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(openSelection)
        table.registerForDraggedTypes([internalFileType, .fileURL])
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        flow.itemSize = NSSize(width: 100, height: 90)
        flow.minimumInteritemSpacing = 6
        flow.minimumLineSpacing = 8
        flow.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        grid.collectionViewLayout = flow
        grid.isSelectable = true; grid.allowsMultipleSelection = true
        grid.dataSource = self; grid.delegate = self
        grid.register(NativeIconItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("icon"))
        grid.registerForDraggedTypes([internalFileType, .fileURL])
        grid.setDraggingSourceOperationMask(.copy, forLocal: true)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openSelection))
        doubleClick.numberOfClicksRequired = 2
        grid.addGestureRecognizer(doubleClick)
        for browser in [table as NSView, grid as NSView, outline as NSView] {
            let menu = NSMenu()
            menu.delegate = self
            browser.menu = menu
        }
        table.activate = { [weak self] in self?.send("activate") }
        grid.activate = { [weak self] in self?.send("activate") }
        table.keyAction = { [weak self] in self?.keyAction($0) ?? false }
        grid.keyAction = { [weak self] in self?.keyAction($0) ?? false }
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        footer.textColor = .secondaryLabelColor
        footer.font = .systemFont(ofSize: 11)
        let copy = button(side == "local" ? "Copy to Android →" : "← Copy to Mac", "transfer")
        copy.controlSize = .large
        footer.lineBreakMode = .byTruncatingTail
        usageBar.translatesAutoresizingMaskIntoConstraints = false
        usageBar.heightAnchor.constraint(equalToConstant: 28).isActive = true
        storageName.font = .systemFont(ofSize: 11)
        storageName.textColor = .secondaryLabelColor
        storageName.lineBreakMode = .byTruncatingTail
        storageName.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footer.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        usageBar.isHidden = true
        let footerRow = horizontalStack([footer, flexibleSpace(), storageName])
        let stack = NSStackView(views: [head, shortcuts, bookmarkRow, nav, edit, commands, status, scroll, footerRow, usageBar, copy])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 64)
        ])
        for row in [head, shortcuts, bookmarkRow, nav, edit, commands, status, scroll, footerRow, usageBar, copy] {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        status.stringValue = "Choose a folder."
        updateEnabled()
    }

    func updateActive(_ active: Bool) {
        layer?.borderColor = (active ? NSColor.controlAccentColor : NSColor.separatorColor).cgColor
    }
    func setStatus(_ message: String, loading: Bool = false) {
        self.loading = loading
        status.stringValue = message
        updateEnabled()
    }
    func setEntries(_ items: [Record], path: String, free: Any?, capacity: Record = [:], preserveSelection: Bool = false, parentInfo: Record? = nil, parentIdentity: [Any]? = nil) {
        let samePath = (self.path == path)
        let oldPaths = (preserveSelection && samePath) ? Set(selectedPaths) : []
        let oldScrollOrigin: NSPoint? = (preserveSelection && samePath) ? scroll.contentView.bounds.origin : nil
        let expanded: Set<String>? = (preserveSelection && samePath && viewMode == "details")
            ? Set((0..<outline.numberOfRows).compactMap { row -> String? in
                guard let node = outline.item(atRow: row) as? DetailNode, outline.isItemExpanded(node) else { return nil }
                return node.path
            })
            : nil
        self.path = path; self.parentInfo = parentInfo; self.parentIdentity = parentIdentity
        localCapacity = capacity; entries = items
        pathField.stringValue = path; ready = true; loading = false
        updateStorage()
        render(selectionPaths: oldPaths, expandedPaths: expanded, scrollOrigin: oldScrollOrigin, resetDetails: true)
    }
    func invalidate(_ message: String) {
        generation += 1; detailEpoch += 1; renderEpoch += 1; invalidateSelectionCache()
        parentInfo = nil; parentIdentity = nil
        detailRoots = []; pendingExpandedPaths = []; pendingSelectionPaths = []
        ready = false; loading = false; entries = []; visible = []
        if viewMode == "details" { outline.reloadData() }
        else if viewMode == "list" { table.reloadData() }
        else { grid.reloadData() }
        status.stringValue = message; footer.stringValue = ""; updateStorage(); selectionChanged?(self); updateEnabled()
    }

    private func filterAndSort(_ items: [Record]) -> [Record] {
        let search = filter.stringValue
        return items.filter {
            (showHidden || !$0.text("name").hasPrefix(".")) &&
            (search.isEmpty || $0.text("name").localizedCaseInsensitiveContains(search))
        }.sorted { a, b in
            if a.flag("directory") != b.flag("directory") { return a.flag("directory") }
            let order: ComparisonResult
            if sortMode == "size" || sortMode == "modified" {
                let key = sortMode == "size" ? "size" : "modified"
                let x = (a[key] as? NSNumber)?.doubleValue ?? -1, y = (b[key] as? NSNumber)?.doubleValue ?? -1
                order = x == y ? a.text("name").localizedStandardCompare(b.text("name")) : (x < y ? .orderedAscending : .orderedDescending)
            } else if sortMode == "type" {
                let x = (a.text("name") as NSString).pathExtension, y = (b.text("name") as NSString).pathExtension
                order = x == y ? a.text("name").localizedStandardCompare(b.text("name")) : x.localizedStandardCompare(y)
            } else { order = a.text("name").localizedStandardCompare(b.text("name")) }
            return descending ? order == .orderedDescending : order == .orderedAscending
        }
    }

    private func rebuildDetailNodes(from entries: [Record], parent: String, parentNode: DetailNode?, existing: [String: DetailNode]) -> [DetailNode] {
        let filtered = filterAndSort(entries)
        return filtered.map { entry in
            let fullPath = joinedPath(parent, entry.text("name"))
            if let prior = existing[fullPath] {
                prior.parent = parentNode
                if let raw = prior.rawChildren {
                    var childMap: [String: DetailNode] = [:]
                    for c in prior.children ?? [] { childMap[c.path] = c }
                    prior.children = rebuildDetailNodes(from: raw, parent: prior.path, parentNode: prior, existing: childMap)
                }
                return prior
            }
            return DetailNode(entry, parent: parent, parentNode: parentNode)
        }
    }

    func render(selection: Set<String>? = nil, expandedPaths: Set<String>? = nil) {
        let paths: Set<String>? = selection.map { Set($0.map { joinedPath(path, $0) }) }
        render(selectionPaths: paths, expandedPaths: expandedPaths, scrollOrigin: nil, resetDetails: false)
    }

    func render(selectionPaths: Set<String>? = nil, expandedPaths: Set<String>? = nil, scrollOrigin: NSPoint? = nil, resetDetails: Bool = false) {
        let keepPaths = selectionPaths ?? Set(selectedPaths)
        visible = filterAndSort(entries)
        renderEpoch += 1
        invalidateSelectionCache()
        updating = true
        if viewMode == "details" {
            let currentExpanded: Set<String> = expandedPaths ?? Set((0..<outline.numberOfRows).compactMap { row -> String? in
                guard let node = outline.item(atRow: row) as? DetailNode, outline.isItemExpanded(node) else { return nil }
                return node.path
            })
            if resetDetails || detailRoots.isEmpty {
                detailEpoch += 1
                detailRoots = visible.map { DetailNode($0, parent: path, parentNode: nil) }
                pendingExpandedPaths = currentExpanded
                pendingSelectionPaths = keepPaths
            } else {
                var existingMap: [String: DetailNode] = [:]
                for root in detailRoots { existingMap[root.path] = root }
                detailRoots = rebuildDetailNodes(from: entries, parent: path, parentNode: nil, existing: existingMap)
                pendingExpandedPaths = currentExpanded
                pendingSelectionPaths = keepPaths
            }
            outline.reloadData()
            // Re-expand matching roots (and any already-loaded nested nodes).
            func restoreExpansion(_ nodes: [DetailNode]) {
                for node in nodes where pendingExpandedPaths.contains(node.path) {
                    outline.expandItem(node)
                    if let loaded = node.children {
                        restoreExpansion(loaded)
                    }
                }
            }
            restoreExpansion(detailRoots)
            var rowIndexes = IndexSet()
            for row in 0..<outline.numberOfRows {
                if let node = outline.item(atRow: row) as? DetailNode, keepPaths.contains(node.path) {
                    rowIndexes.insert(row)
                }
            }
            outline.selectRowIndexes(rowIndexes, byExtendingSelection: false)
        } else if viewMode == "list" {
            if !detailRoots.isEmpty { detailEpoch += 1; detailRoots = [] }
            pendingExpandedPaths = []
            pendingSelectionPaths = []
            table.reloadData()
            let indexes = IndexSet(visible.indices.filter { keepPaths.contains(joinedPath(path, visible[$0].text("name"))) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        } else {
            if !detailRoots.isEmpty { detailEpoch += 1; detailRoots = [] }
            pendingExpandedPaths = []
            pendingSelectionPaths = []
            flow.invalidateLayout()
            grid.reloadData()
            let indexes = IndexSet(visible.indices.filter { keepPaths.contains(joinedPath(path, visible[$0].text("name"))) })
            grid.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
        }
        if let origin = scrollOrigin, let docView = scroll.documentView {
            let maxY = max(0, docView.bounds.height - scroll.contentView.bounds.height)
            let maxX = max(0, docView.bounds.width - scroll.contentView.bounds.width)
            let clamped = NSPoint(x: min(max(0, origin.x), maxX), y: min(max(0, origin.y), maxY))
            scroll.contentView.scroll(to: clamped)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        updating = false
        status.stringValue = loading ? "Loading…" : ready ? "\(visible.count) items" : status.stringValue
        updateEnabled()
        selectionChanged?(self)
    }
    func setSelectionSummary(_ text: String, exceedsSpace: Bool = false, tooltip: String? = nil) {
        footer.stringValue = text
        footer.textColor = exceedsSpace ? .systemRed : .secondaryLabelColor
        footer.toolTip = tooltip ?? text
    }
    private func updateStorage() {
        let prior = availableBytes
        availableBytes = nil
        usageBar.isHidden = true
        storageName.stringValue = ""
        defer { if prior != availableBytes { capacityChanged?() } }
        guard ready else { return }
        let volume: Record
        if side == "local" {
            volume = localCapacity
        } else {
            let matches = storageVolumes.compactMap { volume -> (Record, Int)? in
                guard volume.flag("accessible") else { return nil }
                let aliases = [volume.text("path"), volume.text("canonical")].filter { !$0.isEmpty }
                let match = aliases.filter { path == $0 || path.hasPrefix($0 + "/") }.map(\.count).max()
                return match.map { (volume, $0) }
            }
            volume = matches.max(by: { $0.1 < $1.1 })?.0 ?? [:]
        }
        guard let total = (volume["total"] as? NSNumber)?.doubleValue, total > 0,
              let used = (volume["used"] as? NSNumber)?.doubleValue,
              let available = volume["free"] as? NSNumber else { return }
        availableBytes = available.int64Value
        let fraction = min(1, max(0, used / total))
        let percent = Int((fraction * 100).rounded(.down))
        let description = "\(percent)% used · \(formatBytes(available)) free"
        storageName.stringValue = volume.text("name", side == "local" ? "Mac storage" : "Android storage")
        usageBar.fraction = fraction
        usageBar.label = description
        usageBar.toolTip = storageName.stringValue + " · " + formatBytes(volume["used"]) + " used of " + formatBytes(volume["total"]) + " · " + formatBytes(available) + " free"
        usageBar.isHidden = false
    }
    func applyPreferences(_ preferences: Record) {
        let requested = preferences.text("view", "details")
        viewMode = ["details", "list", "grid", "large"].contains(requested) ? requested : "details"
        sortMode = preferences.text("sort", "name")
        if !["name","size","type","modified"].contains(sortMode) { sortMode = "name" }
        descending = preferences.flag("desc")
        let listCols = preferences.record("listColumns")
        if let showSize = listCols["size"] as? Bool {
            table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("size"))?.isHidden = !showSize
        }
        if let showModified = listCols["modified"] as? Bool {
            table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("modified"))?.isHidden = !showModified
        }
        viewMenu.selectItem(at: ["details", "list", "grid", "large"].firstIndex(of: viewMode) ?? 0)
        sortMenu.selectItem(at: ["name", "size", "type", "modified"].firstIndex(of: sortMode) ?? 0)
        updateSortIndicators()
        updateView()
    }
    var preferences: Record {
        ["view":viewMode,"sort":sortMode,"desc":descending,
         "listColumns":["size":table.tableColumn(withIdentifier:NSUserInterfaceItemIdentifier("size"))?.isHidden != true,
                        "modified":table.tableColumn(withIdentifier:NSUserInterfaceItemIdentifier("modified"))?.isHidden != true]]
    }
    func setBookmarks(_ paths: [String]) {
        bookmarks.removeAllItems(); bookmarks.addItem(withTitle: "Bookmarks")
        for path in paths { bookmarks.addItem(withTitle: path); bookmarks.lastItem?.representedObject = path }
        actions["bookmark"]?.title = paths.contains(path) ? "★" : "☆"
    }
    func setVolumes(_ items: [Record]) {
        storageVolumes = items
        volumes.removeAllItems(); volumes.addItem(withTitle: "Storage volumes")
        for item in items {
            volumes.addItem(withTitle: item.text("name") + (item["free"] is NSNumber ? " · " + formatBytes(item["free"]) + " free" : ""))
            volumes.lastItem?.representedObject = item.text("path")
            volumes.lastItem?.isEnabled = item.flag("accessible")
        }
        volumes.isEnabled = ready || !items.isEmpty
        updateStorage()
    }
    func updateEnabled() {
        let usable = ready && !loading
        let snap = selectionSnapshot
        let hasSel = !snap.entries.isEmpty
        let singleSel = snap.entries.count == 1
        for key in ["mkdir","rename","copy","paste","properties","delete","bookmark","transfer","reveal"] {
            actions[key]?.isEnabled = usable && (!(["rename","properties"].contains(key)) || singleSel) &&
                (!(["copy","delete","transfer"].contains(key)) || hasSel)
        }
        pathField.isEnabled = available && !loading
        actions["up"]?.isEnabled = usable && path != "/"
        actions["back"]?.isEnabled = usable && !history.isEmpty
        actions["refresh"]?.isEnabled = !loading
        if snap.nestedSelection { for key in ["rename","delete","properties"] { actions[key]?.isEnabled = false } }
        outline.isEnabled = usable
        table.isEnabled = usable
        grid.isSelectable = usable
    }
    func setMutationEnabled(_ enabled: Bool) {
        for key in ["rename","mkdir","delete"] { if !enabled { actions[key]?.isEnabled = false } }
    }
    func selectAllFiles() {
        invalidateSelectionCache()
        if viewMode == "details" { outline.selectAll(nil) }
        else if viewMode == "list" { table.selectAll(nil) }
        else { grid.selectionIndexPaths = Set(visible.indices.map{IndexPath(item:$0,section:0)}) }
        selectionChanged?(self); updateEnabled()
    }
    private func updateView() {
        let oldPaths = Set(selectedPaths)
        if viewMode == "details" {
            scroll.documentView = outline
            scroll.hasHorizontalScroller = true
        } else if viewMode == "list" {
            scroll.documentView = table
            scroll.hasHorizontalScroller = true
        } else {
            flow.itemSize = viewMode == "large" ? NSSize(width: 132, height: 122) : NSSize(width: 100, height: 90)
            scroll.documentView = grid
            scroll.hasHorizontalScroller = false
            if scroll.contentView.bounds.width > 0 {
                grid.setFrameSize(NSSize(width: scroll.contentView.bounds.width, height: max(grid.frame.height, scroll.contentView.bounds.height)))
            }
        }
        viewMenu.selectItem(at: ["details", "list", "grid", "large"].firstIndex(of: viewMode) ?? 0)
        sortMenu.selectItem(at: ["name", "size", "type", "modified"].firstIndex(of: sortMode) ?? 0)
        actions["sortOrder"]?.title = descending ? "↓" : "↑"
        actions["columns"]?.isHidden = (viewMode != "list")
        updateSortIndicators()
        render(selectionPaths: oldPaths, expandedPaths: nil, scrollOrigin: nil, resetDetails: viewMode == "details")
    }
    @objc private func changeView() {
        viewMode = ["details", "list", "grid", "large"][max(0, viewMenu.indexOfSelectedItem)]
        updateView(); send("preferences")
    }
    @objc private func changeSort() {
        sortMode = ["name", "size", "type", "modified"][max(0, sortMenu.indexOfSelectedItem)]
        updateSortIndicators(); render(); send("preferences")
    }
    @objc private func selectBookmark() { if let path = bookmarks.selectedItem?.representedObject as? String { send("navigate",path) } }
    @objc private func selectVolume() { if let path = volumes.selectedItem?.representedObject as? String { send("navigate",path) } }
    @objc private func goPath() { send("navigate",pathField.stringValue) }
    @objc private func buttonAction(_ sender: NSButton) {
        let key = sender.identifier?.rawValue ?? ""
        if key == "sortOrder" { descending.toggle(); actions[key]?.title=descending ? "↓" : "↑"; updateSortIndicators(); render(); send("preferences"); return }
        if key == "columns" {
            let menu = NSMenu()
            for (key,label) in [("size","Size"),("modified","Modified")] {
                let item = NSMenuItem(title:label,action:#selector(toggleColumn(_:)),keyEquivalent:"")
                item.target=self;item.representedObject=key
                item.state=table.tableColumn(withIdentifier:NSUserInterfaceItemIdentifier(key))?.isHidden == true ? .off : .on
                menu.addItem(item)
            }
            menu.popUp(positioning:nil,at:NSPoint(x:0,y:sender.bounds.height),in:sender)
            return
        }
        send(key)
    }
    @objc private func toggleColumn(_ item: NSMenuItem) {
        if let key=item.representedObject as? String, let column=table.tableColumn(withIdentifier:NSUserInterfaceItemIdentifier(key)) {
            column.isHidden.toggle();send("preferences")
        }
    }
    private func send(_ key: String,_ value: String?=nil) { action?(key,self,value) }
    @objc private func openSelection() {
        guard let entry=selected.first,selected.count==1 else{return}
        if entry.flag("directory"){send("navigate",entry.text("detailPath",joinedPath(path,entry.text("name"))))}else{send("preview")}
    }
    private func keyAction(_ event:NSEvent)->Bool {
        if event.modifierFlags.contains(.command) { return false }
        switch event.keyCode {
        case 49:send("preview")
        case 51,117:send("delete")
        case 120:send("rename")
        case 36: if event.modifierFlags.contains(.option){send("properties")}else{openSelection()}
        default:return false
        }
        return true
    }
    func controlTextDidChange(_ obj: Notification) { if obj.object as? NSSearchField === filter { render(selection:[]) } }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let node = item as? DetailNode { return node.children?.count ?? 0 }
        return detailRoots.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? DetailNode { return node.children![index] }
        return detailRoots[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? DetailNode)?.expandable == true
    }
    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? DetailNode else { return false }
        if node.children != nil { return true }
        guard !node.loading, let loadChildren = loadChildren else { return false }
        node.loading = true
        let epoch = detailEpoch
        loadChildren(node.path) { [weak self, weak node] result in
            guard let self = self, let node = node, self.detailEpoch == epoch, self.ready else { return }
            node.loading = false
            if let error = result["error"] as? String { self.setStatus(error); return }
            node.rawChildren = result.records("entries")
            node.children = self.filterAndSort(node.rawChildren ?? []).map { DetailNode($0, parent: node.path, parentNode: node) }
            self.renderEpoch += 1
            self.invalidateSelectionCache()
            self.outline.reloadItem(node, reloadChildren: true)
            self.outline.expandItem(node)
            // Restore any nested expansions and full-path selections captured across refresh (REM-30).
            if let loaded = node.children, !self.pendingExpandedPaths.isEmpty {
                for child in loaded where self.pendingExpandedPaths.contains(child.path) {
                    self.outline.expandItem(child)
                }
            }
            if !self.pendingSelectionPaths.isEmpty {
                var selectedRows = self.outline.selectedRowIndexes
                var added = false
                for row in 0..<self.outline.numberOfRows {
                    if let itemNode = self.outline.item(atRow: row) as? DetailNode,
                       self.pendingSelectionPaths.contains(itemNode.path) {
                        if !selectedRows.contains(row) {
                            selectedRows.insert(row)
                            added = true
                        }
                    }
                }
                if added {
                    self.updating = true
                    self.outline.selectRowIndexes(selectedRows, byExtendingSelection: false)
                    self.updating = false
                    self.selectionChanged?(self)
                    self.updateEnabled()
                }
            }
        }
        return false
    }
    func outlineView(_ outlineView:NSOutlineView, viewFor tableColumn:NSTableColumn?, item:Any)->NSView? {
        guard let node = item as? DetailNode else { return nil }
        let entry = node.entry
        let key = tableColumn?.identifier.rawValue ?? "name"
        let value: String
        switch key {
        case "size": value = entry.flag("directory") ? "—" : formatBytes(entry["size"])
        case "modified": value = formatDate(entry["modified"])
        case "type": value = entry.flag("directory") ? "Folder" : (entry.text("name") as NSString).pathExtension.uppercased()
        default: value = entry.text("name") + (node.loading ? " · Loading…" : "")
        }
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }
    func outlineViewSelectionDidChange(_ notification:Notification) {
        if !updating { invalidateSelectionCache(); selectionChanged?(self); updateEnabled() }
    }
    func outlineView(_ outlineView: NSOutlineView, didClick tableColumn: NSTableColumn) {
        let key = tableColumn.identifier.rawValue
        guard ["name","size","type","modified"].contains(key) else { return }
        if sortMode == key { descending.toggle() }
        else { sortMode = key; descending = false }
        updateSortIndicators()
        render()
        send("preferences")
    }
    private func updateSortIndicators() {
        let image = NSImage(named: descending ? "NSDescendingSortIndicator" : "NSAscendingSortIndicator")
        for col in outline.tableColumns {
            outline.setIndicatorImage(col.identifier.rawValue == sortMode ? image : nil, in: col)
        }
        for col in table.tableColumns {
            table.setIndicatorImage(col.identifier.rawValue == sortMode ? image : nil, in: col)
        }
    }
    func numberOfRows(in tableView:NSTableView)->Int { visible.count }
    func tableView(_ tableView:NSTableView,viewFor tableColumn:NSTableColumn?,row:Int)->NSView? {
        let entry=visible[row],key=tableColumn?.identifier.rawValue ?? "name"
        if key=="name" {
            let icon=NSImageView(image:NSImage(systemSymbolName:entry.flag("directory") ? "folder.fill":"doc",accessibilityDescription:nil) ?? NSImage())
            icon.contentTintColor=entry.flag("directory") ? .controlAccentColor:.secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant:18).isActive=true
            let name=NSTextField(labelWithString:entry.text("name"));name.lineBreakMode = .byTruncatingMiddle
            return horizontalStack([icon,name])
        }
        let label=NSTextField(labelWithString:key=="size" ? (entry.flag("directory") ? "—":formatBytes(entry["size"])):formatDate(entry["modified"]))
        label.textColor = .secondaryLabelColor
        return label
    }
    func tableViewSelectionDidChange(_ notification:Notification){ if !updating { invalidateSelectionCache(); selectionChanged?(self);updateEnabled() } }
    func tableView(_ tableView:NSTableView,didClick tableColumn:NSTableColumn) {
        let sort=tableColumn.identifier.rawValue
        if sortMode==sort{descending.toggle()}else{sortMode=sort;descending=false}
        sortMenu.selectItem(at:["name","size","type","modified"].firstIndex(of:sortMode) ?? 0)
        actions["sortOrder"]?.title = descending ? "↓" : "↑"
        updateSortIndicators()
        render();send("preferences")
    }
    func collectionView(_ collectionView:NSCollectionView,numberOfItemsInSection section:Int)->Int{visible.count}
    func collectionView(_ collectionView:NSCollectionView,itemForRepresentedObjectAt indexPath:IndexPath)->NSCollectionViewItem{
        let item=collectionView.makeItem(withIdentifier:NSUserInterfaceItemIdentifier("icon"),for:indexPath) as! NativeIconItem
        item.configure(visible[indexPath.item],large:viewMode=="large");return item
    }
    func collectionView(_ collectionView:NSCollectionView,didSelectItemsAt indexPaths:Set<IndexPath>){if !updating{invalidateSelectionCache();selectionChanged?(self);updateEnabled()}}
    func collectionView(_ collectionView:NSCollectionView,didDeselectItemsAt indexPaths:Set<IndexPath>){if !updating{invalidateSelectionCache();selectionChanged?(self);updateEnabled()}}
    func menuNeedsUpdate(_ menu:NSMenu) {
        menu.removeAllItems()
        for (label,key) in [("Open","open"),("Quick Look","preview"),("Copy","copy"),("Copy to Finder Clipboard","export"),("Paste","paste"),("New Folder","mkdir"),("Rename","rename"),("Properties","properties"),("Delete Permanently…","delete"),("Refresh","refresh"),("Toggle Bookmark","bookmark")] {
            if key=="export" && side=="local"{continue}
            let item=NSMenuItem(title:label,action:#selector(contextAction(_:)),keyEquivalent:"")
            item.target=self;item.representedObject=key
            if ["open","preview","copy","export","rename","properties","delete"].contains(key){item.isEnabled = !selected.isEmpty && (!nestedSelection || ["open","copy"].contains(key))}
            menu.addItem(item)
        }
    }
    @objc private func contextAction(_ item:NSMenuItem){if let key=item.representedObject as? String{if key=="open"{openSelection()}else{send(key)}}}

    private func writer(_ index:Int)->NSPasteboardWriting? {
        guard visible.indices.contains(index) else { return nil }
        let name = visible[index].text("name")
        let fullPath = joinedPath(path, name)
        guard let base = dragRecord?(self, name) else { return nil }
        let record = NativeEngine.DragDropPolicy.makeInternalDragRecord(
            sourceSide: side,
            fullPath: fullPath,
            serial: base.text("serial"),
            transportID: base.text("transport_id")
        )
        guard let data = try? JSONSerialization.data(withJSONObject: record) else { return nil }
        let item = NSPasteboardItem()
        item.setData(data, forType: internalFileType)
        if side == "local" {
            item.setString(URL(fileURLWithPath: fullPath).absoluteString, forType: .fileURL)
        }
        return item
    }
    private func destination(_ row:Int)->String{
        guard visible.indices.contains(row),visible[row].flag("directory"),!visible[row].flag("link") else{return path}
        return joinedPath(path,visible[row].text("name"))
    }
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? DetailNode else { return nil }
        let name = node.entry.text("name")
        guard let base = dragRecord?(self, name) else { return nil }
        let record = NativeEngine.DragDropPolicy.makeInternalDragRecord(
            sourceSide: side,
            fullPath: node.path,
            serial: base.text("serial"),
            transportID: base.text("transport_id")
        )
        guard let data = try? JSONSerialization.data(withJSONObject: record) else { return nil }
        let pbItem = NSPasteboardItem()
        pbItem.setData(data, forType: internalFileType)
        if side == "local" {
            pbItem.setString(URL(fileURLWithPath: node.path).absoluteString, forType: .fileURL)
        }
        return pbItem
    }
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard ready else { return [] }
        if let node = item as? DetailNode, node.entry.flag("directory"), !node.entry.flag("link") {
            outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        } else {
            outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        }
        return .copy
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        let dest: String
        if let node = item as? DetailNode, node.entry.flag("directory"), !node.entry.flag("link") {
            dest = node.path
        } else {
            dest = path
        }
        return drop?(info.draggingPasteboard, self, dest) ?? false
    }
    func tableView(_ tableView:NSTableView,pasteboardWriterForRow row:Int)->NSPasteboardWriting?{writer(row)}
    func tableView(_ tableView:NSTableView,validateDrop info:NSDraggingInfo,proposedRow row:Int,proposedDropOperation operation:NSTableView.DropOperation)->NSDragOperation{
        guard ready else{return []}
        tableView.setDropRow(row,dropOperation:.on)
        return .copy
    }
    func tableView(_ tableView:NSTableView,acceptDrop info:NSDraggingInfo,row:Int,dropOperation operation:NSTableView.DropOperation)->Bool{
        drop?(info.draggingPasteboard,self,destination(row)) ?? false
    }
    func collectionView(_ collectionView:NSCollectionView,pasteboardWriterForItemAt indexPath:IndexPath)->NSPasteboardWriting?{writer(indexPath.item)}
    func collectionView(_ collectionView:NSCollectionView,validateDrop info:NSDraggingInfo,proposedIndexPath proposedDropIndexPath:AutoreleasingUnsafeMutablePointer<NSIndexPath>,dropOperation proposedDropOperation:UnsafeMutablePointer<NSCollectionView.DropOperation>)->NSDragOperation{
        guard ready else{return []}
        proposedDropOperation.pointee = .on
        return .copy
    }
    func collectionView(_ collectionView:NSCollectionView,acceptDrop info:NSDraggingInfo,indexPath:IndexPath,dropOperation:NSCollectionView.DropOperation)->Bool{
        drop?(info.draggingPasteboard,self,destination(indexPath.item)) ?? false
    }
    static func internalRecords(_ pasteboard:NSPasteboard)->[Record] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            guard let data=item.data(forType:internalFileType) else{return nil}
            return try? JSONSerialization.jsonObject(with:data) as? Record
        }
    }
}
