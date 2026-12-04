import Foundation
import XCTest
@testable import QuotaCore

final class UpdateManifestTests: XCTestCase {
  func testAManifestNamesANewerBuildAndWhereItsZipIs() throws {
    let json = #"{"commit":"bbb","built":"2026-12-04T12:00:00Z","subject":"quotabar: x","zip":"QuotaBar-bbb.zip","sha256":"\#(String(repeating: "a", count: 64))"}"#
    let m = try XCTUnwrap(UpdateManifest.parse(Data(json.utf8)))
    XCTAssertTrue(m.isNewer(than: "aaa", built: "2026-12-04T11:00:00Z"))
    XCTAssertFalse(m.isNewer(than: "aaa", built: "2026-12-04T13:00:00Z"))
    XCTAssertFalse(m.isNewer(than: "bbb", built: nil))
    XCTAssertTrue(m.isNewer(than: "aaa", built: nil))
    XCTAssertEqual(m.zipURL(from: URL(string: "https://s3.example/quotabar/latest.json")!)?.absoluteString,
                   "https://s3.example/quotabar/QuotaBar-bbb.zip")
    XCTAssertNil(UpdateManifest.parse(Data(#"{"commit":"b","built":"x","zip":"z","sha256":"short"}"#.utf8)))
  }

  func testTheZipMustBeTheOneNamed() {
    let data = Data("zip".utf8)
    let m = UpdateManifest(commit: "c", built: "", zip: "z", sha256: "4c39d7c75f0a6ab2c22ad0e09a3d4e4e4e5d9bc6e40c8e0f0c1a3e4dc1e6b6e2")
    XCTAssertFalse(m.matches(data))
    var ok = m
    ok.sha256 = "c0a48a6a2c7b0b0a2be0d5a3a6c5fa2e0f6b9c5a6c3e4c6b1d1b8f7a4c3b2a10"
    XCTAssertFalse(ok.matches(Data()))
    ok.sha256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    XCTAssertTrue(ok.matches(Data()))
  }
}
