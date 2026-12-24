import CoreText
import CryptoKit
import Foundation

// F21：本机字形探测（方案 C 端侧兜底）。
// 逐字用与候选框一致的中文系统 UI 字体排版，实际排版字体落到 LastResort 或字形号为 0 即判本机缺字，
// 写出 <user_data_dir>/qi_local/qi_missing_glyphs.{txt,ver}，由 qi_glyph_filter.lua 在分页前滤掉会显示成方框的候选。
// 先扫主清单（约 421 字）写 stage=primary，再分批扫补充清单（约 2 万字）升级为 stage=full。
// iOS 内存红线：键盘扩展只扫主清单（几毫秒、几乎零内存增量）；补充清单只在主 App 进程里扫。
enum GlyphProbe {
    private static let queue = DispatchQueue(label: "im.yiqi.glyph-probe", qos: .utility)
    private static let lock = NSLock()
    private static var scheduled = false
    private static let batchSize = 512

    static var isExtension: Bool { Bundle.main.bundlePath.hasSuffix(".appex") }

    /// 键盘扩展启动引擎后、主 App 回到前台时调用；已在扫或缓存命中时几乎零开销。
    static func startForCurrentProcess() {
        guard let shared = QiStore.sharedSupportDir else { return }
        let user = QiStore.rimeUserDir
        let includeAux = !isExtension
        lock.lock()
        defer { lock.unlock() }
        guard !scheduled else { return }
        scheduled = true
        queue.async {
            run(shared: shared, user: user, includeAux: includeAux)
            lock.lock()
            scheduled = false
            lock.unlock()
        }
    }

    // MARK: - 流程

    static func run(shared: URL, user: URL, includeAux: Bool) {
        guard let primary = Manifest.load(shared.appendingPathComponent("qi_probe_chars.txt")) else { return }
        let aux = includeAux ? Manifest.load(shared.appendingPathComponent("qi_probe_chars_aux.txt")) : nil
        let local = user.appendingPathComponent("qi_local", isDirectory: true)
        let os = osVersion
        let fullManifest = aux.map { primary.sha + "+" + $0.sha }
        let current = Header.read(local)

        if let fullManifest {
            if current?.matches(stage: "full", manifest: fullManifest, os: os) == true { return }
        } else if current?.covers(primary: primary.sha, os: os) == true {
            return
        }

        let font = probeFont()
        let primaryMissing = missing(in: primary.chars, font: font)
        if current?.covers(primary: primary.sha, os: os) != true {
            commit(local, stage: "primary", manifest: primary.sha, os: os, missing: primaryMissing)
        }
        guard let aux, let fullManifest else { return }
        var seen = Set(primaryMissing)
        var all = primaryMissing
        for ch in missing(in: aux.chars, font: font) where seen.insert(ch).inserted { all.append(ch) }
        commit(local, stage: "full", manifest: fullManifest, os: os, missing: all)
    }

    // MARK: - 字形检测

    /// 与候选框一致：系统中文 UI 字体，排版时由 CoreText 级联回退到本机已装的任一字体。
    static func probeFont() -> CTFont {
        CTFontCreateUIFontForLanguage(.system, 16, "zh-Hans" as CFString)
            ?? CTFontCreateWithName("PingFangSC-Regular" as CFString, 16, nil)
    }

    static func missing(in chars: [String], font: CTFont) -> [String] {
        var out: [String] = []
        var i = 0
        while i < chars.count {
            let end = min(i + batchSize, chars.count)
            autoreleasepool {
                for ch in chars[i..<end] where !hasGlyph(ch, font: font) { out.append(ch) }
            }
            i = end
        }
        return out
    }

