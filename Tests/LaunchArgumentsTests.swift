import XCTest
@testable import Double_Bubble

// Per-account launch arguments: what someone types, what is stored, what ends
// up in a shell script that runs on every Open, and what decides whether a
// signed copy is rebuilt. Nothing here launches an application or goes near
// `~/.double_bubble` — the scripts that are executed run out of a temporary
// directory against a stand-in executable.

// MARK: - Parsing

final class LaunchArgumentsParsingTests: XCTestCase {

    private func parsed(_ text: String, file: StaticString = #filePath, line: UInt = #line) -> [String]? {
        switch LaunchArguments.parse(text) {
        case .success(let arguments): return arguments
        case .failure(let error):
            XCTFail("expected success, got \(error)", file: file, line: line)
            return nil
        }
    }

    private func failure(_ text: String) -> LaunchArguments.ParseError? {
        if case .failure(let error) = LaunchArguments.parse(text) { return error }
        return nil
    }

    func testNothingTypedIsNoArguments() {
        XCTAssertEqual(parsed(""), [])
        XCTAssertEqual(parsed("   \t "), [])
    }

    func testSplitsOnSpacesAndTabs() {
        XCTAssertEqual(parsed("--remote-debugging-port=9223"), ["--remote-debugging-port=9223"])
        XCTAssertEqual(parsed("  --a   --b=1\t-c  "), ["--a", "--b=1", "-c"])
    }

    func testQuotesKeepSpacesAndJoinIntoOneWord() {
        XCTAssertEqual(parsed("--title='My Window' --x"), ["--title=My Window", "--x"])
        XCTAssertEqual(parsed("--title=\"My Window\""), ["--title=My Window"])
        XCTAssertEqual(parsed("a\\ b"), ["a b"])
        XCTAssertEqual(parsed("'it'\\''s'"), ["it's"])
        XCTAssertEqual(parsed("\"say \\\"hi\\\"\""), ["say \"hi\""])
        XCTAssertEqual(parsed("--empty ''"), ["--empty", ""])
    }

    /// Splitting like a shell is not the same as being one.
    func testNothingIsEverExpanded() {
        XCTAssertEqual(parsed("--dir=$HOME/x"), ["--dir=$HOME/x"])
        XCTAssertEqual(parsed("$(touch /tmp/x)"), ["$(touch", "/tmp/x)"])
        XCTAssertEqual(parsed("'$(touch /tmp/x)'"), ["$(touch /tmp/x)"])
        XCTAssertEqual(parsed("`id`"), ["`id`"])
        XCTAssertEqual(parsed("a;b|c&d>e"), ["a;b|c&d>e"])
        XCTAssertEqual(parsed("~/x *"), ["~/x", "*"])
    }

    func testRoundTripsThroughTheDisplayForm() {
        let lists: [[String]] = [
            [],
            ["--remote-debugging-port=9223"],
            ["--a", "--title=My Window", "it's", "", "$(id)", "`id`", "back\\slash", "\"q\""],
            ["--proxy-server=http://127.0.0.1:8080", "--lang=ru"],
        ]
        for list in lists {
            let text = LaunchArguments.describe(list)
            XCTAssertEqual(parsed(text), list, "via \(text)")
        }
        // What most people type comes back exactly as they typed it.
        let typed = "--remote-debugging-port=9223 --lang=ru"
        XCTAssertEqual(LaunchArguments.describe(parsed(typed) ?? []), typed)
    }

    // MARK: Rejections

    /// Refused, not quoted: a single-quoted word can carry a line break, but
    /// nobody typing a flag means one, and a NUL cannot be in a file at all.
    func testLineBreaksAndControlCharactersAreRejected() {
        XCTAssertEqual(failure("--a\n--b"), .controlCharacter)
        XCTAssertEqual(failure("'--a\nrm -rf x'"), .controlCharacter)
        XCTAssertEqual(failure("\"--a\r\n\""), .controlCharacter)
        XCTAssertEqual(failure("--a\\\n--b"), .controlCharacter)
        XCTAssertEqual(failure("--a\u{0}b"), .controlCharacter)
        XCTAssertEqual(failure("--a\u{1B}[0m"), .controlCharacter)
        XCTAssertEqual(failure("'a\tb'"), .controlCharacter)
        XCTAssertEqual(failure("--a\u{2028}--b"), .controlCharacter)
        XCTAssertEqual(failure("--a\u{85}--b"), .controlCharacter)
    }

