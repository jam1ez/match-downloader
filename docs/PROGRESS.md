# Progress log: native SwiftUI Match Downloader

> Log of the SwiftUI rewrite and later fixes; add an entry per fix (see [DEBUGGING.md](DEBUGGING.md)). It was `redesign/swiftui/PROGRESS.md`. Files the early entries mention that no longer exist (`PLAN.md`, `PROMPT.md`, `REVIEW.md`, `redesign/mac/`, the screenshots, `tools/Desktop.swift`, and the `/next` and `/classic` web pages) were removed in cleanups and remain in git history.

Last updated: 2026-11-18, after native Phases 0–4 implementation and nonvisual verification. **Nothing has been committed.** Read the continuation and final checkpoint below for current state. The initial handoff below is retained as history.

Current status: native root bundle built; Swift/Python/Node/iOS and native workflow integration checks pass. REVIEW.md records the remaining Medium startup warning and unverified interactive/accessibility acceptance checks. Computer use remains disabled.

## Ground rules still in force (from the user's run instructions)
- Brief: `redesign/swiftui/PROMPT.md` (follow everything below its divider) and `redesign/swiftui/PLAN.md`.
- Keep this log current after each phase and before long steps.
- No screenshots or computer use unless the user asks. Skip visual checks and list them at the end.
- Keep tool output short. Build and test quietly; show failures or summaries only.
- Test only against a COPY of the library on port 8799 with MATCH_DOWNLOADER_DATA. Never touch the real `library/`. Never two servers on one library. The real app may be running on port 8766 (an old engine, started before the token change): leave it alone.
- Other sessions may edit this folder: touch only needed files, commit nothing, don't switch branches.
- `xcode-select` points at the Command Line Tools: use `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` for `swift`/`xcodebuild`.
- Python venv: `.venv/bin/python`. Xcode 26.6, Swift 6.3.3, iOS Simulator SDK 26.5 is installed.

## Preconditions: DONE
Rename finished (`/api/health` returns `"app": "Match Downloader"`, `Match Downloader.app` exists). Computer-use permission was NOT asked, per the user's instruction (skip visual checks).

## Phase 0: IN PROGRESS

### Done and verified
- **Engine (`app.py`)**: token file `<library>/.session-token` (0600, written at start in `__main__`, removed on exit only if it still holds our token); `MATCH_DOWNLOADER_TOKEN` overrides the token; `/api/health` now returns `"api": 1`. No other engine change.
- **Python tests (`tests/test_app.py`)**: added `test_health_reports_api_version`, `test_token_file_lifecycle` (subprocess on port 0, checks perms 0600, token in page, removed after SIGTERM), `test_token_env_override`.
  - Verified: `.venv/bin/python -m unittest discover -s tests` = 65 tests OK. `node --test tests/test_preview.mjs` = 3 pass, 0 fail.
- **Test library copy**: `/path/to/scratch` (events, ocr-tools, library.sqlite via sqlite3 .backup; one clip row, no clip video file copied).
- **Test server**: running in the background, pid 48067, `MATCH_DOWNLOADER_DATA=/path/to/scratch .venv/bin/python app.py --port 8799 --no-browser`, log `/path/to/scratch`. Token is in `/path/to/scratch`. Stop it with `kill 48067` when finished (it removes its token file on SIGTERM).
- **Fixtures** (real JSON captured from the 8799 server, in `mac/Tests/MatchCoreTests/Fixtures/`): `health.json`, `library.json` (one real "ready" reviewed clip, contains a real clip title and notes), `catalogue.json` (24 events), `event-with-recording.json` (VE-V5-26-65786 whole: 69 matches, 1 recording with metadata), `event-schedule.json` (RE-V5RC-25-9904 trimmed to 53 matches in original order: first 30 plus Q59, Q60, Q66, Q67, Q68, Q70, Q71, R161-1, QF1-1, SF1-1, F1-1 for the Canyon and Desert divisions, and F1-1 for Grand FInals). Q60-Q70 should select Q60, Q66, Q67, Q68, Q70 in each of the two divisions = 10 matches. Not yet captured: a probe result, a failing/needs-review library, an event with anchor/wallclock recordings or discovery candidates (the models handle these but no fixture exercises them).

### Written but NEVER COMPILED (may have errors)
All under `mac/`:
- `Package.swift`: swift-tools-version 6.2; macOS 26 and iOS 26; targets `MatchCore`, executable `MatchDownloader`, test target `MatchCoreTests` (resources: `.copy("Fixtures")`); `swiftLanguageModes: [.v6]`. Uncompiled. **It will fail to resolve until `Sources/MatchDownloader/` contains at least one .swift file (the directory is empty).**
- `mac/.gitignore`: .build, .swiftpm, xcodeproj, DerivedData. (Fine; not code.)
- `Sources/MatchCore/JSONValue.swift`: open-ended JSON enum with typed accessors. Uncompiled.
- `Sources/MatchCore/Models.swift`: Codable models: Health, ClipStatus, Clip (snake_case keys mapped, analysis and detect-anchor helpers), ClipAnalysis, LibraryState, QueueResult, Catalogue(Event), Division, Alliance, StreamOption, Match (`id` JSON key mapped to `matchID`), Program, Recording, StreamMetadata (wraps JSONValue), ChannelRecording, DiscoveryCandidate, Discovery, AutoTiming, StreamSummary, EventDetail (JSON `id` mapped to `eventID`), StreamProbe, PreviewSource, requests QueueRequest, StreamDraft (custom encode omitting nil id/duration), NewClip (accepts numeric or text times). Uncompiled and not yet tested against the fixtures. Things to check on first compile: `EventDetail.recordingDurations` is typed `[String: Double]?` and `location` is `JSONValue?`; check they decode the fixtures.
- `Sources/MatchCore/APIClient.swift`: `APIError`, `SessionToken` (reads the token file, env override), `APIClient` struct with one async function per endpoint in PLAN.md's table (health, library, videoURL, catalogue, loadEvent, queue, calibrate, saveStream, deleteStream, chooseStream, discoverStreams, probeStream, autoTime, previewSource, addClip, retry/cancel/delete/setNotes/setBounds), token provider closure with one retry on 403, error text taken from the engine's `{"error": …}`. Uncompiled. Possible compile issues: the `catch APIError.server(_, 403)` pattern may need the `status:` label; `#if canImport(FoundationNetworking)` import is harmless on Apple platforms.