    /// 缺字时 CoreText 会回退到 LastResort 并返回非零字形（画出方框），所以两项都要查。
    static func hasGlyph(_ ch: String, font: CTFont) -> Bool {
        let attrs = [kCTFontAttributeName: font] as CFDictionary
        guard let str = CFAttributedStringCreate(nil, ch as CFString, attrs) else { return false }
        let line = CTLineCreateWithAttributedString(str)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun], !runs.isEmpty else { return false }
        for run in runs {
            let runAttrs = CTRunGetAttributes(run) as NSDictionary
            guard let value = runAttrs[kCTFontAttributeName as String],
                  CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return false }
            let runFont = value as! CTFont
            if (CTFontCopyPostScriptName(runFont) as String).contains("LastResort") { return false }
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { return false }
            var glyphs = [CGGlyph](repeating: 0, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            if glyphs.contains(0) { return false }
        }
        return true
    }

    // MARK: - 系统版本

    /// 系统版本 + 构建号：系统更新可能增删字体，变了就重扫。不含空格，作为头行字段。
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var size = 0
        var build = ""
        if sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 {
            var buf = [UInt8](repeating: 0, count: size)
            if sysctlbyname("kern.osversion", &buf, &size, nil, 0) == 0 {
                build = String(decoding: buf.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        let safe = String(build.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
        return "ios\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" + (safe.isEmpty ? "" : "-" + safe)
    }

    // MARK: - 清单

    struct Manifest {
        var sha: String
        var chars: [String]

        /// 第 1 行 `# sha256:<hex>`，其后每行一个字；缺失或读不出时返回 nil（安全跳过）。
        static func load(_ url: URL) -> Manifest? {
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
                $0.hasSuffix("\r") ? String($0.dropLast()) : String($0)
            }
            var sha = ""
            if let first = lines.first, first.hasPrefix("# sha256:") {
                sha = first.dropFirst("# sha256:".count).trimmingCharacters(in: .whitespaces).lowercased()
                lines.removeFirst()
            }
            if sha.count != 64 || !sha.allSatisfy({ $0.isHexDigit }) {
                sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            // 与 qi_glyph_filter.lua 一致：每行恰好一个码位才参与探测
            let chars = lines.filter { $0.unicodeScalars.count == 1 }
            return Manifest(sha: sha, chars: chars)
        }
    }

    // MARK: - 缓存头行

    struct Header {
        var fields: [String: String]

        static func parse(_ line: String) -> Header? {
            let parts = line.split(separator: " ")
            guard parts.count >= 3, parts[0] == "#", parts[1] == "v1" else { return nil }
            var f: [String: String] = [:]
            for p in parts.dropFirst(2) {
                guard let eq = p.firstIndex(of: "=") else { continue }
                f[String(p[..<eq])] = String(p[p.index(after: eq)...])
            }
            return Header(fields: f)
        }

        static func read(_ local: URL) -> Header? {
            guard let s = try? String(contentsOf: local.appendingPathComponent("qi_missing_glyphs.ver"), encoding: .utf8),
                  let line = s.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first else { return nil }
            return parse(String(line))
        }

        func matches(stage: String, manifest: String, os: String) -> Bool {
            fields["stage"] == stage && fields["manifest"] == manifest && fields["os"] == os
        }

        /// 已有本机、本份主清单的结果（primary，或以它为前缀的 full）。
        func covers(primary: String, os: String) -> Bool {
            guard fields["os"] == os, let m = fields["manifest"] else { return false }
            switch fields["stage"] {
            case "primary": return m == primary
            case "full": return m.hasPrefix(primary + "+")
            default: return false
            }
        }
    }

    // MARK: - 写盘

    /// 先原子写 .txt 就位，再原子写 .ver；跨进程加锁，且绝不把同一份清单的 full 降级回 primary。
    static func commit(_ local: URL, stage: String, manifest: String, os: String, missing: [String]) {
        let fm = FileManager.default
        do { try fm.createDirectory(at: local, withIntermediateDirectories: true) } catch { return }
        let fd = open(local.appendingPathComponent(".qi_glyph_probe.lock").path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return }
        defer { flock(fd, LOCK_UN) }

        if let cur = Header.read(local) {
            if cur.matches(stage: stage, manifest: manifest, os: os) { return }
            if stage == "primary", cur.fields["stage"] == "full", cur.covers(primary: manifest, os: os) { return }
        }
        let gen = Int64(Date().timeIntervalSince1970 * 1000)
        let header = "# v1 manifest=\(manifest) os=\(os) stage=\(stage) gen=\(gen)"
        let body = missing.isEmpty ? "" : missing.joined(separator: "\n") + "\n"
        do {
            try Data((header + "\n" + body).utf8).write(to: local.appendingPathComponent("qi_missing_glyphs.txt"), options: .atomic)
            try Data((header + "\n").utf8).write(to: local.appendingPathComponent("qi_missing_glyphs.ver"), options: .atomic)
        } catch {
            return
        }
    }
}
