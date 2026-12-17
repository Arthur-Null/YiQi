import Foundation

private final class DropDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let expected: Int?
    let progress: QiAirDropClient.Progress?

    init(expected: Int? = nil, progress: QiAirDropClient.Progress? = nil) {
        self.expected = expected
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let expected, (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return }
        guard totalBytesExpectedToWrite == expected, totalBytesWritten <= expected else {
            downloadTask.cancel()
            return
        }
        let full = Int(totalBytesWritten) / (DropWire.chunk + 16)
        let partial = Int(totalBytesWritten) % (DropWire.chunk + 16)
        let size = expected - ((expected + DropWire.chunk + 15) / (DropWire.chunk + 16)) * 16
        progress?(min(size, full * DropWire.chunk + min(partial, DropWire.chunk)), size)
    }
}

final class DropHTTP: Sendable {
    private let base: URL
    private let token, deviceID: String
    private let session: URLSession

    init(key: QiKey, deviceID: String) throws {
        guard DropWire.device(deviceID), key.raw.count == 32 else { throw QiAirDropError.invalidDevice }
        guard var components = URLComponents(url: key.server, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, let host = components.host, !host.isEmpty
        else { throw QiAirDropError.insecureServer }
        switch components.scheme?.lowercased() {
        case "wss": components.scheme = "https"
        case "ws" where ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased()):
            components.scheme = "http"
        default: throw QiAirDropError.insecureServer
        }
        components.path = "/v1/"
        components.query = nil
        components.fragment = nil
        guard let base = components.url else { throw QiAirDropError.insecureServer }
        self.base = base
        self.deviceID = deviceID
        token = key.authToken
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: DropDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: base)!.absoluteURL)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(deviceID, forHTTPHeaderField: "X-YiQi-Device-ID")
        request.setValue("YiQi", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func call(_ method: String, _ path: String, body: Data? = nil, binary: Bool = false,
              status: [Int] = [200]) async throws -> Data {
        var req = request(method, path)
        if let body {
            guard body.count <= (binary ? 4194304 : 16384) else { throw QiAirDropError.tooLarge }
            req.httpBody = body
            req.setValue(binary ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw QiAirDropError.invalidData }
        guard status.contains(http.statusCode) else { throw QiAirDropError.http(http.statusCode) }
        guard http.statusCode == 204 ? data.isEmpty : http.mimeType == "application/json"
        else { throw QiAirDropError.invalidData }
        return data
    }

    func probe() async throws -> Bool {
        struct Capabilities: Decodable { let capabilities: [String] }
        do {
            let data = try await call("GET", "capabilities")
            return try DropJSON.decode(Capabilities.self, data).capabilities.contains("airdrop-v1")
        } catch QiAirDropError.http(let code) where code == 404 || code == 405 { return false }
    }

    func download(_ creation: DropCreation, progress: QiAirDropClient.Progress?) async throws -> URL {
        let req = request("GET", "transfers/\(creation.transferId)/content")
        let delegate = DropDelegate(expected: creation.ciphertextSize, progress: progress)
        let (url, response) = try await session.download(for: req, delegate: delegate)
        do {
            guard let http = response as? HTTPURLResponse else { throw QiAirDropError.invalidData }
            guard http.statusCode == 200 else { throw QiAirDropError.http(http.statusCode) }
            guard http.mimeType == "application/octet-stream", http.expectedContentLength == creation.ciphertextSize,
                  http.value(forHTTPHeaderField: "Content-Encoding") == nil else { throw QiAirDropError.invalidData }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
