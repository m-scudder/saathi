# Saathi — Milestone 1: all-day Watch recorder

A personal watchOS recorder with an iOS companion. Milestone 1 answers two questions:

1. **How many hours a day can the Watch record?**
2. **How much battery does recording use per hour?**

There is no transcription, backend or AI yet.

```
Saathi.xcodeproj           iOS app "Saathi" + watchOS app "SaathiWatch" (embedded)
RecorderCore/              Swift package shared by both: constants, wire format, analysis (+ unit tests)
SaathiWatch/               Watch app: WatchRecorder, ChunkWriter, TransferQueue, TelemetryLogger, UI
SaathiPhone/               iPhone app: receiver, SwiftData store, Today / Days / Battery screens, export
Config/Shared.xcconfig     bundle-id prefix + team id (edit this first)
Config/SaathiWatch-Info.plist   WKApplication + UIBackgroundModes=audio
tools/generate_pbxproj.py  regenerates the project file if targets/settings change
```

The project uses Xcode 16 **folder-synchronized groups**: any file you add under `SaathiPhone/` or `SaathiWatch/` is compiled automatically. You never need to edit the project to add a file.

## Setup

Requirements: Xcode 16 or later, an iPhone on iOS 17+ paired with an Apple Watch on watchOS 10+, and a free or paid Apple developer account.

1. Open `Config/Shared.xcconfig` and set:
   - `SAATHI_BUNDLE_ID_PREFIX` to something you own, e.g. `com.yourname`.
   - `DEVELOPMENT_TEAM` to your team ID (Xcode › Settings › Accounts › your team). You can also leave it empty and pick the team in *Signing & Capabilities* for both targets.
2. Open `Saathi.xcodeproj`. Xcode resolves the local `RecorderCore` package automatically.
3. Enable Developer Mode on both iPhone and Watch (Settings › Privacy & Security › Developer Mode).
4. Select the **Saathi** scheme with your iPhone as the destination and press Run. This installs the iOS app with the Watch app embedded. If the Watch app doesn't appear, open the Watch app on the iPhone and install Saathi under *Available Apps*. Alternatively, run the **SaathiWatch** scheme with the Watch as the destination.
5. On the Watch, open Saathi and tap **Start**. Allow the microphone and notifications prompts.

Already configured in the project (no manual steps):
- Watch target: Background Modes → Audio (`UIBackgroundModes = [audio]` in `Config/SaathiWatch-Info.plist`).
- `NSMicrophoneUsageDescription` on both targets.
- The iPhone app has Files sharing enabled, so chunks are also visible in Files › On My iPhone › Saathi.

Unit tests for the shared logic (silence accumulator, wire format, gap detection, drain rates) run on a Mac:

```bash
cd RecorderCore && swift test
```

## How it works

### Watch
- **WatchRecorder** (`@MainActor`) owns the `AVAudioSession` (`.record`, mode `.default`, activated only from the Start tap), the `AVAudioEngine`, interruption and route-change observers, and the persisted recorder state.
- **ChunkWriter** receives the input-node tap. It converts each buffer to 16 kHz mono and writes AAC at about 24 kbps (`.m4a`). It rotates to a new file every `RecorderConstants.chunkDuration` (5 min).
  - **Why AVAudioEngine and not two overlapping AVAudioRecorders:** there is a single capture stream, and every buffer goes into exactly one file. The buffer that crosses the 5-minute mark ends the current file, and the next buffer opens the next file, so there are no gaps and no overlap by construction. Two `AVAudioRecorder`s start and stop with tens to hundreds of milliseconds of jitter, which gives you either a hole or a duplicate. watchOS also does not promise that two recorders can hold the mic at once. The full reasoning is in a comment in `ChunkWriter.swift`.
  - Silence: the same buffers feed an RMS meter. A chunk with more than 95% of its frames below −50 dBFS is marked silent. Its file is deleted, and only its metadata goes to the phone. Both numbers are constants in `RecorderConstants`.
- **TransferQueue** persists every outgoing item to `pending-transfers.json`:
  - Kept chunks go via `transferFile` with metadata (`chunkId`, `sessionId`, `startedAt`, `endedAt`, `durationSec`, `isSilent`, battery at start and end).
  - Silent chunks and session start/stop events go via `transferUserInfo`.
  - The local file is deleted only after `didFinish fileTransfer` succeeds.
  - On launch, activation and foreground, any pending item that the system isn't already sending is sent again. The phone de-duplicates by id.
