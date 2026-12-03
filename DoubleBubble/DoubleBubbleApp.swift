import SwiftUI
import AppKit

@main
struct DoubleBubbleApp: App {
    @StateObject private var library: AppLibrary
    /// One window means one shared state object; with a `WindowGroup` this
    /// would have to be a `@FocusedObject` so the menu acted on the right one.
    @StateObject private var ui = LibraryUIState()
    @ObservedObject private var localizer = Localizer.shared
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        let library = AppLibrary()
        _library = StateObject(wrappedValue: library)
        appDelegate.library = library
    }

    var body: some Scene {
        Window("Double Bubble", id: "main") {
            LibraryView(library: library, ui: ui) { opener in
                appDelegate.openMainWindow = opener
            }
                .frame(minWidth: Metrics.windowMinWidth, minHeight: Metrics.windowMinHeight)
                // Belt and braces with `application(_:open:)` below: SwiftUI
                // delivers a URL to whichever of the two it decides on, and
                // `AppLibrary.open` refuses a second launch of an account
                // already in flight, so hearing it twice costs nothing.
                .onOpenURL { appDelegate.handle(urls: [$0]) }
                .themed()
                // Dates and byte counts SwiftUI formats for itself read this,
                // not `AppleLanguages` — without it the interface came back in
                // Russian with "3 days ago" still sitting next to it.
                .environment(\.locale, localizer.locale)
                // A picked language republishes `localizer`, but ordinary
                // SwiftUI diffing can decide `library` alone is unchanged and
                // skip re-rendering the subtree — this `.id()` forces a fresh
                // one instead, the one reliable way to make every `L(...)`
                // call in it re-resolve against the new bundle.
                .id(localizer.language)
        }
        .windowResizability(.contentMinSize)
        .commands {
            // View ▸ Hide Sidebar and ⌃⌘S. `NavigationSplitView` can collapse
            // its sidebar, but nothing offered the command, so the only way to
            // do it was to drag the divider to the edge.
            SidebarCommands()
            LibraryCommands(library: library, ui: ui, localizer: localizer)
        }

        // Menu Bar Extra
        MenuBarExtra {
            MenuBarMenuView(library: library) { opener in
                appDelegate.openMainWindow = opener
            }
                .environment(\.locale, localizer.locale)
                .id(localizer.language)
        } label: {
            MenuBarExtraLabel { opener in
                if appDelegate.openMainWindow == nil {
                    appDelegate.openMainWindow = opener
                }
            }
        }
        .menuBarExtraStyle(.menu)

        // Settings get a window of their own, which is where macOS puts them:
        // ⌘, and the application menu both land here. The toolbar gear was
        // taken out on that reasoning and then put back, because someone went
        // looking for it there — see the comment on `sharedToolbar`. All three
        // doors open this one window.
        Settings {
            SettingsView(library: library)
                .themed()
                .environment(\.locale, localizer.locale)
                .id(localizer.language)
        }
    }
}

private struct MenuBarExtraLabel: View {
    var onOpenWindowReady: (@escaping () -> Void) -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Label(L("Double Bubble"), systemImage: "bubbles.and.sparkles.fill")
            .onAppear {
                onOpenWindowReady { openWindow(id: "main") }
            }
    }
}

// MARK: - App Delegate
//
// SwiftUI's Scene lifecycle has no hook for "should the app quit right now" —
// only AppKit's applicationShouldTerminate does. Without this, ⌘Q while two
// copies of Slack are open just quits Double Bubble and silently orphans
// both: they keep running, but nothing can Stop or re-attach to them until
// the app relaunches and re-discovers them.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Assigned immediately during `DoubleBubbleApp.init()`, and also handles
    /// any pending URLs that arrived before then.
    weak var library: AppLibrary? {
        didSet { flushPendingURLs() }
    }

    /// SwiftUI's `openWindow(id: "main")` action, forwarded so Dock clicks
    /// reopen the main window even after SwiftUI destroys the closed `NSWindow`.
    var openMainWindow: (() -> Void)?

    private var pendingURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationService.requestAuthorizationIfNeeded()
        DockIcon.start()
        Task { await UpdateChecker.shared.checkIfDue() }
    }

    // MARK: URLs

    /// `doublebubble://…`, from the launcher of a stale copy or from anything
    /// else that opens a URL. See `DeepLink`.
    func application(_ application: NSApplication, open urls: [URL]) {
        handle(urls: urls)
    }

    func handle(urls: [URL]) {
        guard let library else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            guard let link = DeepLink.parse(url) else {
                Diagnostics.launch.notice(
                    "ignoring a URL this app does not answer to: \(url.absoluteString, privacy: .public)")
                continue
            }
            Task { @MainActor in await library.handle(link) }
        }
    }

    private func flushPendingURLs() {
        guard library != nil, !pendingURLs.isEmpty else { return }
        let urls = pendingURLs
        pendingURLs = []
        handle(urls: urls)
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let library, library.totalRunningCount > 0 else { return .terminateNow }

        // Was raw English regardless of the chosen language — `NSAlert` never
        // went through the catalogue at all, so a Russian interface asked
        // "Quit Double Bubble?" in English.
        let alert = NSAlert()
        let count = library.totalRunningCount
        alert.messageText = L("Quit Double Bubble?")
        alert.informativeText = count == 1
            ? L("One account is still open. It will keep running in the background — Double Bubble will reconnect to it next time it launches.")
            : L("\(count) accounts are still open. They’ll keep running in the background — Double Bubble will reconnect to them next time it launches.")
        alert.addButton(withTitle: L("Quit"))
        alert.addButton(withTitle: L("Cancel"))
        alert.alertStyle = .warning

        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        library?.flushPendingCleanups()
    }

    /// Brings the window back when the Dock icon is clicked with no window
    /// open — otherwise the click does nothing and the app looks hung.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        let mainWindow = NSApp.windows.first {
            $0.identifier?.rawValue.contains("main") == true
        }
        if let mainWindow, mainWindow.isVisible {
            return true
        }
        if let mainWindow, mainWindow.isMiniaturized {
            mainWindow.deminiaturize(nil)
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return true
        }
        if let openMainWindow {
            openMainWindow()
        } else {
            mainWindow?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}
