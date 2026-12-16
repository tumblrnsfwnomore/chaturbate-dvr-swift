# Chaturbate DVR (Swift/SwiftUI)

A native macOS application for recording Chaturbate streams, built with Swift and SwiftUI.

> [!NOTE]
> Forked from the original, now deprecated, [Go version by teacat](https://github.com/teacat/chaturbate-dvr).

## Features

- Record multiple Chaturbate streams simultaneously
- Real-time channel status and statistics
- Pause, resume, and stop recording controls
- Customizable filename patterns
- Automatic file splitting by duration or size
- Trim a completed recording or split it into two or more files at draggable cut points
- Select multiple recordings to combine, optimize, repair, reveal, or move them to Trash in bulk
- Optimize one recording or the current filtered library using H.264/H.265 with selectable quality
- Native macOS SwiftUI interface
- Persistent channel configuration

## Requirements

- macOS 26 or later
- Xcode 14.0 or later
- Swift 5.9 or later

## Building

## Using the shell script

The included shell script builds a complete app bundle in the dist folder.

```bash
./scripts/package-app.sh
```

### Using Xcode

1. Open `Package.swift` in Xcode.
2. Select your target device/simulator.
3. Press `Cmd+R` to build and run.

### Using Swift Package Manager

```bash
swift build
swift run
```

## Usage

### Adding a Channel

1. Click the `+` button in the toolbar.
2. Enter the channel username.
3. Configure quality settings (resolution, framerate).
4. Set limits (max duration, max file size) if needed.
5. Click `Add`.

### Managing Channels

- `Pause`: Temporarily stop recording (keeps the channel in the list)
- `Resume`: Continue recording from where you left off
- `Delete`: Remove a channel from monitoring and prevent its recording folder from being imported again. Existing recordings, favorites, and channel metadata remain available in the Recordings tab.
- `Edit` → `Aliases`: Former or alternate usernames for a channel. Starting a channel under an alias is blocked, and renaming a channel keeps its old name as an alias.
- `Edit` → `Merge…`: Folds a duplicate channel (for example, one that was renamed on Chaturbate) into another. Recording history moves to the kept channel and existing files stay in place. The source channel must not be recording.

Completed recordings can also be edited from their detail view. `Trim` keeps the selected range, while `Split` partitions the full recording at one or more cut points into separate numbered files and preserves the original.

The **Add Channel** sheet includes Auto-Record (off by default), quality, split and session limits, output directory, and filename pattern. It initializes recording defaults from Settings. Auto-Record is also available while editing a channel, alongside the identity, alias, merge, quality, limit, and output settings.

Paused channels are checked in paced sweeps, including when recording is globally paused. Recently online channels are checked first. A sweep schedules at most two checks per second and respects the shared request limit, so 600 channels take at least about five minutes to check; slow requests or other activity can extend this. The configured check interval sets the minimum time between sweep starts.

Channels classified as **Banned** or **Not Found** are excluded from automatic startup, paused-status, and recording scans. A manual refresh can recheck one explicitly and clear the classification if the channel returns.

**Offline Mode** is separate from the global recording toggle. Enable it from the Activity sidebar's Network section to stop all Chaturbate network traffic, cancel channel monitoring and active stream recordings, and display every channel as offline. Channel configuration, recording history, local playback, editing, repair, and maintenance remain available. Disabling Offline Mode resumes normal checks without changing each channel's auto-record setting.

When no account is configured, network access defaults to anonymous public streaming. Signing in is optional and enables account-only features such as followed-channel import and account-gated status; normal public recording, previews, and manually added channels continue anonymously. Followed-cam import validates that the current session is still signed in before use and is disabled in the Import sheet while the app is anonymous.

HTTP 429 responses use an app-wide exponential backoff that honors the server's `Retry-After` delay. After six consecutive failed recovery rounds (at least roughly five minutes of evidence), the app automatically enters Offline Mode and requires an explicit user resume. Individual CDN 403 responses, including expired stream access, do not trigger this global shutdown.

During single-pass recording, a media `session_missed` or `viewer_restricted` response stops further requests through that recording's relay and triggers a status check. A playlist `cache_expired` response also stops the relay and uses the normal recording retry delay; neither response alone proves the channel is offline. Requests already in flight can still complete.

Paused-channel status checks are paced independently of thumbnails. Thumbnail attempts are at least five minutes apart per channel, run one at a time, and use lower-priority request slots than status checks. If the media server rejects one with HTTP 403, previews pause for five minutes and back off further on repeated rejections; recording and status checks remain independent.

The channel detail live player fetches a fresh stream source on opening rather than reusing a cached thumbnail source, and uses a local HLS relay and the same media transport as recording. If playback cannot start, the thumbnail is labeled as unavailable rather than appearing to be live video. Playback and relay failures are recorded in the app log without signed stream URLs.

For a duplicate-session investigation, use **Settings → Logs → Stream Session Diagnostics**. Compare **Player only**, which prevents new paused-channel live thumbnail fetches, with **Player and thumbnails**. Close and reopen the channel for each comparison, allow any in-progress thumbnail to finish, and keep recordings and other viewers of the test channel off. Space attempts out and stop if 403s recur. The selected mode persists across app launches; turn it off when finished. Player automatic recovery is disabled while diagnostics are enabled to avoid repeated requests after a failure. The player-only mode does not disable recording-slot monitoring or recording thumbnails.

The diagnostic log correlates acquisitions and player, recording, and thumbnail activity using random per-run source IDs, not stream URLs or tokens. IDs match only identical full URLs within the same run; different IDs do not prove different server sessions.

**Tools → Error report** summarizes recent application warnings and errors alongside playback, thumbnail, and recording activity. Choose a period and optionally include all sessions; by default the report uses the latest session. Browse grouped incidents, category and channel counts, recent warnings, and the activity timeline in expandable sections. **Copy Agent Handoff** creates a structured Markdown brief with likely causes, correlated evidence, recovery outcomes, suspected subsystems, and concrete investigation steps; it can also be saved as a `.md` file to attach to an agent chat. The plain report remains available for users who want the complete condensed log view. Routine status HTML fallback outcomes are omitted; separately identified fallback request failures remain visible. Older generic fallback warnings cannot distinguish request failures from routine outcomes and are omitted. The report is generated locally by the separate Tools worker, can be cancelled, and includes channel names but excludes raw URLs, tokens, cookies, file paths, and unrecognized warning details. It scans at most the newest 32 MiB of selected logs and states when coverage is limited. Related HTTP, relay, and player events are grouped into incidents while remaining visible separately in the detailed timeline. Stream-source correlation appears only while Stream Session Diagnostics is enabled.

**Tools → Retention analysis** is a dry-run simulator for existing ledger recordings. It can combine a maximum age, maximum storage per channel, and maximum recorded time per channel. Age-expired recordings are selected first, followed by the oldest remaining recordings needed to bring each channel under every enabled cap. Results show totals and per-channel impact, the oldest-first deletion candidates, and a copyable report. Active, finalizing, discarded, missing, and favorite recordings are excluded, as are all recordings belonging to a favorite channel. Analysis never deletes files or changes the ledger.

**Settings → Retention** lets you save those limits as a policy, disabled by default. Enabling it runs a sweep and then repeats daily. A policy can also be applied from the Retention analysis result after confirmation. Sweeps move matching recordings to the macOS Trash rather than permanently deleting them and report failures in the log. A star/favorite on a channel protects all its recordings; a star on an individual recording protects that file alone.

## Configuration

Single-pass recording is enabled by default and requires ffmpeg. Turn it off in Settings to use segment-based recording. Existing saved preferences are preserved; changes apply to new recordings.

MMCDN media requests use the bundled `ChaturbateDVRMediaTLSHelper`, a localhost-only Go helper that prefers HTTP/3 and falls back to its browser-like TLS/HTTP2 transport when QUIC connections cannot be established. HTTP rejections do not trigger protocol fallback. If the helper is unavailable, the app falls back to URLSession. The helper accepts only `*.live.mmcdn.com` HTTPS URLs and does not receive Chaturbate account cookies. Building a packaged app requires Go 1.26 or newer; `scripts/package-app.sh` builds and ad-hoc signs the helper into the `.app` bundle.

A 10 GB minimum-free-space reserve is enabled by default. Before opening a recording, rolling to another file, or continuing active writes, ChaturbateDVR checks the output volume and stops rather than consuming that reserve. Configure the reserve in **Settings → Output**. It never deletes recordings automatically.

Break detection uses person and motion analysis plus optional OCR for break/end messages shown in the stream. A saved visual template—including a still photo containing a person—holds automatic recording until that screen or message is no longer visible on the stream. The channel remains marked online during this hold. OCR uses a single app-wide FIFO queue, is sampled sooner when no-person or static-frame evidence appears, and staggers normal requests between channels. English recognition falls back from fast to accurate mode for ambiguous frames, tolerates common OCR substitutions, and uses a short timeout and circuit breaker. Configure OCR in Settings.

On any channel's detail view, **Break** saves the displayed live-video frame or, when
no video player is shown, the displayed thumbnail as that channel's break-screen
template. This works even when the channel is not recording or is offline. If the
displayed image is unavailable, the app reports an error instead of saving another
frame. Saving replaces any previous template for that channel.

Detailed OCR diagnostics are written separately to `~/Library/Application Support/ChaturbateDVR/logs/chaturbate-dvr-ocr-YYYY-MM-DD.log`. Request IDs link queueing, starts, timeout context, and actual Vision completion, including completion after a timeout. Diagnostics include execution and dispatch time, observed contention, timeout-handler delay, recognition observation and confidence counts, accurate fallback usage, configured settings, and build. At timeout they also include process CPU utilization, resident memory, and automatic/manual recording slot counts. CPU is averaged over the request and 100% represents one core; slot counts can include recordings still starting. They do not log arbitrary recognized text or images.

Use **Tools → OCR audit** to review the newest OCR session or all sessions over a selected number of days. The read-only audit runs in the separate Tools worker, summarizes live requests and preflight activity, groups OCR quality into no-text/low/medium/high confidence buckets, and correlates newly logged timeouts with Vision completion; older logs lack these details. Audit input is limited to 32 MB; choose fewer days if the limit is exceeded. The period is a rolling window (last N × 24 hours, spanning midnight). Results appear as summary cards and per-channel and timeout tables, with a Copy Report button.

The **Tools** view scans a bounded selection of recent recordings for possible break screens. It shows a progress/summary banner, the candidates, and a per-recording list (clean, candidates, or the readable reason a file could not be scanned, with Copy Failures). Unreadable trailing frames are skipped rather than failing the recording.
Choose a channel, recording limit, tail length, and sampling interval, then review the
thumbnails and select **Save as Break** for a confirmed screen. Scanning is read-only,
can be cancelled, and its progress appears in Tasks. Results are cached for reuse until
the app exits; select **Rescan** to ignore the cache. Saving replaces the channel's
existing template. Vision can miss people or text, so candidates require human review.
Tools scans run in a separate worker process with one Vision slot, separate from live
recording checks. The worker still shares CPU, memory, disk, and macOS services with the app.
A single saved image may not identify a moving break video at other points in the clip.
Automatic recording preflight fails open if analysis is unavailable; manual recordings
can bypass an existing automatic break hold.

To review possible break screens in existing recordings, first estimate a bounded scan:

```bash
swift scripts/audit-break-screens.swift --dry-run
```

Then build the offline review report:

```bash
swift scripts/audit-break-screens.swift --limit 25 --channel louiseelizabeth --open
```

The scanner samples only the tail of each selected recording by default and caches results.
It never modifies recordings. The packaged app registers `chaturbate-dvr://`, so clicking
**Save as Break** in the report imports the selected signature directly after macOS opens
ChaturbateDVR.

Channel configurations are automatically saved to:

```text
~/Library/Application Support/ChaturbateDVR/channels.json
```

## Architecture

### Key Components

- `HTTPClient`: Handles HTTP requests with retry logic
- `ChaturbateClient`: Fetches stream information from Chaturbate
- `Playlist`: Parses HLS playlist files
- `Channel`: Manages individual channel recording
- `ChannelManager`: Coordinates multiple channels
- `ContentView`: Main SwiftUI interface

### Concurrency

The app uses modern Swift concurrency features:

- `async/await` for asynchronous operations
- `actor` for thread-safe state management
- `Task` for concurrent channel monitoring

## Troubleshooting

### Channel Shows as Offline

- Verify the channel username is correct
- Check your internet connection
- The channel may actually be offline
- A channel broadcasting in a private show is shown as `Private (Online)` and is not recordable until a public stream becomes available
- A channel whose performer is temporarily away is shown as `Away (Online)` and continues to be checked for a public stream
- A channel using hidden-camera mode is shown as `Hidden (Online)` and continues to be checked for a public stream

### Recording Issues

- Ensure you have sufficient disk space
- Check file permissions in the output directory
- Verify the filename pattern is valid
- Fragmented MP4 streams now record split audio renditions and mux audio+video on finalize when an audio group is advertised in the HLS master playlist
- Finalize, repair, and audio-sync work can be cancelled from the Tasks screen; failed tasks can be retried there
- Media-duration reads during finalization recover automatically: AVFoundation gets a single 5-minute deadline (recordings on slow or network volumes can take minutes to answer), then `ffprobe` (if installed) is used. Results are cached per unchanged file so retries don't re-read the drive. Only if every step stalls does the attempt fail (and be retried), always preserving the source recording
- Task history persists across app restarts; interrupted work is shown as failed and must be retried explicitly
- Graceful shutdown waits for active finalization and ledger updates; remaining tasks are cancelled and awaited if shutdown exceeds five minutes

### Audit MP4 Timeline And Audio Health

To scan a recordings directory for likely timestamp-corrupted files (retime candidates)
and files missing an audio stream:

```bash
./scripts/audit-retime-candidates.sh --input "/path/to/recordings"
```

Useful options:

```bash
./scripts/audit-retime-candidates.sh \
  --input "/path/to/recordings" \
  --output-dir /tmp \
  --large-gap-sec 5 \
  --huge-gap-sec 30
```

The script writes a TSV report plus list files for:

- `retime_required`
- `retime_review`
- `likely_ok`
- `no_audio`

### Batch Repair Timeline-Corrupted Files

After running the retime audit, batch-repair all required candidates:

```bash
./scripts/batch-retime-repair.sh \
  --report audits/retime-audit-YYYYMMDD-HHMMSS.tsv \
  --class retime_required
```

Run a preview first:

```bash
./scripts/batch-retime-repair.sh \
  --report audits/retime-audit-YYYYMMDD-HHMMSS.tsv \
  --class retime_required \
  --dry-run
```

Review a small batch in a separate folder:

```bash
./scripts/batch-retime-repair.sh \
  --report audits/retime-audit-YYYYMMDD-HHMMSS.tsv \
  --class retime_required \
  --output-dir /tmp/retime-review \
  --limit 5
```

By default, repaired files are written as sibling files with `_retimed.mp4` suffix.
Use `--replace-source` only when you want verified outputs to replace originals.

### Batch Convert Recordings to Smaller MP4 Files

For large backlogs (hundreds or thousands of files), use the included batch conversion script:

```bash
chmod +x ./scripts/batch-handbrake-convert.sh
./scripts/batch-handbrake-convert.sh --input ~/Recordings --dry-run
```

Then run a real conversion with parallel workers:

```bash
./scripts/batch-handbrake-convert.sh --input ~/Recordings
```

The script defaults are intentionally conservative for long unattended runs:

- `workers=1`
- lower CPU priority (`nice=12`)
- short pause between launches (`sleep-between=2`)

If your machine still feels busy, reduce impact even more:

```bash
./scripts/batch-handbrake-convert.sh --input ~/Recordings --workers 1 --nice 15 --sleep-between 4
```

If your machine can handle more, increase workers gradually:

```bash
./scripts/batch-handbrake-convert.sh --input ~/Recordings --workers 2
```

If results look good and you want to reclaim space, remove originals after each verified conversion:

```bash
./scripts/batch-handbrake-convert.sh --input ~/Recordings --delete-source
```

To replace source files directly after verification (in-place workflow):

```bash
./scripts/batch-handbrake-convert.sh --input ~/Recordings --replace-source
```

Requirements:

- `HandBrakeCLI` (required)
- `ffprobe` (optional, used for duration-based verification)

## Development

Tests that create a channel manager must use `ChannelManager(testingAppFolder:)`
with a temporary directory, not `makeApplicationManager()`. The test initializer
uses a separate ledger and does not start recovery or background workers. Create
independent `RecordingLedger` instances with a temporary app folder as well.

### Project Structure

```text
Sources/
 ChaturbateDVR/
  Models/        # Data models
  Networking/    # HTTP client
  M3U8/          # Playlist parser
  Chaturbate/    # Chaturbate API client
  Channel/       # Channel recording logic
  Manager/       # Channel management
  Views/         # SwiftUI views
```

### Adding Features

1. Create new Swift files in the appropriate directories.
2. Follow Swift naming conventions.
3. Use `actor` for shared mutable state.
4. Use `async/await` for asynchronous operations.

## License

Same as the original Go version.
