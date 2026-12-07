@preconcurrency import AVFoundation
import Foundation
import Observation
import os
import RecorderCore

/// Owns the audio session, the engine and the chunk writer, and turns
/// finished chunks into transfers.
///
/// Lifecycle: `start()` must be called from a user tap while the app is in
/// the foreground (watchOS only lets a foreground app activate a recording
/// session). Once the engine runs, the "audio" background mode keeps the
/// app alive with the wrist down. Any interruption ends the session; there
/// is deliberately no automatic resume.
@MainActor
@Observable
final class WatchRecorder {
    enum Status: String {
        case idle, starting, recording, stopping
    }

    private(set) var status: Status = .idle
    private(set) var sessionStartedAt: Date?
    /// Finalized chunks in the current/last session (kept + silent).
    private(set) var chunksCaptured = 0
    private(set) var silentChunksDropped = 0
    private(set) var lastStopReason: StopReason?
    private(set) var lastError: String?

    var isRecording: Bool { status == .recording }

    @ObservationIgnored private let transfers: TransferQueue
    @ObservationIgnored private let telemetry: TelemetryLogger

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var writer: ChunkWriter?
    @ObservationIgnored private var sessionId: UUID?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// Battery level when each open chunk started, keyed by chunk id.
    @ObservationIgnored private var batteryAtChunkStart: [UUID: Double] = [:]

    init(transfers: TransferQueue, telemetry: TelemetryLogger) {
        self.transfers = transfers
        self.telemetry = telemetry
    }

    // MARK: - Start

    func start() async {
        guard status == .idle else {
            Log.recorder.notice("start() ignored in state \(self.status.rawValue, privacy: .public)")
            return
        }
        transition(to: .starting)
        lastError = nil

        guard await ensureMicrophonePermission() else {
            fail("Microphone access denied. Enable it in Settings › Privacy › Microphone.")
            return
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.record, mode: .default, options: [])
            try audioSession.setActive(true)
            Log.recorder.info("Audio session active: category=record mode=default sampleRate=\(audioSession.sampleRate)")
        } catch {
            fail("Could not activate audio session: \(error.localizedDescription)")
            return
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            deactivateSession()
            fail("No microphone input available (format \(format.description))")
            return
        }

        let sessionId = UUID()
        let writer: ChunkWriter
        do {
            writer = try ChunkWriter(inputFormat: format, sessionId: sessionId, callbacks: makeWriterCallbacks())
        } catch {
            deactivateSession()
            fail("Could not create writer: \(error)")
            return
        }

