import Foundation
import AppKit

/// `doublebubble://open?account=<UUID>` — the one URL this app answers to.
///
/// It exists for the launcher baked into every copy (see
/// `LaunchEngine.StalenessCheck`): a copy started from the Dock that finds
/// the original has moved on hands its own launch back here, and this is how
/// it says which account it is. Anything else that can open a URL — a
/// shortcut, a script, Spotlight — gets the same door for free.
///
/// Parsing is pure and never throws: a launcher is a file on disk and a URL
/// is typed by anyone, so a malformed one is logged and ignored, never
/// something to crash on.
enum DeepLink: Equatable {
    case open(accountID: UUID)

    /// The scheme registered in Info.plist (`CFBundleURLTypes`).
    static let scheme = "doublebubble"

    /// The URL that opens one account, as the launcher writes it.
    static func openURL(accountID: UUID) -> String {
        "\(scheme)://open?account=\(accountID.uuidString)"
    }

    static func parse(_ url: URL) -> DeepLink? {
        guard url.scheme?.lowercased() == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        switch components.host?.lowercased() {
        case "open":
            guard let raw = components.queryItems?.first(where: { $0.name == "account" })?.value,
                  let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }
            return .open(accountID: id)
        default:
            return nil
        }
    }
}

// MARK: - Answering one

extension AppLibrary {

    /// The account with this id and the app it belongs to, if any.
    static func locate(
        accountID: UUID, in apps: [ManagedApp]
    ) -> (app: ManagedApp, account: Account)? {
        for app in apps {
            if let account = app.account(accountID) { return (app, account) }
        }
        return nil
    }

    func locate(accountID: UUID) -> (app: ManagedApp, account: Account)? {
        Self.locate(accountID: accountID, in: apps)
    }

    /// Does what the link asks: opens the account exactly as a click on it
    /// would — which rebuilds a stale copy first — or, when it is already
    /// running, brings it forward.
    ///
    /// One case in between. When a stale copy is started from the Dock while
    /// Double Bubble is not running, the launcher starts *this* app and
    /// exits; but for a moment both are alive, and `init` adopts the
    /// launcher's process as the account's running instance. Opening would
    /// then only bring a process forward that is about to vanish. So a
    /// running instance of an account whose copy is known to be stale is
    /// given a few seconds to exit before it is taken at its word — a copy
    /// that is genuinely still running outlives that, and is brought forward
    /// as before.
    @MainActor
    func handle(_ link: DeepLink) async {
        switch link {
        case .open(let accountID):
            guard let found = locate(accountID: accountID) else {
                Diagnostics.launch.notice(
                    "ignoring doublebubble://open for unknown account \(accountID.uuidString, privacy: .public)")
                return
            }
            let (app, account) = found

            if let existing = instances[account.id], isRunning(account) {
                var exited = false
                if staleAccounts[account.id] != nil {
                    exited = await Self.waitForExit(of: existing.pid, upTo: 3)
                }
                if exited {
                    ProcessMonitor.shared.unregister(pid: existing.pid)
                    instances[account.id] = nil
                } else {
                    NSRunningApplication(processIdentifier: existing.pid)?.activate()
                    return
                }
            }

            do {
                try await open(account: account, in: app)
            } catch {
                Diagnostics.launch.error(
                    "doublebubble://open for \(account.name, privacy: .public) failed — \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// True once the process is gone, false if it is still there after
    /// `seconds`. `kill(pid, 0)` rather than the monitor, which polls every
    /// five seconds — this is a wait measured in tenths.
    private static func waitForExit(of pid: pid_t, upTo seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }
}
