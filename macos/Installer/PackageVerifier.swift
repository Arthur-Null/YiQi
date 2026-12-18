import Foundation
import CryptoKit
import YiQiCore

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// Linked into both the companion and the privileged helper. Each verifier reads
// the metadata and signature from its own copy of the archive.
enum PackageVerifier {
    static let team = "P2D24C8SS5"
    static let helper = "/Applications/YiQi.app/Contents/Helpers/YiQiUpdateHelper"
    static let maxSize: Int64 = 512 << 20
    static let environment = ["PATH": "/usr/bin:/usr/sbin:/bin:/sbin", "LC_ALL": "C", "LANG": "C"]
    static let installing = "im.yiqi.app.installing"

    static func run(_ tool: String, _ arguments: [String], failure: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError(failure) }
        return String(decoding: output, as: UTF8.self)
    }

    static func verifyHelper() throws {
        var applications = stat()
        guard lstat("/Applications", &applications) == 0, applications.st_uid == 0,
              applications.st_mode & S_IFMT == S_IFDIR else { throw UpdateError("应用程序目录不安全。") }
        var path = helper
        while path != "/Applications" {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_uid == 0, st.st_mode & 0o022 == 0,
                  st.st_mode & S_IFMT == (path == helper ? S_IFREG : S_IFDIR)
            else { throw UpdateError("更新助手路径或权限不安全。") }
            path = (path as NSString).deletingLastPathComponent
        }
        let requirement = #"=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\#(team)""#
        _ = try run("/usr/bin/codesign", ["--verify", "--strict", "-R",
                                      requirement + #" and identifier "im.yiqi.app.update-helper""#, helper],
                    failure: "更新助手签名无效，请手动安装正式签名版本。")
        _ = try run("/usr/bin/codesign", ["--verify", "--strict", "-R",
                                      requirement + #" and identifier "im.yiqi.app""#, "/Applications/YiQi.app"],
                    failure: "当前应用签名无效，请手动安装正式签名版本。")
    }

    static func verify(_ pkg: URL, current: String, version: String, digest: String?, size: Int64?) throws -> String {
        var st = stat()
        guard lstat(pkg.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              (1...maxSize).contains(st.st_size), size == nil || size == st.st_size
        else { throw UpdateError("安装包大小异常或下载不完整。") }
        let handle = try FileHandle(forReadingFrom: pkg)
        defer { try? handle.close() }
        var sha = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { sha.update(data: data) }
        let actual = "sha256:" + sha.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == nil || digest?.lowercased() == actual else { throw UpdateError("安装包 SHA-256 校验失败。") }

        let error = "安装包签名无效或开发者身份不符。"
        let signature = try run("/usr/sbin/pkgutil", ["--check-signature", pkg.path], failure: error)
        let lines = signature.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains(where: { $0.hasPrefix("1. Developer ID Installer: ") && $0.hasSuffix(" (\(team))") }),
              lines.contains("2. Developer ID Certification Authority"),
              lines.contains("3. Apple Root CA"),
              lines.contains(where: { $0.hasPrefix("Status: signed by a developer certificate issued by Apple for distribution") })
        else { throw UpdateError(error) }

        let expanded = pkg.deletingLastPathComponent().appendingPathComponent("expanded-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: expanded) }
        _ = try run("/usr/sbin/pkgutil", ["--expand", pkg.path, expanded.path], failure: "无法读取安装包清单。")
        let xml = try XMLDocument(contentsOf: expanded.appendingPathComponent("Distribution"), options: .nodeLoadExternalEntitiesNever)
        let component = try XMLDocument(contentsOf: expanded.appendingPathComponent("yiqi.pkg/PackageInfo"), options: .nodeLoadExternalEntitiesNever)
        let bundles = try component.nodes(forXPath: "/pkg-info/bundle[@id='im.yiqi.app']")
        let refs = try xml.nodes(forXPath: "/installer-gui-script//pkg-ref")
        guard !refs.isEmpty, refs.allSatisfy({ ($0 as? XMLElement)?.attribute(forName: "id")?.stringValue == "im.yiqi.app" }),
              let selected = try xml.nodes(forXPath: "/installer-gui-script/pkg-ref[text()='#yiqi.pkg']").first as? XMLElement,
              selected.attribute(forName: "version")?.stringValue == version,
              let info = component.rootElement(), info.name == "pkg-info",
              info.attribute(forName: "identifier")?.stringValue == "im.yiqi.app",
              info.attribute(forName: "version")?.stringValue == version,
              info.attribute(forName: "install-location")?.stringValue == "/",
              bundles.count == 1, let app = bundles.first as? XMLElement,
              app.attribute(forName: "path")?.stringValue == "./Applications/YiQi.app",
              app.attribute(forName: "CFBundleShortVersionString")?.stringValue == version,
              app.attribute(forName: "CFBundleVersion")?.stringValue == version,
              QiReleaseChecker.isNewer(version, than: current)
        else { throw UpdateError("安装包产品或版本不符，无法覆盖当前版本。") }
        return actual
    }
}
