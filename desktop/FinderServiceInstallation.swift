import Cocoa
import Darwin

struct FinderServiceInstallation {
    static let identifier = "com.droidbridge.desktop.finder-services"
    static let currentVersion = 2
    let directory: URL
    let archive: URL
    private let files = FileManager.default

    var destination: URL { directory.appendingPathComponent("DroidBridge.service", isDirectory: true) }
    var exists: Bool {
        (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey])) != nil
    }
    var installed: Bool { isOwnedService(destination) }

    var installedVersion: Int? {
        guard installed else { return nil }
        return version(of: destination)
    }

    private func version(of bundle: URL) -> Int? {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = info["CFBundleVersion"] as? String else { return nil }
        return Int(value)
    }

    private func isOwnedService(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true,
              Bundle(url: url)?.bundleIdentifier == Self.identifier else { return false }
        return (try? run("/usr/bin/codesign", ["--verify", "--deep", "--strict", url.path])) != nil
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "DroidBridgeFinderServices", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Could not verify or unpack Finder Services."])
        }
    }

    private func withStagedBundle(_ operation: (URL) throws -> Void) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let stage = directory.appendingPathComponent(".droidbridge-install-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, stage.path])
        let bundle = stage.appendingPathComponent("DroidBridge.service", isDirectory: true)
        guard isOwnedService(bundle) else { throw CocoaError(.fileReadCorruptFile) }
        try operation(bundle)
    }

    func install(updateSystem: Bool = true) throws {
        guard !exists else { throw CocoaError(.fileWriteFileExists) }
        try withStagedBundle { bundle in
            try files.moveItem(at: bundle, to: destination)
        }
        if updateSystem { NSUpdateDynamicServices() }
    }

    /// Upgrade only a verified, already opted-in installation. An atomic
    /// same-volume exchange preserves the previous helper on failure.
    @discardableResult
    func upgradeIfNeeded(updateSystem: Bool = true) throws -> Bool {
        guard let oldVersion = installedVersion, oldVersion < Self.currentVersion else { return false }
        try withStagedBundle { bundle in
            guard version(of: bundle) == Self.currentVersion, installedVersion == oldVersion else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let result = bundle.withUnsafeFileSystemRepresentation { source in
                destination.withUnsafeFileSystemRepresentation { target in
                    guard let source = source, let target = target else { return Int32(-1) }
                    return renamex_np(source, target, UInt32(RENAME_SWAP))
                }
            }
            if result != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        if updateSystem { NSUpdateDynamicServices() }
        return true
    }

    func remove(updateSystem: Bool = true) throws {
        guard installed else { throw CocoaError(.fileReadCorruptFile) }
        try files.removeItem(at: destination)
        if updateSystem { NSUpdateDynamicServices() }
    }
}
