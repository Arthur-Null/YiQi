import Foundation
import CryptoKit

private struct DropSaved: Codable {
    let directory: URL
    let name, digest: String
    let inode: UInt64
    let published: Bool
}

extension QiAirDropClient {
    public static func sanitizeFileName(_ fileName: String, transferID: String = "") -> String {
        let leaf = fileName.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: ":*?\"<>|"))
        var result = ""
        for scalar in leaf.precomposedStringWithCanonicalMapping.unicodeScalars {
            let s = forbidden.contains(scalar) ? "_" : String(scalar)
            if result.utf8.count + s.utf8.count > 230 { break }
            result += s
        }
        while result.last == "." || result.last == " " { result.removeLast() }
        let base = result.components(separatedBy: ".")[0].trimmingCharacters(in: .whitespaces).uppercased()
        if base.isEmpty || base.range(of: #"^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$"#,
                                     options: .regularExpression) != nil {
            return DropWire.hex(transferID) ? "YiQi-" + transferID : "YiQi"
        }
        return result
    }

    private static func numbered(_ name: String, _ n: Int) -> String {
        if n == 0 { return name }
        let ext = (name as NSString).pathExtension
        let suffix = " (\(n))"
        if ext.isEmpty { return name + suffix }
        return (name as NSString).deletingPathExtension + suffix + "." + ext
    }

    /// A preview only. receiveTransfer uses an exclusive rename to resolve races.
    public static func uniqueDestinationURL(in directory: URL, fileName: String) -> URL {
        let name = sanitizeFileName(fileName)
        var n = 0, info = stat()
        while true {
            let url = directory.appendingPathComponent(numbered(name, n))
            if lstat(url.path, &info) != 0 { return url }
            n += 1
        }
    }

    static func decrypt(_ input: FileHandle, to output: FileHandle, envelope: DropEnvelope, route: Data) throws {
        try envelope.validate()
        let blocks = try DropBlocks(size: envelope.plaintextSize, route: route,
                                    key: DropWire.base64(envelope.fileKey), prefix: DropWire.base64(envelope.noncePrefix))
        var hash = SHA256()
        for i in 0..<blocks.layout.count {
            try Task.checkCancellation()
            try autoreleasepool {
                let block = try input.exact(blocks.layout.length(i) + 16)
                let plain = try blocks.open(block, at: i)
                hash.update(data: plain)
                try output.write(contentsOf: plain)
            }
        }
        try input.requireEOF()
        guard hash.finalize().dropHex == envelope.sha256 else { throw QiAirDropError.invalidData }
        try output.synchronize()
    }

    func acknowledgeSaved(_ transfer: QiAirDropTransfer) async throws -> Bool {
        let record = stateDirectory.appendingPathComponent(transfer.id + ".json")
        guard FileManager.default.fileExists(atPath: record.path), let creation = transfer.creation,
              let envelope = try? creation.envelope(key: key),
              let url = try saved(record, envelope: envelope, directory: nil) else { return false }
        receiving.insert(transfer.id)
        defer { receiving.remove(transfer.id) }
        do {
            _ = try await http.call("POST", "transfers/" + transfer.id + "/ack", status: [204])
            return true
        } catch {
            throw QiAirDropError.pendingAcknowledgement(url)
        }
    }

    private func saved(_ record: URL, envelope: DropEnvelope, directory: URL?) throws -> URL? {
        guard FileManager.default.fileExists(atPath: record.path) else { return nil }
        let saved = try JSONDecoder().decode(DropSaved.self, from: Data(contentsOf: record))
        guard saved.digest == envelope.sha256, saved.name != "..", !saved.name.contains("/")
        else { throw QiAirDropError.invalidData }
        // App container paths can change after an iOS update.
        guard let base = FileManager.default.fileExists(atPath: saved.directory.path) ? saved.directory : directory else { return nil }
        let url = base.appendingPathComponent(saved.name)
        let dir = try Self.openDirectory(base, create: false)
        defer { close(dir) }
        var info = stat()
        guard fstatat(dir, saved.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw QiAirDropError.invalidData
        }
        guard saved.published || info.st_ino == saved.inode else { return nil }
        let fd = openat(dir, saved.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw QiAirDropError.invalidData }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let layout = try DropLayout(envelope.plaintextSize)
        guard try file.dropStat().st_size == layout.size else { return nil }
        var digest = SHA256()
        for i in 0..<layout.count {
            try Task.checkCancellation()
            try autoreleasepool { digest.update(data: try file.exact(layout.length(i))) }
        }
        try file.requireEOF()
        return digest.finalize().dropHex == envelope.sha256 ? url : nil
    }

    // Reject symlinks even in intermediate components. Apple maps /var and /tmp into /private.
    private static func openDirectory(_ url: URL, create: Bool) throws -> Int32 {
        let path = url.path
        guard path.hasPrefix("/"), !url.pathComponents.contains("..") else { throw QiAirDropError.invalidData }
        let systemAlias = path.hasPrefix("/var/") || path.hasPrefix("/tmp/")
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let dir = open(systemAlias ? "/private" + path : path, flags)
        if dir >= 0 { return dir }
        guard errno == ENOENT, create, path != "/" else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let parent = try openDirectory(url.deletingLastPathComponent(), create: true)
        defer { close(parent) }
        let name = url.lastPathComponent
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST
        else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let child = openat(parent, name, flags)
        guard child >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return child
    }

    func publish(_ download: URL, directory: URL, creation: DropCreation,
                         envelope: DropEnvelope, record: URL) throws -> URL {
        let manager = FileManager.default
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try manager.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: permissions)
        let dir = try Self.openDirectory(directory, create: true)
        defer { close(dir) }
        let temp = ".yiqi-" + UUID().uuidString
        let fd = openat(dir, temp, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close(); unlinkat(dir, temp, 0) }
        let input = try FileHandle.dropInput(download)
        defer { try? input.close() }
        let route = try DropWire.route(creation.transferId, creation.fromDeviceId, creation.toDeviceId)
        try Self.decrypt(input, to: output, envelope: envelope, route: route)
        let inode = try output.dropStat().st_ino
        try output.close()
        let safe = Self.sanitizeFileName(envelope.fileName, transferID: creation.transferId)
        for n in 0...Int.max {
            try Task.checkCancellation()
            let name = Self.numbered(safe, n)
            func journal(_ published: Bool) throws {
                let saved = DropSaved(directory: directory, name: name, digest: envelope.sha256,
                                      inode: inode, published: published)
                try JSONEncoder().encode(saved).write(to: record, options: .atomic)
            }
            var info = stat()
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            try journal(false)
            if renameatx_np(dir, temp, dir, name, UInt32(RENAME_EXCL)) == 0 {
                guard fsync(dir) == 0 else { throw POSIXError(.EIO) }
                try journal(true)
                return directory.appendingPathComponent(name)
            }
            if errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw QiAirDropError.invalidData
    }

    /// Cancelling this task stops the local download. Reject explicitly with cancelTransfer.
    public func receiveTransfer(_ transfer: QiAirDropTransfer, toDirectory directory: URL,
                                progress: Progress? = nil) async throws -> URL {
        guard directory.isFileURL, transfer.toDeviceID == deviceID, transfer.state == .ready,
              let creation = transfer.creation else { throw QiAirDropError.invalidData }
        let envelope = try creation.envelope(key: key)
        let id = creation.transferId
        guard receiving.insert(id).inserted else { throw QiAirDropError.busy }
        defer { receiving.remove(id) }
        let record = stateDirectory.appendingPathComponent(id + ".json")
        let destination: URL
        var reconcile = false
        if let existing = try saved(record, envelope: envelope, directory: directory) {
            destination = existing
            reconcile = true
        } else {
            let download = try await http.download(creation, progress: progress)
            defer { try? FileManager.default.removeItem(at: download) }
            destination = try publish(download, directory: directory, creation: creation, envelope: envelope, record: record)
        }
        for attempt in 0...3 {
            do {
                if reconcile {
                    let row = try await transferList().inbox.first { $0.id == id }
                    if row?.state == .received { return destination }
                    guard row?.creation == creation else { throw QiAirDropError.http(409) }
                }
                _ = try await http.call("POST", "transfers/" + id + "/ack", status: [204])
                return destination
            } catch {
                guard attempt < 3, Self.transient(error), !Task.isCancelled else { break }
                try? await Task.sleep(nanoseconds: 500_000_000 << attempt)
                reconcile = true
            }
        }
        throw QiAirDropError.pendingAcknowledgement(destination)
    }
}
