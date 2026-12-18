import Foundation

public struct QiVersion: Comparable, Sendable {
    private let core: [Int]
    private let prerelease: [String]
    public var isPrerelease: Bool { !prerelease.isEmpty }

    public init?(_ value: String) {
        var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") { value.removeFirst() }
        let withoutBuild = value.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !numbers.isEmpty, numbers.count <= 3,
              numbers.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) && Int($0) != nil }) else { return nil }
        core = numbers.map { Int($0)! } + Array(repeating: 0, count: 3 - numbers.count)
        prerelease = parts.count > 1 ? parts[1].split(separator: ".", omittingEmptySubsequences: false).map(String.init) : []
        guard prerelease.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }) else { return nil }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.core == rhs.core && lhs.prerelease == rhs.prerelease
    }
    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
        if lhs.prerelease.isEmpty || rhs.prerelease.isEmpty {
            return !lhs.prerelease.isEmpty && rhs.prerelease.isEmpty
        }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            switch (Int(a), Int(b)) {
            case let (.some(x), .some(y)): return x < y
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

public enum QiReleaseChecker {
    public struct Release: Equatable, Sendable {
        public var version: String
        public var download: URL
        public var digest: String?
        public var size: Int64?
        public init(version: String, download: URL, digest: String? = nil, size: Int64? = nil) {
            self.version = version
            self.download = download
            self.digest = digest
            self.size = size
        }
    }
    public static let releases = URL(string: "https://api.github.com/repos/Arthur-Null/YiQi/releases?per_page=10")!

    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidate = QiVersion(candidate), let current = QiVersion(current) else { return false }
        return candidate > current
    }

    public static func select(data: Data, assetName: String, current: String, includeBeta: Bool) throws -> Release? {
        struct Asset: Decodable { let name: String; let browser_download_url: URL; let digest: String?; let size: Int64? }
        struct Entry: Decodable { let tag_name: String; let draft: Bool; let prerelease: Bool; let assets: [Asset] }
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var selected: Release?
        for entry in entries where !entry.draft {
            guard let version = QiVersion(entry.tag_name),
                  includeBeta || (!entry.prerelease && !version.isPrerelease),
                  let asset = entry.assets.first(where: { $0.name == assetName }),
                  isNewer(entry.tag_name, than: current) else { continue }
            let tag = entry.tag_name.hasPrefix("v") ? String(entry.tag_name.dropFirst()) : entry.tag_name
            if selected == nil || isNewer(tag, than: selected!.version) {
                selected = Release(version: tag, download: asset.browser_download_url,
                                   digest: asset.digest, size: asset.size)
            }
        }
        return selected
    }

    public static func check(assetName: String, current: String, includeBeta: Bool,
                             session: URLSession = .shared, _ done: @escaping (Release?, Bool) -> Void) {
        var request = URLRequest(url: releases)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        session.dataTask(with: request) { data, response, error in
            let result = Result { () throws -> Release? in
                guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200, let data else {
                    throw CocoaError(.fileReadUnknown)
                }
                return try select(data: data, assetName: assetName, current: current, includeBeta: includeBeta)
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let release): done(release, true)
                case .failure: done(nil, false)
                }
            }
        }.resume()
    }
}
