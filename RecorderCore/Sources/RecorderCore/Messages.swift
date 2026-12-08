import Foundation

// MARK: - Payloads sent from Watch to iPhone

/// Metadata attached to every chunk. Sent with `WCSession.transferFile` for
/// kept chunks and with `transferUserInfo` (no file) for silent chunks, so
/// the phone can count drops and tell silence apart from real gaps.
public struct ChunkMetadata: Codable, Sendable, Hashable, Identifiable {
    public var chunkId: UUID
    /// The recording session (one Start → Stop) this chunk belongs to.
    public var sessionId: UUID
    /// 0-based position of the chunk within its session.
    public var sequence: Int
    public var startedAt: Date
    public var endedAt: Date
    public var durationSec: Double
    public var isSilent: Bool
    /// Fraction of frames that were below the silence threshold (0...1).
    public var silentFraction: Double
    /// Battery level 0...1, or -1 when unknown.
    public var watchBatteryAtStart: Double
    public var watchBatteryAtEnd: Double

    public var id: UUID { chunkId }

    public init(
        chunkId: UUID, sessionId: UUID, sequence: Int,
        startedAt: Date, endedAt: Date, durationSec: Double,
        isSilent: Bool, silentFraction: Double,
        watchBatteryAtStart: Double, watchBatteryAtEnd: Double
    ) {
        self.chunkId = chunkId
        self.sessionId = sessionId
        self.sequence = sequence
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSec = durationSec
        self.isSilent = isSilent
        self.silentFraction = silentFraction
        self.watchBatteryAtStart = watchBatteryAtStart
        self.watchBatteryAtEnd = watchBatteryAtEnd
    }
}

/// Start/stop of a recording session, so the phone knows when recording was
/// supposed to be happening (needed for gap detection and chart shading).
public struct SessionEvent: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case started
        case stopped
    }

    public var sessionId: UUID
    public var kind: Kind
    public var timestamp: Date
    /// Why the session stopped (`StopReason.rawValue`); nil for `.started`.
    public var reason: String?
    public var battery: Double

    public init(sessionId: UUID, kind: Kind, timestamp: Date, reason: String?, battery: Double) {
        self.sessionId = sessionId
        self.kind = kind
        self.timestamp = timestamp
        self.reason = reason
        self.battery = battery
    }
}

/// Why a recording session ended.
public enum StopReason: String, Codable, Sendable {
    case user
    case interruption
    case routeChange
    case engineConfigurationChange
    case mediaServicesReset
    case writeFailed
    case startFailed
    /// The app was terminated while recording and noticed on next launch.
    case recoveredAfterTermination

    public var isUserInitiated: Bool { self == .user }
}

extension StopReason {
    /// Plain words for people, shown on the Watch and iPhone.
    public var displayText: String {
        switch self {
        case .user: "Stopped"
        case .interruption: "Interrupted by another app or a call"
        case .routeChange: "Audio route changed"
        case .engineConfigurationChange: "Audio configuration changed"
        case .mediaServicesReset: "Audio services were reset"
        case .writeFailed: "Could not write audio"
        case .startFailed: "Could not start"
        case .recoveredAfterTermination: "App was terminated"
        }
    }
}

/// One line of the Watch telemetry log (JSON Lines).
public struct TelemetryEntry: Codable, Sendable, Hashable {
    public var timestamp: Date
    /// 0...1, or -1 when unknown.
    public var batteryLevel: Double
    public var isRecording: Bool
    public var pendingTransfers: Int
    /// What caused the line: "timer", "start", "stop", "launch", "active".
    public var trigger: String

    public init(timestamp: Date, batteryLevel: Double, isRecording: Bool, pendingTransfers: Int, trigger: String) {
        self.timestamp = timestamp
        self.batteryLevel = batteryLevel
        self.isRecording = isRecording
        self.pendingTransfers = pendingTransfers
        self.trigger = trigger
    }
}

// MARK: - Wire format

/// What a WatchConnectivity transfer carries. Metadata dictionaries must be
/// property-list types, so every payload travels as JSON `Data` under one key.
public enum TransferKind: String, Codable, Sendable {
    case chunk
    case silentChunk
    case telemetryLog
    case sessionEvent
}

public enum WireKeys {
    public static let kind = "kind"
    public static let payload = "payload"
    /// Stable id of a queued transfer, used to match `didFinish` callbacks
    /// back to the on-disk pending queue.
    public static let transferId = "transferId"
}

public enum WireCoding {
    // Computed (fresh instance per use) to stay clear of Sendable questions
    // around shared coder instances under Swift 6 strict concurrency.
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(ISODate.string(from: date))
        }
        e.outputFormatting = [.sortedKeys]
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = ISODate.date(from: s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Bad date \(s)")
            }
            return date
        }
        return d
    }

    /// Builds a WatchConnectivity metadata / userInfo dictionary.
    public static func dictionary<T: Encodable>(kind: TransferKind, transferId: UUID, payload: T?) throws -> [String: Any] {
        var dict: [String: Any] = [
            WireKeys.kind: kind.rawValue,
            WireKeys.transferId: transferId.uuidString,
        ]
        if let payload {
            dict[WireKeys.payload] = try encoder.encode(payload)
        }
        return dict
    }

    public static func kind(of dict: [String: Any]) -> TransferKind? {
        (dict[WireKeys.kind] as? String).flatMap(TransferKind.init(rawValue:))
    }

    public static func transferId(of dict: [String: Any]) -> UUID? {
        (dict[WireKeys.transferId] as? String).flatMap(UUID.init(uuidString:))
    }

    public static func payload<T: Decodable>(_ type: T.Type, from dict: [String: Any]) throws -> T {
        guard let data = dict[WireKeys.payload] as? Data else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Missing payload"))
        }
        return try decoder.decode(T.self, from: data)
    }

    /// Encodes telemetry entries as JSON Lines.
    public static func jsonLine(_ entry: TelemetryEntry) throws -> Data {
        var data = try encoder.encode(entry)
        data.append(0x0A)
        return data
    }

    /// Decodes a JSON Lines telemetry log, skipping malformed lines (a line can
    /// be torn if the app was killed mid-append).
    public static func telemetryEntries(fromJSONLines data: Data) -> [TelemetryEntry] {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).compactMap {
            try? decoder.decode(TelemetryEntry.self, from: Data($0))
        }
    }
}

/// Thread-safe ISO 8601 helpers (ISO8601DateFormatter is not Sendable, so a
/// fresh formatter is made per call; volumes here are tiny).
public enum ISODate {
    public static func string(from date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    public static func date(from string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: string)
    }
}
