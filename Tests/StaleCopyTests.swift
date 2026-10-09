import XCTest
@testable import Double_Bubble

// A copy that is behind the application it was made from. Two halves: the
// check the launcher runs on a start Double Bubble did not perform, and the
// scan Double Bubble runs at startup. Everything here runs out of a temporary
// directory against a fake Info.plist and a stand-in `open` on PATH; nothing
// goes near `~/.double_bubble` or launches an application.

// MARK: - The launcher's check

final class StalenessScriptTests: XCTestCase {

    private let accountID = UUID(uuidString: "1C0A7CB9-0000-4000-8000-000000000001")!
    private var fm: FileManager { .default }

    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("stale-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func executable(_ url: URL, _ script: String) throws {
        try script.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// A fake application: just enough bundle for `PlistBuddy` to read.
    @discardableResult
    private func installApp(at app: URL, short: String?, build: String?) throws -> URL {
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": "com.example.fake"]
        if let short { plist["CFBundleShortVersionString"] = short }
        if let build { plist["CFBundleVersion"] = build }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    /// What one run of a rendered script did.
    private struct Run {
        var status: Int32
        /// Lines the stand-in application printed — empty when it never ran.
        var appOutput: [String]
        /// The arguments the stand-in `open` was called with, or nil.
        var openArguments: [String]?
    }

    /// Runs `script` with a stand-in `open` first on PATH that records its
    /// arguments and exits with `openStatus`, and with `environment` on top
    /// of a bare one.
    private func run(
        _ script: URL, in dir: URL, openStatus: Int32 = 0, environment: [String: String] = [:]
    ) throws -> Run {
        let bin = dir.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let record = dir.appendingPathComponent("open-was-called")
        try? fm.removeItem(at: record)
        try executable(
            bin.appendingPathComponent("open"),
            "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done > '\(record.path)'\nexit \(openStatus)\n")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path]
        process.currentDirectoryURL = dir
        var env = ["PATH": "\(bin.path):/usr/bin:/bin", "HOME": dir.path]
        for (key, value) in environment { env[key] = value }
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let lines = (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n").map(String.init)
        let called = (try? String(contentsOf: record, encoding: .utf8))?
            .split(separator: "\n").map(String.init)
        return Run(status: process.terminationStatus, appOutput: lines, openArguments: called)
    }

    /// A shim whose stand-in executable prints a marker, with a check baked
    /// against the given stamp.
    private func shim(in dir: URL, source: URL, stamp: String) throws -> URL {
        try executable(dir.appendingPathComponent("Real"), "#!/bin/sh\necho ran\n")
        let shim = dir.appendingPathComponent("doublebubble-launcher")
        try LaunchEngine.launcherScript(
            realExecutable: "Real", isolationArguments: ["--user-data-dir=/d"],
            extraArguments: [], homeDir: nil,
            staleness: .init(sourceApp: source.path, versionStamp: stamp, accountID: accountID)
        ).write(to: shim, atomically: true, encoding: .utf8)
        return shim
    }

    // MARK: Rendering

    func testTheStampIsWhatPlistBuddyPrints() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        XCTAssertEqual(LaunchEngine.versionStamp(at: app), "2.31226.0\n2.31226.0")

        let plist = app.appendingPathComponent("Contents/Info.plist").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/PlistBuddy")
        process.arguments = ["-c", "Print :CFBundleShortVersionString", "-c", "Print :CFBundleVersion", plist]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let printed = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        process.waitUntilExit()
        XCTAssertEqual(printed, "2.31226.0\n2.31226.0\n")

        XCTAssertEqual(
            LaunchEngine.versionStamp(at: try installApp(at: dir.appendingPathComponent("B.app"), short: "1.2", build: nil)),
            "1.2")
        XCTAssertEqual(
            LaunchEngine.versionStamp(at: try installApp(at: dir.appendingPathComponent("C.app"), short: nil, build: "7")),
            "7")
        XCTAssertNil(LaunchEngine.versionStamp(at: try installApp(at: dir.appendingPathComponent("D.app"), short: nil, build: nil)))
        XCTAssertNil(LaunchEngine.versionStamp(at: dir.appendingPathComponent("Missing.app")))
    }

    func testTheShimTextWithACheck() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "Electron",
                isolationArguments: ["--user-data-dir=/data/App-1234abcd"],
                extraArguments: [], homeDir: "/homes/App-1234abcd",
                staleness: .init(sourceApp: "/Applications/Claude.app",
                                 versionStamp: "2.31226.0\n2.31226.0", accountID: accountID)),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            if [ -z "$DOUBLEBUBBLE_LAUNCHED" ] && [ -x /usr/libexec/PlistBuddy ] && [ -r '/Applications/Claude.app/Contents/Info.plist' ]; then
              DB_NOW=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '/Applications/Claude.app/Contents/Info.plist' 2>/dev/null; /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' '/Applications/Claude.app/Contents/Info.plist' 2>/dev/null)
              if [ -n "$DB_NOW" ] && [ "$DB_NOW" != '2.31226.0
            2.31226.0' ]; then
                open -b 'com.doublebubble.app' 'doublebubble://open?account=1C0A7CB9-0000-4000-8000-000000000001' >/dev/null 2>&1 && exit 0
              fi
            fi
            HOME='/homes/App-1234abcd'
            export HOME
            exec "$DIR"/'Electron' '--user-data-dir=/data/App-1234abcd' "$@"
            """
        )
    }

    /// `nil` is the old text exactly — the pin tests in
    /// `LauncherScriptTests` say the same thing by never passing one.
    func testNoCheckIsTheOldText() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "App", isolationArguments: [], extraArguments: [], homeDir: nil),
            LaunchEngine.launcherScript(
                realExecutable: "App", isolationArguments: [], extraArguments: [], homeDir: nil,
                staleness: nil))
        XCTAssertFalse(
            LaunchEngine.wrapperScript(
                realBinary: "/x", isolationArguments: [], extraArguments: [], homeDir: nil)
            .contains("DOUBLEBUBBLE_LAUNCHED"))
    }

    // MARK: Measured

    func testACurrentCopyJustRuns() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        let shim = try shim(in: dir, source: app, stamp: "2.31226.0\n2.31226.0")

        let run = try run(shim, in: dir)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.appOutput, ["ran"])
        XCTAssertNil(run.openArguments, "open must not be called for a current copy")
    }

    func testAStaleCopyHandsTheLaunchToDoubleBubbleAndExits() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        let shim = try shim(in: dir, source: app, stamp: "2.26454.0\n2.26454.0")

        let run = try run(shim, in: dir)
        XCTAssertEqual(run.status, 0)
        XCTAssertEqual(run.appOutput, [], "the stale copy must not start")
        XCTAssertEqual(run.openArguments, [
            "-b", "com.doublebubble.app",
            "doublebubble://open?account=1C0A7CB9-0000-4000-8000-000000000001",
        ])
    }

    /// Only the build number moved — that is still an update.
    func testABuildNumberChangeCounts() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "1.0", build: "101")
        let shim = try shim(in: dir, source: app, stamp: "1.0\n100")
        let run = try run(shim, in: dir)
        XCTAssertEqual(run.appOutput, [])
        XCTAssertNotNil(run.openArguments)
    }

    func testDoubleBubblesOwnLaunchSkipsTheCheck() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        let shim = try shim(in: dir, source: app, stamp: "2.26454.0\n2.26454.0")

        let run = try run(shim, in: dir, environment: LaunchEngine.launchEnvironment)
        XCTAssertEqual(LaunchEngine.launchEnvironment, ["DOUBLEBUBBLE_LAUNCHED": "1"])
        XCTAssertEqual(run.appOutput, ["ran"])
        XCTAssertNil(run.openArguments, "a launch from Double Bubble must never loop back")
    }

    func testWithoutDoubleBubbleTheStaleCopyRunsAnyway() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        let shim = try shim(in: dir, source: app, stamp: "2.26454.0\n2.26454.0")

        // `open -b` fails when nothing answers to the bundle id.
        let refused = try run(shim, in: dir, openStatus: 1)
        XCTAssertEqual(refused.status, 0)
        XCTAssertEqual(refused.appOutput, ["ran"])
        XCTAssertNotNil(refused.openArguments, "it was tried")

        // No `open` on PATH at all — only the `dirname` the shim's first line
        // has always needed.
        let thin = dir.appendingPathComponent("thinbin")
        try fm.createDirectory(at: thin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: thin.appendingPathComponent("dirname"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/dirname"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [shim.path]
        process.currentDirectoryURL = dir
        process.environment = ["PATH": thin.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(out, "ran\n")
    }

    func testWhenTheOriginalIsGoneTheCopyRuns() throws {
        let dir = try scratch()
        let gone = dir.appendingPathComponent("Gone.app")
        let shim = try shim(in: dir, source: gone, stamp: "2.26454.0\n2.26454.0")

        let gone_ = try run(shim, in: dir)
        XCTAssertEqual(gone_.status, 0)
        XCTAssertEqual(gone_.appOutput, ["ran"])
        XCTAssertNil(gone_.openArguments)

        // And an original with no version in it is nothing to compare with.
        let blank = try installApp(at: dir.appendingPathComponent("Blank.app"), short: nil, build: nil)
        let blankShim = try self.shim(in: dir, source: blank, stamp: "1.0")
        let blankRun = try self.run(blankShim, in: dir)
        XCTAssertEqual(blankRun.appOutput, ["ran"])
        XCTAssertNil(blankRun.openArguments)
    }

    /// The source path and the stamp come from a third party's bundle and
    /// are baked into a shell script: single-quoted on the way in, so none
    /// of this is ever evaluated.
    func testHostilePathsAndStampsAreNeverEvaluated() throws {
        let dir = try scratch()
        let canary = dir.appendingPathComponent("canary")
        let app = try installApp(
            at: dir.appendingPathComponent("It's $(touch '\(canary.path)') `touch canary`.app"),
            short: "$(touch canary)", build: "'; touch canary; echo '")
        XCTAssertEqual(LaunchEngine.versionStamp(at: app), "$(touch canary)\n'; touch canary; echo '")

        // Same stamp: runs. Nothing evaluated along the way.
        let current = try shim(in: dir, source: app, stamp: "$(touch canary)\n'; touch canary; echo '")
        XCTAssertEqual(try run(current, in: dir).appOutput, ["ran"])
        XCTAssertFalse(fm.fileExists(atPath: canary.path), "something was evaluated")

        // Different stamp: hands over. Still nothing evaluated.
        let stale = try shim(in: dir, source: app, stamp: "old")
        let run = try run(stale, in: dir)
        XCTAssertEqual(run.appOutput, [])
        XCTAssertNotNil(run.openArguments)
        XCTAssertFalse(fm.fileExists(atPath: canary.path), "something was evaluated")
    }

    func testTheWrapperGetsTheSameCheck() throws {
        let dir = try scratch()
        let app = try installApp(at: dir.appendingPathComponent("A.app"), short: "130.0", build: "130.0")
        let real = dir.appendingPathComponent("Real")
        try executable(real, "#!/bin/sh\necho ran\n")
        let wrapper = dir.appendingPathComponent("launcher")
        try LaunchEngine.wrapperScript(
            realBinary: real.path, isolationArguments: [], extraArguments: [], homeDir: nil,
            staleness: .init(sourceApp: app.path, versionStamp: "129.0\n129.0", accountID: accountID)
        ).write(to: wrapper, atomically: true, encoding: .utf8)

        let stale = try run(wrapper, in: dir)
        XCTAssertEqual(stale.appOutput, [])
        XCTAssertEqual(stale.openArguments?.first, "-b")

        let own = try run(wrapper, in: dir, environment: LaunchEngine.launchEnvironment)
        XCTAssertEqual(own.appOutput, ["ran"])
        XCTAssertNil(own.openArguments)
    }
}

// MARK: - The startup scan

final class StaleAccountsTests: XCTestCase {

    private var fm: FileManager { .default }

    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("stale-scan-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func installApp(at app: URL, short: String, build: String) throws -> URL {
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleShortVersionString": short, "CFBundleVersion": build]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    /// A fingerprint exactly as `LaunchEngine.copyFingerprint` writes one.
    private func writeFingerprint(version: String, in dir: URL) throws -> URL {
        let account = Account(name: "Work", colorHex: "#2E8B84")
        let text = LaunchEngine.copyFingerprint(
            version: version, account: account, bakedArgument: "'--user-data-dir=/d'",
            bubbleCount: 2, homeDirPath: nil)
        let url = dir.appendingPathComponent(".doublebubble-fingerprint")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testACopyBehindTheOriginalIsStale() throws {
        let dir = try scratch()
        let source = try installApp(at: dir.appendingPathComponent("Claude.app"), short: "2.31226.0", build: "2.31226.0")
        let fingerprint = try writeFingerprint(version: "2.26454.0", in: dir)
        XCTAssertEqual(
            AppLibrary.staleCopy(fingerprintURL: fingerprint, sourceApp: source),
            AppLibrary.StaleCopy(copyVersion: "2.26454.0", sourceVersion: "2.31226.0"))
    }

    /// The version in the fingerprint is `bundleVersion(at:)`, "short (build)"
    /// when they differ — compared whole, so a build-only update counts.
    func testTheComparisonIsOnTheWholeVersionString() throws {
        let dir = try scratch()
        let source = try installApp(at: dir.appendingPathComponent("A.app"), short: "1.4.2", build: "301")
        XCTAssertEqual(LaunchEngine.bundleVersion(at: source), "1.4.2 (301)")
        let fingerprint = try writeFingerprint(version: "1.4.2 (300)", in: dir)
        XCTAssertEqual(
            AppLibrary.staleCopy(fingerprintURL: fingerprint, sourceApp: source),
            AppLibrary.StaleCopy(copyVersion: "1.4.2 (300)", sourceVersion: "1.4.2 (301)"))
    }

    func testACurrentCopyIsNot() throws {
        let dir = try scratch()
        let source = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        let fingerprint = try writeFingerprint(version: "2.31226.0", in: dir)
        XCTAssertNil(AppLibrary.staleCopy(fingerprintURL: fingerprint, sourceApp: source))
    }

    func testNoCopyNoOriginalNoAnswer() throws {
        let dir = try scratch()
        let source = try installApp(at: dir.appendingPathComponent("A.app"), short: "2.31226.0", build: "2.31226.0")
        // No fingerprint: there is no copy to be stale.
        XCTAssertNil(AppLibrary.staleCopy(
            fingerprintURL: dir.appendingPathComponent(".doublebubble-fingerprint"), sourceApp: source))
        // No original: nothing to compare with, and not this scan's problem.
        let fingerprint = try writeFingerprint(version: "2.26454.0", in: dir)
        XCTAssertNil(AppLibrary.staleCopy(
            fingerprintURL: fingerprint, sourceApp: dir.appendingPathComponent("Gone.app")))
        // An empty fingerprint — a build that crashed before writing it.
        try "".write(to: fingerprint, atomically: true, encoding: .utf8)
        XCTAssertNil(AppLibrary.staleCopy(fingerprintURL: fingerprint, sourceApp: source))
    }

    /// A copy built when the original's version could not be read is
    /// recorded as "unknown", and is stale the moment the version can be.
    func testAnUnknownVersionIsStaleOnceOneIsKnown() throws {
        let dir = try scratch()
        let source = try installApp(at: dir.appendingPathComponent("A.app"), short: "1.0", build: "1.0")
        let fingerprint = try writeFingerprint(version: "unknown", in: dir)
        XCTAssertEqual(
            AppLibrary.staleCopy(fingerprintURL: fingerprint, sourceApp: source)?.copyVersion, "unknown")
    }
}