### Not started (empty or missing)
- `mac/Sources/MatchDownloader/` (empty directory): needs `App.swift` (@main, WindowGroup with `NavigationSplitView`, accepts `--port` / `--data` or `MATCH_DOWNLOADER_PORT` / `MATCH_DOWNLOADER_DATA`), and `BackendProcess.swift` (app target only, NOT MatchCore).
- `MatchCore` still to write: `MatchQuery.swift` (port of `canonical`/`matchesQuery` in `web/mac/app.js` lines 278-289: Q67, QF1-1, R16 1-1, `Q60-Q70` ranges, comma/semicolon/newline lists, team numbers, case-insensitive), `Labels.swift` (showLabel, roundOf, matchDay, status names, `failure()`, source text, no-position text, clipTitle, sync text), `Format.swift` (clock, parseClock, byte size, plural, dayName, dateRange), and an empty-values-last `SortComparator` (Foundation only). Check whether `SortComparator` needs a Sendable key path under Swift 6.
- `mac/Tests/MatchCoreTests/`: no test .swift files exist yet (fixtures only). Need decoding tests for every fixture, `MatchQuery` tests, formatting tests, empty-last sort tests, and an opt-in integration test against port 8799.
- `mac/scripts/build-app.sh` (empty `scripts/` dir): release build, write Info.plist (bundle id `org.matchdownloader.app`, LSMinimumSystemVersion 26.0, executable "Match Downloader", `NSAppTransportSecurity` > `NSAllowsLocalNetworking`), icon placeholder in `mac/Resources/` (empty), ad-hoc `codesign -s -`, output `Match Downloader.app` beside `app.py`. For Phase 0 it must not overwrite the existing WebKit-wrapper bundle by accident: the existing bundle's `Contents/MacOS/Match Downloader` is git-ignored and its Info.plist still says `org.matchdownloader.desktop`. Cutover is Phase 3.
- BackendProcess design (decided, not written): find the project root (env override, the folder beside the .app, or walk up from the executable until `app.py` is found); if `/api/health` already answers with app "Match Downloader" and `api` present, attach using the token file; if `api` is absent it is an older engine with no token file, so show a clear "quit the old copy and reopen" message; if another app name answers, explain; otherwise start `.venv/bin/python app.py --no-browser --port N` with PATH including /opt/homebrew/bin, log to `<library>/desktop.log`, wait for health, read the token. On quit, send SIGTERM to a backend this app started, wait up to about 5 s, then SIGKILL. Do not stop a backend it only attached to.
- iOS check still to run from `mac/`: `DEVELOPER_DIR=… xcodebuild -scheme MatchCore -destination 'generic/platform=iOS Simulator' build`.

### Phase 0 "Done when" checklist
- [ ] `swift test` passes
- [x] Python suite and Node suite pass (re-run after any further engine change)
- [ ] iOS build of MatchCore succeeds
- [ ] App bundle launches against the 8799 test server
- [ ] Quitting stops a backend the app started

## Phases 1 to 4: NOT STARTED
Follow PROMPT.md. Each phase's "Done when" must be checked before the next.

## Git state at this point
Modified: `app.py`, `tests/test_app.py`. New and untracked: `mac/` (Package.swift, .gitignore, Sources/MatchCore/{JSONValue,Models,APIClient}.swift, fixtures), `redesign/swiftui/PROGRESS.md`. Note: `mac/`, `redesign/` also contain pre-existing "Watermarks Cleaned" folders from an external tool (git-ignored; not mine).

## Visual checks for the user (collected so far; list in final report)
None collected yet. Everything visual in PROMPT.md's Phases 1-4 will be unverified and must be listed.

## Continuation — 2026-11-18 (Codex)
- Located the checkout in the 2026-11-16 ScoutVault outputs folder; no branch changes or commits.
- Read PROMPT, PLAN, this log, the parity checklist, web behavior, API and project apple-design skill.
- Verified rename in source and Swift 6.3.3 / Xcode toolchain. Computer use remains disabled.
- First build exposed missing `NewClip.CodingKeys`; fixed. Added the minimal app entry point required to resolve the package.
- Sandbox caches redirected to /tmp/md-swift-cache and /tmp/md-spm-cache; no home-directory cache writes needed.
- Phase 0 remains in progress. Next: compile, fixture/query/format tests, backend lifecycle, bundle and iOS checks. No later phase started.
- Before long verification: creating our own fresh library copy and running existing suites; port 8766 remains untouched.
- Verification checkpoint: four Swift tests pass (real fixtures, query parity, formatting, empty-last sorting and request encoding); Python 65/65 and Node 3/3 pass.
- BackendProcess and staged bundle script written. Starting iOS and bundle/lifecycle verification. First sandboxed xcodebuild could not access simulator services or recognize the package; retrying with normal Xcode access.

## Phase 0 — COMPLETE (2026-11-18 Codex)
- Existing core compiles after NewClip.CodingKeys repair. Foundation-only shared core verified.
- Added MatchQuery, Format, Labels and EmptyLast with four passing Swift tests using the existing real fixtures.
- Added Mac-only BackendProcess: root/data/port overrides, health/API validation, token handoff, served-library validation, logging, owned-process shutdown and attach preservation.
- Staging build script creates an ad-hoc signed native bundle without replacing the old wrapper.
- Verified: swift build; swift test (4 pass); Python (65 pass); Node (3 pass); required xcodebuild MatchCore iOS Simulator (arm64 and x86_64, BUILD SUCCEEDED).
- Verified staged bundle launches against our own copied library on 8799. Automated --smoke-test launches the real bundle executable; owned backend stops and removes token on quit; attached backend remains running. No computer use or screenshots.
- Copy: /var/folders/28/mhkk8k4s46v3hy9rq6tcd4rh0000gn/T/match-native-z1qgyn8t/library. No test backend left running.
- Deviation: standard macOS application icon is the initial placeholder; bundle remains in mac/.build/staging until cutover.

## Phase 1 — IN PROGRESS
Before long implementation: adding native Downloads table, inspector, review/playback, actions and active-scene polling. Next gate is real fixed/detect/failure jobs on the library copy plus Swift regression checks. Interactive visual and accessibility checks remain skipped per user instruction.
- Phase 1 implementation compiles: native multi-select/sort/resize/customizable table and scopes, search, AVPlayer windows, Save As, guarded action confirmations/Delete key, notes/error inspector, review bounds sheet, active-scene polling, Dock counts and authorized notifications.
- Before long integration run: building staged bundle and exercising real no-clock detection, review trim/playability, notes, failing source, retry/stop/delete with native APIClient. Script makes another fresh copy and refuses occupied 8799. UI interaction itself remains unverified without computer use.

## Phase 1 — IMPLEMENTED; nonvisual gates PASS
- Real native APIClient verification passed against fresh copy match-native-verify-26770e9l: actual OCR job without a clock reached Needs Review; AVFoundation opened review; bounds 1–4 saved a playable 3-second MP4; notes persisted; actual 404 error surfaced; Retry → Stop → Delete passed. Owned test backend stopped.
- Native Table and controls compile; interactive table/keyboard/Save As/notification presentation checks are explicitly skipped with all other computer-use checks. No screenshots taken. These are not claimed as tested interactions.
- Rebuild hit Finder metadata on the staged bundle; build script now clears bundle xattrs before signing. No original bundle touched.

## Phase 2 — IN PROGRESS
Before long implementation: event catalogue/sidebar, schedule, filters/query selection, download and position sheets, and the single permitted embedded preview page/bridge. Will verify fixed job and preview initialization via native integration; provider playback may depend on external service availability.
- Phase 2 native UI and bridge written; compilation fixes underway (SceneStorage requires a nonoptional route). Added an empty-last comparator test through KeyPathComparator, plus schedule/fixed-download/real-probe/YouTube bridge integration checks.
- The `/embed/preview` page registration is the explicitly requested preview-route addition to app.py; all engine operations remain unchanged.
- Before long steps: rebuild and run Swift/Python/Node checks, then the native schedule integration on a new copy.
- Swift tests 5/5, Python 65/65, Node 3/3 pass after the preview route addition.
- First Phase 2 integration verified query selections and fixed 3-second MP4 playback. Probe returned valid real metadata with null duration; corrected the test's assumption and captured probe.json as a real fixture. Retrying before checking YouTube.

