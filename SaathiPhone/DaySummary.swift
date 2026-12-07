import Foundation
import RecorderCore

/// Everything the Today and Battery screens show for one day, computed from
/// stored chunks, sessions and telemetry.
struct DaySummary {
    struct Period: Identifiable {
        var id: UUID
        var start: Date
        var end: Date
    }

    let dayKey: String
    let interval: DateInterval
    let chunks: [Chunk]
    let totalRecorded: TimeInterval
    let keptDuration: TimeInterval
    let silentCount: Int
    let gaps: [Gap]
    let sessions: [RecordingSession]
    /// Session spans clipped to the day (chart shading).
    let recordingPeriods: [Period]
    let samples: [TelemetrySample]
    let drain: DrainSummary
    let lastChunkReceivedAt: Date?

    init(dayKey: String, allChunks: [Chunk], allSessions: [RecordingSession], allSamples: [TelemetrySample], now: Date = Date()) {
        let interval = DayKey.interval(for: dayKey) ?? DateInterval(start: now, duration: 86_400)
        self.dayKey = dayKey
        self.interval = interval

        chunks = allChunks.filter { $0.dayKey == dayKey }.sorted { $0.startedAt < $1.startedAt }
        totalRecorded = chunks.reduce(0) { $0 + $1.durationSec }
        keptDuration = chunks.filter { !$0.isSilent }.reduce(0) { $0 + $1.durationSec }
        silentCount = chunks.filter(\.isSilent).count
        lastChunkReceivedAt = chunks.map(\.receivedAt).max()

        sessions = allSessions
            .filter { $0.startedAt < interval.end && ($0.endedAt ?? now) > interval.start }
            .sorted { $0.startedAt < $1.startedAt }
        let sessionIds = Set(sessions.map(\.sessionId))
        let sessionChunks = allChunks
            .filter { sessionIds.contains($0.sessionId) }
            .map { ChunkSpan(sessionId: $0.sessionId, start: $0.startedAt, end: $0.endedAt) }
        gaps = GapAnalysis.gaps(sessions: sessions.map(\.span), chunks: sessionChunks, now: now)
            .compactMap { $0.clipped(to: interval) }

        recordingPeriods = sessions.compactMap { session in
            let start = max(session.startedAt, interval.start)
            let end = min(session.endedAt ?? now, interval.end)
            return end > start ? Period(id: session.sessionId, start: start, end: end) : nil
        }

        samples = allSamples.filter { $0.dayKey == dayKey }.sorted { $0.timestamp < $1.timestamp }
        drain = BatteryAnalysis.drain(samples: samples.map {
            BatterySample(timestamp: $0.timestamp, level: $0.batteryLevel, isRecording: $0.isRecording)
        })
    }

    var gapTotal: TimeInterval { gaps.reduce(0) { $0 + $1.duration } }
}

extension TimeInterval {
    /// "3h 12m", "12m 05s", "45s"
    var hms: String {
        let total = Int(self.rounded())
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        if h > 0 { return "\(h)h \(String(format: "%02d", m))m" }
        if m > 0 { return "\(m)m \(String(format: "%02d", s))s" }
        return "\(s)s"
    }
}

extension Double {
    /// Battery level 0...1 (or -1) as "83%".
    var batteryPercent: String {
        self < 0 ? "—" : "\(Int((self * 100).rounded()))%"
    }
}
