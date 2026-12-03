import SwiftUI
import AppKit
import Combine

/// The app's data layer: a list of managed apps, each with its own accounts,
/// plus the in-memory record of which accounts are currently running.
final class AppLibrary: ObservableObject {

    @Published var apps: [ManagedApp] = [] {
        didSet { save() }
    }

    /// accountID -> running instance. In-memory only; a relaunch starts clean.
    @Published var instances: [UUID: AppInstance] = [:]

    /// Saved batch recipes. Deliberately app-agnostic — see `AccountPreset`.
    @Published var presets: [AccountPreset] = [] {
        didSet { savePresets() }
    }

    /// True when XCTest is in the process — the test bundle is hosted by this
    /// app, so this class is built and run by the test runner too.
    static let isRunningTests = NSClassFromString("XCTestCase") != nil

    /// Set when the library was present but could not be read.
    ///
    /// Nothing is deleted and nothing is overwritten while this is set — see
    /// `init`. A flag rather than a sentence because `init` is not on the main
    /// actor and `L()` is; the window says it in words.
    @Published private(set) var loadFailed = false

    /// A copy on disk built from an older version of its application than the
    /// one installed now.
    struct StaleCopy: Equatable {
        /// The version baked into the copy, from its fingerprint.
        var copyVersion: String
        /// The version the original is on now.
        var sourceVersion: String
    }

    /// Accounts whose copy is behind the application it was copied from,
    /// keyed by account id. See `refreshStaleAccounts`.
    @Published private(set) var staleAccounts: [UUID: StaleCopy] = [:]

    /// Accounts whose launch is in progress. A second `open` for the same
    /// account while the first is still copying would start a second copy on
    /// top of the first, deleting the directory under it — and a URL can
    /// arrive twice.
    private var opening: Set<UUID> = []

    /// A copy of the library beside the data it describes.
    ///
    /// The library lived in one place, `UserDefaults`, in about four kilobytes
    /// — while describing gigabytes of logins and profiles that are useless
    /// without it. A second copy costs nothing and is written on every save.
    static var backupURL: URL {
        URL(fileURLWithPath: NSString(string: "~/.double_bubble/library.json").expandingTildeInPath)
    }

    private let storeKey = "com.doublebubble.library"
    private let legacyKey = "com.doublebubble.profiles"
    private let presetKey = "com.doublebubble.presets"
    private let privateHomePathsKey = "com.doublebubble.privateHomePaths"
    private let appBundleIDsKey = "com.doublebubble.appBundleIDs"
    private let pendingCleanupsKey = "com.doublebubble.pendingCleanups"

    // Resolving a bookmark and reading an icon are syscalls, and both are
    // touched from view bodies — cache them per app.
    private var urlCache: [UUID: URL] = [:]
    private var iconCache: [UUID: NSImage] = [:]
    private var artworkCache: [UUID: NSImage] = [:]
    private var strategyCache: [UUID: LaunchStrategy] = [:]
    private var sandboxCache: [UUID: LaunchEngine.SandboxInfo] = [:]
    private var libraryValidationCache: [UUID: Bool] = [:]

    /// Persisted per-app isolation metadata so cleanup (such as deleting or
    /// clearing a ShadowHome) still works after the original `.app` is deleted.
    private var privateHomePathsMetadata: [String: [String]] = [:]
    private var bundleIDMetadata: [String: String] = [:]

    private let cleanupLock = NSLock()
    private let cleanupGroup = DispatchGroup()
    private var isTerminating = false
    private var activeCleanupItems: [PendingCleanup] = []

    private var cancellables = Set<AnyCancellable>()

    init() {
        // Absent and unreadable are not the same thing, and treating them the
        // same was a way to lose everything.
        //
        // A library that fails to decode used to fall through to the legacy
        // migration, which returns an empty list, and then `save()` wrote that
        // emptiness over the bytes that had failed to parse. The three sweeps
        // below then ran with no keys at all, read every real account as an
        // orphan, and trashed a gigabyte of logins — while the mapping that
        // would have explained them was already overwritten.
        //
        // So: read the preferences, fall back to the copy on disk, and if the
        // data was there and neither could be read, change nothing. No save,
        // no sweep, and a message saying so.
        switch Self.load(
            stored: UserDefaults.standard.data(forKey: storeKey),
            backup: try? Data(contentsOf: Self.backupURL),
            backupExists: FileManager.default.fileExists(atPath: Self.backupURL.path)
        ) {
        case .decoded(let decoded):
            apps = decoded
        case .recovered(let decoded):
            apps = decoded
            save()          // the copy was good and the preferences were not
        case .unreadable:
            loadFailed = true
            apps = []
        case .fresh:
            // Property observers don't fire from init, so persist explicitly.
            apps = Self.migrateFromLegacyProfiles(key: legacyKey)
            save()
        }

        if !Self.isRunningTests {
            loadAppMetadata()
        }

        if let data = UserDefaults.standard.data(forKey: presetKey),
           let decoded = try? JSONDecoder().decode([AccountPreset].self, from: data) {
            presets = decoded
        }

        // Unit tests run with this app as their host, so every `xcodebuild
        // test` constructs this against the real library on a real machine —
        // and these three sweeps delete: application copies, data folders, and
        // the sign-ins inside private homes, on the strength of one key set.
        // Whatever the risk of that is at launch, it is not a risk worth
        // taking because somebody pressed ⌘U.
        // `loadFailed` means the key set below would be a lie, and these
        // sweeps act on it by deleting.
        if !Self.isRunningTests, !loadFailed {
            for app in apps {
                if let url = url(for: app) {
                    recordAppMetadata(for: app, url: url)
                }
            }
            drainPersistedCleanups()
            let isolationKeys = Set(apps.flatMap { $0.accounts.map(\.isolationKey) })
            LaunchEngine.shared.cleanUpOrphanedBundles(keeping: isolationKeys)
            LaunchEngine.shared.cleanUpOrphanedData(keeping: isolationKeys)
            LaunchEngine.shared.cleanUpOrphanedHomes(keeping: isolationKeys)
        }
        adoptRunningInstances()
        pruneDeadInstances()

        // Read-only: a few Info.plists and fingerprint files. Not under tests
        // for the same reason as the sweeps — nothing hosted by the test
        // runner should look at the operator's real copies.
        if !Self.isRunningTests, !loadFailed {
            refreshStaleAccounts()
            // An update usually lands while this app is in the background;
            // coming back to it is the moment the notice is worth having.
            NotificationCenter.default
                .publisher(for: NSApplication.didBecomeActiveNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshStaleAccounts() }
                .store(in: &cancellables)
        }
    }

