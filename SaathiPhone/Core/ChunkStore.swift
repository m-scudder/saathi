import Foundation
import Observation
import os
import RecorderCore
import SwiftData

/// Writes everything received from the Watch into SwiftData, de-duplicating
/// re-sends (the Watch re-sends anything it has not seen confirmed).
@MainActor
@Observable
final class ChunkStore {
    let container: ModelContainer
    private(set) var link = WatchLinkStatus()
    private(set) var lastReceivedAt: Date?

    @ObservationIgnored private var receiver: PhoneReceiver?
    /// Called after a chunk with audio is stored (starts transcription).
    @ObservationIgnored var onNewAudio: (@MainActor () -> Void)?

    private var context: ModelContext { container.mainContext }

    init() {
        do {
            container = try ModelContainer(for: Schema(SaathiSchema.models))
        } catch {
            fatalError("SwiftData container failed: \(error)")
        }
    }

    /// Must run at launch, including background launches for transfers, so
    /// the delegate is set before WatchConnectivity delivers queued items.
    func activate() {
        let receiver = PhoneReceiver(
            deliver: { [weak self] item in Task { @MainActor in self?.ingest(item) } },
            status: { [weak self] status in Task { @MainActor in self?.link = status } }
        )
        self.receiver = receiver
        receiver.activate()
    }

    func ingest(_ item: Incoming) {
        var hasNewAudio = false
        switch item {
        case .chunk(let meta, let path):
            insertChunk(meta, relativePath: path)
            hasNewAudio = true
        case .silentChunk(let meta):
            insertChunk(meta, relativePath: nil)
        case .sessionEvent(let event):
            apply(event)
        case .telemetry(let entries):
            insertTelemetry(entries)
        }
        do {
            try context.save()
        } catch {
            Log.store.error("Save failed: \(error.localizedDescription, privacy: .public)")
        }
        if hasNewAudio { onNewAudio?() }
    }

    private func insertChunk(_ meta: ChunkMetadata, relativePath: String?) {
        let id = meta.chunkId
        let existing = try? context.fetch(FetchDescriptor<Chunk>(predicate: #Predicate { $0.chunkId == id }))
        guard existing?.isEmpty ?? true else {
            Log.store.info("Chunk \(id.uuidString, privacy: .public) already stored")
            return
        }
        context.insert(Chunk(meta: meta, relativePath: relativePath))
        lastReceivedAt = Date()

        let session = ensureSession(meta.sessionId, inferredStart: meta.startedAt)
        if !session.hasStartEvent, meta.startedAt < session.startedAt {
            session.startedAt = meta.startedAt
        }
        Log.store.info("Stored \(meta.isSilent ? "silent " : "", privacy: .public)chunk \(id.uuidString, privacy: .public)")
    }

    private func apply(_ event: SessionEvent) {
        let session = ensureSession(event.sessionId, inferredStart: event.timestamp)
        switch event.kind {
        case .started:
            session.startedAt = event.timestamp
            session.hasStartEvent = true
        case .stopped:
            session.endedAt = event.timestamp
            session.stopReason = event.reason
        }
        Log.store.info("Session \(event.sessionId.uuidString, privacy: .public) \(event.kind.rawValue, privacy: .public)")
    }

    private func ensureSession(_ id: UUID, inferredStart: Date) -> RecordingSession {
        if let found = try? context.fetch(FetchDescriptor<RecordingSession>(predicate: #Predicate { $0.sessionId == id })).first {
            return found
        }
        let session = RecordingSession(sessionId: id, startedAt: inferredStart, hasStartEvent: false)
        context.insert(session)
        return session
    }

    private func insertTelemetry(_ entries: [TelemetryEntry]) {
        var inserted = 0
        for entry in entries {
            let key = TelemetrySample.key(for: entry.timestamp)
            let exists = (try? context.fetchCount(FetchDescriptor<TelemetrySample>(predicate: #Predicate { $0.key == key }))) ?? 0
            if exists == 0 {
                context.insert(TelemetrySample(entry: entry))
                inserted += 1
            }
        }
        Log.store.info("Stored \(inserted) of \(entries.count) telemetry samples")
    }
}
