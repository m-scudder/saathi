import Foundation
import Observation
import os
import RecorderCore
@preconcurrency import WatchConnectivity

/// Something received from the Watch, reduced to Sendable values.
enum Incoming: Sendable {
    /// A chunk file, already moved into Documents/chunks/<day>/.
    case chunk(ChunkMetadata, relativePath: String)
    case silentChunk(ChunkMetadata)
    case sessionEvent(SessionEvent)
    case telemetry([TelemetryEntry])
}

/// WCSession delegate for the phone.
///
/// `didReceive file:` hands us a URL that is deleted as soon as the method
/// returns, so the move into Documents happens synchronously on the
/// delegate's queue. Everything else is hopped to the main actor and
/// written to SwiftData by `ChunkStore`.
final class PhoneReceiver: NSObject, WCSessionDelegate, Sendable {
    private let deliver: @Sendable (Incoming) -> Void
    private let status: @Sendable (WatchLinkStatus) -> Void

    init(deliver: @escaping @Sendable (Incoming) -> Void, status: @escaping @Sendable (WatchLinkStatus) -> Void) {
        self.deliver = deliver
        self.status = status
    }

    func activate() {
        guard WCSession.isSupported() else {
            Log.receiver.error("WCSession not supported on this device")
            return
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
        Log.receiver.info("WCSession activate() requested")
    }

    // MARK: Activation

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        if let error {
            Log.receiver.error("Activation error: \(error.localizedDescription, privacy: .public)")
        }
        Log.receiver.info("Activation state \(activationState.rawValue) paired=\(session.isPaired) watchAppInstalled=\(session.isWatchAppInstalled)")
        status(WatchLinkStatus(session))
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        Log.receiver.info("Watch state changed paired=\(session.isPaired) watchAppInstalled=\(session.isWatchAppInstalled)")
        status(WatchLinkStatus(session))
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        Log.receiver.info("Session inactive (watch switch)")
    }

    func sessionDidDeactivate(_ session: WCSession) {
        Log.receiver.info("Session deactivated; reactivating for the new watch")
        session.activate()
    }

    // MARK: Files

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = file.metadata ?? [:]
        guard let kind = WireCoding.kind(of: metadata) else {
            Log.receiver.error("File without kind: \(file.fileURL.lastPathComponent, privacy: .public)")
            return
        }
        do {
            switch kind {
            case .chunk:
                let meta = try WireCoding.payload(ChunkMetadata.self, from: metadata)
                let dir = PhoneStorage.chunkDirectory(dayKey: DayKey.string(for: meta.startedAt))
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let destination = dir.appendingPathComponent("\(meta.chunkId.uuidString).\(RecorderConstants.chunkFileExtension)")
                if FileManager.default.fileExists(atPath: destination.path) {
                    // Re-send of a chunk we already have; keep the first copy.
                    Log.receiver.info("Duplicate chunk file \(meta.chunkId.uuidString, privacy: .public) ignored")
                } else {
                    try FileManager.default.moveItem(at: file.fileURL, to: destination)
                }
                Log.receiver.info("Received chunk \(meta.chunkId.uuidString, privacy: .public) seq=\(meta.sequence) \(meta.durationSec)s")
                deliver(.chunk(meta, relativePath: PhoneStorage.relativeToDocuments(destination)))

            case .telemetryLog:
                let data = try Data(contentsOf: file.fileURL)
                try FileManager.default.createDirectory(at: PhoneStorage.telemetryDirectory, withIntermediateDirectories: true)
                let raw = PhoneStorage.telemetryDirectory.appendingPathComponent(file.fileURL.lastPathComponent)
                if !FileManager.default.fileExists(atPath: raw.path) {
                    try data.write(to: raw)
                }
                let entries = WireCoding.telemetryEntries(fromJSONLines: data)
                Log.receiver.info("Received telemetry log with \(entries.count) lines")
                deliver(.telemetry(entries))

            case .silentChunk, .sessionEvent:
                Log.receiver.error("Unexpected \(kind.rawValue, privacy: .public) as a file")
            }
        } catch {
            Log.receiver.error("Handling received \(kind.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: User info

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let kind = WireCoding.kind(of: userInfo) else {
            Log.receiver.error("userInfo without kind")
            return
        }
        do {
            switch kind {
            case .silentChunk:
                let meta = try WireCoding.payload(ChunkMetadata.self, from: userInfo)
                Log.receiver.info("Received silent chunk \(meta.chunkId.uuidString, privacy: .public) seq=\(meta.sequence)")
                deliver(.silentChunk(meta))
            case .sessionEvent:
                let event = try WireCoding.payload(SessionEvent.self, from: userInfo)
                Log.receiver.info("Received session \(event.kind.rawValue, privacy: .public) \(event.sessionId.uuidString, privacy: .public) reason=\(event.reason ?? "-", privacy: .public)")
                deliver(.sessionEvent(event))
            case .chunk, .telemetryLog:
                Log.receiver.error("Unexpected \(kind.rawValue, privacy: .public) as userInfo")
            }
        } catch {
            Log.receiver.error("Decoding \(kind.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Pairing state shown on the Today screen.
struct WatchLinkStatus: Sendable, Equatable {
    var isPaired = false
    var isWatchAppInstalled = false
    var activated = false

    init() {}

    init(_ session: WCSession) {
        isPaired = session.isPaired
        isWatchAppInstalled = session.isWatchAppInstalled
        activated = session.activationState == .activated
    }
}