    func testUnfinishedQuotingIsRejected() {
        XCTAssertEqual(failure("--title='My Window"), .unterminatedQuote)
        XCTAssertEqual(failure("--title=\"My Window"), .unterminatedQuote)
        XCTAssertEqual(failure("--a \\"), .danglingEscape)
    }

    func testLimits() {
        let sixteen = (1...16).map { "--f\($0)" }.joined(separator: " ")
        XCTAssertEqual(parsed(sixteen)?.count, 16)
        XCTAssertEqual(failure(sixteen + " --f17"), .tooMany)

        XCTAssertEqual(parsed(String(repeating: "a", count: 512))?.first?.count, 512)
        XCTAssertEqual(failure(String(repeating: "a", count: 513)), .tooLong)
    }

    /// The flags Double Bubble bakes itself. A second `--user-data-dir` with a
    /// different value is how an account opens somebody else's profile.
    func testTheIsolationFlagsAreReserved() {
        XCTAssertTrue(LaunchArguments.reservedFlags.contains("--user-data-dir"))
        XCTAssertTrue(LaunchArguments.reservedFlags.contains("-workdir"))
        XCTAssertTrue(LaunchArguments.reservedFlags.contains("--config-dir"))

        XCTAssertEqual(failure("--user-data-dir=/tmp/x"), .reserved("--user-data-dir"))
        XCTAssertEqual(failure("--a --user-data-dir /tmp/x"), .reserved("--user-data-dir"))
        XCTAssertEqual(failure("'--user-data-dir=/tmp/x'"), .reserved("--user-data-dir"))
        XCTAssertEqual(failure("--user-data-\"dir\"=/x"), .reserved("--user-data-dir"))
        XCTAssertEqual(failure("-workdir /tmp/x"), .reserved("-workdir"))
        XCTAssertEqual(failure("--config-dir=/tmp/x"), .reserved("--config-dir"))
    }

    /// Every flag the knowledge base can bake is reserved, including one added
    /// after this was written.
    func testEveryFlagInTheKnowledgeBaseIsReserved() {
        for (prefix, descriptor) in AppKnowledgeBase.registry {
            switch descriptor.kind {
            case .configDir(let flag, _), .copyThenFlag(let flag, _):
                XCTAssertNotNil(LaunchArguments.reservedFlag(in: flag), "\(prefix): \(flag)")
                XCTAssertNotNil(LaunchArguments.reservedFlag(in: flag + "=/x"), "\(prefix): \(flag)")
            default:
                break
            }
        }
    }

    func testFlagsThatOnlyLookSimilarAreAllowed() {
        XCTAssertEqual(parsed("--user-data-dir-name=x"), ["--user-data-dir-name=x"])
        XCTAssertEqual(parsed("--workdir=/x"), ["--workdir=/x"])
        XCTAssertEqual(parsed("--remote-debugging-port=9223"), ["--remote-debugging-port=9223"])
    }

    // MARK: What the launcher is given

    /// The library is a JSON file, and people edit it.
    func testArgumentsThatWouldNotParseNeverReachTheLauncher() {
        let stored = ["--ok", "--user-data-dir=/elsewhere", "line\nbreak", "nul\u{0}", "--also-ok",
                      String(repeating: "x", count: 513)]
        XCTAssertEqual(LaunchArguments.sanitized(stored), ["--ok", "--also-ok"])
        XCTAssertEqual(LaunchArguments.sanitized(nil), [])
        XCTAssertEqual(LaunchArguments.sanitized((1...40).map { "--f\($0)" }).count, 16)

        var account = Account(name: "Work", colorHex: "#2E8B84")
        XCTAssertEqual(account.effectiveLaunchArguments, [])
        account.launchArguments = stored
        XCTAssertEqual(account.effectiveLaunchArguments, ["--ok", "--also-ok"])
    }

