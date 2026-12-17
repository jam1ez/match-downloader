# Prompt: VEX robot tracker with vision-based live scoring

Paste everything below the line into a new Claude Code session started in a new, empty project folder (for example `~/Projects/vex-vision`). Fill in the `<…>` placeholders first.

---

## Role and goal

You are helping me build a computer-vision system for VEX Robotics Competition (V5RC) match video. It has two jobs:

1. **Track robots** on the field and map their positions to field coordinates (paths, heatmaps, distance driven).
2. **Estimate the score live** from what the camera sees (game pieces in goals, zones, parking), updating about once a second.

Work in phases (below). Finish and validate each phase before starting the next. Before writing any code, do the familiarisation steps and report back what you learned and anything that contradicts this brief.

## Familiarisation: read this first

### Domain primer

- **Match structure (V5RC):** a 15 s autonomous period, a short pause, then a 1:45 driver-controlled period. The on-screen countdown shows both phases. In my recordings the pause is typically about 15 s. The scoring rules for autonomous and driver periods differ (for example an autonomous bonus).
- **The game changes every season.** The field elements, game pieces, goals and scoring rules are all new each year. Do not assume a game. Find the current season's game manual (from vexrobotics.com / the official game manual) and summarise the scoring rules, field layout, game piece types and end-of-match conditions before designing anything. Season: `<current season name>`.
- **Alliances:** 2 red robots and 2 blue robots per match. Robots carry team numbers on licence plates in alliance colour.
- **Official results:** final match scores are on RobotEvents (`events.vex.com/api/v2`, needs a bearer token). These final scores are accurate and are the ground truth.
- **Stream overlays:** the on-screen **clock is reliable**. The on-screen **live score is almost never accurate**, so never use it as ground truth or as a training signal. The overlay also shows the match label (for example `Q67`).
- **Camera footage:** most streams are filmed from a low side or corner angle, not overhead. Robots often block game pieces and each other. Resolution and compression vary a lot between events (720p is common). Some cameras pan or zoom.

### Existing project you can reuse: Match Downloader

My other project is at `/Users/jamie/Projects/match-downloader` (Python engine + SwiftUI Mac app). **Read it, but do not modify it.** Copy or import what you need into the new project.

What it already does, and where:

- `events.py`: loads event schedules and match lists (RobotEvents API v2, or the `openscout.ing` proxy when no token is set). `canonical_label()` normalises match labels.
- `event_streams.py`, `auto_timing.py`: find each event's livestream recording (YouTube, BoxCast, Vimeo, MP4) and the video position of each match.
- `jobs.py`: downloads just a match's section of a recording with yt-dlp and encodes MP4 with FFmpeg (VideoToolbox when available).
- `boundaries.py` + `tools/ocr.swift`: **match timer OCR.** FFmpeg extracts frames at 0.5 fps scaled to 1280x720. An Apple Vision helper (`VNRecognizeTextRequest`) returns text rows as JSON: `{"file","rows":[{"text","confidence","x","y","w","h"}]}`, coordinates normalised, origin top-left. `tracks()` → `runs()` → `detect()` find the two countdown phases and return precise boundaries.
- `library/`: downloaded matches. Each match is a folder `library/<id>/` with `clip.mp4`, `job.log`, and, for timer-detected clips, `boundaries.json` and `timer-observations.json`. `library/library.sqlite` has a `clips` table:
  `clips(id, title, url, start, end, notes, status, detail, created, event_ref, match_ref, clip_mode, source_start, analysis_json, detect_settings)`.

Example `boundaries.json` (times in seconds from the clip start):

```json
{
  "match_start": 68.0, "match_end": 202.0, "pause": 16.0,
  "phases": [
    {"start": 68.0, "end": 82.0, "maximum": 14, "minimum": 0, "samples": 8},
    {"start": 98.0, "end": 202.0, "maximum": 104, "minimum": 0, "samples": 53}
  ],
  "confidence": "review",
  "clock_position": {"x": 0.93, "y": 0.93}
}
```

`clock_position` is where the overlay clock sits. Mask or crop it out for detection, and reuse it for period timing.

### Familiarisation steps (do these, then report)