        Self.installTap(on: input, format: format, writer: writer)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            deactivateSession()
            fail("Could not start audio engine: \(error.localizedDescription)")
            return
        }

        self.engine = engine
        self.writer = writer
        self.sessionId = sessionId
        sessionStartedAt = Date()
        chunksCaptured = 0
        silentChunksDropped = 0
        lastStopReason = nil
        addObservers(engine: engine)

        persistState()
        transfers.enqueueSessionEvent(SessionEvent(sessionId: sessionId, kind: .started, timestamp: Date(), reason: nil, battery: Battery.level))
        transition(to: .recording)
        telemetry.append(trigger: "start")
        Log.recorder.info("Recording session \(sessionId.uuidString, privacy: .public) started, input \(format.description, privacy: .public)")
    }

    /// Builds the tap block outside the main actor. A closure literal written
    /// inside this @MainActor class would otherwise be inferred as
    /// main-actor isolated and trap when AVAudioEngine calls it on its own thread.
    private nonisolated static func installTap(on input: AVAudioInputNode, format: AVAudioFormat, writer: ChunkWriter) {
        input.installTap(onBus: 0, bufferSize: RecorderConstants.tapBufferSize, format: format) { @Sendable buffer, _ in
            writer.append(buffer)
        }
    }

    private func makeWriterCallbacks() -> ChunkWriter.Callbacks {
        ChunkWriter.Callbacks(
            chunkStarted: { [weak self] id, _, _ in
                Task { @MainActor in self?.batteryAtChunkStart[id] = Battery.level }
            },
            chunkFinished: { [weak self] chunk in
                Task { @MainActor in self?.handleFinished(chunk) }
            },
            failed: { [weak self] message in
                Task { @MainActor in
                    self?.lastError = message
                    self?.stop(reason: .writeFailed)
                }
            }
        )
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            Log.recorder.error("Microphone permission denied")
            return false
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            Log.recorder.info("Microphone permission prompt result: \(granted)")
            return granted
        @unknown default:
            return false
        }
    }

    // MARK: - Stop

    func stop(reason: StopReason) {
        guard status == .recording else {
            Log.recorder.notice("stop(\(reason.rawValue, privacy: .public)) ignored in state \(self.status.rawValue, privacy: .public)")
            return
        }
        transition(to: .stopping)
        Log.recorder.info("Stopping session, reason=\(reason.rawValue, privacy: .public)")

        removeObservers()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        // Tap is removed, so this is the last chunk: finalize it synchronously.
        if let last = writer?.finish() {
            handleFinished(last)
        }
        deactivateSession()

        if let sessionId {
            transfers.enqueueSessionEvent(SessionEvent(sessionId: sessionId, kind: .stopped, timestamp: Date(), reason: reason.rawValue, battery: Battery.level))
        }
        engine = nil
        writer = nil
        lastStopReason = reason
        persistState(stopReason: reason)
        transition(to: .idle)
        telemetry.append(trigger: "stop")
        sendTelemetry()

        if !reason.isUserInitiated {
            Alerts.recordingStopped(reason: reason)
        }
    }

    private func deactivateSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            Log.recorder.info("Audio session deactivated")
        } catch {
            Log.recorder.error("Deactivating audio session failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func fail(_ message: String) {
        Log.recorder.error("Start failed: \(message, privacy: .public)")
        lastError = message
        lastStopReason = .startFailed
        transition(to: .idle)
    }

    // MARK: - Chunks

    private func handleFinished(_ chunk: FinishedChunk) {
        let batteryEnd = Battery.level
        let batteryStart = batteryAtChunkStart.removeValue(forKey: chunk.id) ?? batteryEnd
        let meta = ChunkMetadata(
            chunkId: chunk.id,
            sessionId: chunk.sessionId,
            sequence: chunk.sequence,
            startedAt: chunk.startedAt,
            endedAt: chunk.endedAt,
            durationSec: chunk.durationSec,
            isSilent: chunk.isSilent,
            silentFraction: chunk.silentFraction,
            watchBatteryAtStart: batteryStart,
            watchBatteryAtEnd: batteryEnd
        )
        chunksCaptured += 1

        if chunk.isSilent {
            silentChunksDropped += 1
            try? FileManager.default.removeItem(at: chunk.url)
            transfers.enqueueSilentChunk(meta)
            Log.recorder.info("Chunk #\(chunk.sequence) silent (\(chunk.silentFraction)), deleted")
        } else {
            transfers.enqueueChunk(meta, fileURL: chunk.url)
            Log.recorder.info("Chunk #\(chunk.sequence) queued (\(chunk.durationSec)s)")
        }
        persistState()
        // Telemetry rides along with each chunk batch (not after the final
        // chunk of a stop; `stop` sends it after logging its own line).
        if status == .recording { sendTelemetry() }
    }

    private func sendTelemetry() {
        if let log = telemetry.rollForTransfer() {
            transfers.enqueueTelemetryLog(log)
        }
    }

    // MARK: - Interruptions & route changes

    private func addObservers(engine: AVAudioEngine) {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let info = InterruptionInfo(note)
            MainActor.assumeIsolated { self?.handleInterruption(info) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let info = RouteChangeInfo(note)
            MainActor.assumeIsolated { self?.handleRouteChange(info) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Log.recorder.error("Media services were reset")
                self?.stop(reason: .mediaServicesReset)
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Log.recorder.error("AVAudioEngine configuration changed; engine has stopped")
                self?.stop(reason: .engineConfigurationChange)
            }
        })
    }

    private func removeObservers() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
    }

    private func handleInterruption(_ info: InterruptionInfo) {
        Log.recorder.notice("Interruption \(info.description, privacy: .public)")
        switch info.type {
        case .began:
            stop(reason: .interruption)
        case .ended:
            // By design no auto-resume: starting a session from the background
            // is not allowed on watchOS, and silently resuming would hide the
            // interruption from the test numbers.
            Log.recorder.info("Interruption ended; waiting for the user to restart")
        case .none:
            break
        }
    }

    private func handleRouteChange(_ info: RouteChangeInfo) {
        Log.recorder.notice("Route change \(info.description, privacy: .public)")
        guard isRecording else { return }
        let engineRunning = engine?.isRunning ?? false
        if info.reason == .noSuitableRouteForCategory || !engineRunning {
            stop(reason: .routeChange)
        }
    }

    // MARK: - State

    private func transition(to newStatus: Status) {
        Log.recorder.info("State \(self.status.rawValue, privacy: .public) -> \(newStatus.rawValue, privacy: .public)")
        status = newStatus
    }

    private func persistState(stopReason: StopReason? = nil) {
        PersistedRecorderState(
            isRecording: status == .recording || status == .starting,
            sessionId: sessionId,
            sessionStartedAt: sessionStartedAt,
            chunksCaptured: chunksCaptured,
            lastStopReason: stopReason ?? lastStopReason,
            lastStopAt: stopReason == nil ? nil : Date()
        ).save()
    }

    // MARK: - Launch recovery

    /// Called once at launch. If the previous process died while recording,
    /// close out that session on the phone and salvage any chunk files that
    /// were written but never queued.
    func recoverAfterLaunch() {
        let previous = PersistedRecorderState.load()
        if previous.isRecording, let lostSession = previous.sessionId {
            Log.recorder.error("Previous process ended while recording session \(lostSession.uuidString, privacy: .public)")
            transfers.enqueueSessionEvent(SessionEvent(
                sessionId: lostSession, kind: .stopped, timestamp: Date(),
                reason: StopReason.recoveredAfterTermination.rawValue, battery: Battery.level
            ))
            lastStopReason = .recoveredAfterTermination
            var idle = previous
            idle.isRecording = false
            idle.lastStopReason = .recoveredAfterTermination
            idle.lastStopAt = Date()
            idle.save()
        } else {
            lastStopReason = previous.lastStopReason
        }
        chunksCaptured = previous.chunksCaptured
        salvageOrphanChunks(sessionId: previous.sessionId)
    }

    private func salvageOrphanChunks(sessionId: UUID?) {
        let queued = transfers.queuedFileNames
        let files = (try? FileManager.default.contentsOfDirectory(
            at: WatchStorage.chunksDirectory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]
        )) ?? []
        for url in files where !queued.contains(url.lastPathComponent) {
            // A chunk that was open when the process died never got its
            // container finalized and is usually unreadable.
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let sessionId,
                  let file = try? AVAudioFile(forReading: url),
                  file.length > 0
            else {
                Log.recorder.notice("Deleting unrecoverable orphan \(url.lastPathComponent, privacy: .public)")
                try? FileManager.default.removeItem(at: url)
                continue
            }
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let duration = Double(file.length) / file.fileFormat.sampleRate
            let start = values?.creationDate ?? Date()
            let meta = ChunkMetadata(
                chunkId: id, sessionId: sessionId, sequence: -1,
                startedAt: start, endedAt: start.addingTimeInterval(duration), durationSec: duration,
                isSilent: false, silentFraction: -1, watchBatteryAtStart: -1, watchBatteryAtEnd: -1
            )
            Log.recorder.notice("Salvaged orphan chunk \(url.lastPathComponent, privacy: .public) (\(duration)s)")
            transfers.enqueueChunk(meta, fileURL: url)
        }
    }
}