    func testNoArgumentsAreStoredAsNothing() {
        XCTAssertNil(LaunchArguments.stored([]))
        XCTAssertEqual(LaunchArguments.stored(["--a"]), ["--a"])
    }
}

// MARK: - The scripts

final class LauncherScriptTests: XCTestCase {

    // MARK: The shim inside a copy

    /// Byte for byte what `bakeIsolationFlag` wrote before launch arguments
    /// existed.
    func testShimWithOnlyAnIsolationFlagIsWhatItAlwaysWas() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "Electron",
                isolationArguments: ["--user-data-dir=/data/App-1234abcd"],
                extraArguments: [], homeDir: nil),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            exec "$DIR"/'Electron' '--user-data-dir=/data/App-1234abcd' "$@"
            """
        )
    }

    /// The layout that was patched in by hand and measured working: the extra
    /// flag before the isolation flag.
    func testExtraArgumentsComeBeforeTheIsolationFlag() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "Electron",
                isolationArguments: ["--user-data-dir=/data/App-1234abcd"],
                extraArguments: ["--remote-debugging-port=9223"], homeDir: nil),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            exec "$DIR"/'Electron' '--remote-debugging-port=9223' '--user-data-dir=/data/App-1234abcd' "$@"
            """
        )
    }

    func testShimWithAHomeAndASeparateValueFlag() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "Telegram",
                isolationArguments: LaunchEngine.isolationArguments(
                    flag: "-workdir", separateValue: true, dataDirectory: "/data/T-1234abcd"),
                extraArguments: ["-debug", "--x=1"], homeDir: "/homes/T-1234abcd"),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            HOME='/homes/T-1234abcd'
            export HOME
            exec "$DIR"/'Telegram' '-debug' '--x=1' '-workdir' '/data/T-1234abcd' "$@"
            """
        )
    }

    /// A plain `.bundleCopy` app: no flag, no home, only the arguments.
    func testShimWithNothingButExtraArguments() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "Spotify", isolationArguments: [],
                extraArguments: ["--a"], homeDir: nil),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            exec "$DIR"/'Spotify' '--a' "$@"
            """
        )
    }

    func testShimWithOnlyAHome() {
        XCTAssertEqual(
            LaunchEngine.launcherScript(
                realExecutable: "App", isolationArguments: [], extraArguments: [],
                homeDir: "/homes/it's here"),
            """
            #!/bin/sh
            DIR=$(cd "$(dirname "$0")" && pwd)
            HOME='/homes/it'\\''s here'
            export HOME
            exec "$DIR"/'App' "$@"
            """
        )
    }

    // MARK: The thin wrapper

    func testWrapperScripts() {
        XCTAssertEqual(
            LaunchEngine.wrapperScript(
                realBinary: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                isolationArguments: ["--user-data-dir=/data/Chrome-1234abcd"],
                extraArguments: [], homeDir: nil),
            """
            #!/bin/sh
            exec '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' '--user-data-dir=/data/Chrome-1234abcd' "$@"
            """
        )
        XCTAssertEqual(
            LaunchEngine.wrapperScript(
                realBinary: "/Applications/X.app/Contents/MacOS/X",
                isolationArguments: ["--user-data-dir=/data/X-1234abcd"],
                extraArguments: ["--remote-debugging-port=9223", "--lang=ru"],
                homeDir: "/homes/X-1234abcd"),
            """
            #!/bin/sh
            HOME='/homes/X-1234abcd'
            export HOME
            exec '/Applications/X.app/Contents/MacOS/X' '--remote-debugging-port=9223' '--lang=ru' '--user-data-dir=/data/X-1234abcd' "$@"
            """
        )
        // The app's own profile: no directory, so no flag at all.
        XCTAssertEqual(
            LaunchEngine.wrapperScript(
                realBinary: "/Applications/X.app/Contents/MacOS/X",
                isolationArguments: [], extraArguments: [], homeDir: nil),
            """
            #!/bin/sh
            exec '/Applications/X.app/Contents/MacOS/X' "$@"
            """
        )
    }

    // MARK: Quoting, measured rather than read

    /// Arguments chosen to do something if any of them is ever evaluated.
    private func hostile(canary: URL) -> [String] {
        [
            "$(touch '\(canary.path)')",
            "`touch \(canary.path)`",
            "'; touch \(canary.path); echo '",
            "\"; touch \(canary.path); echo \"",
            "a b  c",
            "it's",
            "$HOME",
            "*",
            "--x=1;touch \(canary.path)",
            "&& touch \(canary.path)",
            "| touch \(canary.path)",
            "> \(canary.path)",
            "\\",
            "",
        ]
    }

    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("launcher script-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Writes a stand-in executable that reports its HOME and its argv, one
    /// per line, and nothing else.
    private func installStandIn(at url: URL) throws {
        let script = "#!/bin/sh\nprintf 'HOME=%s\\n' \"$HOME\"\nfor a in \"$@\"; do printf '[%s]\\n' \"$a\"; done\n"
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func run(_ script: URL, passing arguments: [String] = []) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path] + arguments
        process.currentDirectoryURL = script.deletingLastPathComponent()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init).dropLast()
            .map { $0 }
    }

    func testShimPassesHostileArgumentsThroughUntouched() throws {
        let dir = try scratch()
        let canary = dir.appendingPathComponent("canary")
        // An executable name out of a third-party Info.plist, at its worst.
        let realName = "Real $(touch canary) 'App'"
        try installStandIn(at: dir.appendingPathComponent(realName))

        let home = dir.appendingPathComponent("home $(touch canary)").path
        let extra = hostile(canary: canary)
        let isolation = ["--user-data-dir=\(dir.path)/data $(touch canary)"]
        let shim = dir.appendingPathComponent("doublebubble-launcher")
        try LaunchEngine.launcherScript(
            realExecutable: realName, isolationArguments: isolation,
            extraArguments: extra, homeDir: home
        ).write(to: shim, atomically: true, encoding: .utf8)

        let output = try run(shim, passing: ["from caller"])
        XCTAssertEqual(
            output,
            ["HOME=\(home)"] + (extra + isolation + ["from caller"]).map { "[\($0)]" })
        // The relative `touch canary` would land here too: the script runs
        // with this directory as its working directory.
        XCTAssertFalse(FileManager.default.fileExists(atPath: canary.path), "something was evaluated")
    }

    func testWrapperPassesHostileArgumentsThroughUntouched() throws {
        let dir = try scratch()
        let canary = dir.appendingPathComponent("canary")
        let real = dir.appendingPathComponent("Real `touch canary` \"App\"")
        try installStandIn(at: real)

        let extra = hostile(canary: canary)
        let isolation = ["--user-data-dir=\(dir.path)/data"]
        let wrapper = dir.appendingPathComponent("launcher")
        try LaunchEngine.wrapperScript(
            realBinary: real.path, isolationArguments: isolation,
            extraArguments: extra, homeDir: nil
        ).write(to: wrapper, atomically: true, encoding: .utf8)

        let output = try run(wrapper)
        XCTAssertEqual(Array(output.dropFirst()), (extra + isolation).map { "[\($0)]" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: canary.path), "something was evaluated")
    }

    /// Everything the parser lets through survives the script unchanged —
    /// the two halves agree about what an argument is.
    func testWhatIsTypedIsWhatTheAppReceives() throws {
        let dir = try scratch()
        try installStandIn(at: dir.appendingPathComponent("App"))
        let typed = "--remote-debugging-port=9223 --title='My $(id) Window' \"`id`\" it\\'s"
        guard case .success(let arguments) = LaunchArguments.parse(typed) else {
            return XCTFail("should parse")
        }
        let shim = dir.appendingPathComponent("doublebubble-launcher")
        try LaunchEngine.launcherScript(
            realExecutable: "App", isolationArguments: [], extraArguments: arguments, homeDir: nil
        ).write(to: shim, atomically: true, encoding: .utf8)

        XCTAssertEqual(
            Array(try run(shim).dropFirst()),
            ["[--remote-debugging-port=9223]", "[--title=My $(id) Window]", "[`id`]", "[it's]"])
    }
}

