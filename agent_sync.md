# AI AGENT SYNC STATE
Keep this short. Overwrite, don't append — history lives in git, not here.

**CURRENT_GOAL:** [Claude Code, 9 Oct 2026] v2.2.0 committed, pushed and released on the owner's word.

**LAST_ACTION:**
[Claude Code] -> [next agent]: shipped everything that was in the working tree as 2.2.0:
- roadmap step 5 (per-account launch arguments, `LaunchArguments.swift`), deep link
  `doublebubble://open?account=`, stale-copy notice, `AppLibrary.save()` silent under XCTest;
- Kyrgyz interface (`ky`, 506 strings, state `needs_review`: translated by Antigravity agents
  and read by Claude, NOT by a native speaker), language menu at the top of the welcome sheet
  (`LanguagePicker`, shared with Settings);
- no Liquid Glass: Dock icon flat only (toggle and glass .icns removed, `make_app_icon.py`
  renders flat), toolbar items `.withoutGlass()` (`sharedBackgroundVisibility(.hidden)` behind
  `#if compiler(>=6.2)` for CI), own sidebar button instead of the system glass one.
  `UIDesignRequiresCompatibility` is in Info.plist but macOS 27 ignores it.

**STATUS:**
- `main` == v2.2.0. 119 tests green locally. Installed in /Applications and seen on screen
  (window, Dock icon, welcome sheet in Kyrgyz); library intact (4 apps, 6 accounts).
- Open: after a relaunch the app can come up with no window until the Dock icon is clicked
  (seen before the glass changes too, not investigated). Owner still to decide the rebrand guard.

**17 Sept, second hub run (orchestrator report, 3 tasks) — measured:**
- `dispatcher.rate_limit_notice`: a rate limit is only a SHORT final paragraph after the turn
  stopped. The agent quoting the old 429 regex mid-turn requeued its own task. Suite 368 passed.
- OPEN BUG: while the clone is busy with attempt 1, attempt 2 sits in DELIVERING, reconcile's
  15 s delivery timeout burns attempts and marks the task FAILED although the agent finishes the
  work (no double injection). Workaround used: `--delivery-timeout 60`. Fix: the redelivery gate
  must ADOPT an in-flight older attempt instead of delivering.
- Agents compute metrics correctly in scripts but TRANSCRIBE wrong numbers into prose (8144 vs
  8032, 67 vs 81); scripted find/replace edits duplicate phrases. First report version: 57
  confirmed errors; after one fix round 50 fixed right, 7 needed an operator pass.
- Report: `~/work_tree/research/hub-orchestrator-report` (checkers in tools/), artifact
  https://claude.ai/artifact/KUkJwoqUYLc7XJt7HP6JnL

**18 Sept: Hangar exists** — `~/work_tree/Hangar`, native SwiftUI console for the hub
(hybrid: Swift owns fleet/UI/DB reads, Python dispatcher runs as a child process). v0.2: UI on a
house design system synthesised from Intact + Cerberus DNS + this repo's ThemePalette/Typography/
Metrics (`Hangar/docs/DESIGN.md`). 99 tests green, seen on screen. Its own agent_sync.md has details.

**18 Sept, hub: fast end of turn (measured, do not re-derive).** A short reply without tools
renders NO "Worked for" footer, and "Worked for" also renders mid-turn after tool batches (12
footers for 7 turns live), so «как тебя зовут» waited the full quiet_grace (600 s) although the
agent answered in 5 s. The one marker rendered exactly once per CLOSED turn is the feedback row
(`button[aria-label="Good response"]`, 7 for 7 steps). Now: `snapshot.turnEnds`, baseline at
delivery, proof `turn_closed` / `turn_closed_without_done_line` after `--marker-grace` (3 s),
`turn_closed_no_reply` when the turn closed with no paragraph. Guard `snapshot.turnBusy` (the
Cancel (⌃C) control is visible for the whole turn): no proof may close a task while it shows.
Measured with a 0.5 s DOM probe on two 3-tool turns (30 s, 22 s): feedback row appears only with
the final line, "Worked for" grows mid-turn (+14 s, +9.6 s), tasks stored complete text incl. the
ИТОГ line; short reply 12.3 s delivery→COMPLETED. Suite 384 passed / 7 skipped (the hub.db-mtime
guard fails only while a live dispatcher runs). Stub DOM now supports `[a*="v"]` and `a, b`.
Backup: `~/.antigravity-hub-backups/20260918-turnclosed/`.

**20 Sept, hub v4 + honest states (measured):** `doctor` fails on zero attachable clones;
`tasks.allowed_workers` + `hub.py run --accounts` = a POOL of agents per company (392 tests; live
hub.db migrated 3->4, 92 tasks before and after, backup `~/.antigravity-hub-backups/20260920-allowlist/`).
No clone is running; no dispatcher is running; desk `borsok` was stopped on the owner's instruction.
Hangar is installed at /Applications/Hangar.app (see its agent_sync.md).

**21 Sept: Claude-facing interface.** `hub.py agent …` (hub_agent.py, 65 tests, suite 457) + skill
`~/.claude/skills/antigravity-agents/`. Engine: Claude may start/stop. Clone launch: only after the
owner's yes. Code tasks: worktree `agent/<task-id>`, review computed by the command. No live run yet.

**NEXT (queue):**
- Hub: fix the attempt-burn bug above; new conversation per task (startNewConversation); lease renewal on tool steps, not
  only on paragraph growth; permission-dialog detector in the dispatcher.
- Roadmap step 5 (THIS repo, ask first): per-account launch args/env, ports 9311-9313,
  shadow home for bf0d3282, fleet.json — unblocks parallel clones.
