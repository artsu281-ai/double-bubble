import XCTest
@testable import Double_Bubble

/// The parts of the launcher that can be tested without launching anything.
///
/// `LaunchEngine` is 1195 lines at 18% coverage and it is the file that copies
/// bundles, re-signs them, writes shims and deletes things. These do not fix
/// that; they pin the two pieces where being wrong is silent and expensive —
/// the function that turns an application's name into a directory name, and
/// the one that decides where an account's wrapper lives.
final class LaunchEngineTests: XCTestCase {

    // MARK: Directory names

    /// `slug` builds every path this app owns: `~/.double_bubble/data/<slug>-
    /// <key>`, the same for bundles and homes. Change what it returns and
    /// every existing account's data is orphaned at once, in silence, because
    /// the app simply looks somewhere else and finds nothing. Pinned here so
    /// that change cannot happen by accident.
    func testSlugKeepsWhatIsSafeInAPathAndReplacesTheRest() {
        XCTAssertEqual(LaunchEngine.slug(for: "Claude"), "Claude")
        XCTAssertEqual(LaunchEngine.slug(for: "Antigravity IDE"), "Antigravity_IDE")
        XCTAssertEqual(LaunchEngine.slug(for: "My Wallet"), "My_Wallet")
        XCTAssertEqual(LaunchEngine.slug(for: "Visual-Studio_Code"), "Visual-Studio_Code")
    }

    func testSlugNeverProducesAPathSeparator() {
        XCTAssertFalse(LaunchEngine.slug(for: "a/b").contains("/"))
        XCTAssertFalse(LaunchEngine.slug(for: "../etc").contains("/"))
        XCTAssertEqual(LaunchEngine.slug(for: "../etc"), "___etc")
    }

    func testSlugHandlesNonLatinNames() {
        // Not transliterated, just made safe — the account key after it is what
        // keeps two apps apart, so the slug only has to be stable.
        let slug = LaunchEngine.slug(for: "Телеграм")
        XCTAssertEqual(slug.count, "Телеграм".count)
        XCTAssertFalse(slug.contains("/"))
    }

    // MARK: The distinct-icon upgrade

    /// A per-account Dock icon needs a bundle to put the icon in, so a
    /// flag-based strategy becomes a copy-based one. This mapping decides
    /// whether an app is copied at all — hundreds of megabytes, and whether
    /// the sandbox check applies to it.
    func testFlagStrategiesBecomeCopiesWhenIconsAreWanted() {
        XCTAssertEqual(
            LaunchEngine.upgradedForDistinctIcons(.electronFlag(binaryPath: "/bin/x")),
            .copyThenFlag(flag: "--user-data-dir", separateValue: false)
        )
        XCTAssertEqual(
            LaunchEngine.upgradedForDistinctIcons(
                .configDir(binaryPath: "/bin/x", flag: "-workdir", separateValue: true)),
            .copyThenFlag(flag: "-workdir", separateValue: true)
        )
    }

    func testStrategiesThatAlreadyCopyAreLeftAlone() {
        XCTAssertEqual(LaunchEngine.upgradedForDistinctIcons(.bundleCopy), .bundleCopy)
        XCTAssertEqual(
            LaunchEngine.upgradedForDistinctIcons(.copyThenFlag(flag: "-w", separateValue: false)),
            .copyThenFlag(flag: "-w", separateValue: false)
        )
        XCTAssertEqual(
            LaunchEngine.upgradedForDistinctIcons(.jetbrains(binaryPath: "/bin/x")),
            .jetbrains(binaryPath: "/bin/x")
        )
    }

    func testOnlyStrategiesThatCanBeUpgradedOfferTheChoice() {
        XCTAssertTrue(LaunchEngine.supportsDistinctIconsUpgrade(.electronFlag(binaryPath: "/bin/x")))
        XCTAssertTrue(LaunchEngine.supportsDistinctIconsUpgrade(
            .configDir(binaryPath: "/bin/x", flag: "-w", separateValue: false)))
        XCTAssertFalse(LaunchEngine.supportsDistinctIconsUpgrade(.bundleCopy))
        XCTAssertFalse(LaunchEngine.supportsDistinctIconsUpgrade(.jetbrains(binaryPath: "/bin/x")))
    }

    // MARK: Where a wrapper lives

    /// The wrapper used to be deleted and rebuilt on every launch, and its
    /// filename came from the account's name — so renaming an account moved
    /// the bundle and left a pinned Dock tile pointing at nothing. Neither may
    /// happen again, and no account here exercises this path: every
    /// application in the library has per-account icons on, so all of them are
    /// copies. These are the only thing standing behind that fix.
    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wrapper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testANewAccountGetsAWrapperNamedAfterTheFallback() throws {
        let dir = try scratch()
        let url = LaunchEngine.shared.wrapperLocation(in: dir, fallbackName: "Work")
        XCTAssertEqual(url.lastPathComponent, "Work.app")
    }

    func testAWrapperAlreadyThereKeepsItsName() throws {
        let dir = try scratch()
        let existing = dir.appendingPathComponent("Old Name.app")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        // Renaming the account must not move the bundle: the Dock pins a path.
        let url = LaunchEngine.shared.wrapperLocation(in: dir, fallbackName: "New Name")
        XCTAssertEqual(url.lastPathComponent, "Old Name.app")
    }

    func testLeftoverBundlesAreRemoved() throws {
        let dir = try scratch()
        for name in ["Keep.app", "Stale.app"] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }

        // Toggling per-account Dock icons switches an account between a wrapper
        // and a full copy; a leftover of the other shape must not be launched.
        let url = LaunchEngine.shared.wrapperLocation(in: dir, fallbackName: "Whatever")
        XCTAssertEqual(url.lastPathComponent, "Keep.app")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("Stale.app").path))
    }

    func testNothingOutsideTheAccountDirectoryIsTouched() throws {
        let dir = try scratch()
        let bystander = dir.appendingPathComponent("notes.txt")
        FileManager.default.createFile(atPath: bystander.path, contents: Data("x".utf8))

        _ = LaunchEngine.shared.wrapperLocation(in: dir, fallbackName: "Work")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bystander.path))
    }

    // MARK: Wrapper name & path traversal guards

    func testSafeWrapperNameSanitizesTraversalAndControlCharacters() {
        let name = LaunchEngine.safeWrapperName("../../Desktop/evil\0name", fallback: "Chrome")
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(".."))
        XCTAssertFalse(name.contains("\0"))
        XCTAssertEqual(name, "Chrome")

        XCTAssertEqual(LaunchEngine.safeWrapperName("Work / Personal", fallback: "App"), "Work _ Personal")
        XCTAssertEqual(LaunchEngine.safeWrapperName("...", fallback: "App"), "App")
    }

    func testWrapperLocationNeverEscapesAccountDirectory() throws {
        let dir = try scratch()
        let url = LaunchEngine.shared.wrapperLocation(in: dir, fallbackName: "../../Desktop/evil")
        XCTAssertEqual(url.standardizedFileURL.deletingLastPathComponent(), dir.standardizedFileURL)
    }

    // MARK: Private home failure propagation

    func testPreparePrivateHomeThrowsInsteadOfFallingBackToNil() throws {
        let root = try scratch()
        XCTAssertThrowsError(
            try LaunchEngine.shared.preparePrivateHome(
                paths: ["a/../../../Desktop"],
                slug: "Antigravity",
                isolationKey: "deadbeef",
                usesDefaultProfile: false,
                shadowRoot: root
            )
        ) { error in
            guard case LaunchError.privateHomePreparationFailed = error else {
                return XCTFail("expected privateHomePreparationFailed, got \(error)")
            }
            XCTAssertNotNil((error as? LocalizedError)?.recoverySuggestion)
        }

        // Default-profile accounts deliberately bypass shadow home creation.
        XCTAssertNil(
            try LaunchEngine.shared.preparePrivateHome(
                paths: [".gemini"],
                slug: "Antigravity",
                isolationKey: "deadbeef",
                usesDefaultProfile: true,
                shadowRoot: root
            )
        )
    }

    // MARK: Baked binary selection

    func testBakedBinarySkipsNonExecutablesAndIgnoredExtensionsDeterministically() throws {
        let fm = FileManager.default
        let dir = try scratch()
        let copyURL = dir.appendingPathComponent("TestApp.app", isDirectory: true)
        let macos = copyURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)

        func makeExecutable(_ name: String) throws {
            let file = macos.appendingPathComponent(name)
            try "#!/bin/sh\necho ok\n".write(to: file, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        try makeExecutable("doublebubble-launcher")
        try makeExecutable("aaa.dylib")
        try makeExecutable("bbb.so")
        try fm.createDirectory(at: macos.appendingPathComponent("Aaa.framework"), withIntermediateDirectories: true)
        try fm.createDirectory(at: macos.appendingPathComponent("Bbb.dSYM"), withIntermediateDirectories: true)
        try fm.createDirectory(at: macos.appendingPathComponent("AaaSubdir"), withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: macos.appendingPathComponent("aaa_readme").path, contents: Data("x".utf8)))
        try makeExecutable("zzz_RealBinary")

        let picked = LaunchEngine.shared.bakedBinary(in: copyURL)
        XCTAssertEqual(picked?.lastPathComponent, "zzz_RealBinary")
    }

    // MARK: Chromium browsers & blocked system apps

    func testChromiumBrowsersAreSupportedViaOriginalBundleWithoutCopying() throws {
        let fm = FileManager.default
        let dir = try scratch()
        let browsers: [(name: String, bundleID: String)] = [
            ("Google Chrome", "com.google.Chrome"),
            ("Microsoft Edge", "com.microsoft.edgemac"),
            ("Brave Browser", "com.brave.Browser"),
            ("Vivaldi", "com.vivaldi.Vivaldi"),
            ("Opera", "com.operasoftware.Opera"),
            ("Yandex", "ru.yandex.desktop.yandex-browser"),
        ]

        for (index, item) in browsers.enumerated() {
            let app = dir.appendingPathComponent("\(item.name)-\(index).app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)

            let bin = macos.appendingPathComponent(item.name)
            try "#!/bin/sh\nexit 0\n".write(to: bin, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)

            let plist: [String: Any] = [
                "CFBundleIdentifier": item.bundleID,
                "CFBundleName": item.name,
                "CFBundleExecutable": item.name,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))

            XCTAssertTrue(LaunchEngine.shared.requiresOriginalBundle(for: app))
            let resolved = LaunchEngine.shared.resolvedStrategy(for: app, distinctIcons: true)
            guard case .electronFlag = resolved else {
                return XCTFail("expected .electronFlag for \(item.bundleID), got \(resolved)")
            }

            let entry = try XCTUnwrap(InstalledApps.describe(app))
            XCTAssertFalse(entry.blocked, "\(item.name) should not be blocked")
            XCTAssertTrue(entry.requiresOriginalBundle, "\(item.name) should note shared Dock icon / original bundle")
        }
    }

    func testAppleSystemAppStoreRemainsBlocked() {
        let appStore = URL(fileURLWithPath: "/System/Applications/App Store.app")
        guard FileManager.default.fileExists(atPath: appStore.path) else { return }
        XCTAssertTrue(InstalledApps.cannotBeCopied(appStore))
        XCTAssertNotNil(InstalledApps.blockReason(for: appStore))
    }
}
