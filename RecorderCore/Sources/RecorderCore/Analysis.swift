import Foundation

// MARK: - Day keys

public enum DayKey {
    /// "yyyy-MM-dd" in the given calendar's time zone. Used for folder names
    /// (Documents/chunks/YYYY-MM-DD/) and for grouping.
    public static func string(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Start and end of the day named by `key`.
    public static func interval(for key: String, calendar: Calendar = .current) -> DateInterval? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let end = calendar.date(byAdding: .day, value: 1, to: start)
        else { return nil }
        return DateInterval(start: start, end: end)
    }
}

// MARK: - Gap detection

public struct SessionSpan: Sendable, Hashable {
    public var sessionId: UUID
    public var start: Date
    /// nil while the session is still running.
    public var end: Date?

    public init(sessionId: UUID, start: Date, end: Date?) {
        self.sessionId = sessionId
        self.start = start
        self.end = end
    }
}

public struct ChunkSpan: Sendable, Hashable {
    public var sessionId: UUID
    public var start: Date
    public var end: Date

    public init(sessionId: UUID, start: Date, end: Date) {
        self.sessionId = sessionId
        self.start = start
        self.end = end
    }
}

public struct Gap: Sendable, Hashable, Identifiable {
    public var sessionId: UUID
    public var start: Date
    public var end: Date
    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var id: String { "\(sessionId)-\(start.timeIntervalSince1970)" }

    public init(sessionId: UUID, start: Date, end: Date) {
        self.sessionId = sessionId
        self.start = start
        self.end = end
    }

    /// The part of this gap inside `interval`, if any.
    public func clipped(to interval: DateInterval) -> Gap? {
        let s = max(start, interval.start), e = min(end, interval.end)
        return e > s ? Gap(sessionId: sessionId, start: s, end: e) : nil
    }
}

public enum GapAnalysis {
    /// Periods longer than `threshold` inside a session with no chunk
    /// (silent chunks count as coverage: they were recorded, just dropped).
    ///
    /// For a session that is still open, the end is taken as
    /// `now - chunkDuration` because the in-progress chunk has not been
    /// delivered yet; otherwise every running session would end in a gap.
    public static func gaps(
        sessions: [SessionSpan],
        chunks: [ChunkSpan],
        now: Date = Date(),
        threshold: TimeInterval = RecorderConstants.gapThreshold,
        chunkDuration: TimeInterval = RecorderConstants.chunkDuration
    ) -> [Gap] {
        let bySession = Dictionary(grouping: chunks, by: \.sessionId)
        var result: [Gap] = []
        for session in sessions {
            let sessionEnd = session.end ?? now.addingTimeInterval(-chunkDuration)
            guard sessionEnd > session.start else { continue }
            var cursor = session.start
            for chunk in (bySession[session.sessionId] ?? []).sorted(by: { $0.start < $1.start }) {
                if chunk.start.timeIntervalSince(cursor) > threshold {
                    result.append(Gap(sessionId: session.sessionId, start: cursor, end: chunk.start))
                }
                cursor = max(cursor, chunk.end)
            }
            if sessionEnd.timeIntervalSince(cursor) > threshold {
                result.append(Gap(sessionId: session.sessionId, start: cursor, end: sessionEnd))
            }
        }
        return result.sorted { $0.start < $1.start }
    }
}

// MARK: - Battery drain

public struct BatterySample: Sendable, Hashable {
    public var timestamp: Date
    /// 0...1, or negative when unknown.
    public var level: Double
    public var isRecording: Bool

    public init(timestamp: Date, level: Double, isRecording: Bool) {
        self.timestamp = timestamp
        self.level = level
        self.isRecording = isRecording
    }
}

public struct DrainSummary: Sendable, Equatable {
    /// Percentage points per hour (positive = draining). nil if no data.
    public var recordingPercentPerHour: Double?
    public var idlePercentPerHour: Double?
    public var recordingHoursMeasured: Double
    public var idleHoursMeasured: Double
}

public enum BatteryAnalysis {
    /// Drain rates from consecutive telemetry samples.
    ///
    /// The interval between two samples is attributed to the state of the
    /// *earlier* sample. The Watch logs a sample at every start and stop, so
    /// "start(true) → … → stop(false)" is all recording time and
    /// "stop(false) → next launch/start" is idle time.
    ///
    /// Pairs are skipped when the level rose (charging), a level is unknown,
    /// or they are further apart than `maxPairInterval`.
    public static func drain(
        samples: [BatterySample],
        maxPairInterval: TimeInterval = RecorderConstants.maxDrainPairInterval
    ) -> DrainSummary {
        let sorted = samples.filter { $0.level >= 0 }.sorted { $0.timestamp < $1.timestamp }
        var recDrop = 0.0, recHours = 0.0, idleDrop = 0.0, idleHours = 0.0
        for (a, b) in zip(sorted, sorted.dropFirst()) {
            let dt = b.timestamp.timeIntervalSince(a.timestamp)
            guard dt > 0, dt <= maxPairInterval else { continue }
            let drop = (a.level - b.level) * 100
            guard drop >= 0 else { continue } // charging
            if a.isRecording {
                recDrop += drop; recHours += dt / 3600
            } else {
                idleDrop += drop; idleHours += dt / 3600
            }
        }
        return DrainSummary(
            recordingPercentPerHour: recHours > 0 ? recDrop / recHours : nil,
            idlePercentPerHour: idleHours > 0 ? idleDrop / idleHours : nil,
            recordingHoursMeasured: recHours,
            idleHoursMeasured: idleHours
        )
    }
}
