import Foundation
import Observation
import os
import RecorderCore
import SwiftData
import UIKit

/// Transcribes received chunks one at a time, oldest first, and stores the
/// lines as `TranscriptSegment`s. Runs while the app is open and in the
/// overnight background-processing task.
@MainActor
@Observable
final class TranscriptionQueue {
    private(set) var isRunning = false
    private(set) var currentChunkStart: Date?
    private(set) var pendingCount = 0
    /// A problem that stops all transcription (permission, missing key…).
    private(set) var blockingError: String?

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// Called with the day keys whose transcript changed after each chunk.
    @ObservationIgnored var onTranscribed: (@MainActor (Set<String>) -> Void)?
    /// Called when the queue stops after working through chunks.
    @ObservationIgnored var onIdle: (@MainActor () -> Void)?

    private var context: ModelContext { container.mainContext }

    init(container: ModelContainer, settings: AppSettings) {
        self.container = container
        self.settings = settings
        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshPendingCount()
    }

    private var isCharging: Bool {
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
    }

    /// Starts the worker if there is work and it is allowed to run now.
    func kick(force: Bool = false) {
        refreshPendingCount()
        guard worker == nil, pendingCount > 0 else { return }
        if settings.transcribeOnlyWhileCharging && !isCharging && !force {
            Log.transcription.info("Not transcribing: waiting for charger (\(self.pendingCount) pending)")
            return
        }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            self?.onIdle?()
        }
    }

    /// Background task entry point: process until done or cancelled.
    func runUntilDone() async {
        if let worker {
            await worker.value
        } else {
            worker = Task { [weak self] in await self?.drain() }
            await worker?.value
            worker = nil
        }
    }

    func cancel() {
        worker?.cancel()
    }

    /// Marks failed chunks pending again (after fixing a setting).
    func retryFailed() {
        let failed = (try? context.fetch(FetchDescriptor<Chunk>())) ?? []
        for chunk in failed where chunk.transcriptState?.hasPrefix("failed") == true {
            chunk.transcriptState = nil
        }
        try? context.save()
        blockingError = nil
        kick(force: true)
    }

    /// Re-transcribes a whole day (e.g. after switching engine or language).
    func retranscribe(dayKey: String) {
        let chunks = (try? context.fetch(FetchDescriptor<Chunk>(predicate: #Predicate { $0.dayKey == dayKey }))) ?? []
        for chunk in chunks where !chunk.isSilent { chunk.transcriptState = nil }
        try? context.save()
        blockingError = nil
        kick(force: true)
    }

    private func refreshPendingCount() {
        pendingCount = nextChunks(limit: nil).count
    }

    private func nextChunks(limit: Int?) -> [Chunk] {
        // Kept simple for the type checker: waiting = has audio, not silent, no state yet.
        let waiting = #Predicate<Chunk> { chunk in
            chunk.transcriptState == nil && chunk.isSilent == false && chunk.relativePath != nil
        }
        var descriptor = FetchDescriptor<Chunk>(predicate: waiting, sortBy: [SortDescriptor(\Chunk.startedAt)])
        descriptor.fetchLimit = limit
        return (try? context.fetch(descriptor)) ?? []
    }

    private func drain() async {
        await drainChunks()
        // Free the Whisper model's memory (hundreds of MB) once there's no work.
        await WhisperRuntime.shared.unload()
    }

    private func drainChunks() async {
        isRunning = true
        blockingError = nil
        defer {
            isRunning = false
            currentChunkStart = nil
            refreshPendingCount()
        }

        while !Task.isCancelled, let chunk = nextChunks(limit: 1).first {
            let config = settings.transcriptionConfig
            let engine: any TranscriptionEngine
            do {
                engine = try TranscriptionEngines.make(config)
            } catch {
                blockingError = error.localizedDescription
                return
            }
            guard let url = chunk.fileURL, FileManager.default.fileExists(atPath: url.path) else {
                chunk.transcriptState = "failed: file missing"
                try? context.save()
                continue
            }

            currentChunkStart = chunk.startedAt
            let started = Date()
            do {
                let lines = try await engine.transcribe(fileURL: url)
                let days = store(lines, for: chunk)
                Log.transcription.info("Transcribed \(chunk.chunkId.uuidString, privacy: .public): \(lines.count) lines in \(Date().timeIntervalSince(started))s")
                refreshPendingCount()
                onTranscribed?(days)
            } catch is CancellationError {
                Log.transcription.info("Transcription cancelled")
                return
            } catch let error as TranscriptionError where error.isBlocking {
                Log.transcription.error("Blocking transcription error: \(error.localizedDescription, privacy: .public)")
                blockingError = error.localizedDescription
                return
            } catch {
                Log.transcription.error("Chunk \(chunk.chunkId.uuidString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                chunk.transcriptState = "failed: \(error.localizedDescription)"
                try? context.save()
            }
        }
    }

    private func store(_ lines: [TranscriptLine], for chunk: Chunk) -> Set<String> {
        let id = chunk.chunkId
        let old = (try? context.fetch(FetchDescriptor<TranscriptSegment>(predicate: #Predicate { $0.chunkId == id }))) ?? []
        for segment in old { context.delete(segment) }
        var days: Set<String> = [chunk.dayKey]
        for (index, line) in lines.enumerated() {
            let segment = TranscriptSegment(chunk: chunk, index: index, line: line)
            context.insert(segment)
            days.insert(segment.dayKey)
        }
        chunk.transcriptState = lines.isEmpty ? "empty" : "done"
        do {
            try context.save()
        } catch {
            Log.transcription.error("Saving transcript failed: \(error.localizedDescription, privacy: .public)")
        }
        return days
    }
}
