import Foundation
import XCTest
@testable import QuotaCore

final class DesktopModelsTests: XCTestCase {
  private func published(_ doc: String) -> Data {
    let o: [String: Any] = ["documentBytes": Data(doc.utf8).base64EncodedString()]
    return try! JSONSerialization.data(withJSONObject: o)
  }

  func testIdsOfTheCcdSurfaceOfferedOnAGateway() {
    let doc = """
    {"surfaces":{"ccd":{"model_selector_config":[{"id":"ccd","models":[
      {"id":"claude-opus-5-5","offered_on":["first_party","gateway"]},
      {"id":"claude-sonnet-5-5","offered_on":["gateway"]},
      {"id":"claude-only-1p","offered_on":["first_party"]},
      {"id":"claude-opus-5-5","offered_on":["gateway"]},
      {"id":"claude-haiku-5-5"}]}]},
      "chat":{"model_selector_config":[{"models":[{"id":"claude-chat"}]}]}}}
    """
    XCTAssertEqual(DesktopModels.ids(published: published(doc)), ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"])
  }

  func testNotACatalogIsNoModels() {
    XCTAssertTrue(DesktopModels.ids(published: Data("{}".utf8)).isEmpty)
    XCTAssertEqual(DesktopModels.ids(root: "/nonexistent/quotabar-test"), DesktopModels.builtIn)
  }
}
