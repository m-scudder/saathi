import BackgroundTasks
import Foundation
import Observation
import os
import RecorderCore
import SwiftData

/// Owns every long-lived service and wires them together.
@MainActor
@Observable
final class AppServices {
    let store: ChunkStore
    let settings: AppSettings
    let transcription: TranscriptionQueue
    let digests: DigestService
    let ask: AskEngine
    let player: AudioPlayer
    let whisperModels = WhisperModelStore()
    let localModels = LocalModelStore()
    let router = Router()

    init() {
        let store = ChunkStore()
        let settings = AppSettings()
        self.store = store
        self.settings = settings
        transcription = TranscriptionQueue(container: store.container, settings: settings)
        digests = DigestService(container: store.container, settings: settings, localModels: localModels)
        ask = AskEngine(container: store.container, settings: settings, localModels: localModels)
        player = AudioPlayer(container: store.container)

        store.onNewAudio = { [weak self] in self?.transcription.kick() }
        transcription.onTranscribed = { [weak self] days in self?.digests.autoRefresh(days: days) }
        whisperModels.onReady = { [weak self] in self?.transcription.retryFailed() }
        digests.isTranscribing = { [weak self] in self?.transcription.isRunning ?? false }
        transcription.onIdle = { [weak self] in self?.digests.runDeferred() }
    }

    /// Called from `App.init`, including background launches for transfers.
    func launch() {
        store.activate()
        BackgroundProcessing.register(services: self)
        transcription.kick()
    }

    func enteredForeground() {
        transcription.kick()
        digests.autoRefresh(days: [DayKey.string(for: Date())])
    }

    func enteredBackground() {
        BackgroundProcessing.schedule()
        // A loaded language model holds gigabytes; iOS ends background apps that keep it.
        if digests.running.isEmpty && !ask.isWorking {
            Task { await LocalLLMRuntime.shared.unload() }
        }
    }

    // MARK: Background processing

    /// Overnight work: transcribe everything pending, then refresh digests
    /// for the days that changed.
    func runBackgroundProcessing() async {
        Log.background.info("Background processing started")
        // Collect touched days instead of auto-refreshing per chunk; digests run once at the end.
        let collector = DayCollector()
        let previous = transcription.onTranscribed
        transcription.onTranscribed = { days in collector.days.formUnion(days) }
        await transcription.runUntilDone()
        transcription.onTranscribed = previous
        var touched = collector.days

        // Also finish yesterday's digest even if nothing new was transcribed tonight.
        if let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date()) {
            touched.insert(DayKey.string(for: yesterday))
        }
        for day in touched.sorted() where !Task.isCancelled {
            if digests.newLineCount(for: day) > 0, settings.autoSummarize, digests.isReady {
                await digests.generate(dayKey: day)
            }
        }
        await LocalLLMRuntime.shared.unloadIfIdle()
        Log.background.info("Background processing finished (\(touched.count) days touched)")
    }

    func cancelBackgroundWork() {
        transcription.cancel()
    }
}

/// BGProcessingTask that runs while the phone charges (typically overnight).
enum BackgroundProcessing {
    static let identifier = "app.saathi.process"

    @MainActor
    static func register(services: AppServices) {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { @Sendable task in
            let box = UncheckedSendable(task)
            Task { @MainActor in
                let work = Task { @MainActor in await services.runBackgroundProcessing() }
                box.value.expirationHandler = { @Sendable in
                    Log.background.notice("Background task expired")
                    Task { @MainActor in
                        services.cancelBackgroundWork()
                        work.cancel()
                    }
                }
                await work.value
                box.value.setTaskCompleted(success: !work.isCancelled)
                schedule()
            }
        }
        Log.background.info("BG task registered: \(registered)")
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            Log.background.info("BG processing scheduled")
        } catch {
            Log.background.error("BG schedule failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Carries a non-Sendable system object (a BGTask) across an isolation hop
/// where the system guarantees it is safe.
final class UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

@MainActor
private final class DayCollector {
    var days: Set<String> = []
}