    // MARK: - Stale copies

    /// Compares what a copy's fingerprint says it was built from with what
    /// the original is now. `nil` when there is no copy, no readable
    /// original, or nothing between them.
    ///
    /// The version is the first component of the fingerprint, which is the
    /// one thing about its layout that may never change — see
    /// `LaunchEngine.copyFingerprint`.
    static func staleCopy(fingerprintURL: URL, sourceApp: URL) -> StaleCopy? {
        guard let stored = try? String(contentsOf: fingerprintURL, encoding: .utf8),
              let copyVersion = stored.components(separatedBy: "\u{0}").first,
              !copyVersion.isEmpty,
              let sourceVersion = LaunchEngine.bundleVersion(at: sourceApp),
              copyVersion != sourceVersion
        else { return nil }
        return StaleCopy(copyVersion: copyVersion, sourceVersion: sourceVersion)
    }

    /// Re-reads every full copy's fingerprint against its original.
    ///
    /// Only the strategies that copy the *binary* are looked at. A thin
    /// wrapper runs the installed binary whatever its fingerprint says, so a
    /// notice about it being behind would be describing a picture, not a
    /// build. Nothing is rebuilt from here, ever: a rebuild deletes the
    /// directory, and a stale copy may be running out of it right now. The
    /// next Open rebuilds a stopped one; a running one is told to close.
    func refreshStaleAccounts() {
        var found: [UUID: StaleCopy] = [:]
        for app in apps {
            switch strategy(for: app) {
            case .bundleCopy, .copyThenFlag: break
            default: continue
            }
            guard let source = url(for: app) else { continue }
            for account in app.accounts {
                guard let folder = bundleCopyFolder(for: app, account: account) else { continue }
                let fingerprint = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
                    .appendingPathComponent(".doublebubble-fingerprint")
                if let stale = Self.staleCopy(fingerprintURL: fingerprint, sourceApp: source) {
                    found[account.id] = stale
                }
            }
        }
        if found != staleAccounts { staleAccounts = found }
    }

