import Foundation
import XCTest

@testable import AuroraAppleInstallerApp

final class InstallStatsSenderTests: XCTestCase {
  private actor Service {
    private var replies: [Int?]
    private(set) var calls = 0
    init(_ replies: [Int?]) { self.replies = replies }
    func reply() -> Int? {
      calls += 1
      return replies.removeFirst()
    }
  }

  func testTheRequestCarriesOnlyTheReportAndFixedHeaders() {
    let request = InstallStatsSender.request(Data("{}".utf8))
    XCTAssertEqual(
      request.url?.absoluteString, "https://telemetry.aurorasilicon.org/api/report")
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.httpBody, Data("{}".utf8))
    XCTAssertEqual(
      request.allHTTPHeaderFields,
      [
        "Content-Type": "application/json", "User-Agent": "AuroraInstaller",
        "Accept-Language": "en",
      ])
  }

  func testRetriesOnlyWhenTheServiceDidNotAnswerOrFailed() async {
    for (replies, sent, calls) in [
      ([201], true, 1), ([200], true, 1), ([nil, 503, 201], true, 3), ([nil, nil, nil], false, 3),
      ([400], false, 1), ([429], false, 1), ([302], false, 1),
    ] as [([Int?], Bool, Int)] {
      let service = Service(replies)
      let result = await InstallStatsSender.send(
        Data(), retryDelay: .zero, transport: { _ in await service.reply() })
      let made = await service.calls
      XCTAssertEqual(result, sent, "\(replies)")
      XCTAssertEqual(made, calls, "\(replies)")
    }
  }
}