// MARK: - Notification parsing (Sendable copies of userInfo)

private struct InterruptionInfo: Sendable, CustomStringConvertible {
    enum Kind: Sendable { case began, ended, none }
    let type: Kind
    let reasonRaw: UInt?
    let shouldResume: Bool

    init(_ note: Notification) {
        let info = note.userInfo ?? [:]
        let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt
        switch typeRaw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
        case .began: type = .began
        case .ended: type = .ended
        default: type = .none
        }
        reasonRaw = info[AVAudioSessionInterruptionReasonKey] as? UInt
        let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:))
        shouldResume = options?.contains(.shouldResume) ?? false
    }

    var description: String {
        // Reason is logged raw: the set of InterruptionReason cases differs
        // between SDKs (0 = default, 2 = builtInMicMuted, 3 = routeDisconnected on iOS).
        "type=\(type) reasonRaw=\(reasonRaw.map(String.init) ?? "n/a") shouldResume=\(shouldResume)"
    }
}

private struct RouteChangeInfo: Sendable, CustomStringConvertible {
    let reason: AVAudioSession.RouteChangeReason?
    let inputs: String

    init(_ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        inputs = AVAudioSession.sharedInstance().currentRoute.inputs
            .map { "\($0.portType.rawValue):\($0.portName)" }
            .joined(separator: ",")
    }

    var description: String {
        let name: String
        switch reason {
        case .newDeviceAvailable?: name = "newDeviceAvailable"
        case .oldDeviceUnavailable?: name = "oldDeviceUnavailable"
        case .categoryChange?: name = "categoryChange"
        case .override?: name = "override"
        case .wakeFromSleep?: name = "wakeFromSleep"
        case .noSuitableRouteForCategory?: name = "noSuitableRouteForCategory"
        case .routeConfigurationChange?: name = "routeConfigurationChange"
        default: name = "unknown"
        }
        return "reason=\(name) inputs=[\(inputs)]"
    }
}
