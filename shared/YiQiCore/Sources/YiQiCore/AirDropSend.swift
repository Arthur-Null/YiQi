import Foundation
import CryptoKit

extension FileHandle {
    static func dropInput(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw QiAirDropError.invalidData }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = try handle.dropStat()
        return handle
    }

    func dropStat() throws -> stat {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG
        else { throw QiAirDropError.invalidData }
        guard info.st_size <= DropWire.maximum + 3200 else { throw QiAirDropError.tooLarge }
        return info
    }

    func exact(_ length: Int) throws -> Data {
        if length == 0 { return Data() }
        guard let bytes = try read(upToCount: length), bytes.count == length else { throw QiAirDropError.invalidData }
        return bytes
    }

    func requireEOF() throws {
        guard try read(upToCount: 1)?.isEmpty != false else { throw QiAirDropError.invalidData }
    }
}

extension QiAirDropClient {
    // Build the immutable encrypted snapshot and its digest in one bounded pass before reserving space.
    func prepare(_ fileURL: URL, to recipient: String, output: FileHandle) throws -> DropCreation {
        let input = try FileHandle.dropInput(fileURL)
        defer { try? input.close() }
        let before = try input.dropStat()
        let id = DropWire.random(16).dropHex
        let route = try DropWire.route(id, deviceID, recipient)
        let secret = DropWire.random(32), prefix = DropWire.random(8)
        let blocks = try DropBlocks(size: Int(before.st_size), route: route, key: secret, prefix: prefix)
        let layout = blocks.layout
        var hash = SHA256()
        for i in 0..<layout.count {
            try Task.checkCancellation()
            try autoreleasepool {
                let bytes = try input.exact(layout.length(i))
                hash.update(data: bytes)
                try output.write(contentsOf: blocks.seal(bytes, at: i))
            }
        }
        try input.requireEOF()
        let after = try input.dropStat()
        var current = stat()
        guard lstat(fileURL.path, &current) == 0, current.st_ino == before.st_ino, current.st_dev == before.st_dev,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw QiAirDropError.sourceChanged }
        let envelope = DropEnvelope(fileName: fileURL.lastPathComponent, mimeType: "application/octet-stream",
                                    plaintextSize: layout.size, sha256: hash.finalize().dropHex,
                                    chunkSize: DropWire.chunk, chunkCount: layout.count,
                                    noncePrefix: prefix.base64EncodedString(), fileKey: secret.base64EncodedString())
        try envelope.validate()
        let cipher = try DropWire.seal(JSONEncoder().encode(envelope), key: key.derive(DropWire.envelope),
                                       aad: DropWire.lengthPrefixed(DropWire.envelope) + route)
        return DropCreation(transferId: id, fromDeviceId: deviceID, toDeviceId: recipient,
                            plaintextSize: layout.size, chunkCount: layout.count,
                            ciphertextSize: layout.encryptedSize, envelopeCipher: cipher)
    }

    static func transient(_ error: Error) -> Bool {
        if case QiAirDropError.http(let code) = error { return code == 429 || (500...599).contains(code) }
        return error is URLError
    }

    @discardableResult
    public func sendFile(fileURL: URL, toDeviceID: String, progress: Progress? = nil) async throws -> QiAirDropTransfer {
        guard DropWire.device(toDeviceID), toDeviceID != deviceID else { throw QiAirDropError.invalidDevice }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fd = open(file.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let snapshot = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? snapshot.close() }
        // Only the open descriptor retains the file, even if the process is killed.
        try FileManager.default.removeItem(at: file)
        let creation = try prepare(fileURL, to: toDeviceID, output: snapshot)
        let devices = try await fetchDevices()
        guard devices.contains(where: { $0.id == toDeviceID && $0.profile != nil }),
              devices.contains(where: { $0.id == deviceID }) else { throw QiAirDropError.invalidDevice }
        let id = creation.transferId
        do {
            return try await upload(creation, snapshot: snapshot, progress: progress)
        } catch {
            if Task.isCancelled {
                await Task.detached { [self] in try? await cancelTransfer(id: id) }.value
                throw CancellationError()
            }
            throw error
        }
    }

    func upload(_ creation: DropCreation, snapshot: FileHandle, progress: Progress?) async throws -> QiAirDropTransfer {
        struct Cursor: Decodable { let nextChunk: Int }
        let layout = try DropLayout(creation.plaintextSize)
        let path = "transfers/" + creation.transferId
        let body = try JSONEncoder().encode(creation)
        var cursor: Int?
        var failures = 0
        var reconcile = false
        while true {
            try Task.checkCancellation()
            do {
                if reconcile {
                    let current = try await transferList().sent.first { $0.id == creation.transferId }
                    if let current {
                        if current.state == .received { return current }
                        guard current.creation == creation else { throw QiAirDropError.http(410) }
                        if current.state == .ready { return current }
                        cursor = current.nextChunk
                    } else if cursor != nil { throw QiAirDropError.http(404) }
                    reconcile = false
                }
                if cursor == nil {
                    let data = try await http.call("POST", "transfers", body: body, status: [200, 201])
                    let row = try DropJSON.decode(DropRow.self, data)
                    guard row.creation == creation else { throw QiAirDropError.invalidData }
                    cursor = row.nextChunk
                }
                guard let start = cursor else { throw QiAirDropError.invalidData }
                progress?(min(start * DropWire.chunk, layout.size), layout.size)
                if start == layout.count {
                    let data = try await http.call("POST", path + "/commit")
                    let row = try DropJSON.decode(DropRow.self, data)
                    guard row.creation == creation, row.state == .ready else { throw QiAirDropError.invalidData }
                    return try row.transfer(key: key, deviceID: deviceID, inbox: false)
                }
                let batch = layout.batch(at: start)
                try snapshot.seek(toOffset: UInt64(start * (DropWire.chunk + 16)))
                let data = try await http.call("PUT", path + "/chunks?startChunk=\(start)",
                                               body: snapshot.exact(batch.bytes), binary: true)
                guard try DropJSON.decode(Cursor.self, data).nextChunk == batch.end else { throw QiAirDropError.invalidData }
                cursor = batch.end
                failures = 0
            } catch {
                guard failures < 3, Self.transient(error) || (error as? QiAirDropError) == .http(409) else { throw error }
                failures += 1
                try await Task.sleep(nanoseconds: 250_000_000 << failures)
                reconcile = true
            }
        }
    }
}