1. Read `boundaries.py`, `tools/ocr.swift`, `events.py` and the `clips` table in Match Downloader. Summarise what you can reuse.
2. List the clips in `library/` with their `event_ref`, `match_ref` and whether `boundaries.json` exists. Count how many distinct events they cover.
3. Extract 10 frames from 3 different clips (start, mid-auto, mid-driver, end) and look at them. Describe camera angles, visibility of game pieces and goals, overlay layout and image quality.
4. Summarise the current season's scoring rules from the official game manual. List which scoring elements can realistically be seen from these camera angles and which cannot.
5. Propose the label classes and the field-mapping approach. Wait for my OK.

## Constraints and known facts

- **Hardware:** Apple Silicon Mac, macOS 26. Prefer Core ML / Apple Vision / VideoToolbox for inference and decoding. Python 3.10+.
- **Latency:** compute is not the bottleneck. A small YOLO model on Core ML runs at about 10 to 30 ms per frame. Running detection at 5 to 10 fps is enough, since scores change slowly. The live stream itself (HLS) lags real life by about 10 to 30 s. That doesn't matter to viewers watching the same stream. Target: score shown within about 1 s of the frame it describes.
- **Smoothing:** robots hide pieces. Smooth the score over time (about 0.5 to 2 s window, or a state model where pieces in goals rarely disappear) instead of showing raw per-frame counts. Make the window configurable.
- **Ground truth:**
  - Final scores: RobotEvents official scores (free, use 50+ matches).
  - Mid-match scores: I will hand-score 10 to 20 matches at checkpoints (end of autonomous, then every 15 s). Build a small tool for me to do this quickly.
  - Never the stream overlay's score.
- **Expected labelling budget:** robots 300 to 500 frames for a first model, 1,000+ for robustness. Game pieces 1,000 to 2,000 frames (small, many per frame, often partly hidden). Pieces in goals or stacks get their own class or region. Roughly 10 to 20 hours of my time in total, so make labelling efficient.
- **Data hygiene:**
  - Take frames at least 2 s apart, from many events.
  - Split train/validation/test **by event**, never by random frame, or accuracy will be overestimated.
  - Include hard conditions: bad lighting, low resolution, motion blur, crowded corners.
- **Labelling workflow:** model-assisted. I label about 200 frames, you train, the model pre-labels the next batch, I correct it. Use CVAT or Label Studio (local, no cloud upload of my data unless I agree). SAM may be used to turn clicks into boxes.

## Phases

Each phase ends with a short written report (what was built, measured results, known failures) and needs my OK to continue.

1. **Dataset tooling.** Frame sampler that reads Match Downloader's library and clip boundaries and exports frames by period (auto/driver). Event-level split. Export to the labelling tool's format.
   *Done when:* I can export 200 well-spread frames from at least 10 events with one command.
2. **Robot detection + tracking.** Fine-tune a pretrained YOLO (small variant) on robots, with alliance colour as a class or attribute. Track across frames with ByteTrack.
   *Done when:* robot detection mAP@0.5 on held-out events is reported, and the tracker keeps IDs through a full match on 3 test clips (report ID switches).
3. **Field mapping.** Homography from the 4 field corners. Start with me clicking corners once per camera. Automatic keypoints are optional later. Output robot positions in field coordinates (inches or tiles), plus heatmaps and paths.
   *Done when:* plotted paths on 3 clips look right to me, and corner reprojection error is reported.
4. **Game piece detection + score estimation.** Detect game pieces and goal/zone states. A rules module turns detections into a score per alliance, with separate auto and driver logic driven by the clock boundaries.
   *Done when:* final-score error against RobotEvents is reported (mean absolute error and % of matches with the correct winner) on 50+ held-out matches. Mid-match error is reported on my hand-scored checkpoints.
5. **Live mode.** Read a live stream (yt-dlp/FFmpeg) or a local capture device, run at 5 to 10 fps, smooth, and display the score and robot overlay. Measure frame-to-score latency.
   *Done when:* it runs on a recorded match played back as a stream at real-time speed, with latency and fps reported.

## Working rules

- Ask me before downloading large datasets or models (state name, source and size), and before any cloud upload.
- Keep the season's game rules in one config or module so next season only needs new labels and a new rules file.
- Write tests for the scoring rules module with hand-made detection inputs.
- Report numbers honestly. If accuracy is poor, say so and explain the main failure cases with example frames.
- Do not commit video, frames, labels or API tokens to git. Keep them in a data folder listed in `.gitignore`.