// MARK: - The fingerprint

final class CopyFingerprintTests: XCTestCase {

    private let dataDir = "/Users/u/.double_bubble/data/Antigravity_IDE-291be7f4"
    private let homeDir = "/Users/u/.double_bubble/homes/Antigravity_IDE-291be7f4"

    private var account: Account { Account(name: "Work", colorHex: "#2E8B84") }

    private func fingerprint(
        _ account: Account, baked: String?, bubbles: Int = 2, home: String? = nil
    ) -> String {
        LaunchEngine.copyFingerprint(
            version: "1.4.2 (300)", account: account, bakedArgument: baked,
            bubbleCount: bubbles, homeDirPath: home)
    }

    /// These four strings were produced by 2.1.1's own `copyFingerprint`,
    /// compiled verbatim out of `git show 1c0e366:…/LaunchEngine.swift`. They
    /// are what sits in `.doublebubble-fingerprint` beside every copy that
    /// already exists. If one of them changes, the first Open after the
    /// upgrade rebuilds that copy with a new ad-hoc signature and every
    /// permission macOS tied to the old one stops applying, silently, for
    /// every account of every user. They may not change.
    func testAnAccountWithoutArgumentsKeepsTheFingerprintItAlwaysHad() {
        let copyThenFlag = LaunchEngine.fingerprintForm(
            ofIsolationArguments: LaunchEngine.isolationArguments(
                flag: "--user-data-dir", separateValue: false, dataDirectory: dataDir))
        XCTAssertEqual(
            fingerprint(account, baked: copyThenFlag, bubbles: 3, home: homeDir),
            "1.4.2 (300)\u{0}Work\u{0}#2E8B84\u{0}none\u{0}tint\u{0}3\u{0}"
                + "'--user-data-dir=/Users/u/.double_bubble/data/Antigravity_IDE-291be7f4'\u{0}"
                + "/Users/u/.double_bubble/homes/Antigravity_IDE-291be7f4")

        let separate = LaunchEngine.fingerprintForm(
            ofIsolationArguments: LaunchEngine.isolationArguments(
                flag: "-workdir", separateValue: true, dataDirectory: dataDir))
        XCTAssertEqual(
            fingerprint(account, baked: separate),
            "1.4.2 (300)\u{0}Work\u{0}#2E8B84\u{0}none\u{0}tint\u{0}2\u{0}"
                + "'-workdir' '/Users/u/.double_bubble/data/Antigravity_IDE-291be7f4'\u{0}none")

        var pictured = account
        pictured.iconData = Data([0x89, 0x50, 0x4E, 0x47])
        pictured.iconAccent = "plate"
        // A plain `.bundleCopy`: no flag at all.
        XCTAssertEqual(
            fingerprint(pictured, baked: LaunchEngine.fingerprintForm(ofIsolationArguments: [])),
            "1.4.2 (300)\u{0}Work\u{0}#2E8B84\u{0}"
                + "0f4636c78f65d3639ece5a064b5ae753e3408614a14fb18ab4d7540d2c248543"
                + "\u{0}plate\u{0}2\u{0}none\u{0}none")
        // The thin wrapper's variant.
        XCTAssertEqual(
            fingerprint(
                pictured,
                baked: ["/Applications/X.app/Contents/MacOS/X", "default"].joined(separator: "\u{0}"),
                bubbles: 4),
            "1.4.2 (300)\u{0}Work\u{0}#2E8B84\u{0}"
                + "0f4636c78f65d3639ece5a064b5ae753e3408614a14fb18ab4d7540d2c248543"
                + "\u{0}plate\u{0}4\u{0}/Applications/X.app/Contents/MacOS/X\u{0}default\u{0}none")
    }

