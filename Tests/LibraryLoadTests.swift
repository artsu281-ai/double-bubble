import XCTest
@testable import Double_Bubble

/// What happens to a library that cannot be read.
///
/// This is the one piece of logic in the app where being wrong costs the user
/// their data rather than their time. A library that failed to decode used to
/// fall through to the legacy migration, which returns nothing, and then the
/// save that followed wrote that nothing over the bytes that had failed to
/// parse — after which three sweeps ran with no keys at all, read every real
/// account as an orphan, and trashed the lot. On the machine this was found
/// on: 1.2 GB of logins and profiles, and the mapping that would have
/// explained them already overwritten.
///
/// The distinction that prevents it is between *nothing stored* and *stored
/// and unreadable*. These tests are that distinction.
final class LibraryLoadTests: XCTestCase {

    private func encoded(_ names: [String]) -> Data {
        let apps = names.map { ManagedApp(name: $0, targetAppBookmark: nil, accounts: []) }
        return try! JSONEncoder().encode(apps)
    }

    func testPreferencesAreUsedWhenTheyParse() {
        let result = AppLibrary.load(stored: encoded(["Claude"]), backup: nil)
        guard case .decoded(let apps) = result else { return XCTFail("expected .decoded, got \(result)") }
        XCTAssertEqual(apps.map(\.name), ["Claude"])
    }

    func testNothingStoredIsAFreshInstall() {
        XCTAssertEqual(AppLibrary.load(stored: nil, backup: nil), .fresh)
    }

    /// The case the whole thing exists for.
    func testUnreadablePreferencesAreNotMistakenForAFreshInstall() {
        let garbage = Data("not json at all".utf8)
        XCTAssertEqual(AppLibrary.load(stored: garbage, backup: nil), .unreadable)
    }

    func testTruncatedPreferencesAreUnreadable() {
        var truncated = encoded(["Claude", "Gemini"])
        truncated.removeLast(truncated.count / 3)
        XCTAssertEqual(AppLibrary.load(stored: truncated, backup: nil), .unreadable)
    }

    func testEmptyDataIsUnreadableRatherThanEmptyLibrary() {
        // Zero bytes is a written-then-lost file, not a user with no apps.
        XCTAssertEqual(AppLibrary.load(stored: Data(), backup: nil), .unreadable)
    }

    /// An empty *array* is different: that user really has no applications.
    func testAnEmptyLibraryIsStillALibrary() {
        guard case .decoded(let apps) = AppLibrary.load(stored: encoded([]), backup: nil) else {
            return XCTFail("an empty array is a valid library")
        }
        XCTAssertTrue(apps.isEmpty)
    }

    func testTheCopyOnDiskIsUsedWhenPreferencesFail() {
        let result = AppLibrary.load(stored: Data("broken".utf8), backup: encoded(["Gemini"]))
        guard case .recovered(let apps) = result else { return XCTFail("expected .recovered, got \(result)") }
        XCTAssertEqual(apps.map(\.name), ["Gemini"])
    }

    /// Preferences cleared by something else are the same accident.
    func testTheCopyIsUsedWhenPreferencesAreGoneEntirely() {
        let result = AppLibrary.load(stored: nil, backup: encoded(["Gemini"]))
        guard case .recovered(let apps) = result else { return XCTFail("expected .recovered, got \(result)") }
        XCTAssertEqual(apps.map(\.name), ["Gemini"])
    }

    func testGoodPreferencesWinOverTheCopy() {
        let result = AppLibrary.load(stored: encoded(["Claude"]), backup: encoded(["Stale"]))
        guard case .decoded(let apps) = result else { return XCTFail("expected .decoded, got \(result)") }
        XCTAssertEqual(apps.map(\.name), ["Claude"])
    }

    func testBothBrokenIsStillUnreadable() {
        XCTAssertEqual(
            AppLibrary.load(stored: Data("a".utf8), backup: Data("b".utf8)),
            .unreadable
        )
    }

    func testUnreadableBackupWithMissingPreferencesIsNotMistakenForAFreshInstall() {
        XCTAssertEqual(
            AppLibrary.load(stored: nil, backup: Data("broken".utf8)),
            .unreadable
        )
    }

    func testExistingUnreadableBackupFileWithMissingPreferencesIsUnreadable() {
        XCTAssertEqual(
            AppLibrary.load(stored: nil, backup: nil, backupExists: true),
            .unreadable
        )
    }

    func testResolvePrivateHomePathsFallsBackWhenSourceAppIsMissing() {
        XCTAssertEqual(
            AppLibrary.resolvePrivateHomePaths(bundleID: "com.google.antigravity", cachedPaths: []),
            [".gemini"]
        )
        XCTAssertEqual(
            AppLibrary.resolvePrivateHomePaths(
                bundleID: nil,
                cachedPaths: [".gemini", "a/../../../Desktop", "/etc", "."]
            ),
            [".gemini"]
        )
    }

