import Foundation
import RecorderCore

/// File locations on the Watch and the small amount of persisted recorder state.
enum WatchStorage {
    static var root: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Saathi", isDirectory: true)
        ensureDirectory(url)
        return url
    }

    /// Chunk files live here from creation until the phone confirms receipt.
    static var chunksDirectory: URL { subdirectory("chunks") }
    /// Telemetry logs rolled out for transfer.
    static var telemetryOutbox: URL { subdirectory("telemetry-outbox") }
    /// The telemetry log currently being appended to.
    static var currentTelemetryLog: URL { root.appendingPathComponent("telemetry-current.jsonl") }
    static var pendingQueueFile: URL { root.appendingPathComponent("pending-transfers.json") }
    static var recorderStateFile: URL { root.appendingPathComponent("recorder-state.json") }

    static func newChunkURL(id: UUID) -> URL {
        chunksDirectory.appendingPathComponent("\(id.uuidString).\(RecorderConstants.chunkFileExtension)")
    }

    private static func subdirectory(_ name: String) -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        ensureDirectory(url)
        return url
    }

    private static func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

/// Persisted so that a crash / watchdog kill while recording is detected on
/// the next launch and the session is closed out on the phone.
struct PersistedRecorderState: Codable {
    var isRecording: Bool
    var sessionId: UUID?
    var sessionStartedAt: Date?
    var chunksCaptured: Int
    var lastStopReason: StopReason?
    var lastStopAt: Date?

    static let idle = PersistedRecorderState(isRecording: false, sessionId: nil, sessionStartedAt: nil, chunksCaptured: 0, lastStopReason: nil, lastStopAt: nil)

    static func load() -> PersistedRecorderState {
        guard let data = try? Data(contentsOf: WatchStorage.recorderStateFile),
              let state = try? WireCoding.decoder.decode(PersistedRecorderState.self, from: data)
        else { return .idle }
        return state
    }

    func save() {
        do {
            let data = try WireCoding.encoder.encode(self)
            try data.write(to: WatchStorage.recorderStateFile, options: .atomic)
        } catch {
            Log.recorder.error("Failed to persist recorder state: \(error.localizedDescription, privacy: .public)")
        }
    }
}