- **TelemetryLogger** appends a JSON line (`timestamp`, `batteryLevel`, `isRecording`, `pendingTransfers`, `trigger`) every 5 minutes, and also on launch, foreground, start and stop. The log is rolled and transferred with each chunk.
- **Interruptions:** an interruption, a route change that leaves no usable input, an engine configuration change or a media-services reset all stop the session cleanly. The current chunk is finalized and queued, the state is persisted, and a "Recording stopped — tap to resume" notification fires along with a failure haptic. There is no automatic resume.
- **Crash recovery:** if the app is killed while recording, the next launch notices from the persisted state. It sends a `stopped` event (`recoveredAfterTermination`), salvages any readable orphan chunk files and deletes unreadable ones.

### iPhone
- **PhoneReceiver** (the `WCSessionDelegate`) moves each received file into `Documents/chunks/YYYY-MM-DD/<chunkId>.m4a` before the delegate method returns. **ChunkStore** then writes `Chunk`, `RecordingSession` and `TelemetrySample` records to SwiftData. WatchConnectivity is activated in `App.init`, so background launches for transfers are handled too.
- **Today:** shows hours recorded, kept (non-silent) time, silent chunks dropped, gaps, the last chunk received, drain while recording and while idle, a projected time from full to empty, sessions with their stop reasons, and Watch link status. A gap is a period of more than 10 minutes with no chunk while a session was active. Silent chunks count as covered time.
- **Days:** lists each day. A day's chunk list has `AVAudioPlayer` playback.
- **Battery:** a Swift Charts plot of Watch battery % over time, with recording sessions shaded and drain %/h while recording vs idle.
- **Export** (the share button on Today or a day) zips `chunks/*.m4a`, `chunks.json`, `sessions.json`, `telemetry.json` and `summary.json` using `NSFileCoordinator`'s `.forUploading`, which zips a folder with no third-party code.

### Logging
Everything goes through `os.Logger`. Subsystems are `app.saathi.watch` and `app.saathi.phone`. Watch categories are `recorder`, `chunk-writer`, `transfer`, `telemetry` and `alerts`; phone categories are `receiver`, `store`, `playback` and `export`. Every state transition (`State idle -> starting`, …), interruption (type, raw reason, shouldResume), route change (reason and inputs), chunk open/close and transfer is logged. To view logs, open Console.app on a Mac with the Watch or iPhone selected and filter with `subsystem:app.saathi`.

## Running a full-day test

