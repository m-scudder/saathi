# Saathi — your day, remembered

A personal all-day voice recorder for Apple Watch, with an iPhone app that transcribes the audio, summarizes each day with Claude (or an open model running on the phone), and lets you search and ask about anything you heard.

- **Milestone 1: Watch recorder + battery telemetry.** How many hours a day can the Watch record, and at what battery cost per hour?
- **Milestone 2: iPhone app.** Transcription (Hindi, English, Hinglish), daily summaries with to-dos, full-text search, and an "Ask" chat over all your days. Every answer links to the exact moment, and you can play the audio from there.

```
Saathi.xcodeproj           iOS app "Saathi" + watchOS app "SaathiWatch" (embedded)
RecorderCore/              Swift package shared by both: constants, wire format, analysis (+ unit tests)
SaathiWatch/               Watch app: WatchRecorder, ChunkWriter, TransferQueue, TelemetryLogger, UI
SaathiPhone/Core/          receiver, SwiftData models + store, settings, Keychain, audio player, background tasks, export
SaathiPhone/Intelligence/  transcription engines + queue, Claude client, day digests, Ask (tool-use agent)
SaathiPhone/Views/         Today feed, transcript, Search, Ask, Watch & battery, Settings, onboarding
Config/Shared.xcconfig     bundle-id prefix + team id (edit this first)
Config/SaathiWatch-Info.plist   WKApplication + UIBackgroundModes=audio
Config/SaathiPhone-Info.plist   BGTaskScheduler id + UIBackgroundModes=processing + saathi:// URL scheme
tools/generate_pbxproj.py  regenerates the project file if targets/settings change
```

The project uses Xcode 16 **folder-synchronized groups**: any file you add under `SaathiPhone/` or `SaathiWatch/` is compiled automatically. You never need to edit the project to add a file.

## Setup

Requirements: Xcode 16 or later, an iPhone on iOS 17+ paired with an Apple Watch on watchOS 10+, and a free or paid Apple developer account.

1. Open `Config/Shared.xcconfig` and set:
   - `SAATHI_BUNDLE_ID_PREFIX` to something you own, e.g. `com.yourname`.
   - `DEVELOPMENT_TEAM` to your team ID (Xcode › Settings › Accounts › your team). You can also leave it empty and pick the team in *Signing & Capabilities* for both targets.
