import Cocoa

private struct FinderRequest: Codable {
    let side: String
    let paths: [String]
}

private final class FinderServiceProvider: NSObject {
    private var idleTimer: Timer?

    func resetIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
            NSUnregisterServicesProvider("DroidBridgeFinderServices")
            exit(0)
        }
    }

    @objc(copyFinderFiles:userData:error:)
    func copyFinderFiles(_ pasteboard: NSPasteboard, userData: String,
                         error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        resetIdleTimer()
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        let paths = objects.compactMap { ($0 as? URL)?.path }
        let appIdentifier = "com.droidbridge.desktop"
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier)
            .compactMap(\.bundleURL)
        let installedApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appIdentifier)
        let candidates = runningApps + [installedApp].compactMap { $0 }
        let app = candidates.first { Bundle(url: $0)?.url(forResource: "FinderServices", withExtension: "zip") != nil }
        guard userData == "remote", !paths.isEmpty, paths.count <= 10_000,
              let app = app else {
            error.pointee = "Select Finder files and make sure DroidBridge is installed."
            return
        }
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DroidBridge/Finder Requests", isDirectory: true)
        let id = UUID().uuidString
        let requestFile = directory.appendingPathComponent(id + ".json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            let data = try JSONEncoder().encode(FinderRequest(side: userData, paths: paths))
            guard data.count <= 16 * 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: requestFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: requestFile.path)
            let url = URL(string: "droidbridge-finder-request://copy/" + id)!
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, failure in
                if let failure = failure {
                    try? FileManager.default.removeItem(at: requestFile)
                    NSLog("DroidBridge Finder request could not be delivered: %@", failure.localizedDescription)
                }
            }
        } catch let failure {
            try? FileManager.default.removeItem(at: requestFile)
            error.pointee = "Could not hand files to DroidBridge: \(failure.localizedDescription)" as NSString
        }
    }
}

private let provider = FinderServiceProvider()
NSRegisterServicesProvider(provider, "DroidBridgeFinderServices")
provider.resetIdleTimer()
RunLoop.main.run()