## Phase 2 — IMPLEMENTED; nonvisual gates PASS
- Native sidebar/catalogue/filter/Add Events; schedule with all requested columns, alliance scores/winner weight, empty-last sorts; filters/search Return-to-select; context menu, recording chooser, match inspector, download and calibration sheets.
- One requested new web page, `/embed/preview`, reuses existing preview.js and reports to a main-frame/origin-checked WKScriptMessageHandler; native Jump/Get Time and browser links. Space toggles preview windows.
- Native integration on fresh copy match-native-verify-yg9htfv5 passed Q67/QF1-1/Q60–Q70 selection parity, real fixed 3-second download/playability, real probe metadata, and real YouTube Q67 player ready at 3687.0 seconds. Backend stopped afterwards.
- Real probe fixture captured; added KeyPathComparator empty-last test. Python 65/65 and Node 3/3 remain passing.
- UI interactions/screenshots remain unverified per no-computer-use instruction. Xcode emitted a SwiftUI NSTableView reentrancy warning during app initialization; investigate during polish.

## Phase 3 — IN PROGRESS
Before long implementation: recording management/editor and automatic timing, Clip from Link/import, commands/settings, and cutover only after verification. Keep tools/Desktop.swift and browser interfaces.
- Phase 3 compiles with six Swift tests passing. Added recording inspector/editor (all sync/scope fields, probe/channel choices, embedded player/time capture/±10s), auto-discovery/timing on load with stale-response guards, Clip from Link and checked JSON import, native menus and Settings.
- Before long verification: test recording mutations/calibration, import, invalid inputs against a fresh copy; rebuild staged bundle. Cutover and README follow passing checks.
- Phase 3 native integration passed on fresh copy match-native-verify-qp_jl3qf: Add/Edit/Choose/Remove recording, calibration, bad event-code feedback, invalid clip rejection, numeric JSON import and real saved MP4. Owned backend stopped.
- Added API token-refresh/error-path tests; corrected a test counter expectation for a subsequent separate request. Re-running before cutover.
- Before long cutover build: default build destination now the root Match Downloader.app; signing completes in a temporary bundle first, then the prior bundle is preserved under mac/.build/previous-bundle-*. Native icon placeholder added. README describes native launch, browser fallback and overrides. No running app or real library is stopped or touched.

## Phase 3 — IMPLEMENTED; nonvisual gates PASS
- Native recording mutation/calibration and JSON import integration passed, including invalid link and bad event-code feedback. All 8 Swift tests pass (includes token refresh/error fidelity); previous regression suites remain green.
- Cutover script builds/signs a complete bundle before replacing the old app and preserves the old bundle in mac/.build. README now documents the SwiftUI app and native/browser paths; tools/Desktop.swift remains intact.
- Sandbox iconutil rejected a valid iconset; normal Xcode/tool access compiled it successfully. This was an environment restriction, not an icon-source error.
- Visual/keyboard interaction, notification banners, every-provider editor player and accessibility system-setting checks remain unverified per instruction. No claim of hands-on parity verification.

## Phase 4 — IN PROGRESS
Before long polish/review: inspect source with apple-design references; improve independent-window state, state restoration and narrow layout; remove initialization reentrancy; label controls/columns; then final build, all test suites, iOS compilation and native integration regression on copied libraries.
- Phase 4 polish: each workspace now owns an independent EventStore; polling is shared with active-window subscribers; identical library responses no longer trigger row replacement. Deferred selection restoration avoids changes during table initialization. Per-event selection and last route restore, native column width autosave supplements SwiftUI customization, and narrow windows collapse sidebar/scroll filters/use a compact scope menu. Recording sheets can fit shorter screens. Alliance VoiceOver labels explicitly say teams, score and winner.
- Next: source review fixes and final verification; visual/system-settings checks remain excluded.
- Source review fixes: sort direction/columns now restore; column widths use standard NSTableView autosave; empty states give a next action; inspector labels reflect Show/Hide; changed recording links clear obsolete sync details; preview messages ignore empty warnings; startup refuses another session token on a different port; generated cleanup reports excluded from Swift source discovery.
- Before final long checks: rebuilding the root bundle, then running all three opt-in native integration phases sequentially (fresh copy each), Swift/Python/Node regression, iOS MatchCore build and signature validation. No visual/system-setting checks will be performed.
- Final regression checkpoint: Python 65/65, Node 3/3, Swift 8/8, iOS MatchCore BUILD SUCCEEDED. Release compiler needed the schedule table extracted into its own computed view; fixed and release build/signing now succeeds.
- Re-running native checks on the final root bundle. Earlier native runs all passed but used the preceding bundle while the new release was rebuilding; retain those as prior evidence, not final-build evidence. Table initialization persistence writes are deferred to avoid delegate reentrancy.