2. Open `Saathi.xcodeproj`. Xcode resolves the local `RecorderCore` package and fetches [WhisperKit](https://github.com/argmaxinc/WhisperKit) (MIT), [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) (MIT) and [swift-transformers](https://github.com/huggingface/swift-transformers) (Apache 2.0) from GitHub automatically. MLX compiles Metal shaders, so Xcode 26 needs its Metal Toolchain component: if the build says it's missing, run `xcodebuild -downloadComponent MetalToolchain` once (or install it from Xcode › Settings › Components).
3. Enable Developer Mode on both iPhone and Watch (Settings › Privacy & Security › Developer Mode).
4. Select the **Saathi** scheme with your iPhone as the destination and press Run. This installs the iOS app with the Watch app embedded. If the Watch app doesn't appear, open the Watch app on the iPhone and install Saathi under *Available Apps*. Alternatively, run the **SaathiWatch** scheme with the Watch as the destination.
5. On the Watch, open Saathi and tap **Start**. Allow the microphone and notifications prompts.
6. On the iPhone, go through the welcome screens:
   - Allow **Speech Recognition**.
   - Optionally paste an **Anthropic API key**. Create one at console.anthropic.com › API keys. You can add it later in Settings (gear icon on Today).
7. **Hindi on-device:** iOS needs the language installed for on-device recognition. Add Hindi under Settings › General › Keyboard › Keyboards (and enable Dictation). If Hindi isn't available on-device, the "Hindi + English (auto)" setting falls back to English only. You can also turn off "Keep audio on this iPhone" to let Apple's servers recognize it.
8. **Better Hinglish without an API key:** in Settings › Transcription, pick **Whisper (on this iPhone)** and tap **Download model** (one-time, about 500–650 MB; use Wi-Fi and keep the app open until it says Ready).
9. **Summaries and Ask without an API key:** in Settings › Summaries & Ask, pick **Qwen (on this iPhone)** and tap **Download model** (one-time, about 1.8 GB for 2B or 3.1 GB for 4B).

Already configured in the project (no manual steps):
- Watch target: Background Modes → Audio (`UIBackgroundModes = [audio]` in `Config/SaathiWatch-Info.plist`).
- `NSMicrophoneUsageDescription` on both targets, and `NSSpeechRecognitionUsageDescription` on the iPhone.
- iPhone: background processing task `app.saathi.process` for overnight transcription and summaries. App icon and accent color in `Assets.xcassets` (both targets).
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
- **Watch tab** (milestone-1 "Today"): shows hours recorded, kept (non-silent) time, silent chunks dropped, gaps, the last chunk received, drain while recording and while idle, a projected time from full to empty, sessions with their stop reasons, and Watch link status. A gap is a period of more than 10 minutes with no chunk while a session was active. Silent chunks count as covered time.
- **Days:** lists each day. A day's chunk list has `AVAudioPlayer` playback.
- **Battery:** a Swift Charts plot of Watch battery % over time, with recording sessions shaded and drain %/h while recording vs idle.
- **Export** (the share button on the Watch tab, a day, or the Today ⋯ menu) zips `chunks/*.m4a`, `chunks.json`, `sessions.json`, `telemetry.json` and `summary.json` using `NSFileCoordinator`'s `.forUploading`, which zips a folder with no third-party code.

### iPhone app (milestone 2)

The app was designed after the layout of popular "AI memory" and meeting-notes apps: a day feed of conversation cards, a summary on top, to-dos, search, and a chat to ask questions.

**Tabs**
- **Today:** a date strip covering the last 3 weeks, with dots on recorded days. Below it:
  - Hours captured and a live "Recording" pill.
  - Transcription progress.
  - Claude's **summary**: headline, overview, people, decisions.
  - **To-dos & commitments**: tap one to jump to when it was said.
  - **Conversation cards** with times, people and topics. Tap a card to open the transcript there; tap ▶︎ to play the audio.
  - Before a summary exists, the transcript is grouped into "moments" at 5-minute silences.
  - The ⋯ menu offers Update summary, Re-transcribe day, and Export (audio + transcript + summary as a zip).
- **Transcript** (a sheet): every line with its time. Tap a line to play from there. The playing line is highlighted and followed. Includes Find-in-transcript and Share as text.
- **Search:** full-text search across all days, grouped by day, with matches highlighted. Tap a result to open the transcript at that moment. "Ask Saathi about …" sends the query to Ask.
- **Ask:** a chat with Claude about any of your days ("What did I promise Rahul?", "When did we talk about the flat?").
  - Claude uses four tools that run locally on the phone: `list_days`, `get_day_digest`, `search_transcripts` and `get_transcript`.
  - Only the lines Claude asks for are sent.
  - Answers cite moments as `[YYYY-MM-DD HH:mm]`, which become tappable links that open the transcript and play the audio.
- **Watch:** the milestone-1 screen (hours, gaps, drain, sessions, link status), with Battery chart and Recordings by day underneath.
- **Mini player:** sits above the tab bar and plays straight through chunk boundaries, with ±15 s skip.

**Transcription** (`Intelligence/TranscriptionQueue.swift`)
- Each received chunk with audio is transcribed oldest-first and stored as `TranscriptSegment` lines (start/end time, text, confidence, engine). Silent chunks are skipped.
- **Apple (default):**
  - Uses `SFSpeechRecognizer`, on-device only by default.
  - Each chunk is split into utterances by a simple voice detector (energy above the chunk's noise floor; pauses up to 0.8 s stay inside an utterance, long ones split at about 25 s). Each utterance is recognized separately and becomes one transcript line. Long requests lost everything after the first pause on-device.
  - Apple's recognizer handles one language at a time. **"Hindi + English (auto)"** runs both `hi-IN` and `en-IN` on every window and keeps the more confident result. This handles a day that switches languages, but not word-level code-mixing inside one sentence.
- **Whisper on this iPhone (optional, no API key):**
  - Runs OpenAI's open-weight Whisper with [WhisperKit](https://github.com/argmaxinc/WhisperKit) on the Neural Engine (`Intelligence/WhisperOnDevice.swift`). Audio never leaves the phone.
  - Models are Argmax's Core ML builds from Hugging Face (`argmaxinc/whisperkit-coreml`). "Best for this iPhone" picks **Large v3 Turbo** (`openai_whisper-large-v3-v20240930_626MB`) where WhisperKit's device table supports it, otherwise **Small**. Tiny/base and English-only models are never used because they handle Hindi poorly.
  - The model is downloaded once to Application Support (excluded from backups), then loaded once so Core ML compiles it for the chip. After that, transcription works offline.
  - Uses voice-activity chunking, Whisper's language detection (or a fixed `hi`/`en`) and the same Hinglish prompt as the cloud engine. Segments that look like silence (high no-speech probability and low confidence) are dropped.
  - The model stays loaded while the queue drains and is released afterwards. Choosing this engine turns on "Only transcribe while charging", since it is heavy on battery.
- **Cloud (optional):** any OpenAI-compatible `/audio/transcriptions` endpoint (OpenAI `whisper-1`/`gpt-4o-transcribe`, Groq `whisper-large-v3`, a self-hosted Whisper server). Whisper-family models handle Hinglish much better. Audio leaves the phone.
- It runs while the app is open. A `BGProcessingTask` also runs overnight while charging. Setting: "Only transcribe while charging".
- Permission, key or missing-model problems pause the queue with a banner instead of failing every chunk. Other failures mark the chunk failed. Use Settings › Retry failed transcriptions.

**Summaries** (`Intelligence/DigestService.swift`)
- Claude (Opus 5.5 by default; Sonnet 5.5 or Haiku 5.5 in Settings) reads the day's transcript text and returns a structured JSON digest: headline, overview, conversations with start/end times, action items with owner/due/time, decisions and people. A JSON schema enforces the format (structured outputs).
- Automatic refresh rules:
  - The first summary is made once there are 15 transcript lines.
  - During the current day, it is refreshed at most every 90 minutes and only with 40+ new lines.
  - A past day is refreshed once after new lines arrive.
  - Overnight, yesterday's summary is finalized.
- Days longer than ~350k characters are summarized in parts and merged.

**On-device summaries and Ask (optional, no API key)** (`Intelligence/LocalLLM.swift`)
- Runs Alibaba's open-weight **Qwen 3.5** with [MLX Swift](https://github.com/ml-explore/mlx-swift-lm) on the iPhone's GPU. Transcripts never leave the phone.
- Models are MLX 4-bit conversions from Hugging Face: `mlx-community/Qwen3.5-4B-4bit` (about 3.1 GB) on iPhones with 8 GB of memory or more, otherwise `mlx-community/Qwen3.5-2B-4bit` (about 1.8 GB). You can pick either in Settings. Files are fetched one by one into Application Support (excluded from backup), and an interrupted download keeps the files it already finished. A model counts as ready only after it has loaded once.
- Summaries use the same prompt and JSON schema as Claude. Grammar-constrained decoding (MLXGuidedGeneration / XGrammar) guarantees valid JSON. The model reads ~30k characters at a time, so a full day is summarized in several parts and merged.
- Ask uses the same four tools through the model's native tool calling. Tool results are capped at 12k characters.
- Automatic summaries run only while charging and only after the transcription queue is idle, so Whisper and the language model are never in memory together. The model is released after summaries, when the chat is cleared, and when the app goes to the background.
- Quality is well below Claude, especially for questions across many days.

**Claude API** (`Intelligence/ClaudeClient.swift`)
- Plain `URLSession` against the Messages API. There is no official Swift SDK.
- Always streams. Uses server-side fallback (`fallbacks: "default"`) and explicit `effort: medium`.
- The tool loop echoes assistant content (thinking, tool_use) back unchanged and keeps the history append-only.
- The API key is stored in the Keychain (this device only).

**Costs** (your own Anthropic account): a full day of speech is roughly 50k–200k input tokens. That is about **$0.30–$1.50 per day with Opus 5.5**, a few times less with Sonnet 5.5, and much less with Haiku 5.5. Asking a question usually costs a few cents. Apple on-device transcription is free.

**Privacy:**
- Audio stays on your Watch and iPhone, unless you pick the cloud transcription engine or turn off "Keep audio on this iPhone".
- Only transcript text goes to Claude, and only for summaries and questions. With the Qwen engine, nothing leaves the phone.
- There is no backend.

### Logging
Everything goes through `os.Logger`. Subsystems are `app.saathi.watch` and `app.saathi.phone`. Watch categories are `recorder`, `chunk-writer`, `transfer`, `telemetry` and `alerts`; phone categories are `receiver`, `store`, `playback`, `export`, `transcription`, `claude`, `digest`, `ask` and `background`. Every state transition (`State idle -> starting`, …), interruption (type, raw reason, shouldResume), route change (reason and inputs), chunk open/close and transfer is logged. To view logs, open Console.app on a Mac with the Watch or iPhone selected and filter with `subsystem:app.saathi`.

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
- **App icon:** a generated 1024 px single-size icon (Xcode 15+ derives the other sizes).
- **SwiftData migration:** milestone-2 models (`TranscriptSegment`, `DayDigestRecord`) and the optional `Chunk.transcriptState` are additive, so existing milestone-1 stores migrate automatically.
- **Speakers aren't identified.** Apple's recognizer has no diarization; Claude infers who's who from context where it can.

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
- **Milestone 2 (iPhone app):**
  - Swift 6 compilation of the new files: `ClaudeClient`, `AskEngine`, the SwiftUI views (`@Query` inits with `#Predicate`, `@Bindable` inside `body`, `AttributedString` highlighting).
  - That `SFSpeechRecognizer` with `requiresOnDeviceRecognition` supports `hi-IN` on your iPhone, and how well "auto" picks the right language for Hinglish.
  - The speech error codes treated as "no speech" (203, 1110, 301).
  - That speech recognition keeps working inside the overnight `BGProcessingTask`, and that iOS actually grants the task (it decides when, usually while charging and idle).
  - The quality of the Claude digests on real, noisy Hinglish transcripts, and the cost per day.
  - SwiftData search performance with `localizedStandardContains` over months of transcript lines (fine for weeks; may need an FTS index later).

Please report back the two numbers and anything from this list that failed. The fixes will be quick once the compiler or device tells us what broke.