1. Charge the Watch to 100%. Keep the iPhone nearby with Bluetooth on. The iPhone app doesn't need to be open.
2. In the morning, open Saathi on the Watch and tap **Start**, then lower your wrist. Don't force-quit the app.
3. Go about your day. Every 5 minutes, a chunk (or a silent marker) and a telemetry log are queued to the phone.
4. If the Watch taps you with "Recording stopped", open the notification and tap **Start** again. Each restart is a new session, and its stop reason shows on the phone.
5. To measure **idle** drain, also leave periods where you stop recording but open the app now and then. Each launch and foreground writes a telemetry line, and the time between "stop" and the next line counts as idle.
6. At the end of the day, tap **Stop**, then open the iPhone app:
   - **Today** shows the hours recorded today (answer #1) and the drain %/h while recording (answer #2), plus how many gaps and silent drops there were.
   - **Battery** shows the curve.
   - **Export** shares the zip for offline analysis.
7. Repeat on a few days with different activity, for example a quiet office day vs. a day with a workout and phone calls.

Storage: 24 kbps is about 10.8 MB per recorded hour on the Watch while chunks wait to transfer. They are deleted from the Watch once the phone confirms them.

## Known watchOS limitations

- **Start must be in the foreground.** watchOS only lets the app activate a recording session from a user action while it is frontmost. The app can't start or resume recording from the background, a notification action or a timer.
- **Interruptions end the session.** A phone call, Siri, another app taking the audio session, an alarm or a media-services reset all end the session. So do some route changes. By design there is no auto-resume. You get a notification and haptic and must tap Start again. Expect several sessions on a normal day.
- **The app must stay alive.** Background recording relies on the `audio` background mode and the engine running. If the system terminates the app (memory pressure, an OS update, a force-quit), the chunk in progress is usually lost because its `.m4a` container was never finalized. Recovery on the next launch closes the session and deletes the unreadable file.
- **Upload after recording ends.** File transfers are handled by the system. They continue while the Watch app is suspended and are delivered when the phone is reachable, sometimes in bursts and with delays of minutes. The phone app gets woken to receive them. However, the Watch app only learns that a transfer finished (and deletes the local file) the next time it runs. Opening the Watch app after a session flushes the queue and updates "Last sync". Items the system did not report are sent again, and the phone ignores duplicates.
- **Telemetry only while the app runs.** When not recording, the Watch app is suspended and the 5-minute timer doesn't fire. Idle drain is measured between the "stop" line and the next launch/foreground line, so it is coarser than recording drain.
- **Battery granularity.** `WKInterfaceDevice.batteryLevel` is coarse (often 1% steps, sometimes larger), so drain rates are only meaningful over an hour or more.
- **Low Power Mode, Wrist Detection and Water Lock** may change behaviour and haven't been characterised.

## Assumptions

- **Single-target watchOS app** (Xcode 14+ style, `WKApplication = YES`), embedded in the iOS app via an "Embed Watch Content" phase. Bundle ids are `<prefix>.saathi` and `<prefix>.saathi.watchkitapp`.
- **Both targets compile in Swift 6 language mode** with complete concurrency checking.
- **"Frames" for silence detection** means audio frames. Each tap buffer (about 85 ms) gets one RMS value, and all its frames count as silent or not. This is weighted by frame count, so >95% means >95% of the chunk's audio duration.
- **Rotation happens on the buffer that crosses 5:00.** Chunks are therefore 5 minutes plus up to about one buffer (around 0.1 s) long. Chunk timestamps are chained: each chunk starts exactly where the previous one ended, using sample counts rather than wall-clock jitter.
- **Silent chunks are still reported** to the phone (metadata only), so silence isn't counted as a gap.
- **Day boundaries** use the iPhone's local time zone, based on each chunk's start time.
- **Gaps in a running session:** the last `chunkDuration` before "now" isn't counted, because the in-progress chunk hasn't arrived yet.
- **Drain attribution:** the time between two telemetry lines is attributed to the state in the earlier line. Pairs where the battery rose (charging) or that are more than 24 h apart are ignored.
- **Route changes stop recording** only when the engine is no longer running or the reason is `noSuitableRouteForCategory`. Other route changes, such as AirPods connecting, are logged and recording continues. The `.record` category without Bluetooth options keeps the built-in mic.
- **No app icons or asset catalogs** (personal use). Xcode will warn about the missing icon.

## Not verified (needs a physical device and Xcode)

This milestone was written without a Mac. Nothing here has been compiled or run, and every item below needs checking:

- **Build:** that the hand-written `project.pbxproj` opens and builds in Xcode 16+ for device. The project structure was checked by a parser for well-formedness and dangling references. Also that Swift 6 strict concurrency accepts every file without errors. The code uses `@preconcurrency` imports, explicitly `@Sendable` closures and a `nonisolated` tap installer to avoid main-actor-isolated audio callbacks, but the SDK annotations may differ.
- **Recording and file I/O:**
  - That `AVAudioEngine.inputNode` delivers buffers on watchOS with the wrist down for hours under the `audio` background mode.
  - That the AAC encoder accepts 16 kHz mono at 24 kbps on watchOS. If not, `AVAudioFile(forWriting:)` throws. Try 32000 bps or a 22.05 kHz sample rate.
  - That releasing the `AVAudioFile` finalizes the `.m4a` reliably. (`AVAudioFile.close()` exists only on newer OSes and isn't used.)
- **Tuning:** the actual silence threshold. −50 dBFS is a guess and may need tuning against real rooms.
- **Notifications:**
  - Interruption and route-change delivery on watchOS, and which raw `InterruptionReason` values appear.
  - Whether the stop notification and haptic reach the wrist when the app is about to be suspended after an interruption.
- **WatchConnectivity:**
  - Delivery order between `transferFile` and `transferUserInfo`. The phone tolerates out-of-order delivery.
  - Whether `didFinish` callbacks for transfers that completed while the Watch app was suspended are delivered on the next launch. The design re-sends either way.
  - That iOS wakes the companion app in the background to receive files.
- **Battery:** the real `batteryLevel` granularity on current Watch hardware.
- **Export:** that zip export via `NSFileCoordinator(.forUploading)` produces a `.zip` the share sheet accepts.

Please report back the two numbers and anything from this list that failed. The fixes will be quick once the compiler or device tells us what broke.
