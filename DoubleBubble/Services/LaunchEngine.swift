import Foundation
import AppKit
import CryptoKit

// MARK: - LaunchStrategy

/// How Double Bubble launches a second instance of an application.
enum LaunchStrategy: Equatable {
    /// Electron/Chromium: binary + --user-data-dir=<path>
    case electronFlag(binaryPath: String)
    /// JetBrains IDEs: set IDEA_PROPERTIES env to custom .properties file
    case jetbrains(binaryPath: String)
    /// Apps with explicit --config-dir or similar flag
    case configDir(binaryPath: String, flag: String, separateValue: Bool)
    /// Native macOS apps: copy bundle + patch CFBundleIdentifier + re-sign
    case bundleCopy
    /// Copy the bundle, then launch the copy with a data-directory flag
    case copyThenFlag(flag: String, separateValue: Bool)

    var displayName: String {
        switch self {
        case .electronFlag:  return "Direct ⚡"
        case .jetbrains:     return "JetBrains 🧠"
        case .configDir:     return "Config Dir 📁"
        case .bundleCopy:    return "Bundle Copy 📦"
        case .copyThenFlag:  return "Copy + Data Dir 📦"
        }
    }

    /// Short label for badges. Phrased as a description of the isolation, not
    /// as a verb — a chip reading "Copy" next to a button gets misread as an
    /// action the user can take.
    @MainActor
    var label: String {
        switch self {
        case .electronFlag:  return L("Separate data")
        case .jetbrains:     return L("Separate config")
        case .configDir:     return L("Separate config")
        case .bundleCopy:    return L("Separate copy")
        case .copyThenFlag:  return L("Separate copy")
        }
    }

    /// SF Symbol names are API, not copy — they must never be translated.
    var symbolName: String {
        switch self {
        case .electronFlag:  return "bolt.fill"
        case .jetbrains:     return "brain.head.profile"
        case .configDir:     return "folder.badge.gear"
        case .bundleCopy:    return "doc.on.doc.fill"
        case .copyThenFlag:  return "doc.on.doc.fill"
        }
    }

    /// One line explaining how this account stays separate from the other.
    @MainActor
    var explanation: String {
        switch self {
        case .electronFlag:
            return L("Runs the app with its own user-data directory.")
        case .jetbrains:
            return L("Runs the IDE with its own config, system, and plugin folders.")
        case .configDir:
            return L("Runs the app with its own config directory.")
        case .bundleCopy:
            return L("Runs a re-signed copy of the app bundle with its own identifier.")
        case .copyThenFlag:
            return L("Runs a re-signed copy of the app bundle, pointed at its own data directory.")
        }
    }
}

// MARK: - LaunchEngine
//
// Thread-safe. All launch methods are designed to be called concurrently
// from different threads/Tasks for several accounts simultaneously.
// No shared mutable state between launches — every account writes to its own
// directory, keyed by `Account.isolationKey`.

final class LaunchEngine: @unchecked Sendable {

    static let shared = LaunchEngine()

    private let containerRoot: URL   // ~/.double_bubble/
    private let dataRoot: URL        // ~/.double_bubble/data/
    private let bundleRoot: URL      // ~/.double_bubble/bundles/

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        containerRoot = home.appendingPathComponent(".double_bubble", isDirectory: true)
        dataRoot = containerRoot.appendingPathComponent("data", isDirectory: true)
        bundleRoot = containerRoot.appendingPathComponent("bundles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
    }

