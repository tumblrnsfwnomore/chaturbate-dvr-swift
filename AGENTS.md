# Repository Guide for Agents

## Scope and project shape

This is the root guide for the entire repository. The project is a native
macOS application packaged with Swift Package Manager; it has no third-party
Swift package dependencies.

- `Sources/ChaturbateDVR/`: application source
- `Tests/ChaturbateDVRTests/`: XCTest unit tests
- `scripts/`: packaging and recording repair/audit utilities
- `docs/`: operational diagnostics
- `Package.swift`: build targets, resources, platform, and Swift language mode
- `README.md`: user-facing behavior and operational documentation

The package uses Swift tools 6.2, targets macOS 26, and builds the app in Swift
5 language mode. Do not lower the deployment target or introduce a package
dependency without a clear requirement.

## Build and test

Run commands from the repository root:

```bash
swift build
swift test
```

For a focused test iteration:

```bash
swift test --filter RecordingCoordinatorTests
```

`swift run` launches the application, while `./scripts/package-app.sh` creates a
release `.app` bundle under `dist/`. Packaging may download an icon source and
rewrites generated `dist/` content, so it is not required for routine source
changes. There is no configured formatter or linter; preserve the surrounding
Swift style and avoid unrelated formatting churn.

Use the narrowest test command that covers a change. Do not run the full
`swift test` suite for localized UI or other isolated changes; run it when the
change affects shared models, recording coordination, or persistence. Document
any test that cannot run on the current macOS toolchain.

## Architecture and source boundaries

- `ChaturbateDVRApp.swift` owns app lifecycle and graceful shutdown.
- `Models/` defines persisted configuration and shared identifiers.
- `Chaturbate/` implements the Chaturbate-specific network API.
- `Networking/` contains shared HTTP and browser-cookie access.
- `Channel/` owns per-channel state and the recording pipeline.
- `Manager/` coordinates channels, request/recording limits, maintenance, and
  global state.
- `Persistence/` classifies recording files and maintains the SQLite ledger.
- `Views/` contains SwiftUI screens and AppKit integrations.
- `WebServer/` contains the optional local control API and embedded dashboard.

`ChannelManager` is the coordination boundary. Keep Chaturbate-specific network
behavior behind `ChaturbateClient`, and avoid coupling recording coordination
or views to HTTP response and playlist details.

UI-mutating work should remain on the appropriate main actor. Shared mutable
state should use actors or an existing synchronization mechanism, and detached
background work must support cancellation. Check existing task registration and
shutdown behavior before adding long-lived tasks, child processes, or polling.

Tools view processing must run in a separate, bounded Tools worker process,
not in the app's normal recording or Vision workers. Cancel and await the
worker on shutdown, and remember that processes still share system resources.

## Persistence and compatibility rules

The running app stores user data outside the repository:

- configuration: `~/Library/Application Support/ChaturbateDVR/`
- channel configuration: `channels.json`
- recording ledger: `recordings.sqlite`
- default recordings: `~/Documents/ChaturbateDVR/`

Never point normal tests at those locations. Tests that create a manager must
use `ChannelManager(testingAppFolder:)`; the production
`makeApplicationManager()` initializer starts recovery and background workers.
Create each test `RecordingLedger` with an isolated temporary app folder.
Use unique temporary directories and clean up resources created by the test.

Persisted `Codable` models are part of the on-disk compatibility surface. When
adding or changing fields:

- decode newly added fields with `decodeIfPresent` and a safe default;
- retain old coding keys or explicit migration behavior;
- preserve stable channel identifiers and recording paths;
- add a focused round-trip or legacy-payload test for the migration.

Do not silently reset invalid user configuration. Fail explicitly or retain
recoverable data according to the surrounding behavior.

## Recording and media changes

Recording flows use HLS playlists, direct segment writes and/or `ffmpeg`,
thumbnail extraction, finalization, and a recording ledger. Changes in this area
must preserve cleanup and shutdown semantics:

- cancel and await spawned recording or finalization tasks;
- clean up temporary and in-progress files on success and failure;
- do not delete source media until its replacement is verified;
- keep live recording paths registered with the existing live-file registry;
- preserve split-recording links and ledger events when moving or finalizing
  files.

`ffmpeg` and `ffprobe` are external runtime tools and may be absent. Handle that
explicitly with a user-visible or testable error rather than assuming they are
installed. Repair scripts are operational tools: do not run scripts that edit,
replace, or delete recordings against real user media as part of validation.
Prefer fixtures, temporary directories, `--dry-run`, and unit-level helpers.

## Network work

Keep network requests behind the existing client/coordinator abstractions.
Chaturbate requests must respect request pacing, cancellation, retry policy,
and the request-priority model in `ChannelManager`. Do not log authentication
cookies, tokens, or full sensitive headers. Offline, blocked, malformed, and
rate-limited responses should remain distinguishable for UI and recovery
logic.

## Testing expectations

Follow the existing XCTest style with small, deterministic helpers. Unit tests
should not require:

- live site access or valid account cookies;
- production Application Support or Documents directories;
- a running app UI;
- real ffmpeg processing unless the behavior being tested explicitly requires
  an available external binary.

Cover state-machine transitions, timeout/cancellation paths, legacy decoding,
and recording file cleanup when changing the associated logic. Avoid adding
tests that only restate constants or framework behavior.

## Change discipline

- Make surgical changes; preserve unrelated work already present in the tree.
- Create logical commits proactively as work is completed: split independent
  features, fixes, refactors, tests, and documentation when they are separable,
  and do not wait for the user to request commits. Preserve unrelated working
  tree changes in place and commit only files from the current task.
- Keep user-facing state consistent across SwiftUI, the manager, and the local
  web API when behavior changes.
- Update `README.md` for user-visible features, settings, or operational
  procedures, and update `docs/` when diagnostics behavior changes.
- Do not commit generated `.build/`, `dist/`, audit output, logs, recordings, or
  personal configuration.
- Do not commit or expose cookies, credentials, browser data, recording paths
  from a user's machine, or media metadata that is not required for a fixture.
