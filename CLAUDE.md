# Double Bubble — Agent Instructions

Coding agents in this repository work inside **Antigravity** (`CLAUDE.md` is
kept as the standard agent entry filename). Do not rely on standalone
Claude-Code-only hooks — follow the [`agent_sync.md`](agent_sync.md) protocol
directly (existing `.claude/settings.json` and `.claude/hooks/*` scripts stay
intact for compatibility).

## Current shipped state (2026-12-04)

- **Branch & remote:** `main` / `origin/main` at `512406a` (v`2.2.0` + post-2.2.0 audit fixes).
- **Platform & updates:** native macOS app (SwiftUI + AppKit), requires
  **macOS 14.0+ (Sonoma)** on **Apple Silicon (`M1–M4` / `arm64`)**. Optional
  once-a-day update check against GitHub Releases (download & replace only on
  explicit user confirmation).
- **Shipped audit fixes (`512406a`):**
  - `VER-06`: Chromium browsers (`Chrome`, `Edge`, `Brave`, `Vivaldi`, `Opera`,
    `Yandex`) unblocked — separated `requiresOriginalBundle` (allowed via
    original bundle + `--user-data-dir`, sharing one Dock icon) from
    copy-incompatible `blocked` apps (App Store / App Group sandboxed).
  - `VER-07`: Dock reopen and minimized window recovery fixed (`appDelegate.library`
    wired eagerly in `DoubleBubbleApp.init()` + SwiftUI `openWindow(id: "main")` hook).
  - `VER-21`, `VER-22`, `VER-50`: strict path-component + canonical symlink
    containment checks, `account.name` sanitization, throwing on shadow-home
    failure instead of silently falling back to real `~/.gemini`, deterministic
    executable filtering in `bakedBinary(in:)`, persisted metadata & exit-flushed
    cleanups.
  - `VER-05` guard: `AppLibrary.load(stored:backup:backupExists:)` returns
    `.unreadable` whenever a backup exists and avoids showing Welcome over the
    recovery alert.
  - `VER-23`, `VER-37`, `VER-39`, `VER-69`: surfaced `library.open` errors,
    updated `arm64` + updater docs, fixed pluralization & split `"System appearance"`
    / `"System language"` keys, replaced `AccountTile` `.onTapGesture` with `Button`.
- **Verification:** `swift build` and
  `xcodebuild test -project DoubleBubble.xcodeproj -scheme DoubleBubble -destination 'platform=macOS'`
  (`134/134` tests passing across 11 suites).

## Product boundary note

**Claude Desktop** (`com.anthropic.claudefordesktop`) is a legitimately
supported macOS desktop app in Double Bubble alongside Antigravity, Slack,
Telegram, Chrome, and JetBrains IDEs. Never remove `Claude` entries from
`AppKnowledgeBase.swift`, `LaunchEngine.swift`, `Tests/`, or user-facing docs
when updating agent workflow documentation.

## Agent collaboration protocol

More than one AI agent may work in this repo across sessions. Before making
changes, read [`agent_sync.md`](agent_sync.md) to see what the other agent
last did and what's expected next. After finishing a step, overwrite it —
don't append a growing log, git history already is the log.

Format:

```
**CURRENT_GOAL:** <one line>

**LAST_ACTION:**
[Your agent] -> [next agent]: <what you did, telegraphic>

**STATUS:**
- <2-3 bullets, current code state only>

**NEXT (queue):**
<what the next agent should do>
```

Rules:
- Claim a goal in `CURRENT_GOAL` before editing code so two agents don't
  duplicate work.
- Keep entries terse — no greetings, no restating context already in the
  code or in git log.
- Replace the previous entry; don't let this file grow into a chat log.