    /// Removes copied bundles that no longer belong to any account.
    ///
    /// `bundleCopy`/`copyThenFlag` copies are deliberately left in place
    /// between launches now — see `launchViaBundleCopy` — so this only clears
    /// out copies whose account was actually removed from the library, plus
    /// anything left behind by an older build that still deleted eagerly.
    /// Anything still running, or kept for an account that still exists, is
    /// kept; only truly orphaned copies go.
    func cleanUpOrphanedBundles(keeping keys: Set<String>) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: bundleRoot, includingPropertiesForKeys: nil
        ) else { return }

        let livePaths = NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path }
        let pinned = dockPinnedPaths()

        for dir in dirs {
            let inUse = livePaths.contains { $0.hasPrefix(dir.path) }
            // Deleting a copy someone keeps in their Dock turns their tile into
            // a question mark. A pinned copy is in use by definition, even when
            // it isn't running right now.
            let isPinned = pinned.contains { $0.hasPrefix(dir.path) }
            guard !inUse, !isPinned else { continue }

            let name = dir.lastPathComponent
            if let dash = name.lastIndex(of: "-"), keys.contains(String(name[name.index(after: dash)...])) {
                continue
            }
            Diagnostics.attempt("removing the orphaned copy \(name)") {
                try fm.removeItem(at: dir)
            }
        }
    }

    /// Deletes data folders whose account no longer exists.
    ///
    /// Only touches directories named `<slug>-<8 hex>`, which is the shape this
    /// app creates — anything a user dropped in here by hand is left alone.
    /// Runs unattended on every launch, with no one watching — so unlike the
    /// deliberate deletes in `AppLibrary`, this one can never be a hard
    /// delete. `keys` comes from decoding the saved library; if that ever
    /// comes back short (a bad write, a future migration bug), this would
    /// silently read every real account as orphaned and, with `removeItem`,
    /// erase installed plugins, activated licenses, and saved sessions before
    /// anyone had a chance to notice. Trashing costs nothing when the sweep is
    /// right and leaves a way back when it isn't.
    func cleanUpOrphanedData(keeping keys: Set<String>) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: dataRoot, includingPropertiesForKeys: nil
        ) else { return }

        for dir in dirs {
            let name = dir.lastPathComponent
            guard let dash = name.lastIndex(of: "-") else { continue }
            let key = String(name[name.index(after: dash)...])
            guard key.count == 8,
                  key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { continue }
            guard !keys.contains(key) else { continue }
            Diagnostics.attempt("trashing the orphaned data folder \(name)") {
                try fm.trashItem(at: dir, resultingItemURL: nil)
            }
        }
    }

    /// Deletes private homes whose account no longer exists.
    ///
    /// Same shape and the same caution as `cleanUpOrphanedData`: a home holds
    /// the account's sign-in, so an unattended sweep that got `keys` wrong
    /// would silently log someone out of everything. Trashed, not removed.
    /// The links inside are not followed — `trashItem` moves them, it does not
    /// reach through them.
    func cleanUpOrphanedHomes(keeping keys: Set<String>) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: ShadowHome.root, includingPropertiesForKeys: nil
        ) else { return }

        for dir in dirs {
            let name = dir.lastPathComponent
            guard let dash = name.lastIndex(of: "-") else { continue }
            let key = String(name[name.index(after: dash)...])
            guard key.count == 8,
                  key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { continue }
            guard !keys.contains(key) else { continue }
            Diagnostics.attempt("trashing the orphaned private home \(name)") {
                try fm.trashItem(at: dir, resultingItemURL: nil)
            }
        }
    }

    /// Paths of everything the user keeps in their Dock.
    private func dockPinnedPaths() -> [String] {
        guard let tiles = UserDefaults(suiteName: "com.apple.dock")?
            .array(forKey: "persistent-apps") as? [[String: Any]] else { return [] }

        return tiles.compactMap { tile in
            guard let data = tile["tile-data"] as? [String: Any],
                  let file = data["file-data"] as? [String: Any],
                  let raw = file["_CFURLString"] as? String,
                  let url = URL(string: raw) else { return nil }
            return url.isFileURL ? url.standardizedFileURL.path : nil
        }
    }

    struct RunningInstance {
        var pid: pid_t
        var url: URL
        var launchedAt: Date
    }

    /// Finds second copies still running from a previous session, keyed by
    /// `Account.isolationKey`.
    ///
    /// Two sources are needed. Copy-based strategies run out of
    /// `~/.double_bubble/bundles/<slug>-<key>`, so the running application's
    /// own bundle path identifies them. Flag-based strategies run the original
    /// binary, so only the command line mentions
    /// `~/.double_bubble/data/<slug>-<key>`.
    func discoverRunningInstances() -> [String: RunningInstance] {
        var found: [String: RunningInstance] = [:]

        /// Pulls "<slug>-<key>" out of a path under `root` and returns both.
        ///
        /// The candidate has to stop at a slash *and* at whitespace: on a
        /// command line the directory is followed by more flags, and reading
        /// past the space picked up dashes from arguments like `--type=renderer`.
        /// The key is 8 hex characters, so anything else is rejected outright.
        func segment(from text: String, under root: URL) -> (dir: String, key: String)? {
            guard text.hasPrefix(root.path) else { return nil }
            let rest = text.dropFirst(root.path.count).drop(while: { $0 == "/" })
            let dir = rest.prefix { $0 != "/" && !$0.isWhitespace }
            guard let dash = dir.lastIndex(of: "-") else { return nil }

            let key = String(dir[dir.index(after: dash)...])
            guard key.count == 8,
                  key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
            return (String(dir), key)
        }

        for app in NSWorkspace.shared.runningApplications {
            guard let url = app.bundleURL,
                  let match = segment(from: url.path, under: bundleRoot) else { continue }
            found[match.key] = RunningInstance(pid: app.processIdentifier, url: url,
                                              launchedAt: app.launchDate ?? Date())
        }

        let listing = Process()
        listing.executableURL = URL(fileURLWithPath: "/bin/ps")
        listing.arguments = ["-axo", "pid=,args="]
        let pipe = Pipe()
        listing.standardOutput = pipe
        listing.standardError = FileHandle.nullDevice
        guard (try? listing.run()) != nil else { return found }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        listing.waitUntilExit()

        for line in (String(data: out, encoding: .utf8) ?? "").split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " "),
                  let pid = pid_t(trimmed[trimmed.startIndex..<space]) else { continue }
            let args = String(trimmed[trimmed.index(after: space)...])

            // Electron spawns renderer/gpu/utility children that carry the same
            // --user-data-dir. Only the process without --type= is the one worth
            // holding on to; terminating a helper would leave the app running.
            guard !args.contains("--type=") else { continue }

            guard let marker = args.range(of: dataRoot.path),
                  let match = segment(from: String(args[marker.lowerBound...]), under: dataRoot),
                  found[match.key] == nil else { continue }

            found[match.key] = RunningInstance(
                pid: pid,
                url: dataRoot.appendingPathComponent(match.dir, isDirectory: true),
                launchedAt: Date()
            )
        }

        return found
    }

    /// Filesystem-safe form of an app name, used in directory names.
    static func slug(for appName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = appName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "App" : result
    }

    /// Sanitizes an arbitrary display name into a single safe bundle filename stem
    /// (never empty, never `.` or `..`, and never containing `/`, `\`, `:`, NUL, or control chars).
    static func safeWrapperName(_ raw: String, fallback: String = "Account") -> String {
        let sanitizedScalars = raw.unicodeScalars.compactMap { scalar -> Character? in
            if scalar == "\0" || scalar.properties.generalCategory == .control { return nil }
            if scalar == "/" || scalar == "\\" || scalar == ":" { return "_" }
            return Character(scalar)
        }
        var cleaned = String(sanitizedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.contains("..") {
            return fallback == raw ? "Account" : safeWrapperName(fallback, fallback: "Account")
        }
        return cleaned
    }

    // MARK: - Detect Strategy (pure, no side effects)

    func detectStrategy(for appURL: URL) -> LaunchStrategy {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String else {
            return .bundleCopy
        }

        // 0. What the user decided, if they decided anything. Ahead of the
        //    knowledge base deliberately: someone with the application in
        //    front of them, who has tried it, knows more than a table written
        //    without it.
        if let chosen = IsolationOverrides.entry(forBundleID: bundleID)?.kind,
           let strategy = strategy(from: chosen, appURL: appURL) {
            return strategy
        }

        // 1. Check knowledge base first (most specific)
        if let descriptor = AppKnowledgeBase.descriptor(forBundleID: bundleID) {
            return strategy(from: descriptor, appURL: appURL)
        }

        // 2. Auto-detect the Chromium family by framework layout.
        //
        // Matching two hard-coded names missed every branded build: Chrome's
        // is "Google Chrome Framework.framework", Edge's and Brave's follow
        // the same pattern. They all park a "<Name> Framework.framework" next
        // to a Helpers directory, and they all take --user-data-dir.
        if isChromiumLike(appURL), let bin = findMainBinary(in: appURL) {
            return .electronFlag(binaryPath: bin)
        }

        // 3. Auto-detect JetBrains by presence of JetBrains Runtime
        let jbrFW = appURL.appendingPathComponent("Contents/jbr")
        if FileManager.default.fileExists(atPath: jbrFW.path) {
            if let bin = findMainBinary(in: appURL) {
                return .jetbrains(binaryPath: bin)
            }
        }

        return .bundleCopy
    }

    // MARK: - Compatibility

    /// Home-relative paths this app hides its account in, if any.
    func privateHomePaths(for appURL: URL) -> [String] {
        guard let id = bundleID(for: appURL) else { return [] }
        let known = AppKnowledgeBase.descriptor(forBundleID: id)?.privateHomePaths ?? []
        let chosen = IsolationOverrides.entry(forBundleID: id)?.homePaths ?? []
        // Added to, not replaced: someone naming a path they found should not
        // silently switch off the one that was already known to be needed.
        var merged = known
        for path in chosen where !merged.contains(path) { merged.append(path) }
        return merged
    }

    /// The home this account runs with, built and refreshed — `nil` when the
    /// app keeps nothing outside the profile, and for a default-profile
    /// account, which exists precisely to open on the shared login.
    ///
    /// Never swallows preparation errors: falling back to `nil` would pass an
    /// empty `HOME=` override and silently launch the app inside the user's real
    /// home directory.
    private func privateHome(for appURL: URL, slug: String, account: Account) throws -> URL? {
        let paths = privateHomePaths(for: appURL)
        return try preparePrivateHome(
            paths: paths,
            slug: slug,
            isolationKey: account.isolationKey,
            usesDefaultProfile: account.usesDefaultProfile
        )
    }

    func preparePrivateHome(
        paths: [String],
        slug: String,
        isolationKey: String,
        usesDefaultProfile: Bool,
        shadowRoot: URL = ShadowHome.root
    ) throws -> URL? {
        guard !usesDefaultProfile, !paths.isEmpty else { return nil }
        do {
            return try ShadowHome.prepare(
                slug: slug, isolationKey: isolationKey, isolating: paths, under: shadowRoot)
        } catch {
            Diagnostics.launch.error(
                "private home preparation failed for \(slug)-\(isolationKey): \(error.localizedDescription, privacy: .public)")
            throw LaunchError.privateHomePreparationFailed(error.localizedDescription)
        }
    }

    func bundleID(for appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any] else { return nil }
        return plist["CFBundleIdentifier"] as? String
    }

    /// Whether this app refuses to run from a copy — see
    /// `IsolationDescriptor.requiresOriginalBundle`. Unknown apps are allowed
    /// to be copied; that is the fallback for everything without an entry.
    func requiresOriginalBundle(for appURL: URL) -> Bool {
        guard let id = bundleID(for: appURL),
              let descriptor = AppKnowledgeBase.descriptor(forBundleID: id)
        else { return false }
        return descriptor.requiresOriginalBundle
    }

    struct SandboxInfo: Equatable {
        var isSandboxed: Bool
        var appGroups: [String]

        /// Copying a bundle means re-signing it ad-hoc, which strips the Team ID.
        /// A sandboxed app that keeps its data in a shared App Group then can't
        /// reach that group: macOS prompts for "access data from other apps" and
        /// the copy never gets a working container. Copying it is a dead end,
        /// so it's better to say so up front than to leave a broken second copy
        /// running.
        var blocksBundleCopy: Bool { isSandboxed && !appGroups.isEmpty }
    }

    /// True when the app is signed with library validation.
    ///
    /// Such a bundle cannot be re-signed ad-hoc and still launch — macOS just
    /// reports "can't open the application", with nothing pointing at us.
    /// Better to say why before making a copy that was never going to run.
    func usesLibraryValidation(for appURL: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-dv", appURL.path]
        let pipe = Pipe()
        process.standardError = pipe          // codesign reports on stderr
        process.standardOutput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "").contains("library-validation")
    }

    /// True when the bundle lives inside Apple's protected `/System` volume
    /// (such as App Store or Apple system apps) and relies on system containers
    /// that cannot be re-signed and run as a standalone copy.
    func isAppleSystemBundle(for appURL: URL) -> Bool {
        appURL.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix("/System/")
    }

    func sandboxInfo(for appURL: URL) -> SandboxInfo {
        let empty = SandboxInfo(isSandboxed: false, appGroups: [])

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-d", "--entitlements", ":-", appURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { return empty }
        // Drain before waiting, or a large entitlements blob deadlocks the pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any] else { return empty }

        let standardGroups = (plist["com.apple.security.application-groups"] as? [String]) ?? []
        let restrictedGroups = (plist["com.apple.private.security.restricted-application-groups"] as? [String]) ?? []
        return SandboxInfo(
            isSandboxed: (plist["com.apple.security.app-sandbox"] as? Bool) ?? false,
            appGroups: standardGroups + restrictedGroups
        )
    }

    /// A user's choice, turned into a strategy. `nil` for `.automatic`, and
    /// for a flag-based choice on a bundle whose binary can't be found — in
    /// both cases detection carries on as though nothing was chosen.
    private func strategy(
        from kind: IsolationOverrides.Kind, appURL: URL
    ) -> LaunchStrategy? {
        switch kind {
        case .automatic:
            return nil
        case .dataDirectoryFlag:
            return findMainBinary(in: appURL).map { .electronFlag(binaryPath: $0) }
        case .copy:
            return .bundleCopy
        case .copyWithDataDirectoryFlag:
            return .copyThenFlag(flag: "--user-data-dir", separateValue: false)
        }
    }

    private func strategy(from descriptor: IsolationDescriptor, appURL: URL) -> LaunchStrategy {
        switch descriptor.kind {
        case .electronUserDataDir:
            if let bin = findMainBinary(in: appURL) { return .electronFlag(binaryPath: bin) }
        case .jetbrainsVMOptions:
            if let bin = findMainBinary(in: appURL) { return .jetbrains(binaryPath: bin) }
        case .configDir(let flag, let separateValue):
            if let bin = findMainBinary(in: appURL) {
                return .configDir(binaryPath: bin, flag: flag, separateValue: separateValue)
            }
        case .copyThenFlag(let flag, let separateValue):
            return .copyThenFlag(flag: flag, separateValue: separateValue)
        case .bundleCopy:
            break
        }
        return .bundleCopy
    }

    private func isChromiumLike(_ appURL: URL) -> Bool {
        let frameworks = appURL.appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        return names.contains { name in
            guard name.hasSuffix(" Framework.framework") else { return false }
            let helpers = frameworks.appendingPathComponent("\(name)/Versions/Current/Helpers")
            return FileManager.default.fileExists(atPath: helpers.path)
                || name == "Electron Framework.framework"
        }
    }

    private func findMainBinary(in appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let execName = plist["CFBundleExecutable"] as? String {
            let path = appURL.appendingPathComponent("Contents/MacOS/\(execName)").path
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        let macosDir = appURL.appendingPathComponent("Contents/MacOS")
        let fm = FileManager.default
        let ignoredExtensions: Set<String> = ["framework", "dsym", "dylib", "so"]
        let items = ((try? fm.contentsOfDirectory(atPath: macosDir.path)) ?? []).sorted()
        for item in items where !item.hasPrefix(".") {
            let ext = (item as NSString).pathExtension.lowercased()
            guard !ignoredExtensions.contains(ext) else { continue }
            let path = macosDir.appendingPathComponent(item).path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    // MARK: - Launch (async)
    //
    // Fully async — does NOT block the calling thread.
    // Safe to call concurrently for slot A and slot B at the same time.

    /// Rewrites a flag-based strategy into its copy-based twin, which is the
    /// only way a per-account Dock icon can exist: the icon lives in a bundle,
    /// and without a copy there is only the original bundle to brand.
    static func upgradedForDistinctIcons(_ strategy: LaunchStrategy) -> LaunchStrategy {
        switch strategy {
        case .electronFlag:
            return .copyThenFlag(flag: "--user-data-dir", separateValue: false)
        case .configDir(_, let flag, let separateValue):
            return .copyThenFlag(flag: flag, separateValue: separateValue)
        case .jetbrains, .bundleCopy, .copyThenFlag:
            return strategy
        }
    }

    /// Whether offering the distinct-icon option makes sense for this app.
    static func supportsDistinctIconsUpgrade(_ strategy: LaunchStrategy) -> Bool {
        switch strategy {
        case .electronFlag, .configDir: return true
        case .jetbrains, .bundleCopy, .copyThenFlag: return false
        }
    }

    /// Whether the distinct-icon upgrade is viable for a concrete app.
    ///
    /// The strategy must support it *and* the bundle must be copyable.
    /// Apps signed with `library-validation` (every Chromium browser) can't
    /// be re-signed ad-hoc, so offering the toggle would just lead to an
    /// error at launch time.
    func canUpgradeForDistinctIcons(appURL: URL, strategy: LaunchStrategy) -> Bool {
        guard Self.supportsDistinctIconsUpgrade(strategy) else { return false }
        guard !requiresOriginalBundle(for: appURL) else { return false }
        return !usesLibraryValidation(for: appURL)
    }

    func resolvedStrategy(for appURL: URL, distinctIcons: Bool) -> LaunchStrategy {
        let strategy = detectStrategy(for: appURL)
        guard distinctIcons, canUpgradeForDistinctIcons(appURL: appURL, strategy: strategy) else {
            return strategy
        }
        return Self.upgradedForDistinctIcons(strategy)
    }

    /// Human-readable version of a bundle, as "1.2.3 (456)".
    ///
    /// Read straight from Info.plist rather than through LaunchServices, so
    /// it reflects what is on disk right now — which is the whole point when
    /// checking whether an app updated underneath a running copy.
    static func bundleVersion(at appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any]
        else { return nil }

        let short = plist["CFBundleShortVersionString"] as? String
        let build = plist["CFBundleVersion"] as? String
        switch (short, build) {
        case let (short?, build?) where short != build: return "\(short) (\(build))"
        case let (short?, _): return short
        case let (_, build?): return build
        default: return nil
        }
    }

    func launch(
        appURL: URL, appName: String, account: Account, distinctIcons: Bool = false,
        bubbleCount: Int = 2
    ) async throws -> AppInstance {
        _ = appURL.startAccessingSecurityScopedResource()
        defer { appURL.stopAccessingSecurityScopedResource() }

        let strategy = resolvedStrategy(for: appURL, distinctIcons: distinctIcons)
        let slug = Self.slug(for: appName)

        // Read before launching: a copy-based launch rebuilds the copy from
        // this bundle, so this is exactly the build about to start.
        let version = Self.bundleVersion(at: appURL)

        // An account on the app's own profile needs no isolation at all,
        // whatever the app would otherwise use — just the wrapper, so it
        // still arrives with its own name and icon. Routed before the switch
        // because it applies to every strategy, not only the flag-based ones.
        if account.usesDefaultProfile, let binary = findMainBinary(in: appURL) {
            var instance = try await launchElectron(
                appURL: appURL, binaryPath: binary, slug: slug, account: account, bubbleCount: bubbleCount)
            instance.launchedVersion = version
            return instance
        }

        var instance: AppInstance
        switch strategy {
        case .electronFlag(let bin):
            instance = try await launchElectron(
                appURL: appURL, binaryPath: bin, slug: slug, account: account, bubbleCount: bubbleCount)
        case .jetbrains(let bin):
            instance = try await launchJetBrains(binaryPath: bin, slug: slug, account: account)
        case .configDir(let bin, let flag, let separateValue):
            instance = try await launchConfigDir(binaryPath: bin, flag: flag,
                                                 separateValue: separateValue,
                                                 slug: slug, account: account)
        case .bundleCopy:
            guard !sandboxInfo(for: appURL).blocksBundleCopy else {
                throw LaunchError.sandboxedAppGroup
            }
            guard !usesLibraryValidation(for: appURL) else {
                throw LaunchError.libraryValidation
            }
            instance = try await launchViaBundleCopy(appURL: appURL, slug: slug, account: account, bubbleCount: bubbleCount)

        case .copyThenFlag(let flag, let separateValue):
            guard !sandboxInfo(for: appURL).blocksBundleCopy else {
                throw LaunchError.sandboxedAppGroup
            }
            guard !usesLibraryValidation(for: appURL) else {
                throw LaunchError.libraryValidation
            }
            instance = try await launchViaBundleCopy(
                appURL: appURL, slug: slug, account: account,
                workdir: (flag: flag, separateValue: separateValue),
                bubbleCount: bubbleCount
            )
        }

        instance.launchedVersion = version
        return instance
    }

    /// Per-account data directory. The account key is what keeps two apps —
    /// and two accounts of the same app — from sharing a folder.
    private func dataDirectory(slug: String, account: Account) -> URL {
        dataRoot.appendingPathComponent("\(slug)-\(account.isolationKey)", isDirectory: true)
    }

    /// Everything that would change what gets baked into a `bundleCopy`/
    /// `copyThenFlag` copy: the source app's version, and whatever
    /// `patchInfoPlist`/`IconFactory.brand`/`bakeIsolationFlag` stamp onto it
    /// for this account.
    ///
    /// Deliberately not just `account` itself — `Account` also carries fields
    /// like `lastOpenedAt` that have nothing to do with the copy's contents,
    /// and comparing the whole struct would force a rebuild (and a fresh
    /// ad-hoc signature) on every single launch, defeating the point.
    private func copyFingerprint(
        appURL: URL, account: Account, bakedArgument: String?, bubbleCount: Int,
        homeDir: URL? = nil
    ) -> String {
        Self.copyFingerprint(
            version: Self.bundleVersion(at: appURL) ?? "unknown",
            account: account, bakedArgument: bakedArgument,
            bubbleCount: bubbleCount, homeDirPath: homeDir?.path)
    }

    /// The fingerprint itself, with nothing read from disk, so it can be
    /// pinned by a test.
    ///
    /// An account with no launch arguments must produce *exactly* the string
    /// it produced before launch arguments existed. The fingerprint is
    /// compared against a file already sitting beside every copy on every
    /// user's disk; one extra separator here and the next Open after an
    /// upgrade rebuilds every copy of every application, each with a fresh
    /// ad-hoc signature — and every Screen Recording and Accessibility grant
    /// ever given to one of them silently stops applying. So the arguments
    /// are a ninth component that exists only when there are any.
    static func copyFingerprint(
        version: String, account: Account, bakedArgument: String?, bubbleCount: Int,
        homeDirPath: String?
    ) -> String {
        let iconDigest = account.iconData.map {
            SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        } ?? "none"
        // The accent and the bubble count both change what gets drawn on the
        // tile. Leaving them out meant switching an account to a stronger tint,
        // or reordering accounts so the mark should show a different number,
        // left the old icon in place until something unrelated forced a
        // rebuild — the setting looked like it did nothing.
        var components = [version, account.name, account.colorHex, iconDigest,
                account.accent.rawValue, String(bubbleCount),
                bakedArgument ?? "none",
                homeDirPath ?? "none"]
        let extra = account.effectiveLaunchArguments
        if !extra.isEmpty {
            components.append("args:" + extra.map(shellQuoted).joined(separator: " "))
        }
        return components.joined(separator: "\u{0}")
    }

    /// Whether redrawing the tile is all that separates the copy on disk
    /// (`stored`) from what the account now asks for (`current`).
    ///
    /// Colour, picture, accent and bubble count are what `IconFactory.brand`
    /// draws. Everything else in a fingerprint — version, name, isolation
    /// flag, home, launch arguments — is written by the full build only.
    static func rebrandCovers(stored: String?, current: String) -> Bool {
        guard let stored else { return false }
        let drawn: Set<Int> = [2, 3, 4, 5]
        let old = stored.components(separatedBy: "\u{0}")
        let new = current.components(separatedBy: "\u{0}")
        guard old.count == new.count else { return false }
        return zip(old, new).enumerated().allSatisfy { index, pair in
            drawn.contains(index) || pair.0 == pair.1
        }
    }

    /// The isolation flag as argv entries: `--flag=/path`, or `-flag` and
    /// `/path` for apps that want the value on its own.
    static func isolationArguments(
        flag: String, separateValue: Bool, dataDirectory: String
    ) -> [String] {
        separateValue ? [flag, dataDirectory] : ["\(flag)=\(dataDirectory)"]
    }

    /// The isolation flag as the fingerprint has always recorded it: each
    /// entry shell-quoted, joined by a space. `nil` when there is no flag.
    static func fingerprintForm(ofIsolationArguments arguments: [String]) -> String? {
        arguments.isEmpty ? nil : arguments.map(shellQuoted).joined(separator: " ")
    }

    /// The environment every launch performed from here carries — the one
    /// variable that tells the launcher not to hand the start back.
    static var launchEnvironment: [String: String] {
        [launchedByDoubleBubbleVariable: "1"]
    }

    /// The check to bake into this account's launcher, or `nil` when the
    /// original has no version to compare against.
    private func stalenessCheck(appURL: URL, account: Account) -> StalenessCheck? {
        guard let stamp = Self.versionStamp(at: appURL) else { return nil }
        return StalenessCheck(
            sourceApp: appURL.standardizedFileURL.path, versionStamp: stamp,
            accountID: account.id)
    }

    // MARK: - Strategy: Electron / Chromium

    private func launchElectron(
        appURL: URL,
        binaryPath: String,
        slug: String,
        account: Account,
        bubbleCount: Int = 2
    ) async throws -> AppInstance {
        // A default-profile account gets the same wrapper — its own name and
        // icon — but no directory of its own, so the app opens exactly as it
        // would from Finder.
        let userDataDir: URL?
        if account.usesDefaultProfile {
            userDataDir = nil
        } else {
            let dir = dataDirectory(slug: slug, account: account)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            userDataDir = dir
        }

        // Build a stub wrapper .app so macOS shows a separate Dock icon.
        //
        // Chromium browsers are signed with library-validation: copying the
        // real bundle and re-signing it ad-hoc makes macOS refuse to launch
        // the copy. Electron apps tolerate the copy but the user still wants
        // an identifiable icon. The wrapper solves both:
        //
        //   Contents/
        //     Info.plist          — unique bundle ID + display name
        //     MacOS/launcher      — shell script that exec's the real binary
        //     Resources/icon.icns — branded icon
        //
        // It's kilobytes, not gigabytes, and it doesn't touch the original
        // code signature at all.
        let accountDir = bundleRoot.appendingPathComponent(
            "\(slug)-\(account.isolationKey)", isDirectory: true
        )
        let fm = FileManager.default
        try fm.createDirectory(at: accountDir, withIntermediateDirectories: true)

        let safeFallback = Self.safeWrapperName(account.name, fallback: slug)
        let wrapperURL = wrapperLocation(in: accountDir, fallbackName: safeFallback)
        let home = try privateHome(for: appURL, slug: slug, account: account)

        // The wrapper is rebuilt only when something it contains changed.
        //
        // It used to be deleted — the whole account directory with it — and
        // written again on every single launch. A pinned Dock tile points at a
        // bundle; deleting that bundle out from under LaunchServices is
        // precisely how a tile becomes a question mark, and it happened every
        // time the account was opened. Reusing it also skips re-rendering and
        // re-writing an icon that was already correct.
        //
        // The same inputs as a bundle copy, plus the two things only a wrapper
        // has: which binary it exec's and which profile it passes.
        let fingerprintURL = accountDir.appendingPathComponent(".doublebubble-fingerprint")
        let fingerprint = copyFingerprint(
            appURL: appURL, account: account,
            bakedArgument: [binaryPath, userDataDir?.path ?? "default"].joined(separator: "\u{0}"),
            bubbleCount: bubbleCount, homeDir: home)

        // The executable, not just the directory: an unconditional rebuild used
        // to paper over a wrapper left half-written by a crash or a full disk,
        // and reusing one would now launch it.
        let launcher = wrapperURL.appendingPathComponent("Contents/MacOS/launcher")
        let intact = fm.isExecutableFile(atPath: launcher.path)
            && fm.fileExists(atPath: wrapperURL.appendingPathComponent("Contents/Info.plist").path)

        if !intact || (try? String(contentsOf: fingerprintURL, encoding: .utf8)) != fingerprint {
            try buildStubWrapper(
                at: wrapperURL,
                realBinary: binaryPath,
                userDataDir: userDataDir,
                appURL: appURL,
                account: account,
                bubbleCount: bubbleCount,
                homeDir: home,
                staleness: stalenessCheck(appURL: appURL, account: account)
            )
            try? fingerprint.write(to: fingerprintURL, atomically: true, encoding: .utf8)
            // Written in place, so the path never stopped existing — but its
            // name and icon just changed, and LaunchServices is still holding
            // the old ones.
            registerWithLaunchServices(wrapperURL)
        }

        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.environment = Self.launchEnvironment

        let app: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(at: wrapperURL, configuration: config) { app, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let app = app {
                    continuation.resume(returning: app)
                } else {
                    continuation.resume(throwing: LaunchError.launchFailed)
                }
            }
        }

        let inst = AppInstance(id: UUID(), accountId: account.id,
                               pid: app.processIdentifier,
                               bundleCopyURL: wrapperURL,
                               launchedAt: Date(),
                               strategy: .electronFlag(binaryPath: binaryPath))
        ProcessMonitor.shared.registerApp(pid: inst.pid)
        return inst
    }

    /// Where this account's wrapper lives — and, once anything may have
    /// pinned it, where it has to stay.
    ///
    /// A wrapper already there keeps its name whatever that name is, including
    /// the one an earlier version derived from the account's. Renaming an
    /// account used to move the bundle, which left a pinned tile pointing at a
    /// path that no longer existed; the name shown in the Dock and in Finder
    /// comes from `CFBundleDisplayName` inside, which is rewritten anyway, so
    /// nothing is gained by moving the file and a pin is lost by it.
    ///
    /// More than one is not a state this writes, but toggling the per-account
    /// Dock icon switches this account between a wrapper and a full copy, and
    /// a leftover from the other shape has no business being launched. Extras
    /// are unregistered before they go, for the same reason as everything else
    /// here.
    func wrapperLocation(in accountDir: URL, fallbackName: String) -> URL {
        let fm = FileManager.default
        let accountBase = accountDir.standardizedFileURL
        let bundles = ((try? fm.contentsOfDirectory(atPath: accountDir.path)) ?? [])
            .filter {
                $0.hasSuffix(".app")
                    && !$0.contains("/")
                    && !$0.contains("\0")
                    && $0 != "."
                    && $0 != ".."
            }
            .sorted()
        if let first = bundles.first {
            for extra in bundles.dropFirst() {
                let extraURL = accountDir.appendingPathComponent(extra)
                guard extraURL.standardizedFileURL.deletingLastPathComponent() == accountBase else { continue }
                Self.unregister(bundleAt: extraURL.path)
                try? fm.removeItem(at: extraURL)
            }
            let firstURL = accountDir.appendingPathComponent(first)
            if firstURL.standardizedFileURL.deletingLastPathComponent() == accountBase {
                return firstURL
            }
        }
        let safeName = Self.safeWrapperName(fallbackName)
        let candidate = accountDir.appendingPathComponent("\(safeName).app")
        if candidate.standardizedFileURL.deletingLastPathComponent() == accountBase {
            return candidate
        }
        return accountDir.appendingPathComponent("Account.app")
    }

    /// Assembles a minimal .app wrapper that exec's another binary.
    ///
    /// The wrapper is a legitimate macOS app bundle — it has a unique bundle
    /// ID, a branded icon, and an executable. The executable is a tiny shell
    /// script that `exec`s the real binary with `--user-data-dir`, so from
    /// the kernel's standpoint the process *becomes* Chrome (or VS Code,
    /// etc.) the instant `exec` completes.
    private func buildStubWrapper(
        at wrapperURL: URL,
        realBinary: String,
        userDataDir: URL?,
        appURL: URL,
        account: Account,
        bubbleCount: Int = 2,
        homeDir: URL? = nil,
        staleness: StalenessCheck? = nil
    ) throws {
        let fm = FileManager.default
        let contentsDir = wrapperURL.appendingPathComponent("Contents")
        let macosDir = contentsDir.appendingPathComponent("MacOS")
        let resourcesDir = contentsDir.appendingPathComponent("Resources")
        try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

        // 1. Shell launcher that exec's the real binary.
        //
        // With no directory the app is left on the profile it normally uses —
        // that's the "default profile" account, which exists so the ordinary
        // profile can be launched from here too, with its own name and icon,
        // rather than through the app's shared Dock tile.
        let launcherPath = macosDir.appendingPathComponent("launcher")
        let script = Self.wrapperScript(
            realBinary: realBinary,
            isolationArguments: userDataDir.map {
                Self.isolationArguments(
                    flag: "--user-data-dir", separateValue: false, dataDirectory: $0.path)
            } ?? [],
            extraArguments: account.effectiveLaunchArguments,
            homeDir: homeDir?.path,
            staleness: staleness)
        try script.write(to: launcherPath, atomically: true, encoding: .utf8)
        // chmod +x
        try fm.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: launcherPath.path
        )

        // 2. Info.plist
        let bundleID = (bundleID(for: appURL) ?? "unknown")
        let plist: [String: Any] = [
            "CFBundleIdentifier": "\(bundleID).doublebubble.\(account.isolationKey)",
            "CFBundleDisplayName": account.name,
            "CFBundleName": account.name,
            "CFBundleExecutable": "launcher",
            "CFBundleIconFile": IconFactory.iconName,
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "LSUIElement": false,
            "NSHighResolutionCapable": true,
        ]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0
        )
        try plistData.write(to: contentsDir.appendingPathComponent("Info.plist"))

        // 3. Branded icon
        try? IconFactory.brand(
            bundle: wrapperURL,
            baseIcon: IconFactory.baseIcon(forBundle: appURL),
            tint: account.nsColor,
            initial: account.initial,
            accountImage: account.icon,
            bubbleCount: max(2, bubbleCount),
            accent: account.accent
        )

        // 4. Sign the wrapper ad-hoc (it's our own code, not Apple's)
        codesign(path: wrapperURL.path, deep: true)
    }

    // MARK: - Strategy: JetBrains

    private func launchJetBrains(
        binaryPath: String, slug: String, account: Account
    ) async throws -> AppInstance {
        let profileDir = dataDirectory(slug: slug, account: account)
        let configDir  = profileDir.appendingPathComponent("config")
        let systemDir  = profileDir.appendingPathComponent("system")
        let pluginsDir = profileDir.appendingPathComponent("plugins")
        let logsDir    = profileDir.appendingPathComponent("logs")
        for dir in [configDir, systemDir, pluginsDir, logsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let propsFile = profileDir.appendingPathComponent("idea.properties")
        let propsContent = """
        idea.config.path=\(configDir.path)
        idea.system.path=\(systemDir.path)
        idea.plugins.path=\(pluginsDir.path)
        idea.log.path=\(logsDir.path)
        """
        try propsContent.write(to: propsFile, atomically: true, encoding: .utf8)

        var env = ProcessInfo.processInfo.environment
        env["IDEA_PROPERTIES"] = propsFile.path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = account.effectiveLaunchArguments
        process.environment = env
        try process.run()

        try await Task.sleep(nanoseconds: 1_000_000_000)  // 1s

        guard process.isRunning || process.processIdentifier > 0 else {
            throw LaunchError.launchFailed
        }

        let inst = AppInstance(id: UUID(), accountId: account.id,
                               pid: process.processIdentifier,
                               bundleCopyURL: profileDir,
                               launchedAt: Date(),
                               strategy: .jetbrains(binaryPath: binaryPath))
        ProcessMonitor.shared.registerProcess(process, pid: inst.pid)
        return inst
    }

    // MARK: - Strategy: Config Dir flag

    private func launchConfigDir(
        binaryPath: String, flag: String, separateValue: Bool,
        slug: String, account: Account
    ) async throws -> AppInstance {
        let configDir = dataDirectory(slug: slug, account: account)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        // Same order as the launcher scripts: the account's own arguments,
        // then the isolation flag.
        process.arguments = account.effectiveLaunchArguments
            + Self.isolationArguments(
                flag: flag, separateValue: separateValue, dataDirectory: configDir.path)
        process.environment = ProcessInfo.processInfo.environment
        try process.run()

        try await Task.sleep(nanoseconds: 800_000_000)  // 0.8s

        guard process.isRunning || process.processIdentifier > 0 else {
            throw LaunchError.launchFailed
        }

        let inst = AppInstance(id: UUID(), accountId: account.id,
                               pid: process.processIdentifier,
                               bundleCopyURL: configDir,
                               launchedAt: Date(),
                               strategy: .configDir(binaryPath: binaryPath, flag: flag,
                                                    separateValue: separateValue))
        ProcessMonitor.shared.registerProcess(process, pid: inst.pid)
        return inst
    }

    // MARK: - Strategy: Bundle Copy (native apps)

    private func launchViaBundleCopy(
        appURL: URL, slug: String, account: Account,
        workdir: (flag: String, separateValue: Bool)? = nil,
        bubbleCount: Int = 2
    ) async throws -> AppInstance {
        // One directory per account — never a shared "bundle-A".
        let accountDir = bundleRoot.appendingPathComponent(
            "\(slug)-\(account.isolationKey)", isDirectory: true
        )
        let rawAppName = appURL.deletingPathExtension().lastPathComponent
        let appName = Self.safeWrapperName(rawAppName, fallback: slug)
        let copyURL = accountDir.appendingPathComponent(appName + ".app")
        let fingerprintURL = accountDir.appendingPathComponent(".doublebubble-fingerprint")

        // The isolation flag is baked into the copy rather than passed on the
        // command line, so that it applies however the copy is started. See
        // `bakeIsolationFlag`.
        let isolationArguments = workdir.map { w in
            Self.isolationArguments(
                flag: w.flag, separateValue: w.separateValue,
                dataDirectory: dataDirectory(slug: slug, account: account).path)
        } ?? []
        let bakedArgument = Self.fingerprintForm(ofIsolationArguments: isolationArguments)
        let homeDir = try privateHome(for: appURL, slug: slug, account: account)
        let fingerprint = copyFingerprint(
            appURL: appURL, account: account, bakedArgument: bakedArgument,
            bubbleCount: bubbleCount, homeDir: homeDir)

        // Reusing an up-to-date copy, instead of rebuilding unconditionally on
        // every single launch, is what lets a Screen Recording or Accessibility
        // grant survive a Stop/Open. Both are tied by macOS to this exact
        // re-signed copy's identity — rebuild it (fresh ad-hoc signature) and
        // the grant is still checked in System Settings, pointing at a copy
        // that no longer exists, while the new one silently starts unauthorized.
        // Anything that would actually change what's baked into the copy — the
        // source app updating, or the account's name/color/picture changing —
        // still gets a full rebuild.
        let fm = FileManager.default
        let canReuse = fm.fileExists(atPath: copyURL.path)
            && (try? String(contentsOf: fingerprintURL, encoding: .utf8)) == fingerprint

        if !canReuse {
            try? fm.removeItem(at: accountDir)
            try fm.createDirectory(at: accountDir, withIntermediateDirectories: true)
            try fm.copyItem(at: appURL, to: copyURL)

            removeQuarantine(from: copyURL)

            let plistURL = copyURL.appendingPathComponent("Contents/Info.plist")
            try patchInfoPlist(at: plistURL, displayName: account.name, key: account.isolationKey)

            // Bake the isolation flag in before signing, for the same reason as
            // the icon: this rewrites Info.plist and adds an executable.
            // A private home is baked in for exactly the same reason as the
            // flag: a copy started from a pinned tile never sees anything we
            // would have passed at launch, and a copy that opens on the shared
            // login is the bug this exists to fix.
            //
            // Launch arguments are a third reason for the shim, and on their
            // own a sufficient one: a plain `.bundleCopy` app has no flag and
            // usually no private home, and used to get no shim at all. It goes
            // through the very same path — shim as `CFBundleExecutable`, real
            // binary signed explicitly below — so there is one shape of baked
            // copy, not two.
            //
            // And a fourth: the staleness check (see `StalenessCheck`), which
            // every copy gets whenever the original has a version to compare
            // with — so in practice every copy now has the shim.
            let extraArguments = account.effectiveLaunchArguments
            let staleness = stalenessCheck(appURL: appURL, account: account)
            var realBinary: URL?
            if staleness != nil || !isolationArguments.isEmpty || homeDir != nil
                || !extraArguments.isEmpty {
                realBinary = try bakeIsolationFlag(
                    into: copyURL, isolationArguments: isolationArguments,
                    extraArguments: extraArguments, homeDir: homeDir,
                    staleness: staleness)
            }

            // Brand the Dock tile before signing — editing resources afterwards
            // would invalidate the signature. A failure here is cosmetic, so the
            // launch carries on with the original artwork.
            try? IconFactory.brand(
                bundle: copyURL,
                baseIcon: IconFactory.baseIcon(forBundle: appURL),
                tint: account.nsColor,
                initial: account.initial,
                accountImage: account.icon,
                bubbleCount: max(2, bubbleCount),
                accent: account.accent
            )

            resignBundle(at: copyURL, alsoSigning: realBinary)

            // Written last, only once everything above actually succeeded — a
            // build that crashed or threw partway through must never be mistaken
            // for a reusable one on the next launch.
            try? fingerprint.write(to: fingerprintURL, atomically: true, encoding: .utf8)
        }

        // Re-signing dropped the sandbox entitlement, so the copy may be
        // pointed at a directory of our choosing — which `bakeIsolationFlag`
        // has already written into it. Without that the copies share one
        // support folder and the second exits on the first one's lock; the
        // directory itself still has to exist before the app opens.
        if workdir != nil {
            try FileManager.default.createDirectory(
                at: dataDirectory(slug: slug, account: account),
                withIntermediateDirectories: true)
        }

        // Opened as a bundle, not by running the binary with the flag appended:
        // the flag now lives inside the copy, so this is the very same launch a
        // Dock click performs. Anything that only worked when Double Bubble
        // passed the flag itself would be a bug users hit the moment they pin
        // the copy — this way there is no separate path left to diverge.
        //
        // Use async-compatible completion handler bridge (no semaphore!)
        let app: NSRunningApplication = try await withCheckedThrowingContinuation { continuation in
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.environment = Self.launchEnvironment
            NSWorkspace.shared.openApplication(at: copyURL, configuration: config) { app, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let app = app {
                    continuation.resume(returning: app)
                } else {
                    continuation.resume(throwing: LaunchError.launchFailed)
                }
            }
        }

        let inst = AppInstance(id: UUID(), accountId: account.id,
                               pid: app.processIdentifier,
                               bundleCopyURL: copyURL,
                               launchedAt: Date(),
                               strategy: workdir.map {
                                   .copyThenFlag(flag: $0.flag,
                                                 separateValue: $0.separateValue)
                               } ?? .bundleCopy)
        ProcessMonitor.shared.registerApp(pid: inst.pid)
        return inst
    }

    // MARK: - Terminate

    func terminate(instance: AppInstance) {
        ProcessMonitor.shared.unregister(pid: instance.pid)

        if let app = NSRunningApplication(processIdentifier: instance.pid) {
            app.terminate()
        } else {
            kill(instance.pid, SIGTERM)
        }

        switch instance.strategy {
        case .electronFlag:
            // Drop the wrapper (kilobytes, rebuilt on next launch — nothing
            // worth keeping). The account's data lives in ~/.double_bubble/data
            // and stays.
            let wrapperDir = instance.bundleCopyURL.deletingLastPathComponent()
            let canonicalRoot = bundleRoot.resolvingSymlinksInPath().standardizedFileURL
            let canonicalTarget = wrapperDir.resolvingSymlinksInPath().standardizedFileURL
            let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
            guard canonicalTarget.path.hasPrefix(rootPrefix) else { break }
            let pid = instance.pid
            DispatchQueue.global(qos: .utility).async {
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline && kill(pid, 0) == 0 {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                try? FileManager.default.removeItem(at: wrapperDir)
            }
        case .bundleCopy, .copyThenFlag:
            // Kept, not dropped: launchViaBundleCopy reuses this exact copy
            // on the next launch when the source app hasn't updated. Deleting
            // it here meant every Stop/Open rebuilt it from scratch with a
            // fresh ad-hoc signature — invisible most of the time, except that
            // macOS ties Screen Recording/Accessibility grants to that
            // signature, so a grant given to this copy silently stopped
            // applying the moment it was rebuilt, while System Settings kept
            // showing it as on. cleanUpOrphanedBundles still reclaims this
            // once the account itself is removed from the library.
            break
        case .jetbrains, .configDir:
            break // preserve user data for next session
        }
    }

    // MARK: - Private Helpers

    private func removeQuarantine(from url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        p.arguments = ["-rd", "com.apple.quarantine", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
    }

    /// Name of the shim installed as the copy's `CFBundleExecutable`.
    /// Prefixed so it can never collide with the app's own executable.
    private static let launcherName = "doublebubble-launcher"

    /// Wraps `'` in a POSIX-safe single-quoted string.
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - The two launcher scripts
    //
    // Pure, so what ends up in a file that runs on every Open can be read in
    // a test instead of inside a signed bundle. Every value is single-quoted
    // on its way in — the executable name comes from a third-party
    // Info.plist, the paths from the filesystem, and the extra arguments from
    // whatever someone typed.
    //
    // The order is the one that was measured working by hand before this
    // existed: the account's own arguments first, the isolation flag after
    // them, whatever the caller passed last.

    private static func scriptWords(
        isolationArguments: [String], extraArguments: [String]
    ) -> String {
        (extraArguments + isolationArguments).map { " " + shellQuoted($0) }.joined()
    }

    private static func homeLines(_ homeDir: String?) -> String {
        homeDir.map { "HOME=\(shellQuoted($0))\nexport HOME\n" } ?? ""
    }

    // MARK: Staleness

    /// What a launcher needs in order to notice, on a launch Double Bubble did
    /// not perform, that the copy it is about to start is older than the
    /// application it was copied from.
    ///
    /// A copy is only ever rebuilt by `launchViaBundleCopy`, which runs when
    /// an account is opened *through Double Bubble*. A copy pinned in the Dock
    /// is started by launchd with Double Bubble nowhere in the picture, and
    /// the copy cannot update itself: its signature is ad-hoc and its own
    /// updater directory stays empty. Measured on this machine: a Claude copy
    /// sat on 2.26454.0 for a day after /Applications/Claude.app had moved to
    /// 2.31226.0, because it had only ever been started from the Dock.
    ///
    /// So the launcher reads the original's version at every start and, when
    /// it no longer matches what was baked in here, hands the launch to
    /// Double Bubble through `doublebubble://open?account=…` — the same path a
    /// click on the account takes, which rebuilds the copy and starts it.
    struct StalenessCheck: Equatable {
        /// The original application bundle the copy was made from.
        var sourceApp: String
        /// `versionStamp(at:)` of that bundle at the moment the copy was built.
        var versionStamp: String
        var accountID: UUID
        /// Double Bubble's own identifier, for `open -b`.
        var bundleID: String = "com.doublebubble.app"
    }

    /// Set in the environment of every launch Double Bubble performs itself,
    /// so the launcher knows this start already went through the rebuild and
    /// does not hand it back — a copy that did would never start at all.
    static let launchedByDoubleBubbleVariable = "DOUBLEBUBBLE_LAUNCHED"

    /// The version of a bundle exactly as the launcher's `PlistBuddy` calls
    /// print it: the short version, then the build, each on its own line,
    /// each omitted when missing. `nil` when the bundle has neither, which
    /// leaves nothing to compare.
    static func versionStamp(at appURL: URL) -> String? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        let parts = [plist["CFBundleShortVersionString"], plist["CFBundleVersion"]]
            .compactMap { $0 as? String }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// The lines that compare the original's version with the baked one and
    /// hand a stale launch to Double Bubble. Empty when there is no check.
    ///
    /// `PlistBuddy` rather than `defaults`: it reads the file in front of it
    /// and exits, with no preferences daemon to wait on, and it lives at an
    /// absolute path, so it is there whatever `PATH` a Dock launch arrives
    /// with. `open` *is* looked up on `PATH` — launchd gives every Dock launch
    /// the standard one — and if it cannot be found, or Double Bubble is not
    /// installed for it to find, the line fails and the copy starts as it is:
    /// a stale copy is better than none. The same when the original is gone.
    /// The shell variables are not exported, so the application sees nothing
    /// of this.
    private static func stalenessLines(_ check: StalenessCheck?) -> String {
        guard let check else { return "" }
        let plist = shellQuoted(check.sourceApp + "/Contents/Info.plist")
        let url = shellQuoted(DeepLink.openURL(accountID: check.accountID))
        return """
        if [ -z "$\(launchedByDoubleBubbleVariable)" ] && [ -x /usr/libexec/PlistBuddy ] && [ -r \(plist) ]; then
          DB_NOW=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \(plist) 2>/dev/null; /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \(plist) 2>/dev/null)
          if [ -n "$DB_NOW" ] && [ "$DB_NOW" != \(shellQuoted(check.versionStamp)) ]; then
            open -b \(shellQuoted(check.bundleID)) \(url) >/dev/null 2>&1 && exit 0
          fi
        fi

        """
    }

    /// The shim that takes a copy's place as `CFBundleExecutable`.
    ///
    /// The real executable is resolved relative to the shim rather than baked
    /// in as an absolute path, so the copy still works if it is ever moved.
    ///
    /// Without a `staleness` check the text is byte for byte what it was
    /// before one existed.
    static func launcherScript(
        realExecutable: String, isolationArguments: [String],
        extraArguments: [String], homeDir: String?,
        staleness: StalenessCheck? = nil
    ) -> String {
        let words = scriptWords(
            isolationArguments: isolationArguments, extraArguments: extraArguments)
        return """
        #!/bin/sh
        DIR=$(cd "$(dirname "$0")" && pwd)
        \(stalenessLines(staleness))\(homeLines(homeDir))exec "$DIR"/\(shellQuoted(realExecutable))\(words) "$@"
        """
    }

    /// The thin wrapper's executable: exec's the installed binary by its
    /// absolute path.
    ///
    /// The binary it runs is always the installed one, so what goes stale in
    /// a wrapper is only what was drawn and written into it. The check is
    /// still here so that a wrapper started from the Dock after an update
    /// comes back through Double Bubble like a copy does, and is rebuilt.
    static func wrapperScript(
        realBinary: String, isolationArguments: [String],
        extraArguments: [String], homeDir: String?,
        staleness: StalenessCheck? = nil
    ) -> String {
        let words = scriptWords(
            isolationArguments: isolationArguments, extraArguments: extraArguments)
        return """
        #!/bin/sh
        \(stalenessLines(staleness))\(homeLines(homeDir))exec \(shellQuoted(realBinary))\(words) "$@"
        """
    }

    /// Writes the isolation flag *into* the copy instead of passing it on the
    /// command line at launch.
    ///
    /// A flag passed by Double Bubble only exists for launches Double Bubble
    /// performs. Everything else that can start an app bundle — clicking a
    /// pinned Dock tile, Finder, Spotlight, `open`, a login item — runs the
    /// executable with no arguments at all, so the app fell back to its
    /// default profile: the user pinned their second account to the Dock,
    /// clicked it, and silently got their *first* account, sharing exactly the
    /// data the copy exists to keep apart. Pinning is a supported workflow
    /// (`cleanUpOrphanedBundles` deliberately spares pinned copies), so the
    /// flag has to be a property of the copy, not of one launch path.
    ///
    /// The copy's real executable stays where it is and a shim takes its place
    /// as `CFBundleExecutable`, exec'ing it with the flag already applied.
    /// Because the real binary is no longer the bundle's main executable,
    /// `codesign --deep` would leave it under the *vendor's* signature — and
    /// the vendor's entitlements are precisely what a `copyThenFlag` app like
    /// Claude Desktop is copied to shed (see `AppKnowledgeBase`). Its path is
    /// returned so `resignBundle` re-signs it ad-hoc explicitly.
    @discardableResult
    private func bakeIsolationFlag(
        into copyURL: URL, isolationArguments: [String], extraArguments: [String],
        homeDir: URL?, staleness: StalenessCheck? = nil
    ) throws -> URL {
        let contentsDir = copyURL.appendingPathComponent("Contents")
        let plistURL = contentsDir.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard var plist = try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
              let realExecName = plist["CFBundleExecutable"] as? String,
              realExecName != Self.launcherName else {
            throw LaunchError.plistReadFailed
        }

        let macosDir = contentsDir.appendingPathComponent("MacOS")
        let realBinary = macosDir.appendingPathComponent(realExecName)
        guard FileManager.default.isExecutableFile(atPath: realBinary.path) else {
            throw LaunchError.launchFailed
        }

        // Resolved relative to the shim rather than baked in as an absolute
        // path, so the copy still works if it is ever moved.
        //
        // The executable name comes out of a third-party Info.plist, so it is
        // single-quoted like any other untrusted value: interpolated bare into
        // a double-quoted word, a name containing `$(...)` would run as a
        // command every time the copy launched.
        let script = Self.launcherScript(
            realExecutable: realExecName, isolationArguments: isolationArguments,
            extraArguments: extraArguments, homeDir: homeDir?.path,
            staleness: staleness)
        let launcherURL = macosDir.appendingPathComponent(Self.launcherName)
        try script.write(to: launcherURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: launcherURL.path)

        plist["CFBundleExecutable"] = Self.launcherName
        let newData = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try newData.write(to: plistURL)

        return realBinary
    }

    // MARK: - Re-branding an existing copy

    /// Redraws an existing copy's Dock tile without rebuilding the copy.
    ///
    /// Branding only ever happened inside the launch path, so an icon setting
    /// changed nothing until the account was next opened. On this machine that
    /// meant tiles four days older than the settings that were supposed to
    /// describe them, and no way to tell from the app that anything was
    /// pending.
    ///
    /// Rewriting in place costs one re-sign — which the next Open would have
    /// paid anyway, now that the accent is part of the fingerprint — and saves
    /// that Open a full re-copy of several hundred megabytes.
    ///
    /// `false` when there is no copy yet. Nothing is wrong in that case: the
    /// first Open builds one with whatever the settings say then.
    @discardableResult
    func rebrandCopy(
        appURL: URL, appName: String, account: Account,
        bubbleCount: Int, workdir: (flag: String, separateValue: Bool)?
    ) -> Bool {
        let slug = Self.slug(for: appName)
        let accountDir = bundleRoot.appendingPathComponent(
            "\(slug)-\(account.isolationKey)", isDirectory: true
        )
        let copyURL = accountDir.appendingPathComponent(
            appURL.deletingPathExtension().lastPathComponent + ".app"
        )

        let fm = FileManager.default
        guard fm.fileExists(atPath: copyURL.path) else { return false }

        do {
            try IconFactory.brand(
                bundle: copyURL,
                baseIcon: IconFactory.baseIcon(forBundle: appURL),
                tint: account.nsColor,
                initial: account.initial,
                accountImage: account.icon,
                bubbleCount: max(2, bubbleCount),
                accent: account.accent
            )
        } catch {
            return false
        }

        resignBundle(at: copyURL, alsoSigning: bakedBinary(in: copyURL))

        // Kept in step deliberately. Without this the next Open would see a
        // stale fingerprint, throw the copy away and rebuild it from scratch —
        // for an icon that is already exactly right.
        let isolationArguments = workdir.map { w in
            Self.isolationArguments(
                flag: w.flag, separateValue: w.separateValue,
                dataDirectory: dataDirectory(slug: slug, account: account).path)
        } ?? []
        let bakedArgument = Self.fingerprintForm(ofIsolationArguments: isolationArguments)
        let homeDir: URL?
        let fingerprintValid: Bool
        do {
            homeDir = try privateHome(for: appURL, slug: slug, account: account)
            fingerprintValid = true
        } catch {
            homeDir = nil
            fingerprintValid = false
        }
        let fingerprint = copyFingerprint(
            appURL: appURL, account: account,
            bakedArgument: bakedArgument, bubbleCount: bubbleCount,
            homeDir: homeDir
        )
        // But only where the rebrand can vouch for it. It redrew the tile and
        // nothing else: if the copy was already out of date in some other way
        // — launch arguments edited since it was built, a rename, the app
        // updated — stamping it current would make the next Open reuse a copy
        // whose launcher still says the old thing, and nothing would ever
        // notice. Left stale, that Open rebuilds it, which is what was owed.
        let fingerprintURL = accountDir.appendingPathComponent(".doublebubble-fingerprint")
        let stored = try? String(contentsOf: fingerprintURL, encoding: .utf8)
        if fingerprintValid, Self.rebrandCovers(stored: stored, current: fingerprint) {
            try? fingerprint.write(to: fingerprintURL, atomically: true, encoding: .utf8)
        }

        // Both the Dock and Finder cache icons they have already read, and a
        // fresh modification date on its own does not clear that. Re-registering
        // the bundle is what makes LaunchServices read the new artwork; a tile
        // already pinned in the Dock can still hold its old picture until the
        // Dock next reloads, which is macOS's to decide, not ours.
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: copyURL.path)
        registerWithLaunchServices(copyURL)
        return true
    }

    /// Tells LaunchServices the bundle changed, so its icon is read again.
    ///
    /// No sudo and no `killall Dock`: `lsregister -f` on a single bundle in the
    /// user's own directory is the narrowest thing that works, and restarting
    /// someone's Dock to update a picture is not a trade this should make on
    /// their behalf.
    private func registerWithLaunchServices(_ bundle: URL) {
        runLSRegister(["-f", bundle.path])
    }

    /// Drops a bundle's registration before it is deleted.
    ///
    /// Deleting a bundle out from under LaunchServices leaves a registration
    /// pointing at nothing, and a Dock tile pinned to it turns into a question
    /// mark rather than picking the new copy up when one appears.
    static func unregister(bundleAt path: String) {
        shared.runLSRegister(["-u", path])
    }

    private func runLSRegister(_ arguments: [String]) {
        let lsregister = "/System/Library/Frameworks/CoreServices.framework"
            + "/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregister) else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsregister)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    /// The copy's real executable, once `bakeIsolationFlag` has demoted it from
    /// `CFBundleExecutable` to an ordinary file. Found by elimination — the
    /// plist no longer names it, and `--deep` does not re-sign it on its own.
    func bakedBinary(in copyURL: URL) -> URL? {
        let macos = copyURL.appendingPathComponent("Contents/MacOS")
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: macos.path)) ?? []).sorted()
        guard names.contains(Self.launcherName) else { return nil }
        let ignoredExtensions: Set<String> = ["framework", "dsym", "dylib", "so"]
        let candidates = names.filter { name in
            guard name != Self.launcherName, !name.hasPrefix(".") else { return false }
            let ext = (name as NSString).pathExtension.lowercased()
            guard !ignoredExtensions.contains(ext) else { return false }
            let path = macos.appendingPathComponent(name).path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
            return fm.isExecutableFile(atPath: path)
        }
        let bundleStem = copyURL.deletingPathExtension().lastPathComponent
        if let matchingBundle = candidates.first(where: { $0 == bundleStem }) {
            return macos.appendingPathComponent(matchingBundle)
        }
        return candidates.first.map { macos.appendingPathComponent($0) }
    }

    private func patchInfoPlist(at plistURL: URL, displayName: String, key: String) throws {
        let data = try Data(contentsOf: plistURL)
        guard var plist = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any] else {
            throw LaunchError.plistReadFailed
        }
        let orig = (plist["CFBundleIdentifier"] as? String) ?? "unknown"
        plist["CFBundleIdentifier"] = "\(orig).doublebubble.\(key)"
        plist["CFBundleDisplayName"] = displayName
        let newData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try newData.write(to: plistURL)
    }

    /// `alsoSigning` is the copy's real executable once `bakeIsolationFlag`
    /// has demoted it from `CFBundleExecutable` to an ordinary file in
    /// `Contents/MacOS`, which `--deep` no longer re-signs on its own. Signing
    /// it ad-hoc is what strips the vendor entitlements the copy has to shed.
    /// Re-signs a copy ad hoc: shallowly if that comes out valid, deeply if not.
    ///
    /// Signing deeply rewrites every nested Mach-O in the bundle, and on APFS
    /// that is what a copy actually costs. Measured on a 436 MB Electron app:
    /// `ditto` clones it in 0.12s for **zero** bytes, and the deep re-sign then
    /// spends **172 MB** breaking the clone's shared blocks apart — the whole
    /// price of an account, paid to re-sign frameworks nothing has touched.
    ///
    /// Nothing needs them re-signed. The vendor entitlements this exists to
    /// shed — Claude Desktop's `keychain-access-groups`, scoped by Anthropic's
    /// Team ID, which two copies of one signed bundle would otherwise share —
    /// live on the *main executable*, not on frameworks. Signing the demoted
    /// real binary and the bundle around it drops them just as completely:
    /// measured, the copy comes out `Signature=adhoc`, `TeamIdentifier=not
    /// set`, entitlements empty, `codesign --verify --deep --strict` clean, and
    /// it launches with every Electron helper loading under the vendor's own
    /// untouched signatures. Zero bytes.
    ///
    /// The deep path stays as a fallback rather than a deletion. It was right
    /// about *something* for some bundle shape, and one app that will not
    /// verify is worth 172 MB; an app that will not launch is not.
    private func resignBundle(at url: URL, alsoSigning realBinary: URL? = nil) {
        if let realBinary { codesign(path: realBinary.path) }
        if codesign(path: url.path) == 0, verifies(bundleAt: url) { return }

        let fm = FileManager.default
        for sub in ["Contents/Frameworks", "Contents/PlugIns"] {
            let dir = url.appendingPathComponent(sub)
            guard fm.fileExists(atPath: dir.path) else { continue }
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).forEach {
                codesign(path: dir.appendingPathComponent($0).path)
            }
        }
        if let realBinary { codesign(path: realBinary.path) }
        codesign(path: url.path, deep: true)
    }

    /// Whether a bundle's signature holds up on its own terms — the same check
    /// the updater runs on a downloaded release.
    private func verifies(bundleAt url: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--verify", "--deep", "--strict", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 0
    }

    @discardableResult
    private func codesign(path: String, deep: Bool = false) -> Int32 {
        var args = ["--force", "--sign", "-"]
        if deep { args.append("--deep") }
        args.append(path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus
    }
}

