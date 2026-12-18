import XCTest
import YiQiCore

final class UpdaterTests: XCTestCase {
    func testSelectedAssetIntegrityMetadata() throws {
        let digest = "sha256:" + String(repeating: "ab", count: 32)
        let url = URL(string: "https://example.org/YiQi.pkg")!
        for metadata in ["", ",\"digest\":null,\"size\":null", ",\"digest\":\"\(digest)\",\"size\":4294967296"] {
            let json = """
            [{"tag_name":"v2.0.0","draft":false,"prerelease":false,"assets":[
              {"name":"other","browser_download_url":"https://example.org/other","size":42},
              {"name":"YiQi.pkg","browser_download_url":"\(url)"\(metadata)}]}]
            """
            let release = try QiReleaseChecker.select(data: Data(json.utf8), assetName: "YiQi.pkg",
                                                      current: "1.0.0", includeBeta: false)
            var expected = QiReleaseChecker.Release(version: "2.0.0", download: url)
            if metadata.contains(digest) {
                expected.digest = digest
                expected.size = 4_294_967_296
            }
            XCTAssertEqual(release, expected)
        }
    }
}
