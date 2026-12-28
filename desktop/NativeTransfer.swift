import CryptoKit
import Foundation

/// Native Swift transfer primitives.
/// Uses Apple CryptoKit for streaming SHA-256 verification and standard `adb push`/`pull`
/// with transport pinning and bounded cancellation.
enum NativeTransfer {
    static func sha256Local(path: String, chunkSize: Int = 256 * 1024, shouldCancel: (() -> Bool)? = nil) throws -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw NativeEngineError.commandFailed("Could not open file for SHA-256: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            if shouldCancel?() == true { throw NativeEngineError.cancelled("Verification cancelled.") }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw NativeEngineError.commandFailed("Error reading file for SHA-256: \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            hasher.update(data: Data(bytes: buffer, count: n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Remote(serial: String, transportID: String? = nil, path: String, adbPath: String? = nil,
                             shouldCancel: (() -> Bool)? = nil, onProcess: ((Process) -> Void)? = nil, onProcessExited: (() -> Void)? = nil) throws -> String {
        let quoted = NativeEngine.shellQuote(path)
        let output = try NativeEngine.adbShell(
            serial: serial,
            transportID: transportID,
            command: "sha256sum < \(quoted) 2>/dev/null || toybox sha256sum < \(quoted)",
            adbPath: adbPath,
            timeout: 3600,
            shouldCancel: shouldCancel,
            onProcess: onProcess,
            onProcessExited: onProcessExited
        )
        let token = output.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard token.count == 64, token.allSatisfy(\.isHexDigit) else {
            throw NativeEngineError.commandFailed("Could not compute remote SHA-256 for \(path).")
        }
        return token.lowercased()
    }

    static func pushFile(localPath: String, remotePath: String, serial: String, transportID: String? = nil,
                         verify: Bool = false, adbPath: String? = nil, timeout: TimeInterval = 86400,
                         shouldCancel: (() -> Bool)? = nil, onProcess: ((Process) -> Void)? = nil, onProcessExited: (() -> Void)? = nil) throws {
        if shouldCancel?() == true { throw NativeEngineError.cancelled("Transfer cancelled.") }
        let ctx = try NativeEngine.pinADBContext(adbPath: adbPath)
        var args: [String] = []
        if let transportID = transportID, !transportID.isEmpty {
            args += ["-t", transportID]
        } else {
            args += ["-s", serial]
        }
        args += ["push", localPath, remotePath]
        let result = try NativeEngine.runProcess(
            executable: ctx.executablePath, arguments: args, timeout: timeout,
            environment: NativeEngine.pinnedADBEnvironment(for: ctx),
            shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited
        )
        guard result.status == 0 else {
            let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.localizedCaseInsensitiveContains("No space left on device") || msg.contains("ENOSPC") {
                throw NativeEngineError.spaceExhausted("Destination Android storage ran out of free space. Existing files were preserved.")
            }
            throw NativeEngineError.commandFailed(msg.isEmpty ? "ADB push failed (\(result.status))." : msg)
        }
        if verify {
            let expected = try sha256Local(path: localPath, shouldCancel: shouldCancel)
            let actual = try sha256Remote(serial: serial, transportID: transportID, path: remotePath, adbPath: ctx.executablePath,
                                          shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited)
            guard expected == actual else {
                throw NativeEngineError.commandFailed("SHA-256 mismatch after uploading \(remotePath).")
            }
        }
    }

    static func pullFile(remotePath: String, localPath: String, serial: String, transportID: String? = nil,
                         verify: Bool = false, adbPath: String? = nil, timeout: TimeInterval = 86400,
                         shouldCancel: (() -> Bool)? = nil, onProcess: ((Process) -> Void)? = nil, onProcessExited: (() -> Void)? = nil) throws {
        if shouldCancel?() == true { throw NativeEngineError.cancelled("Transfer cancelled.") }
        let ctx = try NativeEngine.pinADBContext(adbPath: adbPath)
        var args: [String] = []
        if let transportID = transportID, !transportID.isEmpty {
            args += ["-t", transportID]
        } else {
            args += ["-s", serial]
        }
        args += ["pull", remotePath, localPath]
        let result = try NativeEngine.runProcess(
            executable: ctx.executablePath, arguments: args, timeout: timeout,
            environment: NativeEngine.pinnedADBEnvironment(for: ctx),
            shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited
        )
        guard result.status == 0 else {
            let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if msg.localizedCaseInsensitiveContains("No space left on device") || msg.contains("ENOSPC") {
                throw NativeEngineError.spaceExhausted("Destination Mac volume ran out of free space. Existing files were preserved.")
            }
            throw NativeEngineError.commandFailed(msg.isEmpty ? "ADB pull failed (\(result.status))." : msg)
        }
        if verify {
            let expected = try sha256Remote(serial: serial, transportID: transportID, path: remotePath, adbPath: ctx.executablePath,
                                          shouldCancel: shouldCancel, onProcess: onProcess, onProcessExited: onProcessExited)
            let actual = try sha256Local(path: localPath, shouldCancel: shouldCancel)
            guard expected == actual else {
                throw NativeEngineError.commandFailed("SHA-256 mismatch after downloading \(localPath).")
            }
        }
    }

    static func copyLocalFile(source: String, destination: String, verify: Bool = false, maxBytes: Int64? = nil,
                              shouldCancel: (() -> Bool)? = nil, onProgress: ((Int64) -> Void)? = nil) throws {
        if shouldCancel?() == true { throw NativeEngineError.cancelled("Transfer cancelled.") }
        let srcFD = open(source, O_RDONLY | O_NOFOLLOW)
        guard srcFD >= 0 else {
            throw NativeEngineError.commandFailed("Could not open source file: \(String(cString: strerror(errno)))")
        }
        defer { close(srcFD) }
        var srcSt = stat()
        guard fstat(srcFD, &srcSt) == 0, (srcSt.st_mode & S_IFMT) == S_IFREG else {
            throw NativeEngineError.commandFailed("Source is not a regular file.")
        }

        let temp = destination + ".droidbridge-\(UUID().uuidString).part"
        let dstFD = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard dstFD >= 0 else {
            let err = errno
            if err == ENOSPC || err == EDQUOT {
                throw NativeEngineError.spaceExhausted("Destination volume ran out of free space. Existing files were preserved.")
            }
            throw NativeEngineError.commandFailed("Could not create exclusive staging file: \(String(cString: strerror(err)))")
        }
        var committed = false
        var closedDst = false
        defer {
            if !closedDst { _ = Darwin.close(dstFD) }
            if !committed { _ = unlink(temp) }
        }

        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var hasher = SHA256()
        var totalWritten: Int64 = 0
        while true {
            if shouldCancel?() == true {
                throw NativeEngineError.cancelled("Transfer cancelled.")
            }
            let n = Darwin.read(srcFD, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw NativeEngineError.commandFailed("Error reading source file: \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            if let limit = maxBytes, totalWritten + Int64(n) > limit {
                throw NativeEngineError.commandFailed("File exceeded maximum allowed preview size (\(limit) bytes) while copying.")
            }
            if verify {
                hasher.update(data: Data(bytes: buffer, count: n))
            }
            var written = 0
            while written < n {
                if shouldCancel?() == true {
                    throw NativeEngineError.cancelled("Transfer cancelled.")
                }
                let w = buffer.withUnsafeBytes { ptr in
                    Darwin.write(dstFD, ptr.baseAddress!.advanced(by: written), n - written)
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    if err == ENOSPC || err == EDQUOT {
                        throw NativeEngineError.spaceExhausted("Destination volume ran out of free space while copying. Existing files were preserved.")
                    }
                    throw NativeEngineError.commandFailed("Error writing staging file: \(String(cString: strerror(err)))")
                }
                written += w
            }
            totalWritten += Int64(n)
            try NativeFaultHooks.onLocalCopyChunk?(destination, totalWritten)
            onProgress?(totalWritten)
        }
        if fsync(dstFD) != 0 {
            let err = errno
            if err == ENOSPC || err == EDQUOT {
                throw NativeEngineError.spaceExhausted("Destination volume ran out of free space during flush. Existing files were preserved.")
            }
            throw NativeEngineError.persistenceFailed("Could not flush staged local copy: \(String(cString: strerror(err)))")
        }
        closedDst = true
        if Darwin.close(dstFD) != 0 {
            let err = errno
            if err == ENOSPC || err == EDQUOT {
                throw NativeEngineError.spaceExhausted("Destination volume ran out of free space during close. Existing files were preserved.")
            }
            throw NativeEngineError.persistenceFailed("Could not close staged local copy: \(String(cString: strerror(err)))")
        }

        if verify {
            let expected = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            let actual = try sha256Local(path: temp, shouldCancel: shouldCancel)
            guard expected == actual else {
                throw NativeEngineError.commandFailed("SHA-256 mismatch after copying \(destination).")
            }
        }
        // Exclusive publish: NEVER delete a pre-existing destination inside staging (REM-11).
        try NativeEngine.safeRename(side: "local", src: temp, dst: destination)
        committed = true
    }
}