    func testNoArgumentsHoweverItIsSpelledIsNoArguments() {
        let none = fingerprint(account, baked: nil)
        var empty = account
        empty.launchArguments = []
        XCTAssertEqual(fingerprint(empty, baked: nil), none)

        // Nothing that would reach the launcher, so nothing to rebuild for.
        var onlyInvalid = account
        onlyInvalid.launchArguments = ["--user-data-dir=/elsewhere"]
        XCTAssertEqual(fingerprint(onlyInvalid, baked: nil), none)
    }

    func testArgumentsChangeTheFingerprint() {
        let none = fingerprint(account, baked: "'--user-data-dir=/d'")

        var debug = account
        debug.launchArguments = ["--remote-debugging-port=9223"]
        let withPort = fingerprint(debug, baked: "'--user-data-dir=/d'")
        XCTAssertNotEqual(withPort, none)
        XCTAssertEqual(withPort, none + "\u{0}args:'--remote-debugging-port=9223'")

        debug.launchArguments = ["--remote-debugging-port=9224"]
        XCTAssertNotEqual(fingerprint(debug, baked: "'--user-data-dir=/d'"), withPort)

        // Order is part of what the script says, so it is part of this.
        var ab = account, ba = account
        ab.launchArguments = ["--a", "--b"]
        ba.launchArguments = ["--b", "--a"]
        XCTAssertNotEqual(fingerprint(ab, baked: nil), fingerprint(ba, baked: nil))

        // One argument with a space is not two arguments.
        var one = account, two = account
        one.launchArguments = ["--a --b"]
        two.launchArguments = ["--a", "--b"]
        XCTAssertNotEqual(fingerprint(one, baked: nil), fingerprint(two, baked: nil))
    }

