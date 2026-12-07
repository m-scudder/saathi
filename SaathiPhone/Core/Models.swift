import Foundation
import RecorderCore
import SwiftData

/// One 5-minute chunk. Silent chunks are stored too (without a file) so the
/// phone can count drops and not mistake silence for a gap.
@Model
final class Chunk {
    @Attribute(.unique) var chunkId: UUID
    var sessionId: UUID
    var sequence: Int
    var startedAt: Date
    var endedAt: Date
    var durationSec: Double
    var isSilent: Bool
    var silentFraction: Double
    var batteryAtStart: Double
    var batteryAtEnd: Double
    /// "yyyy-MM-dd" of `startedAt` (phone's time zone).
    var dayKey: String
    /// Path relative to Documents (e.g. "chunks/2026-12-07/<id>.m4a"); nil for silent chunks.
    var relativePath: String?
    var receivedAt: Date
    /// nil/"pending" = waiting for transcription, "done", "empty" (no speech
    /// recognised), "failed: <reason>". Optional so existing stores migrate.
    var transcriptState: String?

    init(meta: ChunkMetadata, relativePath: String?, receivedAt: Date = Date()) {
        chunkId = meta.chunkId
        sessionId = meta.sessionId
        sequence = meta.sequence
        startedAt = meta.startedAt
        endedAt = meta.endedAt
        durationSec = meta.durationSec
        isSilent = meta.isSilent
        silentFraction = meta.silentFraction
        batteryAtStart = meta.watchBatteryAtStart
        batteryAtEnd = meta.watchBatteryAtEnd
        dayKey = DayKey.string(for: meta.startedAt)
        self.relativePath = relativePath
        self.receivedAt = receivedAt
    }

    var fileURL: URL? {
        relativePath.map { PhoneStorage.documents.appendingPathComponent($0) }
    }

    var metadata: ChunkMetadata {
        ChunkMetadata(
            chunkId: chunkId, sessionId: sessionId, sequence: sequence,
            startedAt: startedAt, endedAt: endedAt, durationSec: durationSec,
            isSilent: isSilent, silentFraction: silentFraction,
            watchBatteryAtStart: batteryAtStart, watchBatteryAtEnd: batteryAtEnd
        )
    }
}

/// One line of the Watch telemetry log.
@Model
final class TelemetrySample {
    /// Millisecond timestamp as a string; de-duplicates re-sent logs.
    @Attribute(.unique) var key: String
    var timestamp: Date
    var batteryLevel: Double
    var isRecording: Bool
    var pendingTransfers: Int
    var trigger: String
    var dayKey: String

    init(entry: TelemetryEntry) {
        key = Self.key(for: entry.timestamp)
        timestamp = entry.timestamp
        batteryLevel = entry.batteryLevel
        isRecording = entry.isRecording
        pendingTransfers = entry.pendingTransfers
        trigger = entry.trigger
        dayKey = DayKey.string(for: entry.timestamp)
    }

    static func key(for date: Date) -> String {
        String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }

    var entry: TelemetryEntry {
        TelemetryEntry(timestamp: timestamp, batteryLevel: batteryLevel, isRecording: isRecording, pendingTransfers: pendingTransfers, trigger: trigger)
    }
}

/// One Start → Stop on the Watch.
@Model
final class RecordingSession {
    @Attribute(.unique) var sessionId: UUID
    var startedAt: Date
    /// nil while the session is (believed to be) running.
    var endedAt: Date?
    var stopReason: String?
    /// True once the Watch's explicit "started" event arrived (otherwise
    /// `startedAt` is inferred from the first chunk).
    var hasStartEvent: Bool

    init(sessionId: UUID, startedAt: Date, hasStartEvent: Bool) {
        self.sessionId = sessionId
        self.startedAt = startedAt
        self.hasStartEvent = hasStartEvent
    }

    var span: SessionSpan { SessionSpan(sessionId: sessionId, start: startedAt, end: endedAt) }
}

/// One recognised utterance (a line of transcript) inside a chunk.
@Model
final class TranscriptSegment {
    /// "<chunkId>-<index>"; re-transcribing a chunk replaces its segments.
    @Attribute(.unique) var key: String
    var chunkId: UUID
    var dayKey: String
    var startedAt: Date
    var endedAt: Date
    /// Seconds from the start of the chunk file (for playback).
    var offsetInChunk: Double
    var text: String
    /// Locale or engine that produced it, e.g. "hi-IN", "cloud:whisper-1".
    var source: String
    var confidence: Double

    init(chunk: Chunk, index: Int, line: TranscriptLine) {
        key = "\(chunk.chunkId.uuidString)-\(index)"
        chunkId = chunk.chunkId
        startedAt = chunk.startedAt.addingTimeInterval(line.offset)
        endedAt = chunk.startedAt.addingTimeInterval(line.offset + line.duration)
        dayKey = DayKey.string(for: chunk.startedAt.addingTimeInterval(line.offset))
        offsetInChunk = line.offset
        text = line.text
        source = line.source
        confidence = line.confidence
    }
}

/// Claude's structured digest of one day, stored as JSON.
@Model
final class DayDigestRecord {
    @Attribute(.unique) var dayKey: String
    var generatedAt: Date
    /// End time of the last transcript line the digest saw.
    var coveredThrough: Date
    var segmentCount: Int
    var model: String
    var payload: Data

    init(dayKey: String, digest: DayDigest, coveredThrough: Date, segmentCount: Int, model: String) {
        self.dayKey = dayKey
        generatedAt = Date()
        self.coveredThrough = coveredThrough
        self.segmentCount = segmentCount
        self.model = model
        payload = (try? JSONEncoder().encode(digest)) ?? Data()
    }

    var digest: DayDigest? { try? JSONDecoder().decode(DayDigest.self, from: payload) }
}

/// Every model type, for the container and for previews.
enum SaathiSchema {
    static var models: [any PersistentModel.Type] { [
        Chunk.self, TelemetrySample.self, RecordingSession.self, TranscriptSegment.self, DayDigestRecord.self,
    ] }
}