## Final verification checkpoint — 2026-11-18
- Final release build succeeds and root native bundle is installed. Eight Swift tests, 65 Python tests (including preview route/token injection assertion), three Node tests and iOS MatchCore compilation all pass.
- Final root-bundle integration passed on separate copies: Downloads `match-native-verify-2wozmrgg`, Schedule/YouTube `match-native-verify-qfyooulh`, Recordings/import `match-native-verify-y0wn9u1r`. Actual OCR Needs Review, reviewed 3-second AVFoundation-playable trim, notes, real error/Retry/Stop/Delete, fixed MP4, Q67 at 3687 seconds, probe, recording mutations, calibration and imports passed. Each test backend stopped.
- Phase 4 source implementation/review is complete; REVIEW.md has no Critical/High findings. The AppKit startup reentrancy warning remains Medium after a real deferral fix attempt. Visual, VoiceOver, system settings and hands-on restoration/keyboard checks are unverified because computer use is disabled. Full interactive parity is not claimed.
- File-provider metadata is reapplied to the bundle in Documents: strict signing checks can reject the transient com.apple.FinderInfo xattr. Removing that attribute immediately before verification reports “valid on disk / satisfies its Designated Requirement”. The build script now retries that narrow cleanup/verification; app launches and native integration pass.
- Nothing committed; no branch switched; real library untouched, port 8766 left alone. tools/Desktop.swift and all browser fallback interfaces retained. Root app prior bundles are preserved in mac/.build/previous-bundle-*.
- Final lifecycle repeat on the root bundle passed owned shutdown and attached-server preservation. No server remains on 8799.
- Literal import audit removed the unused conditional FoundationNetworking import; final core imports Foundation only. Rebuilt native bundle, Swift 8/8 and iOS BUILD SUCCEEDED afterwards.
- Last source-review correction: a failed event load now clears the previous event and shows Can’t Open Event, matching the browser behavior instead of leaving the old schedule beneath a newly selected sidebar item.
- Final build report exported to the current chat outputs; local cleanup service returned changed=false with no remaining metadata findings. No code or prose was statistically rewritten.
- 2026-11-18 01:52 Claude: play crash fixed. Cause: SwiftUI VideoPlayer linked only _AVKit_SwiftUI, not AVKit, so creating a player view aborted (crash report Match Downloader-2026-11-18-015117.ips). Replaced with NativePlayerView (AVPlayerView wrapper) in DownloadsView.swift; rebuilt bundle, AVKit now linked, signature ok, swift test passes. Play not clicked by me.
- 2026-11-18 01:56 Claude: schedule table now Match/Division/Red/Blue/Source/Download (Day and Video position removed from the table; still in inspector and Day filter), filter bar tidied, status line (N of M selected / Return hint). Preview and playback windows: default 960x540 (not full screen), content-aspect locked to the video (16:9 for preview; real clip shape for playback), controls moved to toolbar, status in subtitle, no bar under the player. Rebuilt, signed, swift test 8/8. Not visually checked.
- 2026-11-18 01:59 Claude: restyled toward the previous web look: red/blue dots + space-separated teams + dimmed losing score in alliance cells; glass capsule filter pill; floating glass status pill; toolbar split into [refresh, preview, position] | Download… | inspector toggle; match inspector rebuilt (large title, right-aligned facts, alliance card, capsule buttons, Started shown as a time, Day as 'Day N, …'); inset table without alternating rows. Built, signed, swift test 8/8, app relaunched. Not visually checked.
- 2026-11-18 02:05 Claude: visual refinement toward the first (web) design. New Theme.swift (canvas #1c1c1e/#fbfbfd, alliance dot colours, grey selection tint, soft capsule/card/floating-capsule styles, shared InspectorHeading/Section/Facts). Schedule + Downloads tables: inset, no zebra, transparent scroll background on canvas, grey selection via .tint on the Table (UNVERIFIED visually: if rows still select blue, the tint is not honoured by Table and an NSTableView bridge in TablePersistence is the fallback). Filter pill and status pill use soft fills/material instead of glass; inspector scorecard is a soft card; Download inspector rebuilt in the same layout. Files: Theme.swift (new), EventView.swift, DownloadsView.swift. swift test 8/8, iOS MatchCore build ok, relaunched.
- 2026-11-18 02:07 Claude: schedule table decluttered to match the first design: zebra rows back (alternatesRowBackgrounds true), taller rows (Match cell padded), Source column hidden by default (still in header menu and inspector), Division column auto-hidden for single-division events, wider alliance columns, column storage keys bumped to v3. Not visually checked.
- 2026-11-18 02:11 Claude: table lines removed via NSTableView bridge (gridStyleMask empty, intercell width 14) for schedule and downloads tables; schedule Download column is now a single status dot (green saved, blue in progress, orange needs review, red failed, grey waiting/stopped) with tooltip + VoiceOver label (StatusDot in Theme.swift). If lines persist they come from SwiftUI row separators, not the grid. Not visually checked.
- 2026-11-18 02:15 Claude: FIXED hang (100% CPU layout loop at launch, 'not responding'). Cause (from sample): NSTableView column autosave in TablePersistence fought SwiftUI TableColumnCustomization once columns were hidden (Source default-hidden, Division auto-hidden). Removed the autosave; the bridge now only clears grid lines; SwiftUI customization keeps widths/order/visibility. Idle CPU back to ~0-7%. Column widths saved under the old NSTableView autosave key are ignored.
- 2026-11-18 02:24 Claude: videos that can't be embedded (YouTube error 101/150/153 etc.): PreviewBridge.error now captures the player error; the preview window shows a card with the reason and a prominent 'Open in Browser at HH:MM:SS' button; links the player opens in a new window (Watch on YouTube) now go to the default browser at the match time (WKUIDelegate); 'Open in Browser' added to the schedule right-click menu and the match inspector. Files: PreviewView.swift, EventView.swift, Verification.swift (Coordinator init). Not tried against a real embed-blocked video.

## Quit keeps downloads going (2026-11-18)
- Engine: `POST /api/quit-when-idle` (only for an engine the app started, `MATCH_DOWNLOADER_MANAGED=1`). It keeps working, then exits once no clip is queued/downloading/analyzing/processing. Tests added in `tests/test_app.py`.
- App: Quit asks the engine to exit when idle instead of stopping it; reopening the app cancels that. If the engine cannot be asked, it is stopped as before.
- Verified on a throwaway library, port 8799: quit with an active download left the engine running, and it exited after the download finished. Not verified: a real download across a quit.
- Found while testing: `terminate` waits in the modal-panel run-loop mode, which the main dispatch queue does not serve, so the reply uses `RunLoop.main.perform(inModes:)`.

## Archive and remove events (2026-11-18)
- Engine: `POST /api/events/archive` and `/api/events/remove`; archived SKUs live in `library/events/archived.json`; the catalogue response gains `archived`. Remove deletes only the saved schedule and recordings, never clips.
- App: sidebar context menu and swipe actions on saved events (Archive, Unarchive, Remove from This Mac with a confirmation); an Archived section appears when needed.
- Verified: engine test, Swift decode test, release build. Not verified by clicking through the UI.

## Engine version check and speed-ups (2026-11-18)
- Engine API is now 2; the app refuses an older engine still running in the background (that is what caused a "not found" error on Archive) and tells the user how to stop it. A 404 now explains itself.
- Encodes use the Mac hardware encoder (h264_videotoolbox) with libx264 fallback; YouTube downloads prefer H.264/AAC at 30 fps or less, so the review window rarely needs re-encoding.
- Measured on a real 2-minute YouTube clip, temp library, port 8799: about 119 s total, of which about 99 s was the section download (1.2x real time) and 8 s was the hardware encode. The download is now the bottleneck.

## Collapsible sidebar sections (2026-11-18)
- Archived (collapsed by default) and Event Catalogue (open by default) can be collapsed; the choice is remembered, and both open while searching. Not verified by clicking.

## Download progress on hover (2026-11-18)
- Engine: `/api/library` adds `progress {fraction, eta}` for downloading/processing jobs, read from ffmpeg output of the running step only. Reading the match clock has no known length, so no fraction.
- App: Status cell shows a ring (filled when known) and a 2 pt hairline; hovering the cell expands it to a 5 pt bar with "42% · about 1 min left". Inspector shows the bar always. Row height does not change. Reduce Motion respected.
- Verified: real 2-minute download on a temp library reported steady fractions and ETA; Swift and Python tests. Not verified by looking at the hover in the app.

## Progress bar fix (2026-11-18)
- Engine: progress combines yt-dlp video and audio passes, never moves backwards within a step, and holds its place across automatic retries.
- App: the bar fill is a scaled shape (no GeometryReader, no layout animation); the inspector reserves a fixed-height block so nothing shifts.
- Could not reproduce the engine-side bounce on YouTube (raw ffmpeg times were monotone in a live match-detection download); the fixes cover the likely causes. Not verified by looking at the UI.

## New app icon (2026-11-18)
- Replaced the placeholder (flat systemBlue) with a graphite tile on the macOS 824 pt grid: white play triangle over a red/blue scrubber (the two alliances). Drawn by `mac/scripts/make-icon.swift`; `build-app.sh` installs it. Dock caches icons: relaunch, or `killall Dock`.

## Two downloads at once; Worlds folder (2026-11-18)
- Engine runs up to 2 jobs at once (`MATCH_DOWNLOADER_PARALLEL`, 1-4); OCR helper build is locked. Real test: three 90 s clips peaked at 2 running.
- Worlds: `worlds-season.json` picks the year and folder title; `worlds.json` holds each year (2026 SKUs filled in). Catalogue response gains `worlds`; those events leave the general lists. Sidebar folder "Worlds 26" is collapsible; right-click opens the vexworlds.tv channel. `tools/new_worlds_season.py <year> "<title>"` writes next year (reproduces the 2026 block exactly). Real test: RE-V5RC-26-4025 loaded with 2970 of 2982 matches positioned.
- Not verified by looking at the sidebar.

## Sidebar order and defaults (2026-11-18)
- Order: Library, On This Mac, Worlds, Archived, Event Catalogue. Worlds and Archived start collapsed (new storage keys, so earlier choices reset once). Not verified by looking.

## Start and end sliders for Quick Download (2026-11-18)
- Download sheet (and Settings): in Quick Download only, Start (-60 to +60 s) and End (-60 to +120 s) sliders in 5 s steps, a plain-words summary of the resulting clip, and Reset. Preview start includes the start slider.
- Engine: `startAdjust`/`endAdjust` on `/api/events/queue`, fixed mode only, validated, clip must stay at least 5 s. Test added.
- Not verified by looking at the sheet.

- Later the same day: the two sliders became one two-thumb range slider (`ClipRangeSlider`); left thumb is the clip start, right thumb the end, 5 s steps, at least 5 s apart, arrow keys and VoiceOver adjust the focused thumb. Engine unchanged. Not verified by dragging it.

## Adjust saved clips (2026-11-18)
- Engine: `POST /api/clips/<id>/adjust {start,end}` (source seconds). Inside the old range the saved file is trimmed locally; beyond it the wider range is downloaded again. The old file stays until the new one is complete; failure, cancel or an interrupted run restores the old range. Tests added.
- App: "Adjust Length…" (right-click and inspector) opens a sheet with the two-thumb slider: 0:00 is the current start, drag outward to add up to two minutes each side, inward to cut.
- Verified live on a temp library: 60 s download, trim to 40 s (4 s), extend to 90 s (90 s). Not verified by dragging the slider.

## Livestream section and login-required wording (2026-11-18)
- Event panel (no match selected): a "Livestream" section lists the video found for each day with Change… (opens the recording editor for that day, all divisions), Use Automatic (removes your override) and Open. Not verified by clicking.
- UND Signature (RE-V5RC-26-4244): its built-in links are Vimeo event videos 1193358615 and 1216546057 under event 5938928, the same event as the official VEX Events webcast link, so the links are right. Vimeo serves the player only to signed-in viewers (player.vimeo.com 401; yt-dlp "web client only works when logged-in"), so in-app preview and download cannot work without credentials. Not bypassed.
- Engine treats that error as permanent (no wasted retries); failures now say a login is needed and point to Livestream.

## Wrong Vimeo video in preview (2026-11-18)
- Cause: preview.js took the first number in the path as the Vimeo video id. For vimeo.com/event/<event id>/video/<video id> that is the event id (5938928), which is a different public video ("Camel Strips", 1:47), hence "match time is beyond the end of this recording". Fixed in preview.js (id after /video/), the engine (`boxcast()` rewrites event video links to vimeo.com/<id> before yt-dlp, which had also resolved the wrong video), and the Swift Open in Browser link (vimeo.com/<id>#t=Ns). Tests added (node, Python).
- The real video is login/embed-restricted on Vimeo, so preview now reports it as unavailable and offers Open in Browser; not verified that Vimeo seeks to the match time.

## Livestream shift and full test pass (2026-11-18)
- Event panel > Livestream: "Shift All Matches" slider (±5 min, 1 s steps, stepper for ±1 s, Reset). Saved on release to the engine (`POST /api/events/timing-offset {sku, offset}`, ±600 s), stored as `timingOffset` in the event and kept across refreshes. Every found position moves (feed, estimates, your recordings, auto timing); positions set with Set Video Position… or recording calibration stay. Engine API is now 3. Tests added (Python, Swift). Verified against a library copy over HTTP; not verified by dragging the slider (no screen capture here).
- Fix: recording probes (Read Details, recording-length checks) read Vimeo event links as the event id's video, the same wrong-video bug fixed for preview and download. The link rewrite now lives in `event_streams.media_url` and both the engine and probes use it. Test added.
- Fix: `worlds.resolve` no longer raises KeyError for a program missing from its allowed-codes table.
- Full pass: 84 Python, 4 Node, 14 Swift tests pass; clean Swift build has no warnings; web pages (/, /next/, /classic/) load with no console errors.
- Seen, not fixed: AppKit logs "reentrant operation in its NSTableView delegate" on launch (will become an assert in a future macOS); tests leave one unclosed SQLite connection (ResourceWarning).

## Progress bar fill drawn lower than its track (2026-11-18)
- Screenshot showed the blue fill below the grey track in the inspector. The fill was a scaled capsule in an overlay with a 2.5 s implicit animation, which also animated layout shifts. Replaced with `BarFill`, a shape drawn in the same rectangle as the track, with no animation of its own (it steps as the engine reports). Not verified by looking.

## Playback keys and window size (2026-11-18)
- Layout unchanged (system AVPlayerView floating controls). The playback window now answers: Space/K play-pause (replays from the start at the end), Left/Right skip 5 s (Shift: 10 s), J/L 10 s, Up/Down volume, M mute, [ / ] speed, , / . frame step, Home/0 start, End end, F full screen, Esc exit full screen or close. Space no longer closes the window. Command/Control/Option combinations are left to the menu bar.
- `KeyPlayerView` (AVPlayerView subclass) takes first responder and routes keyDown; `PlaybackMath` in MatchCore holds the clamping/speed arithmetic (unit tested). `--verify-player <mp4>` checks every command against a real AVPlayer plus the key mapping: passes. Not verified by pressing keys in a live window.
- Default playback window 1120x630 (was 960x540); the preview window is unchanged.

- Arrow keys fix: AVPlayerView hands focus to an inner view (AVDesktopPlayerViewContentView) that steps one frame per arrow press, so a keyDown override never saw them. `KeyPlayerView` now installs a window-scoped local key monitor that answers first (plus performKeyEquivalent/keyDown as backups). `--verify-player` now sends real key events through the application to a window holding the player: right arrow +5 s, left -5 s, shift-right +10 s, space play/pause: passes. A first version without the monitor failed that same test (one frame).

## Keyboard control in the recording preview
- The recording preview (YouTube, Vimeo and BoxCast/Worlds streams) now answers the same keys as the playback window: space or K play/pause, arrows skip 5 s (Shift: 10 s) and change volume, J/L 10 s, M mute, `[`/`]` speed, 0/Home restart, F full screen, Esc close. Space no longer closes the window.
- `KeyRouter` (window-scoped key monitor) is shared by `KeyPlayerView` and the new `KeyWebView`; `web/preview.js` gained `control()` with adapters for YouTube, Vimeo and plain video; tested in `tests/test_preview.mjs` and the headless `--verify-player` check.


## Audit fixes: cancellation, event state, recovery, duration (2026-11-19)
- Cancelling a queued adjustment restores the saved clip's bounds, mode, detection settings and ready state under the worker lock. Worker claims now read and transition the row under that lock; adjustment steps check cancellation before changing status.
- Event busy state belongs to the current operation. Switching events releases the previous operation's UI state; stale timing/edit completions cannot clear a newer operation or publish an old edit error.
- Library connection errors clear after a successful poll. Operation failures remain available, and the FFmpeg warning follows the latest engine response.
- Manual clip creation enforces 1-3600 seconds in the engine and native form.
- Regression checks reproduced the four original failures before fixes. Working-tree validation: 86 Python tests, 19 Swift tests and 6 Node preview tests pass. Swift build/test output has no warnings. Python retains the previously recorded unclosed SQLite connection ResourceWarning.
- Exact staged source: 84 Python tests, 18 Swift tests and 6 Node preview tests pass. Release bundle builds and passes codesign --verify --deep --strict. The clean checkout reports three pre-existing SwiftPM warnings for absent Watermarks Cleaned exclude folders; no Swift compiler warnings.
- Tests use temporary libraries and controlled responses. No real library changes, live provider validation or visual checks. Existing unrelated edits remain unstaged.

## Scouting — My Team and event selection (2026-11-30)

- **Settings → Scouting** remembers a team number and program for new plans. **Scouting → My Team** uses that preference to list upcoming and past events, then loads the chosen event's roster into the existing review sheet. A missing roster can be replaced by a pasted roster or CSV while retaining the event link.
- Phase 2 can reuse the authenticated `/api/scouting/team-events` and `/api/scouting/event-roster` routes and the saved target event SKU, VEX event ID, season ID and roster source. The picker leaves the normal event catalogue alone. Later Phase 2 work still includes event-wide search, roster refresh and opponent history.
- Verified 33 Swift and 91 Python tests. A live check through an isolated engine on port 8799 found 12 events for 96Z, loaded 94 teams for Mecha Mayhem and saved and reopened the event-linked plan. Visual layout and VoiceOver remain unverified.

## Scouting — Phase 2 event search, roster refresh, and opponent match discovery (2026-11-30)

- **Event Search & Link/SKU Lookup**: Added `/api/scouting/events/search` (`scouting.py`, `server.py`, `APIClient.swift`) and segmented `My Team` / `Find Event` picker in `MyTeamEventsSheet.swift` supporting event names, `RE-…` / `VE-…` codes, and VEX Events URLs with the existing roster review flow. Extended `/api/scouting/event-roster` to resolve by `sku` when `eventId` is absent.
- **Roster Refresh**: Added `RosterRefreshDiff` (`ScoutingModels.swift`), `ScoutingStore.previewRosterRefresh`/`applyRosterRefresh`, and `RosterRefreshSheet.swift` to preview added/removed teams before applying, preserve stars for unchanged teams and manual selections, and leave the existing roster untouched on failure.
- **Past Same-Season Match Discovery**: Added `/api/scouting/discovery/{start,status,cancel}` (`API_VERSION = 6`, coordinated `BackendProcess.engineAPI = 6`), caching under `library/scouting/cache/` (isolated from `library/events/` and **On This Mac**), batched team ID & season event queries, per-event deduplicated division/match fetching with bounded concurrency, library merge, played vs registered-only separation, and partial-failure retry recovery. Added **Past Matches**, **Competitions**, and **Roster** views plus progress/retry banners in `ScoutingView.swift`.
- **Verified automatically**: 95 Python tests (`tests/test_scouting.py` covers SKU/link/name search, 94-team deduplication + `My Team` exclusion + repeated `Q12` match keys, older roster-only plan + library merge + past target event exclusion, and mid-scan timeout/partial recovery), 6 Node preview tests, 37 Swift tests (`MatchCoreTests` + `MatchDownloaderTests`), clean debug macOS build (0 warnings), iOS `MatchCore` build (`BUILD SUCCEEDED`), and isolated port-8799 engine startup/shutdown (`api: 6`).
- **Not verified**: Live end-to-end discovery scan against external VEX servers (upstream `/seasons` and name-search endpoints returned HTTP 429 during read-only probing; `ROBOTEVENTS_API_KEY` unset), release `.app` rebuild, and interactive UI / visual / VoiceOver checks.

### Phase 2 build verification and fixes

- The old app bundle expected the previous engine API. Rebuilt, signed, and installed the API 6 bundle in the project, with the previous bundle retained under `mac/.build/`.
- Discovery now distinguishes unscored 0–0 placeholders from played matches, keeps registered-only opponents on cache hits, and makes an interrupted scan retryable after engine restart. Changes to the opponent scope, program, season, or target event mark existing discoveries stale.
- The default season now rolls forward in June. Event name searches keep partial results visible without caching an incomplete index as complete. Live name search encountered VEX rate limiting, and lookup by event code succeeded.
- Passed 98 Python, 37 Swift, and 6 preview tests. Live authenticated HTTP verification loaded the 94-team Mecha Mayhem roster and found 46 unique played matches for two sampled opponents across four events outside the library.
- The signed app built and verified. Native startup against port 8799 was blocked by a separate preview library. Alternate-port launches did not complete the native smoke check in this environment. The preview and real library were left alone. Interactive layout and VoiceOver are unverified.

### Override-only scouting discovery (2026-11-30)

- Find Past Matches uses the 2026–2027 Override season for discovery, including on plans linked to older events. Older discovery snapshots are ignored, and schedules need a verified season before they can contribute matches. The original plan and library data are preserved.
- Installed the signed API 7 app. Passed 99 Python tests and 37 Swift tests. A live scan from an older-season roster returned 46 played matches across four Override events. The interactive UI was not exercised.

## Scouting — Phase 3 replay detection and recovery (2026-11-30)

- **Replay Readiness Engine (`API_VERSION = 8`)**: Added `_evaluate_event_replays`, per-URL deduplicated probing (including concurrent in-flight probe sharing), permanent media-failure vs transient-failure classification, and per-match `readiness` (`ready`, `needs_timing`, `no_replay`, `unavailable`, `could_not_check`), `eligible`, `readinessReason`, `url`, `timestamp`, `timing`, plus event-level `replayStatus`, `readyMatchCount`, `needsTimingCount`, `replayCandidates`, `recordings`, `days`, and `divisions` in `scouting.py`. Override metadata and manual calibrations persist under `library/scouting/cache/overrides/` without adding discovery events to `library/events/` (**On This Mac**).
- **Recovery API Routes**: Exposed `/api/scouting/discovery/recheck-event`, `/save-recording`, `/calibrate-match`, and `/find-team-events` in `server.py`, coordinated `API_VERSION = 8` (`jobs.py`) / `engineAPI = 8` (`BackendProcess.swift`), and added `MatchReadiness`, `ScoutingReplayCandidate`, `ScoutingEventAppearance`, `ScoutingTeamAppearanceResponse`, `ScoutingModels` readiness helpers, and `APIClient` methods in `MatchCore`.
- **Native UI & Sheets**: Added Readiness column, readiness filters, Space/Return/double-click **Preview** (`PreviewWindow`), **Open in Browser**, **Set Video Position…**, **Add Recording Link…**, **Try Again**, **View Results**, **Teams Still Missing Footage** disclosure (`Find Another Event`), and inspector recovery actions in `ScoutingView.swift`, `ScoutingStore.swift`, and `ScoutingRecoverySheets.swift`.
- **Verified automatically**: 106 Python tests (including 7 new Phase 3 tests for `no_replay`, provider failure + `recheck_event`, wrong-day `needs_timing`, untimed replay recovery + preserved calibration, login-gated Vimeo 401 `unavailable`, shared-URL single probe, and `find_team_appearances`), 6 Node preview tests, 41 macOS Swift tests (`MatchCoreTests` including `ScoutingPhase3Tests` + `MatchDownloaderTests` including `ScoutingStoreTests`), clean debug macOS `swift build` (0 warnings), iOS `MatchCore` Simulator build (`BUILD SUCCEEDED`), and isolated port-8801 engine check (`api: 8`, 403 unauth, 400 validation, empty `events/`, `SIGTERM` `.session-token` cleanup).
- **Not verified**: Release `.app` bundle rebuild/signing, live external replay probing against OpenScout/Jumper/yt-dlp, interactive macOS UI layout, keyboard navigation, and VoiceOver.

## Scouting — Phase 4 recommendations, By Team view, and preview (2026-11-30)

- **Coverage-First Recommender (`ScoutingRecommender.swift`)**: Added deterministic greedy recommendation selection (`API_VERSION` stays `8`) in `MatchCore` counting each opponent once for initial coverage per estimated clip minute (`defaultClipMinutes = 3.0`) within `viewingBudgetMinutes`, preferring starred opponents, avoiding duplicate matchups, breaking ties by recency -> timing confidence -> canonical ID, allocating leftover budget to extra starred clips, joining ready saved offline clips (`eventRef` + `matchRef`) without counting `needs_review`/unlinked clips as saved coverage, and preserving pinned (`selectedMatchKeys`) and excluded (`excludedMatchKeys`) picks across recomputation.
- **Suggested Matches, By Team & Swap Flow**: Added `includeMatch`, `removeMatch`, `swapMatch`, and `resetRecommendations` in `ScoutingStore.swift`, `ScoutingSwapSheet.swift` for picking ranked ready alternatives, and updated `ScoutingView.swift` with **Suggested** (default) and **By Team** (grouped by **Saved Offline**, **Ready Footage Elsewhere**, and **Missing Footage** with inline team matches/actions), **Space**/`Return`/double-click **Preview**, **Include/Remove/Swap** controls, and inspector summaries.
- **Verified automatically**: 106 Python tests, 6 Node preview tests, 46 macOS Swift tests in 8 suites (`ScoutingRecommenderTests` + `ScoutingStoreTests`), clean debug macOS `swift build` (0 warnings), and iOS `MatchCore` Simulator build (`BUILD SUCCEEDED`).
- **Not verified**: Release `.app` bundle rebuild/signing, interactive preview playback, **By Team**/**Suggested** layout, keyboard focus, and VoiceOver.

## Scouting — Phases 5 & 6 download queueing, acceptance, and API 9 release bundle (2026-12-01)

- **Multi-Event Queue Preflight & Endpoint (`API_VERSION = 9`)**: Added `Scouting.prepare_queue` in `scouting.py` and `POST /api/scouting/queue` in `server.py` (coordinated with `jobs.py` `API_VERSION = 9` and `BackendProcess.engineAPI = 9`). Preflights requested keys against current readiness/timing/bounds, deduplicates active jobs in SQLite (`event_ref` + `match_ref`), keeps outside-library events out of `library/events/` (**On This Mac**), returns per-match `acceptedKeys`/`skipped`/`existing`/`rejected`, and leaves `/api/events/queue` and `/api/clips` untouched.
- **MatchCore Coordinator & Native Review Sheet**: Added `ScoutingQueueRequest`/`ScoutingQueueResponse` (`ScoutingModels.swift`), `APIClient.scoutingQueue`, `ScoutingQueueCoordinator.swift` (multi-event grouping, duplicate elimination, partial failure reconciliation, retryable IDs), `ScoutingDownloadSheet.swift` (reusing `DownloadOptions`, preventing double-submit, revealing new clips in **Downloads**, and retrying partial failures), and wired **Review & Download…** and **Show in Downloads** across `ScoutingView.swift` and `WorkspaceView.swift`.
- **Release Bundle & Automated Verification**: Rebuilt, backed up the previous API 7 bundle under `mac/.build/previous-bundle-*`, signed `Match Downloader.app`, and verified `codesign --verify --deep --strict`. Passed **108 Python tests** (including real `ffmpeg` clip encoding to `ready` offline MP4 via `/api/scouting/queue` and full Phase 6 lifecycle/offline-relaunch fixture), **6 Node preview tests**, **49 macOS Swift tests in 9 suites** (0 warnings), **iOS Simulator `MatchCore` build** (`BUILD SUCCEEDED`), isolated port-8801 API 9 engine check (`{"app": "Match Downloader", "status": "ready", "api": 9}`, 403/400 validation, `SIGTERM` cleanup), and native `.app --smoke-test --port 8801` (`MATCH_NATIVE_READY owned=true`).
- **Pending interactive / live acceptance**: Live replay probing against external hosts, interactive macOS UI layout (including `NSTableView` delegate reentrancy warning logged during `--smoke-test` shutdown), live preview window playback, keyboard navigation, and VoiceOver remain unverified by eye.

## Scouting release audit (2026-12-01)

- Added a Keychain-backed VEX Events API key in Settings → Events and corrected official results links for VEX V5, VEX U and VEX AI. The engine applies changes to new requests, honors provider cooldowns and reuses finished-event schedules for 14 days. The existing environment variable remains supported alongside `VEX_EVENTS_API_KEY`.
- Published schedules before checking replays and prioritized recordings that cover opponents still missing footage. Check Remaining Replays reuses the loaded schedule. Individual replay checks can search by title. Cancelling a scan preserves its published schedules, and new recordings on saved events use the library’s recording ID.
- Cached recommendations and throttled snapshot writes. In the copied scouting plan with 1,335 played matches, an unchanged poll returned 19 bytes and the full snapshot was 924,264 bytes.
- Added team links to By Team, keyboard actions for picks, and a Quick Download hint for calibrated or broadcast-start footage. Local plans load independently of the catalogue. The initial catalogue mounts as a fresh outline to avoid AppKit reentering its row-height calculation during insertion.
- The signed API 10 bundle passed the native launch and engine cleanup check with a copy of the scouting data. The run did not log the AppKit warning. Offline playback, the shared OpenScout connection and the VEX U and VEX AI Override season lookups were verified. The suites passed 113 Python, 49 Swift and 6 preview tests.

## Scouting UI layout & clipping fixes (2026-12-01)

- **Replaced `List` + `DisclosureGroup` in `By Team`**: Switched `byTeamView` in `ScoutingView.swift` to `ScrollViewReader` + `ScrollView` + `LazyVStack` with custom disclosure rows so expanding teams (even with 40+ matches) pushes subsequent rows cleanly with zero `NSTableView` height-cache overlap.
- **Wrapping Inspector Actions & Header/Card Truncation**: Added `WrapLayout` in `ScoutingView.swift` for all multi-button action bars and team links inside `scoutingInspector`, gave card containers `.frame(maxWidth: .infinity, alignment: .leading)` with `.lineLimit(1)` / `.fixedSize()` controls, placed long `planHeader` event titles on their own full-width line, capped `missingFootageDisclosure` height (and hid it on `By Team`), and constrained `competitionRow`, `ScoutingSwapSheet`, `ScoutingDownloadSheet`, and `TeamAppearancesSheet` so long event/team names never squeeze buttons.
- **Clean `--smoke-test` Engine Shutdown**: Stopped owned child engine explicitly in `App.swift` `--smoke-test`. Rebuilt and signed `Match Downloader.app` (`codesign --verify --deep --strict`), passed 113 Python tests, 49 Swift tests (0 warnings), 6 Node preview tests, iOS `MatchCore` build, and clean `--smoke-test --port 8801` (`MATCH_NATIVE_READY owned=true`, `SMOKE_TOKEN_REMOVED=yes`, zero AppKit warnings, port `8801` freed). Visually confirming the updated layout requires reopening the rebuilt app.

## Searchable Add Events & Non-Blocking Schedule Open (2026-12-01)

- **Unified Cross-Season & Multi-SKU Search (`API_VERSION = 11`)**: Added `POST /api/events/search` (`scouting.py`, `server.py`, `APIClient.searchEvents`) and `EventCodeParser.extractDirectSKUs` (`Format.swift`) so `AddEventsSheet` resolves single/multiple pasted event codes or VEX Events links directly (`sku[]` batching, preserving order and reporting unresolved codes) and searches event names across recent seasons (`V5RC`, `VIQRC`, `VURC`, `VAIRC`, or all programs) alongside local saved/catalogue/Worlds events.
- **Searchable `AddEventsSheet` Picker & One-Click My Team Tab**: Replaced the plain text box in `AddEventsSheet.swift` with a unified search bar + program filter, instant local matches, debounced cross-season search, batch `Add All` for pasted lists, rows showing date (`Format.eventDateRange`), city, program, and event code with `Open` / `Add` buttons, and a one-click `My Team` tab displaying upcoming and past competitions for the saved team (with inline setup and team switching).
- **Immediate Schedule Open & Separate Replay Status**: Updated `EventStore.swift` (`load` and `openLoaded`) to display the schedule immediately (`loading = false`) as soon as `/api/events/load` returns, running stream discovery and auto-timing asynchronously in the background. Added a dedicated `replayStatusBar` in `EventView.swift` so recording checks, ready counts, missing-recording actions, and failures appear separately from the schedule without blocking interaction.
- **Verification**: Passed 114 Python tests (`unittest`), 6 Node preview tests, 51 macOS Swift tests in 9 suites (`StoreTests`, `CoreTests`, etc.), iOS Simulator `MatchCore` build (`BUILD SUCCEEDED`), signed `Match Downloader.app` release build, and clean `--smoke-test --port 8801` on a disposable data directory.

## Responsiveness and download performance (2026-12-01)

- Indexed schedule text once per event version off the main actor and parsed each query once. On the copied 2,982-match event, the shipped filter returned the same results as the original filter in under 9 ms median for the four benchmark queries.
- Cached saved-event summaries and deferred network name search until submission. Warm catalogue requests fell from 38.5 ms to 0.6 ms median. A public 69-match event returned its schedule in 0.83 s, with recording lookups running afterward.
- Skipped future match schedules while retaining registration lookups. A bounded replay check starts before the rest of a large schedule scan finishes. Polls carry changed events and progress, with a full-snapshot fallback if the client’s version is no longer available. The copied 1.26 MB snapshot produced a 1.7 KB progress update.
- Removed the duplicate initial preview navigation. Quick Download reuses an exact H.264/AAC section when it passes format and duration checks. The measured final MP4 step dropped from 5.54 s to 0.06 s on the copied 720p fixture. Automatic timing limits OCR to one job at a time.
- Signed and installed the API 12 app. Verified its startup and engine cleanup on a copied library, plus 117 Python, 51 Swift and 6 preview tests.

## Quick Scout, incremental refresh, and watch queue (2026-12-01)

- Added **Fill Coverage Gaps**, **Starred Teams**, **Refresh New and Recent Events**, and **Full Scan** to Find Matches. Quick Scout keeps existing results, limits recent-event checks by the viewing budget, and stops scheduling work when it has enough footage. Incremental refresh keeps fresh successful results and retries failures. Finished replay evidence can be reused across plans while its schedule and timing inputs agree.
- Added **Watch Picks** to Suggested. The queue prefers downloaded clips, opens only the current player, and remembers order, watched matches, flags, and the current pick per plan on this Mac.
- Compatible Quick Downloads reuse recording resolution in memory and perform an accurate single cut. The network range fixture verified one resolver call for two clips, the requested start frame, and separate audio. For one copied 40-second clip, median child CPU time fell from 31.48 s to 3.96 s and wall time rose from 4.10 s to 5.48 s.
- Signed and installed the API 13 app. Passed 121 Python, 52 Swift, and 6 preview tests, plus native startup and engine cleanup against a copied library.

## Reliability, HTTP keep-alive, and inspector polish (2026-12-02)

- **Engine & download reliability (`67bb887`)**: Enabled SQLite WAL mode and indexes, event-driven `QUEUE_WAKE`, signed media URL TTL (`media_ttl`), `.session-pid` stale-token recovery, `LibraryStore.sameIgnoringProgress` + `startBackgroundWatch()`, resilient bulk Stop/Retry/Delete, and clearer timeout/404 messages.
- **HTTP keep-alive pooling (`events.py`)**: Added thread-safe `urllib3.PoolManager` connection reuse in `remote()` (with automatic fallback when `urlopen` is patched in tests or `urllib3` is unavailable) to avoid per-request TLS handshakes during multi-event scans.
- **Inspector wrapping & async clip export**: Moved `WrapLayout` (with max-width clamping) into `Theme.swift` and applied it to `DownloadInspector`, `EventView.livestreamRow`, and `RecordingsInspector`; moved `DownloadsView.save` MP4 export off `@MainActor` via `FileManager.copyItem` + `replaceItemAt`; added an empty-queue guard in `ScoutingWatchSheet`.

## Slugger Signature Event catalogue (2026-12-07)

- Built in the Louisville middle school event (`VE-V5-26-65538`). The catalogue merges it with cached and refreshed Jumper results by SKU. An isolated engine returned one catalogue entry and loaded 163 matches from the live event service. Verification covered the API.
- Added the two official Nucor Middle School YouTube recordings for Dec 6 and 7. Existing schedules receive the recordings on load. Saved edits and removals persist across refreshes. Verified both recordings in the running app’s event API. The isolated timing check positioned zero matches because YouTube blocked the recording probes.
- **Status: WIP (broken).** The Slugger catalogue and built-in recordings do not work yet: YouTube blocks the recording probes, so timing positions 0 matches.
