import Foundation

// The production transport remains Foundation's WebSocket with unchanged wire frames.
protocol QiSocket: AnyObject, Sendable {
    var maximumMessageSize: Int { get set }
    var response: URLResponse? { get }
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
}

extension URLSessionWebSocketTask: QiSocket { }
