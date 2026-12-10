import Foundation

// Platform code controls pasteboard permissions, App Group selection and composition state.
public protocol QiClipboardAdapter: AnyObject {
    var changeCount: Int { get }
    func readText() -> String?
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void)
    func writeText(_ text: String)
}

public extension QiClipboardAdapter {
    func readTextAsync(_ completion: @escaping @Sendable (String?) -> Void) {
        completion(readText())
    }
}

public struct QiCachedText: Equatable, Sendable {
    public var text: String
    public var ts: Int64
    public var fromRemote: Bool
    public init(text: String, ts: Int64, fromRemote: Bool) {
        self.text = text; self.ts = ts; self.fromRemote = fromRemote
    }
}

public protocol QiSyncStorage: AnyObject {
    var directory: URL { get }
    var deviceID: String { get }
    var latestClip: QiCachedText? { get set }
    var lastChangeCount: Int? { get set }
}

public extension QiSyncStorage {
    var lastChangeCount: Int? {
        get { nil }
        set { }
    }
}

public protocol QiRimeSyncTrigger {
    // False means the IME is composing; retry after it becomes idle.
    func synchronize() -> Bool
}

public struct QiRimeSyncClosure: QiRimeSyncTrigger {
    private let action: () -> Bool
    public init(_ action: @escaping () -> Bool) { self.action = action }
    public func synchronize() -> Bool { action() }
}