// MARK: - Errors

enum LaunchError: LocalizedError {
    case noAppSelected
    case plistReadFailed
    case launchFailed
    case sandboxedAppGroup
    case libraryValidation
    case privateHomePreparationFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAppSelected:   return "No application selected."
        case .plistReadFailed: return "Could not read Info.plist from the bundle."
        case .launchFailed:    return "Failed to launch. System apps and heavily sandboxed apps may not work."
        case .sandboxedAppGroup, .libraryValidation:
            return "This app can't be run twice by copying it."
        case .privateHomePreparationFailed(let detail):
            return "Could not prepare isolated home directory: \(detail)"
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .sandboxedAppGroup:
            return "It's sandboxed and keeps its data in a shared App Group. "
                 + "A second copy has to be re-signed, which drops the developer's "
                 + "team identity — macOS then blocks that copy from its own data, "
                 + "so it asks for access to another app's folder and never signs in."
        case .libraryValidation:
            return "It's signed with library validation, so macOS refuses to "
                 + "launch a re-signed copy at all. Browsers and other apps in "
                 + "this position almost always accept a data-directory flag "
                 + "instead — if this one does, add it to the knowledge base "
                 + "and no copy is needed."
        case .privateHomePreparationFailed:
            return "Double Bubble aborted the launch so this app would not read or write your real home directory."
        default:
            return nil
        }
    }
}
