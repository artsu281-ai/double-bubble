# AI AGENT SYNC STATE
Keep this short. Overwrite, don't append — history lives in git, not here.

**CURRENT_GOAL:** [Antigravity, 4 Dec 2026] Verified P0/P1 audit remediation (`VER-05` guard, `VER-06`, `VER-07`, `VER-21`, `VER-22`, `VER-23`, `VER-37`, `VER-39`, `VER-50`, `VER-69`).

**LAST_ACTION:**
[Antigravity] -> [owner / next agent]: implemented all `fix_class: auto` audit fixes + safe data-loss guard for `VER-05` in the working tree (uncommitted):
- `VER-06` (`InstalledApps`, `LaunchEngine`, `AddAppView`): separated `requiresOriginalBundle` (Chrome/Edge/Brave/Opera/Vivaldi/Yandex allowed via original bundle + `--user-data-dir`) from copy-incompatible `blocked` apps (App Store, App Group sandboxed).
- `VER-07` (`DoubleBubbleApp`, `LibraryView`, `MenuBarMenuView`): eager `appDelegate.library` wiring in `App.init()` + SwiftUI `openWindow(id: "main")` hook for Dock reopen and minimized window recovery.
- `VER-21`, `VER-22`, `VER-50` (`IsolationOverrides`, `ShadowHome`, `LaunchEngine`, `AppLibrary`): strict path-component + canonical `resolvingSymlinksInPath` containment checks, `account.name` sanitization, throwing instead of silent `try?` fallback to real `~/.gemini`, deterministic executable filtering in `bakedBinary(in:)`, persisted metadata & exit-flushed cleanups when source `.app` is gone.
- `VER-05` (`AppLibrary`, `LibraryView`): `load(stored:backup:backupExists:)` returns `.unreadable` whenever `backup != nil || backupExists` and skips presenting Welcome over the load-failure alert.
- `VER-23`, `VER-37`, `VER-39`, `VER-69` (`OverviewView`, `AccountTile`, `AppTheme`, `AppLanguage`, `AboutSettingsView`, `Localizable.xcstrings`, `README.md`, `USER_GUIDE.md`): surfaced `library.open` errors, documented Apple Silicon (`arm64`) + user-confirmed updater behavior, fixed `%lld running` pluralization, split `"System appearance"` / `"System language"` keys, replaced `AccountTile` `.onTapGesture` with `Button`, updated stale `AppTheme` comment.

**STATUS:**
- Working tree has uncommitted changes across 21 files + `agent_sync.md` (`swift build` and `xcodebuild test` green after edits: 134/134 tests).
- Pending owner `ask` items: `VER-05` (confirm if additional recovery UI is needed beyond existing alert), `VER-38` (native KY review of 509 `needs_review` keys in `Localizable.xcstrings`), `VER-52` (SHA-256 / Ed25519 / TeamID pinning in `Updater.swift`), `VER-63` (`ProcessMonitor` timer tolerance & `IconFactory` downsampling).

**NEXT (queue):**
- Review uncommitted diff, confirm `ask` decisions (`VER-05`, `VER-38`, `VER-52`, `VER-63`), and commit when ready.