    func testPerformCleanupRemovesPrivateHomeAndBundleCopyWithinContainer() throws {
        let fm = FileManager.default
        let container = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cleanup-\(UUID().uuidString)", isDirectory: true)
        let homes = container.appendingPathComponent("homes", isDirectory: true)
        let bundles = container.appendingPathComponent("bundles", isDirectory: true)
        let outside = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: homes, withIntermediateDirectories: true)
        try fm.createDirectory(at: bundles, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock {
            try? fm.removeItem(at: container)
            try? fm.removeItem(at: outside)
        }

        _ = try ShadowHome.prepare(slug: "App", isolationKey: "deadbeef", isolating: [".gemini"], under: homes)
        let token = homes.appendingPathComponent("App-deadbeef/.gemini/token")
        XCTAssertTrue(fm.createFile(atPath: token.path, contents: Data("secret".utf8)))

        let bundleDir = bundles.appendingPathComponent("App-deadbeef", isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        AppLibrary.performCleanup(
            AppLibrary.PendingCleanup(
                kind: .clearPrivateHome,
                path: homes.appendingPathComponent("App-deadbeef").path,
                slug: "App",
                isolationKey: "deadbeef",
                isolatedPaths: [".gemini"]
            ),
            containerRoot: container
        )
        XCTAssertFalse(fm.fileExists(atPath: token.path))

        AppLibrary.performCleanup(
            AppLibrary.PendingCleanup(
                kind: .removePrivateHome,
                path: homes.appendingPathComponent("App-deadbeef").path,
                slug: "App",
                isolationKey: "deadbeef"
            ),
            containerRoot: container
        )
        XCTAssertFalse(fm.fileExists(atPath: homes.appendingPathComponent("App-deadbeef").path))

        AppLibrary.performCleanup(
            AppLibrary.PendingCleanup(kind: .removeBundleCopy, path: bundleDir.path),
            containerRoot: container
        )
        XCTAssertFalse(fm.fileExists(atPath: bundleDir.path))

        // Paths escaping the container must never be removed.
        let victim = outside.appendingPathComponent("keep.txt")
        XCTAssertTrue(fm.createFile(atPath: victim.path, contents: Data("safe".utf8)))
        AppLibrary.performCleanup(
            AppLibrary.PendingCleanup(
                kind: .removeBundleCopy,
                path: bundles.path + "/../../" + outside.lastPathComponent
            ),
            containerRoot: container
        )
        XCTAssertTrue(fm.fileExists(atPath: victim.path))
    }
}

/// Turning what someone typed into paths.
///
/// The field accepts what people write rather than one exact shape, and the
/// shape it stores has to be the one `ShadowHome` expects: a leading `~/` that
/// survived would be appended to the shadow home as a directory literally
/// named `~`, which isolates nothing and looks like it did.
final class IsolationOverrideParsingTests: XCTestCase {

    func testAcceptsEveryWayPeopleWriteAHomePath() {
        XCTAssertEqual(IsolationOverrides.parse("~/.gemini"), [".gemini"])
        XCTAssertEqual(IsolationOverrides.parse("/.gemini"), [".gemini"])
        XCTAssertEqual(IsolationOverrides.parse(".gemini"), [".gemini"])
        XCTAssertEqual(IsolationOverrides.parse("  ~/.gemini  "), [".gemini"])
    }

    func testSplitsOnCommasAndNewlines() {
        XCTAssertEqual(
            IsolationOverrides.parse("~/.gemini, ~/.config/thing"),
            [".gemini", ".config/thing"]
        )
        XCTAssertEqual(IsolationOverrides.parse(".a\n.b"), [".a", ".b"])
    }

    func testTrailingSlashesAreDropped() {
        XCTAssertEqual(IsolationOverrides.parse("~/.gemini/"), [".gemini"])
    }

    /// Nothing that escapes the home directory, and nothing empty.
    func testRefusesPathsThatWouldNotStayInTheHome() {
        XCTAssertEqual(IsolationOverrides.parse("../../etc"), [])
        XCTAssertEqual(IsolationOverrides.parse("a/../../../Desktop"), [])
        XCTAssertEqual(IsolationOverrides.parse("~/.gemini/../../../Desktop"), [])
        XCTAssertEqual(IsolationOverrides.parse("./.gemini"), [])
        XCTAssertEqual(IsolationOverrides.parse("a/./b"), [])
        XCTAssertEqual(IsolationOverrides.parse(".gemini\0/etc"), [])
        XCTAssertEqual(IsolationOverrides.parse("~someone/.ssh"), [])
        XCTAssertEqual(IsolationOverrides.parse("a//b"), [])
        XCTAssertEqual(IsolationOverrides.parse("a\\b"), [])
        XCTAssertEqual(IsolationOverrides.parse("."), [])
        XCTAssertEqual(IsolationOverrides.parse(".."), [])
        XCTAssertEqual(IsolationOverrides.parse("~/"), [])
        XCTAssertEqual(IsolationOverrides.parse(", ,"), [])
        XCTAssertEqual(IsolationOverrides.parse(""), [])
    }

    func testValidatesRawRelativePathsStrictly() {
        XCTAssertTrue(IsolationOverrides.isValidHomeRelativePath(".gemini"))
        XCTAssertTrue(IsolationOverrides.isValidHomeRelativePath(".config/thing"))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath("/etc"))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath("a/../../../Desktop"))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath("a/./b"))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath("."))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath(".."))
        XCTAssertFalse(IsolationOverrides.isValidHomeRelativePath("foo\0bar"))
    }

    func testRoundTripsThroughTheDisplayForm() {
        let typed = "~/.gemini, ~/.codeium"
        let parsed = IsolationOverrides.parse(typed)
        XCTAssertEqual(IsolationOverrides.describe(parsed), typed)
        XCTAssertEqual(IsolationOverrides.parse(IsolationOverrides.describe(parsed)), parsed)
    }

    func testAnEmptyOverrideIsNotStoredAsOne() {
        XCTAssertTrue(IsolationOverrides.Entry().isEmpty)
        XCTAssertTrue(IsolationOverrides.Entry(kind: .automatic, homePaths: []).isEmpty)
        XCTAssertFalse(IsolationOverrides.Entry(kind: .copy, homePaths: []).isEmpty)
        XCTAssertFalse(IsolationOverrides.Entry(kind: .automatic, homePaths: [".x"]).isEmpty)
    }
}
