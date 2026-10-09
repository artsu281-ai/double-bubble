import XCTest
@testable import Double_Bubble

/// `doublebubble://open?account=<UUID>`: what is accepted, what is refused,
/// and how an account is found for it. Nothing here opens anything.
final class DeepLinkTests: XCTestCase {

    private let id = UUID(uuidString: "1C0A7CB9-0000-4000-8000-000000000001")!

    private func parse(_ text: String) -> DeepLink? {
        guard let url = URL(string: text) else { return nil }
        return DeepLink.parse(url)
    }

    // MARK: Well-formed

    func testTheURLTheLauncherWritesParsesBackToTheSameAccount() {
        let text = DeepLink.openURL(accountID: id)
        XCTAssertEqual(text, "doublebubble://open?account=1C0A7CB9-0000-4000-8000-000000000001")
        XCTAssertEqual(parse(text), .open(accountID: id))
    }

    func testCaseAndSpacingAreForgiven() {
        XCTAssertEqual(parse("DoubleBubble://OPEN?account=1c0a7cb9-0000-4000-8000-000000000001"),
                       .open(accountID: id))
        XCTAssertEqual(parse("doublebubble://open?account=%201C0A7CB9-0000-4000-8000-000000000001%20"),
                       .open(accountID: id))
        XCTAssertEqual(parse("doublebubble://open/?other=1&account=1C0A7CB9-0000-4000-8000-000000000001"),
                       .open(accountID: id))
    }

    // MARK: Malformed

    func testAnythingElseIsNil() {
        XCTAssertNil(parse("doublebubble://open"))
        XCTAssertNil(parse("doublebubble://open?account="))
        XCTAssertNil(parse("doublebubble://open?account=not-a-uuid"))
        XCTAssertNil(parse("doublebubble://open?account=1C0A7CB9"))
        XCTAssertNil(parse("doublebubble://open?acct=1C0A7CB9-0000-4000-8000-000000000001"))
        XCTAssertNil(parse("doublebubble://close?account=1C0A7CB9-0000-4000-8000-000000000001"))
        XCTAssertNil(parse("doublebubble://"))
        XCTAssertNil(parse("doublebubble:open?account=1C0A7CB9-0000-4000-8000-000000000001"))
        XCTAssertNil(parse("https://open?account=1C0A7CB9-0000-4000-8000-000000000001"))
        XCTAssertNil(parse("file:///Applications/Claude.app"))
        XCTAssertNil(parse("doublebubble://open?account=1C0A7CB9-0000-4000-8000-000000000001;rm%20-rf"))
    }

    /// A URL `Foundation` refuses to build at all never reaches the parser,
    /// and one it builds out of junk comes back `nil` rather than throwing.
    func testJunkNeverThrows() {
        if let url = URL(string: "doublebubble://open?account=\u{0}") {
            XCTAssertNil(DeepLink.parse(url))
        }
        XCTAssertNil(parse("doublebubble://open?account=%ZZ"))
        XCTAssertNil(parse(""))
    }

    // MARK: Finding the account

    func testLocateFindsTheAccountAndItsApp() {
        let work = Account(id: id, name: "Work", colorHex: "#2E8B84")
        let other = Account(name: "Personal", colorHex: "#3B6EA5")
        let apps = [
            ManagedApp(name: "Slack", targetAppBookmark: nil, accounts: [other]),
            ManagedApp(name: "Claude", targetAppBookmark: nil, accounts: [work]),
        ]
        let found = AppLibrary.locate(accountID: id, in: apps)
        XCTAssertEqual(found?.app.name, "Claude")
        XCTAssertEqual(found?.account, work)
    }

    func testAnUnknownAccountIsNotFound() {
        let apps = [ManagedApp(name: "Claude", targetAppBookmark: nil,
                               accounts: [Account(name: "Work", colorHex: "#2E8B84")])]
        XCTAssertNil(AppLibrary.locate(accountID: id, in: apps))
        XCTAssertNil(AppLibrary.locate(accountID: id, in: []))
    }
}
