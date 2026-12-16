# Match Downloader

Mac app (SwiftUI, `mac/`) that downloads VEX match clips from event recordings.
It drives a local Python engine (HTTP on 127.0.0.1:8766) and also ships an older web UI.

## Folders
- `app.py` starts the engine; `server.py` is its HTTP API; `jobs.py` runs downloads/encodes and holds `API_VERSION`.
- `events.py`, `event_streams.py`, `worlds.py`, `boundaries.py`, `webcast.py`, `auto_timing.py`, `scouting.py`: engine logic.
- `mac/Sources/MatchCore` (models, API client, math) and `mac/Sources/MatchDownloader` (app); `mac/Tests`, `mac/scripts` (build/package).
- `web/` preview page (`preview.js`, `embed/preview.html`) and old web UI. `tools/` helper scripts.
- `tests/` Python unittest plus `test_preview.mjs` (node). `docs/` DEBUGGING.md, PROGRESS.md.
- `worlds.json`, `worlds-season.json`: Worlds events and channels. `library/` is user data (git-ignored).

## Run
- Setup once: `Setup.command` (creates `.venv`). Engine alone: `.venv/bin/python app.py` then open http://127.0.0.1:8766.
- App: `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer mac/scripts/build-app.sh`.
- Test against a temp library: `MATCH_DOWNLOADER_DATA=<dir>` and `--port 8799`.

## Verify: run ./verify before saying done
Runs Python tests, the preview node test, and `swift build --disable-sandbox`. Read its output; it must end `VERIFY PASS`.

## Rules | enforced by
| Rule | Enforced by |
|---|---|
| Python engine code keeps its tests passing (`tests/`) | `./verify` (unittest) |
| Preview page changes keep `tests/test_preview.mjs` passing | `./verify` (node --test) |
| Swift app and MatchCore must compile | `./verify` (swift build) |
| Swift build has no warnings (Swift 6 strict concurrency) | judgment (`./verify` shows warnings but does not fail on them) |
| Bump `API_VERSION` (jobs.py) and `engineAPI` (BackendProcess.swift) together when adding endpoints | judgment (no check ties the two numbers) |
| Engine listens only on 127.0.0.1 | `server.py` Host check; judgment for the bind in `app.py` |
| Never touch the real `library/`; use a temp `MATCH_DOWNLOADER_DATA` and port 8799 | judgment |
| Never run two engines on one library | judgment |
| Don't switch branches; commit only when asked | judgment |
| No bypassing login/DRM/embed restrictions (no cookie or referer workarounds) | judgment |
| Add a short entry to docs/PROGRESS.md for each fix (cause, fix, what was and wasn't verified) | judgment |
| Say what was not verified by eye (visual UI) or live (real YouTube/Vimeo/BoxCast) | judgment |

## Also
- `MatchCore` imports only Foundation so a future iOS viewer can share it; AppKit, NSWorkspace and process launching stay in the app target.
- Other work is often uncommitted in this tree: stage only your own hunks.
- For bug fixes follow `docs/DEBUGGING.md`: reproduce first, then run the checks for the layer you changed.
- Python is compact, each module opens with a docstring stating its job; yt-dlp is the only pip dependency.
- Release: `mac/scripts/package-release.sh <version>` builds from committed HEAD into `dist/`.