    func testTheWrapperFingerprintFollowsTheArgumentsToo() {
        let baked = ["/Applications/X.app/Contents/MacOS/X", "/d"].joined(separator: "\u{0}")
        var debug = account
        debug.launchArguments = ["--remote-debugging-port=9223"]
        XCTAssertNotEqual(fingerprint(debug, baked: baked), fingerprint(account, baked: baked))
    }

    // MARK: What a rebrand may vouch for

    /// `rebrandCopy` redraws the tile and then stamps the copy current. It may
    /// only do that when the tile was all that was out of date — otherwise a
    /// colour change made after an arguments change would bless a launcher
    /// that still has the old arguments in it.
    func testARebrandCoversOnlyWhatItDrew() {
        var recoloured = account
        recoloured.colorHex = "#B84A6B"
        recoloured.iconAccent = "plate"
        recoloured.iconData = Data([1])
        let built = fingerprint(account, baked: "'--user-data-dir=/d'", bubbles: 2, home: "/h")
        XCTAssertTrue(LaunchEngine.rebrandCovers(
            stored: built,
            current: fingerprint(recoloured, baked: "'--user-data-dir=/d'", bubbles: 3, home: "/h")))
        XCTAssertTrue(LaunchEngine.rebrandCovers(stored: built, current: built))
    }

    func testARebrandDoesNotCoverAnythingElse() {
        let built = fingerprint(account, baked: "'--user-data-dir=/d'", home: "/h")

        var withArguments = account
        withArguments.launchArguments = ["--remote-debugging-port=9223"]
        let wanted = fingerprint(withArguments, baked: "'--user-data-dir=/d'", home: "/h")
        XCTAssertFalse(LaunchEngine.rebrandCovers(stored: built, current: wanted))
        XCTAssertFalse(LaunchEngine.rebrandCovers(stored: wanted, current: built))

        var otherPort = withArguments
        otherPort.launchArguments = ["--remote-debugging-port=9224"]
        otherPort.colorHex = "#B84A6B"
        XCTAssertFalse(LaunchEngine.rebrandCovers(
            stored: wanted,
            current: fingerprint(otherPort, baked: "'--user-data-dir=/d'", home: "/h")))

        var renamed = account
        renamed.name = "Office"
        XCTAssertFalse(LaunchEngine.rebrandCovers(
            stored: built, current: fingerprint(renamed, baked: "'--user-data-dir=/d'", home: "/h")))

        XCTAssertFalse(LaunchEngine.rebrandCovers(
            stored: built.replacingOccurrences(of: "1.4.2 (300)", with: "1.4.1 (299)"), current: built))
        XCTAssertFalse(LaunchEngine.rebrandCovers(stored: nil, current: built))
        XCTAssertFalse(LaunchEngine.rebrandCovers(stored: "", current: built))
    }
}