    /// Drops records for copies that exited on their own — the user quitting a
    /// second copy with ⌘Q, or it crashing. Without this the record outlives
    /// the process and blocks the next launch.
    private func pruneDeadInstances() {
        ProcessMonitor.shared.$runningPIDs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] live in
                guard let self else { return }
                let dead = self.instances.filter { !live.contains($0.value.pid) }
                guard !dead.isEmpty else { return }
                for (accountID, _) in dead {
                    self.instances[accountID] = nil
                    // Anything reaching here died on its own: `stop(account:)`
                    // clears the record before the process goes, so a copy the
                    // user stopped is never in this set. Nothing else in the
                    // interface distinguishes "you stopped it" from "it
                    // crashed" — the row simply goes quiet either way.
                    self.announceUnexpectedExit(of: accountID)
                }
            }
            .store(in: &cancellables)
    }

    /// Re-attaches to copies still running from a previous session.
    ///
    /// `instances` lives in memory only, so quitting Double Bubble while a
    /// second copy is open used to orphan it: the UI reported "Not running"
    /// while the process was very much alive, and Stop could no longer reach it.
    private func adoptRunningInstances() {
        let found = LaunchEngine.shared.discoverRunningInstances()
        guard !found.isEmpty else { return }

        for app in apps {
            for account in app.accounts {
                guard let running = found[account.isolationKey] else { continue }
                instances[account.id] = AppInstance(
                    id: UUID(),
                    accountId: account.id,
                    pid: running.pid,
                    bundleCopyURL: running.url,
                    launchedAt: running.launchedAt,
                    strategy: strategy(for: app) ?? .bundleCopy
                )
                ProcessMonitor.shared.registerApp(pid: running.pid)
            }
        }
    }

    /// Tells the user about a copy that quit without being asked to.
    private func announceUnexpectedExit(of accountID: UUID) {
        for app in apps {
            guard let account = app.account(accountID) else { continue }
            NotificationService.notifyUnexpectedExit(
                accountName: account.name, appName: app.name, accountID: accountID
            )
            return
        }
    }

    // MARK: - Persistence

    /// Writes the library to both places it lives.
    ///
    /// Refuses to write while `loadFailed` is set: whatever is in memory then
    /// is not the user's library, and saving it would destroy the thing that
    /// could not be read.
    private func save() {
        // The tests are hosted by the real app, so `apps` here is the operator's real library.
        // Re-encoding it through whatever build is under test would drop every field that build
        // does not know (an older checkout would erase launch arguments).
        guard !Self.isRunningTests else { return }
        guard !loadFailed, let data = try? JSONEncoder().encode(apps) else { return }
        UserDefaults.standard.set(data, forKey: storeKey)

        try? FileManager.default.createDirectory(
            at: Self.backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.backupURL, options: .atomic)
    }

    private func savePresets() {
        guard let data = try? JSONEncoder().encode(presets) else { return }
        UserDefaults.standard.set(data, forKey: presetKey)
    }

    /// Drops everything derived from an app's bundle.
    ///
    /// Needed whenever the bundle underneath changes identity — relocating the
    /// app is the case that matters. Leaving the caches would keep the old
    /// icon, the old strategy and, worst of all, the old resolved URL, so the
    /// repair would appear to do nothing.
    func invalidateCaches(for id: ManagedApp.ID) {
        urlCache[id] = nil
        iconCache[id] = nil
        artworkCache[id] = nil
        strategyCache[id] = nil
        sandboxCache[id] = nil
        libraryValidationCache[id] = nil
        if let app = app(id), let url = url(for: app) {
            recordAppMetadata(for: app, url: url)
        }
    }

    /// One-time upgrade from the old two-slot model.
    ///
    /// If both slots pointed at the same app, they become two accounts of one
    /// app — which is what the user actually had. If they pointed at different
    /// apps, each becomes its own app and gains a second account.
    /// What to do with what was found in the two places the library lives.
    ///
    /// Pulled out of `init` so it can be tested without a library to lose. The
    /// distinction it exists to draw is `fresh` from `unreadable`: nothing
    /// stored means a new installation and the sweeps are right to run, while
    /// stored-but-unparseable means the user's library is there and we cannot
    /// read it — in which case every key the sweeps would act on is missing,
    /// and acting on that deletes their accounts' data.
    enum Load: Equatable {
        /// The preferences parsed.
        case decoded([ManagedApp])
        /// The preferences did not, the copy on disk did.
        case recovered([ManagedApp])
        /// Something is stored and neither copy can be read. Touch nothing.
        case unreadable
        /// Nothing is stored at all.
        case fresh
    }

    static func load(stored: Data?, backup: Data?, backupExists: Bool = false) -> Load {
        let decoder = JSONDecoder()
        if let stored, let apps = try? decoder.decode([ManagedApp].self, from: stored) {
            return .decoded(apps)
        }
        if let backup, let apps = try? decoder.decode([ManagedApp].self, from: backup) {
            // A good copy is worth using whether or not the preferences held
            // anything — a preferences file wiped by something else is the
            // same accident as one that will not parse.
            return .recovered(apps)
        }
        if stored != nil || backup != nil || backupExists {
            return .unreadable
        }
        return .fresh
    }

    private static func migrateFromLegacyProfiles(key: String) -> [ManagedApp] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Profile].self, from: data)
        else { return [] }

        let legacy = ["A", "B"].compactMap { decoded[$0] }
        var result: [ManagedApp] = []
        var indexByPath: [String: Int] = [:]

        for profile in legacy {
            guard let url = profile.targetAppURL else { continue }
            let account = Account(name: profile.name, colorHex: profile.colorHex)

            if let i = indexByPath[url.path] {
                result[i].accounts.append(account)
            } else {
                indexByPath[url.path] = result.count
                result.append(
                    ManagedApp(
                        name: url.deletingPathExtension().lastPathComponent,
                        targetAppBookmark: profile.targetAppBookmark,
                        accounts: [account]
                    )
                )
            }
        }

        // Every app is meant to hold two accounts.
        for i in result.indices where result[i].accounts.count < 2 {
            result[i].accounts.append(Account(name: "Second Account", colorHex: "#FF9F0A"))
        }
        return result
    }

    // MARK: - Apps

    func app(_ id: ManagedApp.ID) -> ManagedApp? { apps.first { $0.id == id } }

    /// New apps start with a single account — most people only ever need one
    /// duplicate. "Add Account" in the detail pane grows it from there, so the
    /// two-account case some people do want is one click away, not a forced
    /// default everyone has to manage.
    func addApp(at url: URL) -> ManagedApp.ID {
        let bookmark = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let app = ManagedApp(
            name: url.deletingPathExtension().lastPathComponent,
            targetAppBookmark: bookmark,
            accounts: [Account(name: Account.defaultName(at: 0), colorHex: Account.presetColors[0])],
            // On by default going forward — telling accounts apart in the Dock
            // is the whole point of the app, so it shouldn't be an opt-in
            // buried in Advanced Settings. Costs extra disk and a slower first
            // open; the toggle is still there for anyone who'd rather not pay
            // that for a given app.
            distinctIcons: true
        )
        apps.append(app)
        recordAppMetadata(for: app, url: url)
        return app.id
    }

    /// Appends another account with a name and color that don't collide with
    /// any account this app already has.
    @discardableResult
    func addAccount(to appID: ManagedApp.ID) -> Account? {
        guard let i = apps.firstIndex(where: { $0.id == appID }) else { return nil }
        let existing = apps[i].accounts
        let color = Account.presetColors.first { hex in !existing.contains { $0.colorHex == hex } }
            ?? Account.presetColors[existing.count % Account.presetColors.count]
        let account = Account(name: Account.defaultName(at: existing.count), colorHex: color)
        apps[i].accounts.append(account)
        return account
    }

    /// Removes one account — including the last one. The app stays in the
    /// library with zero accounts rather than forcing "Remove App" just to
    /// start that app's accounts over; "Add Account" gets it going again.
    ///
    /// Actually wipes the account's isolated data from disk, not just its
    /// entry in the list — "remove" should mean the copy/data is really gone,
    /// not orphaned under a folder nothing references anymore.
    func removeAccount(_ accountID: UUID, from appID: ManagedApp.ID) {
        guard let i = apps.firstIndex(where: { $0.id == appID }),
              let account = apps[i].accounts.first(where: { $0.id == accountID })
        else { return }

        let app = apps[i]
        let stoppedPID = instances[account.id]?.pid
        stop(account: account)
        apps[i].accounts.removeAll { $0.id == accountID }

        let items = removalCleanupItems(for: app, account: account)
        enqueueCleanup(items, waitingForPID: stoppedPID)
    }

    /// Wipes an account's login and data without removing the account
    /// itself — the name and color stay, only what's inside is gone. The
    /// next Open recreates the folder from scratch, same as a fresh account.
    func clearData(for accountID: UUID, in appID: ManagedApp.ID) {
        guard let i = apps.firstIndex(where: { $0.id == appID }),
              let j = apps[i].accounts.firstIndex(where: { $0.id == accountID })
        else { return }

        let app = apps[i]
        let account = apps[i].accounts[j]
        let stoppedPID = instances[account.id]?.pid
        stop(account: account)
        apps[i].accounts[j].lastOpenedAt = nil

        var items: [PendingCleanup] = []
        if let dataItem = dataFolderCleanupItem(for: app, account: account) {
            items.append(dataItem)
        }
        // Without this, "Clear Data" clears everything except the one thing
        // anyone means by it: for an app that keeps its account outside the
        // profile, the sign-in survives the wipe.
        let paths = privateHomePaths(for: app)
        if !account.usesDefaultProfile, !paths.isEmpty {
            let slug = LaunchEngine.slug(for: app.name)
            let home = ShadowHome.directory(slug: slug, isolationKey: account.isolationKey)
            items.append(PendingCleanup(
                kind: .clearPrivateHome,
                path: home.path,
                slug: slug,
                isolationKey: account.isolationKey,
                isolatedPaths: paths
            ))
        }
        enqueueCleanup(items, waitingForPID: stoppedPID)
    }

    struct PendingCleanup: Codable, Equatable, Identifiable {
        enum Kind: String, Codable {
            case trashDataFolder
            case removeBundleCopy
            case removePrivateHome
            case clearPrivateHome
        }

        var id: UUID = UUID()
        var kind: Kind
        var path: String
        var slug: String? = nil
        var isolationKey: String? = nil
        var isolatedPaths: [String]? = nil
    }

    private func removalCleanupItems(for app: ManagedApp, account: Account) -> [PendingCleanup] {
        var items: [PendingCleanup] = []
        if let dataItem = dataFolderCleanupItem(for: app, account: account) {
            items.append(dataItem)
        }
        if let bundleItem = bundleCopyCleanupItem(for: app, account: account) {
            items.append(bundleItem)
        }
        if !account.usesDefaultProfile {
            let slug = LaunchEngine.slug(for: app.name)
            let homeURL = ShadowHome.directory(slug: slug, isolationKey: account.isolationKey)
            if !privateHomePaths(for: app).isEmpty || FileManager.default.fileExists(atPath: homeURL.path) {
                items.append(PendingCleanup(
                    kind: .removePrivateHome,
                    path: homeURL.path,
                    slug: slug,
                    isolationKey: account.isolationKey
                ))
            }
        }
        return items
    }

    private func dataFolderCleanupItem(for app: ManagedApp, account: Account) -> PendingCleanup? {
        guard !account.usesDefaultProfile else { return nil }
        let path: String
        let raw = dataFolder(for: app, account: account)
        if raw != "—" {
            path = (raw as NSString).expandingTildeInPath
        } else {
            let fallback = NSString(
                string: "~/.double_bubble/data/\(LaunchEngine.slug(for: app.name))-\(account.isolationKey)"
            ).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: fallback) else { return nil }
            path = fallback
        }
        return PendingCleanup(kind: .trashDataFolder, path: path)
    }

    private func bundleCopyCleanupItem(for app: ManagedApp, account: Account) -> PendingCleanup? {
        let path: String
        if let folder = bundleCopyFolder(for: app, account: account) {
            path = (folder as NSString).expandingTildeInPath
        } else {
            let fallback = NSString(
                string: "~/.double_bubble/bundles/\(LaunchEngine.slug(for: app.name))-\(account.isolationKey)"
            ).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: fallback) else { return nil }
            path = fallback
        }
        return PendingCleanup(kind: .removeBundleCopy, path: path)
    }

    private func enqueueCleanup(_ items: [PendingCleanup], waitingForPID stoppedPID: pid_t?) {
        guard !items.isEmpty else { return }

        cleanupLock.lock()
        activeCleanupItems.append(contentsOf: items)
        persistActiveCleanupsLocked()
        cleanupLock.unlock()

        cleanupGroup.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { self?.cleanupGroup.leave() }
            if let pid = stoppedPID {
                let deadline = Date().addingTimeInterval(2.5)
                while Date() < deadline && kill(pid, 0) == 0 {
                    let terminating = self?.withCleanupLock { self?.isTerminating ?? false } ?? true
                    if terminating { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            for item in items {
                Self.performCleanup(item)
            }
            self?.markCleanupsCompleted(items)
        }
    }

    /// Ensures pending file cleanups complete before Double Bubble exits so a
    /// quick quit after Remove/Clear doesn't drop a delayed deletion.
    func flushPendingCleanups() {
        withCleanupLock { isTerminating = true }
        _ = cleanupGroup.wait(timeout: .now() + 2.0)

        let remaining = withCleanupLock { activeCleanupItems }
        guard !remaining.isEmpty else { return }
        for item in remaining {
            Self.performCleanup(item)
        }
        markCleanupsCompleted(remaining)
    }

    private func drainPersistedCleanups() {
        guard !Self.isRunningTests,
              let data = UserDefaults.standard.data(forKey: pendingCleanupsKey),
              let saved = try? JSONDecoder().decode([PendingCleanup].self, from: data),
              !saved.isEmpty
        else { return }

        for item in saved {
            Self.performCleanup(item)
        }
        UserDefaults.standard.removeObject(forKey: pendingCleanupsKey)
    }

    private func markCleanupsCompleted(_ completed: [PendingCleanup]) {
        let doneIDs = Set(completed.map(\.id))
        withCleanupLock {
            activeCleanupItems.removeAll { doneIDs.contains($0.id) }
            persistActiveCleanupsLocked()
        }
    }

    private func withCleanupLock<T>(_ body: () -> T) -> T {
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        return body()
    }

    private func persistActiveCleanupsLocked() {
        guard !Self.isRunningTests else { return }
        if activeCleanupItems.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingCleanupsKey)
        } else if let data = try? JSONEncoder().encode(activeCleanupItems) {
            UserDefaults.standard.set(data, forKey: pendingCleanupsKey)
        }
    }

    private static var doubleBubbleRoot: URL {
        URL(fileURLWithPath: NSString(string: "~/.double_bubble").expandingTildeInPath)
    }

    private static func isInsideDoubleBubble(_ path: String, underRoot root: URL = doubleBubbleRoot) -> Bool {
        let canonRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = canonRoot.hasSuffix("/") ? canonRoot : canonRoot + "/"
        let candidate = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return candidate.hasPrefix(prefix)
    }

    static func performCleanup(_ item: PendingCleanup, containerRoot: URL? = nil) {
        let root = containerRoot ?? doubleBubbleRoot
        let fm = FileManager.default
        switch item.kind {
        case .trashDataFolder:
            guard isInsideDoubleBubble(item.path, underRoot: root),
                  fm.fileExists(atPath: item.path) else { return }
            let url = URL(fileURLWithPath: item.path)
            Diagnostics.attempt("trashing the data folder at \(item.path)") {
                try fm.trashItem(at: url, resultingItemURL: nil)
            }

        case .removeBundleCopy:
            let bundlesRoot = root.appendingPathComponent("bundles", isDirectory: true)
            guard isInsideDoubleBubble(item.path, underRoot: bundlesRoot),
                  fm.fileExists(atPath: item.path) else { return }
            let bundle = (try? fm.contentsOfDirectory(atPath: item.path))?
                .first { $0.hasSuffix(".app") }
                .map { item.path + "/" + $0 }
            if let bundle { LaunchEngine.unregister(bundleAt: bundle) }
            Diagnostics.attempt("removing the application copy at \(item.path)") {
                try fm.removeItem(atPath: item.path)
            }

        case .removePrivateHome:
            guard let slug = item.slug, let key = item.isolationKey else { return }
            let homesRoot = containerRoot?.appendingPathComponent("homes", isDirectory: true) ?? ShadowHome.root
            ShadowHome.remove(slug: slug, isolationKey: key, under: homesRoot)

        case .clearPrivateHome:
            guard let slug = item.slug, let key = item.isolationKey,
                  let paths = item.isolatedPaths, !paths.isEmpty else { return }
            let homesRoot = containerRoot?.appendingPathComponent("homes", isDirectory: true) ?? ShadowHome.root
            ShadowHome.clear(slug: slug, isolationKey: key, isolating: paths, under: homesRoot)
        }
    }

    /// Home-relative paths this app keeps its account in — empty for almost
    /// everything, since almost everything respects the profile flag it was
    /// given. See `ShadowHome`.
    ///
    /// Falls back to persisted metadata (`bundleID` / `privateHomePaths`) so
    /// cleanup and disk accounting keep working even if the source `.app` was
    /// removed from disk.
    func privateHomePaths(for app: ManagedApp) -> [String] {
        if let url = url(for: app) {
            let paths = LaunchEngine.shared.privateHomePaths(for: url)
            recordAppMetadata(for: app, url: url, privateHomePaths: paths)
            return paths
        }
        return Self.resolvePrivateHomePaths(
            bundleID: bundleIDMetadata[app.id.uuidString],
            cachedPaths: privateHomePathsMetadata[app.id.uuidString] ?? []
        )
    }

    static func resolvePrivateHomePaths(bundleID: String?, cachedPaths: [String]) -> [String] {
        if let bundleID {
            let known = AppKnowledgeBase.descriptor(forBundleID: bundleID)?.privateHomePaths ?? []
            let chosen = IsolationOverrides.entry(forBundleID: bundleID)?.homePaths ?? []
            var merged = known
            for path in chosen where !merged.contains(path) { merged.append(path) }
            if !merged.isEmpty { return merged }
        }
        return cachedPaths.filter(IsolationOverrides.isValidHomeRelativePath)
    }

    private func loadAppMetadata() {
        if let storedPaths = UserDefaults.standard.dictionary(forKey: privateHomePathsKey) as? [String: [String]] {
            privateHomePathsMetadata = storedPaths
        }
        if let storedIDs = UserDefaults.standard.dictionary(forKey: appBundleIDsKey) as? [String: String] {
            bundleIDMetadata = storedIDs
        }
    }

    func recordAppMetadata(for app: ManagedApp, url: URL, privateHomePaths: [String]? = nil) {
        guard !Self.isRunningTests, !loadFailed else { return }
        let key = app.id.uuidString
        let resolvedPaths = privateHomePaths ?? LaunchEngine.shared.privateHomePaths(for: url)
        let bundleID = LaunchEngine.shared.bundleID(for: url)

        var changed = false
        if privateHomePathsMetadata[key] != resolvedPaths {
            if resolvedPaths.isEmpty {
                privateHomePathsMetadata[key] = nil
            } else {
                privateHomePathsMetadata[key] = resolvedPaths
            }
            UserDefaults.standard.set(privateHomePathsMetadata, forKey: privateHomePathsKey)
            changed = true
        }
        if let bundleID, bundleIDMetadata[key] != bundleID {
            bundleIDMetadata[key] = bundleID
            UserDefaults.standard.set(bundleIDMetadata, forKey: appBundleIDsKey)
            changed = true
        }
        _ = changed
    }

    private func removeAppMetadata(for id: ManagedApp.ID) {
        guard !Self.isRunningTests else { return }
        let key = id.uuidString
        if privateHomePathsMetadata.removeValue(forKey: key) != nil {
            UserDefaults.standard.set(privateHomePathsMetadata, forKey: privateHomePathsKey)
        }
        if bundleIDMetadata.removeValue(forKey: key) != nil {
            UserDefaults.standard.set(bundleIDMetadata, forKey: appBundleIDsKey)
        }
    }

    /// Stops anything still running for this app before dropping it, so we
    /// don't orphan processes we can no longer reach from the UI.
    func removeApp(_ id: ManagedApp.ID) {
        guard let app = app(id) else { return }
        for account in app.accounts {
            // Same contract as removing a single account: the account goes and
            // its data goes with it. Leaving the folders behind meant a
            // re-added app got fresh isolation keys and the old logins sat on
            // disk forever, unreachable from anywhere in the UI.
            let stoppedPID = instances[account.id]?.pid
            stop(account: account)
            let items = removalCleanupItems(for: app, account: account)
            enqueueCleanup(items, waitingForPID: stoppedPID)
        }
        urlCache[id] = nil
        iconCache[id] = nil
        artworkCache[id] = nil
        strategyCache[id] = nil
        sandboxCache[id] = nil
        libraryValidationCache[id] = nil
        removeAppMetadata(for: id)
        apps.removeAll { $0.id == id }
    }

    func togglePinned(_ id: ManagedApp.ID) {
        guard let i = apps.firstIndex(where: { $0.id == id }) else { return }
        apps[i].pinned = !apps[i].isPinned
    }

    func updateAccount(_ account: Account, in appID: ManagedApp.ID) {
        guard let i = apps.firstIndex(where: { $0.id == appID }),
              let j = apps[i].accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let previous = apps[i].accounts[j]
        apps[i].accounts[j] = account

        // The Dock tile lives inside the copy on disk, and used to be redrawn
        // only by a launch — so changing a colour or an accent changed nothing
        // anyone could see until the account was next opened, which might be
        // days. Redraw it now, while the setting is still the thing the user is
        // looking at.
        if canRebrandInPlace(from: previous, to: account), !isRunning(account) {
            rebrandTile(for: account, in: apps[i])
        }
    }

    /// Whether an edit can be applied by redrawing the icon alone.
    ///
    /// A new name can't: it also goes into the copy's `Info.plist`, which only
    /// the full rebuild does. Rebranding anyway would write a fingerprint
    /// claiming the copy is current while the name it displays is not.
    private func canRebrandInPlace(from old: Account, to new: Account) -> Bool {
        guard old.name == new.name else { return false }
        // Nor can new launch arguments: they live in the launcher script,
        // which only the full rebuild writes (and signs).
        guard old.effectiveLaunchArguments == new.effectiveLaunchArguments else { return false }
        return old.colorHex != new.colorHex
            || old.iconAccent != new.iconAccent
            || old.iconData != new.iconData
    }

    private func rebrandTile(for account: Account, in app: ManagedApp) {
        guard brandsIcons(app), let url = url(for: app) else { return }

        // Only the copy-based strategies keep a bundle of ours worth
        // redrawing. An Electron wrapper is rebuilt from scratch on every
        // launch anyway, so it picks the change up on its own.
        let workdir: (flag: String, separateValue: Bool)?
        switch strategy(for: app) {
        case .copyThenFlag(let flag, let separateValue):
            workdir = (flag, separateValue)
        case .bundleCopy:
            workdir = nil
        default:
            return
        }

        LaunchEngine.shared.rebrandCopy(
            appURL: url, appName: app.name, account: account,
            bubbleCount: app.bubbleCount(of: account.id), workdir: workdir
        )
    }

    // MARK: - Derived app info (cached)

    func url(for app: ManagedApp) -> URL? {
        if let cached = urlCache[app.id] { return cached }
        guard let url = app.resolvedURL else { return nil }
        urlCache[app.id] = url
        return url
    }

    /// The app's own artwork, straight from its bundle — the picture its Dock
    /// tile is built from. Distinct from `icon(for:)`, which asks the
    /// Workspace and can hand back a generic placeholder on a cold call.
    func artwork(for app: ManagedApp) -> NSImage? {
        if let cached = artworkCache[app.id] { return cached }
        guard let url = url(for: app) else { return nil }
        let image = IconFactory.baseIcon(forBundle: url)
        artworkCache[app.id] = image
        return image
    }

    func icon(for app: ManagedApp) -> NSImage? {
        if let cached = iconCache[app.id] { return cached }
        guard let url = url(for: app) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        iconCache[app.id] = icon
        return icon
    }

    /// What the app would use on its own, before any per-app preference.
    private func detectedStrategy(for app: ManagedApp) -> LaunchStrategy? {
        if let cached = strategyCache[app.id] { return cached }
        guard let url = url(for: app) else { return nil }
        let strategy = LaunchEngine.shared.detectStrategy(for: url)
        strategyCache[app.id] = strategy
        return strategy
    }

    func strategy(for app: ManagedApp) -> LaunchStrategy? {
        guard let detected = detectedStrategy(for: app) else { return nil }
        guard app.wantsDistinctIcons,
              canUpgradeForDistinctIconsCached(app, strategy: detected)
        else { return detected }
        return LaunchEngine.upgradedForDistinctIcons(detected)
    }

    /// True when this app launches from the original bundle, so a per-account
    /// icon is only reachable by opting into a copy.
    func canOfferDistinctIcons(_ app: ManagedApp) -> Bool {
        guard let detected = detectedStrategy(for: app) else { return false }
        return canUpgradeForDistinctIconsCached(app, strategy: detected)
    }

    /// Cached version of the library-validation check.
    ///
    /// `usesLibraryValidation` spawns `codesign -dv` as a subprocess.
    /// Calling it from a SwiftUI `body` crashes AttributeGraph, because the
    /// render is supposed to be side-effect free. Cache the result so the
    /// process runs at most once per managed app.
    private func canUpgradeForDistinctIconsCached(
        _ app: ManagedApp, strategy: LaunchStrategy
    ) -> Bool {
        guard LaunchEngine.supportsDistinctIconsUpgrade(strategy) else { return false }
        guard let url = url(for: app) else { return false }

        // Checked before the codesign probe: it's a dictionary lookup, and it
        // catches apps whose objection to being copied isn't library
        // validation at all. A Chromium browser's launcher re-executes through
        // the bundle and drops our argv, so a copy that *does* start quietly
        // ignores --user-data-dir and lands on the default profile — sharing
        // the real browser's singleton lock instead of getting its own.
        guard !LaunchEngine.shared.requiresOriginalBundle(for: url) else { return false }

        if let cached = libraryValidationCache[app.id] { return !cached }
        let usesLV = LaunchEngine.shared.usesLibraryValidation(for: url)
        libraryValidationCache[app.id] = usesLV
        return !usesLV
    }

    func setDistinctIcons(_ enabled: Bool, for appID: ManagedApp.ID) {
        guard let i = apps.firstIndex(where: { $0.id == appID }) else { return }
        apps[i].distinctIcons = enabled
        sandboxCache[appID] = nil
        libraryValidationCache[appID] = nil
    }

    /// Non-nil when this app can't work with the strategy we'd have to use for
    /// it. Surfaced in the detail pane so the user finds out before launching,
    /// rather than from a half-broken second copy.
    func blocker(for app: ManagedApp) -> String? {
        guard let url = url(for: app) else {
            return "Double Bubble can no longer find this application. It may have been moved, renamed, or deleted."
        }
        // Only the copy-based strategies can trip over App Group entitlements.
        switch strategy(for: app) {
        case .bundleCopy, .copyThenFlag: break
        default: return nil
        }

        let info: LaunchEngine.SandboxInfo
        if let cached = sandboxCache[app.id] {
            info = cached
        } else {
            info = LaunchEngine.shared.sandboxInfo(for: url)
            sandboxCache[app.id] = info
        }
        guard info.blocksBundleCopy else { return nil }

        let hint = LaunchEngine.shared.bundleID(for: url)
            .flatMap { AppKnowledgeBase.builtInMultiAccountHint(forBundleID: $0) }

        return [LaunchError.sandboxedAppGroup.recoverySuggestion, hint]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    func canOpen(_ app: ManagedApp) -> Bool { blocker(for: app) == nil }

    // MARK: - Alternatives

    struct AlternativeApp {
        var name: String
        var url: URL
    }

    private func knownAlternative(for app: ManagedApp) -> AppKnowledgeBase.Alternative? {
        guard let url = url(for: app),
              let id = LaunchEngine.shared.bundleID(for: url) else { return nil }
        return AppKnowledgeBase.alternative(forBundleID: id)
    }

    /// Explains which other build works, shown whenever this app is blocked.
    func alternativeNote(for app: ManagedApp) -> String? {
        knownAlternative(for: app)?.note
    }

    /// The alternative build, but only if it's actually installed and not
    /// already in the library — otherwise the button would lie.
    func installedAlternative(for app: ManagedApp) -> AlternativeApp? {
        guard let alternative = knownAlternative(for: app) else { return nil }

        for id in alternative.bundleIDs {
            guard let candidate = NSWorkspace.shared
                .urlForApplication(withBundleIdentifier: id) else { continue }
            if apps.contains(where: { url(for: $0)?.path == candidate.path }) { continue }
            return AlternativeApp(
                name: candidate.deletingPathExtension().lastPathComponent,
                url: candidate
            )
        }
        return nil
    }

    func dataFolder(for app: ManagedApp, account: Account) -> String {
        // Double Bubble owns no folder for this one — it's the app's own
        // profile, wherever the app keeps it. Returning "—" is also what
        // stops the delete paths from touching it: erasing this account must
        // never erase the real profile the user has been signed into all
        // along.
        guard !account.usesDefaultProfile else { return "—" }

        let slug = LaunchEngine.slug(for: app.name)
        switch strategy(for: app) {
        case .bundleCopy:
            return "~/.double_bubble/bundles/\(slug)-\(account.isolationKey)"
        case .electronFlag, .jetbrains, .configDir, .copyThenFlag:
            return "~/.double_bubble/data/\(slug)-\(account.isolationKey)"
        case nil:
            return "—"
        }
    }

    /// This account's own signed copy (or thin wrapper) under
    /// `~/.double_bubble/bundles`, when its strategy makes one.
    ///
    /// `.bundleCopy`/`.copyThenFlag`/`.electronFlag` all end up with their own
    /// ad-hoc-signed identity there — a full re-signed copy for the first two,
    /// a small wrapper around the original binary for the third. macOS ties
    /// permissions like Screen Recording and Accessibility to that exact
    /// identity, not to the app in general, so an account whose underlying app
    /// wants one of those needs its own grant — this is what a "grant system
    /// permissions" affordance in the UI points at. `nil` for `.jetbrains`/
    /// `.configDir`, which run the original binary unmodified and have no
    /// separate identity of their own.
    /// The account's own home directory, when this app hides its account in
    /// one — see `ShadowHome`. `nil` for everything else, which is almost
    /// everything.
    ///
    /// Worth its own entry wherever sizes are shown: for an app like
    /// Antigravity this is where the account's real weight sits, and it was
    /// invisible in an interface that carefully accounted for the profile
    /// directory next to it.
    func privateHomeFolder(for app: ManagedApp, account: Account) -> String? {
        guard !account.usesDefaultProfile, !privateHomePaths(for: app).isEmpty else { return nil }
        return ShadowHome.directory(
            slug: LaunchEngine.slug(for: app.name), isolationKey: account.isolationKey
        ).path
    }

    func bundleCopyFolder(for app: ManagedApp, account: Account) -> String? {
        switch strategy(for: app) {
        case .bundleCopy, .copyThenFlag, .electronFlag:
            let slug = LaunchEngine.slug(for: app.name)
            return "~/.double_bubble/bundles/\(slug)-\(account.isolationKey)"
        case .jetbrains, .configDir, nil:
            return nil
        }
    }

    // MARK: - Running state

    func instance(for accountID: UUID) -> AppInstance? { instances[accountID] }

    func isRunning(_ account: Account, monitor: ProcessMonitor = .shared) -> Bool {
        guard let inst = instances[account.id] else { return false }
        return monitor.isRunning(pid: inst.pid)
    }

    func runningCount(for app: ManagedApp, monitor: ProcessMonitor = .shared) -> Int {
        app.accounts.filter { isRunning($0, monitor: monitor) }.count
    }

    /// Across every app — used to warn before quitting Double Bubble itself.
    var totalRunningCount: Int {
        apps.reduce(0) { $0 + runningCount(for: $1) }
    }

    // MARK: - Versions

    /// Version of the app as it sits on disk right now. Deliberately not
    /// cached: catching an update that landed since launch is the entire
    /// reason this is read.
    func currentVersion(for app: ManagedApp) -> String? {
        guard let url = url(for: app) else { return nil }
        return LaunchEngine.bundleVersion(at: url)
    }

    /// The version a running account is still on, when the app on disk has
    /// since moved to a different one. `nil` when it's up to date, not
    /// running, or the launch version is unknown — so the UI stays quiet
    /// unless there's something real to report.
    func outdatedVersion(for account: Account, in app: ManagedApp) -> String? {
        guard let instance = instances[account.id],
              isRunning(account),
              let launched = instance.launchedVersion,
              let current = currentVersion(for: app),
              launched != current
        else { return nil }
        return launched
    }

    @MainActor
    func open(account: Account, in app: ManagedApp) async throws {
        // Only bail if it is *actually* still running. A record left behind by a
        // copy the user quit themselves used to make this method return early,
        // so the Open button did nothing until the app was restarted.
        if let existing = instances[account.id] {
            if ProcessMonitor.shared.isRunning(pid: existing.pid) { return }
            ProcessMonitor.shared.unregister(pid: existing.pid)
            instances[account.id] = nil
        }
        guard !opening.contains(account.id) else { return }
        opening.insert(account.id)
        defer { opening.remove(account.id) }
        guard let url = url(for: app) else { throw LaunchError.noAppSelected }
        recordAppMetadata(for: app, url: url)

        let instance = try await LaunchEngine.shared.launch(
            appURL: url, appName: app.name, account: account,
            distinctIcons: app.wantsDistinctIcons,
            bubbleCount: app.bubbleCount(of: account.id)
        )
        instances[account.id] = instance
        // The launch just rebuilt whatever was behind — that is what the
        // fingerprint comparison in `LaunchEngine` is for.
        staleAccounts[account.id] = nil

        var updated = account
        updated.lastOpenedAt = Date()
        updateAccount(updated, in: app.id)

        bringForward(instance)
    }

    /// Pulls the account we just opened to the front.
    ///
    /// The wrapper hands off to the real binary, so the new process answers to
    /// the same bundle as any instance already running. macOS then treats the
    /// app as merely being activated and brings the *existing* window forward
    /// — open a second browser account while the first is up and the old
    /// profile is what you end up looking at, which reads as "it opened the
    /// wrong account". Activating by pid says which one we meant.
    private func bringForward(_ instance: AppInstance) {
        Task { @MainActor in
            // The window doesn't exist the instant the process does; a couple
            // of short attempts beat one long guess at how slow the app is.
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let running = NSRunningApplication(processIdentifier: instance.pid),
                      !running.isTerminated else { continue }
                if running.activate() { return }
            }
        }
    }

    func stop(account: Account) {
        guard let inst = instances[account.id] else { return }
        LaunchEngine.shared.terminate(instance: inst)
        instances[account.id] = nil
    }
}