// MARK: - The library on disk

final class LaunchArgumentsCodableTests: XCTestCase {

    /// A library encoded by 2.1.1 — `ManagedApp.swift` as of 1c0e366, compiled
    /// on its own and asked to encode one app with a bare account and one
    /// with every optional field set. Sorted keys, so it can be compared.
    private let libraryFrom211 = """
    [{"accounts":[{"colorHex":"#3B6EA5","id":"BF0D3282-0000-4000-8000-000000000002","name":"Personal"},\
    {"colorHex":"#2E8B84","defaultProfile":true,"iconAccent":"plate","iconData":"iVBORw==",\
    "id":"291BE7F4-0000-4000-8000-000000000001","lastOpenedAt":780000000,"name":"Work"}],\
    "distinctIcons":true,"id":"AAAAAAAA-0000-4000-8000-000000000003","name":"Antigravity IDE",\
    "pinned":false,"targetAppBookmark":"AQID"}]
    """

    private func encode(_ apps: [ManagedApp]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(data: try encoder.encode(apps), encoding: .utf8) ?? ""
    }

    /// The house rule, enforced: a field the old library does not have must
    /// not stop it loading — that road ends at `.unreadable`.
    func testALibrarySavedBeforeLaunchArgumentsStillLoads() throws {
        let result = AppLibrary.load(stored: Data(libraryFrom211.utf8), backup: nil)
        guard case .decoded(let apps) = result else { return XCTFail("expected .decoded, got \(result)") }

        XCTAssertEqual(apps.first?.accounts.map(\.name), ["Personal", "Work"])
        XCTAssertEqual(apps.first?.accounts.map(\.launchArguments), [nil, nil])
        XCTAssertEqual(apps.first?.accounts.map(\.effectiveLaunchArguments), [[], []])
        XCTAssertEqual(apps.first?.accounts.last?.usesDefaultProfile, true)
        XCTAssertEqual(apps.first?.accounts.last?.accent, .plate)
    }

    /// And saving it again writes what was there: no new key for an account
    /// nobody gave arguments to, so a downgrade reads it too.
    func testItIsWrittenBackUnchanged() throws {
        let apps = try JSONDecoder().decode([ManagedApp].self, from: Data(libraryFrom211.utf8))
        XCTAssertEqual(try encode(apps), libraryFrom211)
        XCTAssertFalse(try encode(apps).contains("launchArguments"))
    }

    func testLaunchArgumentsRoundTrip() throws {
        var apps = try JSONDecoder().decode([ManagedApp].self, from: Data(libraryFrom211.utf8))
        let arguments = ["--remote-debugging-port=9223", "--title=My Window", "it's"]
        apps[0].accounts[1].launchArguments = arguments

        let encoded = try encode(apps)
        XCTAssertTrue(encoded.contains("\"launchArguments\":[\"--remote-debugging-port=9223\""))

        let result = AppLibrary.load(stored: Data(encoded.utf8), backup: nil)
        guard case .decoded(let decoded) = result else { return XCTFail("expected .decoded, got \(result)") }
        XCTAssertEqual(decoded, apps)
        XCTAssertEqual(decoded[0].accounts[1].launchArguments, arguments)
        XCTAssertNil(decoded[0].accounts[0].launchArguments)
    }
}
