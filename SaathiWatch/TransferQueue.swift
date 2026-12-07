import Foundation
import Observation
import os
import RecorderCore
@preconcurrency import WatchConnectivity

/// One item waiting for the phone to confirm receipt. Persisted to disk so
/// nothing is lost if the app is suspended or killed before confirmation.
struct PendingTransfer: Codable, Identifiable, Sendable {
    enum Channel: String, Codable, Sendable {
        /// `WCSession.transferFile` (chunk audio, telemetry log).
        case file
        /// `WCSession.transferUserInfo` (silent-chunk metadata, session events).
        case userInfo
    }

    var id: UUID
    var kind: TransferKind
    var channel: Channel
    /// File name relative to its directory (chunks dir or telemetry outbox).
    var fileName: String?
    /// JSON-encoded payload (ChunkMetadata / SessionEvent), nil for telemetry logs.
    var payload: Data?
    var createdAt: Date
    var attempts: Int
}

/// Owns everything that leaves the Watch.
///
/// Rules:
/// * A file is deleted only after `didFinish fileTransfer` reports success.
/// * The queue is persisted on every change; on launch / activation every
///   pending item the system is not already sending is sent again.
/// * Re-sends can produce duplicates on the phone (e.g. the transfer
///   finished while the app was not running); the phone de-duplicates by id.
@MainActor
@Observable
final class TransferQueue {
    private(set) var pending: [PendingTransfer] = []
    private(set) var lastSyncAt: Date?
    private(set) var activationState: WCSessionActivationState = .notActivated

    var pendingCount: Int { pending.count }

    @ObservationIgnored private let session: WCSession? = WCSession.isSupported() ? .default : nil
    @ObservationIgnored private var delegateProxy: SessionDelegateProxy?
    private static let lastSyncKey = "lastSyncAt"

    init() {
        pending = Self.loadQueue()
        lastSyncAt = UserDefaults.standard.object(forKey: Self.lastSyncKey) as? Date
        Log.transfer.info("Loaded \(self.pending.count) pending transfers from disk")
    }

    // MARK: Activation

    func activate() {
        guard let session else {
            Log.transfer.error("WCSession not supported")
            return
        }
        let proxy = SessionDelegateProxy { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        delegateProxy = proxy
        session.delegate = proxy
        session.activate()
        Log.transfer.info("WCSession activate() requested")
    }

    // MARK: Enqueue

    func enqueueChunk(_ meta: ChunkMetadata, fileURL: URL) {
        add(kind: .chunk, channel: .file, id: meta.chunkId, fileName: fileURL.lastPathComponent, payload: meta)
    }

    func enqueueSilentChunk(_ meta: ChunkMetadata) {
        add(kind: .silentChunk, channel: .userInfo, id: meta.chunkId, fileName: nil, payload: meta)
    }

    func enqueueSessionEvent(_ event: SessionEvent) {
        add(kind: .sessionEvent, channel: .userInfo, id: UUID(), fileName: nil, payload: event)
    }

    func enqueueTelemetryLog(_ url: URL) {
        add(kind: .telemetryLog, channel: .file, id: UUID(), fileName: url.lastPathComponent, payload: Optional<TelemetryEntry>.none)
    }

    private func add<T: Encodable>(kind: TransferKind, channel: PendingTransfer.Channel, id: UUID, fileName: String?, payload: T?) {
        let data: Data?
        do {
            data = try payload.map { try WireCoding.encoder.encode($0) }
        } catch {
            Log.transfer.error("Encoding \(kind.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let item = PendingTransfer(id: id, kind: kind, channel: channel, fileName: fileName, payload: data, createdAt: Date(), attempts: 0)
        pending.append(item)
        persist()
        Log.transfer.info("Enqueued \(kind.rawValue, privacy: .public) \(id.uuidString, privacy: .public) (pending \(self.pending.count))")
        send(item)
    }

    // MARK: Sending

    /// Sends every pending item the system is not already transferring.
    func retryAll() {
        guard let session, session.activationState == .activated else {
            Log.transfer.info("retryAll skipped: session not activated")
            return
        }
        let inFlight = Set(
            session.outstandingFileTransfers.compactMap { WireCoding.transferId(of: $0.file.metadata ?? [:]) }
            + session.outstandingUserInfoTransfers.compactMap { WireCoding.transferId(of: $0.userInfo) }
        )
        let toSend = pending.filter { !inFlight.contains($0.id) }
        Log.transfer.info("retryAll: \(self.pending.count) pending, \(inFlight.count) in flight, re-sending \(toSend.count)")
        for item in toSend { send(item) }
    }

    private func send(_ item: PendingTransfer) {
        guard let session, session.activationState == .activated else {
            Log.transfer.info("Deferring \(item.id.uuidString, privacy: .public): session not activated")
            return
        }
        guard let dict = wireDictionary(for: item) else { return }

        switch item.channel {
        case .file:
            guard let url = fileURL(for: item), FileManager.default.fileExists(atPath: url.path) else {
                Log.transfer.error("File for \(item.id.uuidString, privacy: .public) missing; dropping from queue")
                remove(item.id)
                return
            }
            session.transferFile(url, metadata: dict)
        case .userInfo:
            session.transferUserInfo(dict)
        }
        if let index = pending.firstIndex(where: { $0.id == item.id }) {
            pending[index].attempts += 1
            persist()
        }
        Log.transfer.info("Sent \(item.kind.rawValue, privacy: .public) \(item.id.uuidString, privacy: .public) via \(item.channel.rawValue, privacy: .public)")
    }

    private func wireDictionary(for item: PendingTransfer) -> [String: Any]? {
        var dict: [String: Any] = [
            WireKeys.kind: item.kind.rawValue,
            WireKeys.transferId: item.id.uuidString,
        ]
        if let payload = item.payload { dict[WireKeys.payload] = payload }
        return dict
    }

    private func fileURL(for item: PendingTransfer) -> URL? {
        guard let name = item.fileName else { return nil }
        switch item.kind {
        case .chunk: return WatchStorage.chunksDirectory.appendingPathComponent(name)
        case .telemetryLog: return WatchStorage.telemetryOutbox.appendingPathComponent(name)
        case .silentChunk, .sessionEvent: return nil
        }
    }

    /// File names the queue still owns (used by orphan recovery).
    var queuedFileNames: Set<String> { Set(pending.compactMap(\.fileName)) }

    // MARK: Delegate events

    private func handle(_ event: SessionDelegateProxy.Event) {
        switch event {
        case .activated(let state, let error):
            activationState = state
            if let error {
                Log.transfer.error("Activation finished with error: \(error, privacy: .public)")
            }
            Log.transfer.info("WCSession activation state: \(state.rawValue)")
            if state == .activated { retryAll() }

        case .finished(let id, let error):
            guard let id else {
                Log.transfer.error("Transfer finished without a transferId in metadata")
                return
            }
            if let error {
                // Leave it in the queue; it is retried on next launch / activation / foreground.
                Log.transfer.error("Transfer \(id.uuidString, privacy: .public) failed: \(error, privacy: .public)")
                return
            }
            complete(id)
        }
    }

    private func complete(_ id: UUID) {
        guard let item = pending.first(where: { $0.id == id }) else {
            Log.transfer.debug("Finished transfer \(id.uuidString, privacy: .public) was not pending (duplicate)")
            return
        }
        if let url = fileURL(for: item) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Log.transfer.error("Could not delete \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        remove(id)
        lastSyncAt = Date()
        UserDefaults.standard.set(lastSyncAt, forKey: Self.lastSyncKey)
        Log.transfer.info("Confirmed \(item.kind.rawValue, privacy: .public) \(id.uuidString, privacy: .public); pending \(self.pending.count)")
    }

    private func remove(_ id: UUID) {
        pending.removeAll { $0.id == id }
        persist()
    }

    // MARK: Persistence

    private func persist() {
        do {
            let data = try WireCoding.encoder.encode(pending)
            try data.write(to: WatchStorage.pendingQueueFile, options: .atomic)
        } catch {
            Log.transfer.error("Persisting queue failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func loadQueue() -> [PendingTransfer] {
        guard let data = try? Data(contentsOf: WatchStorage.pendingQueueFile) else { return [] }
        do {
            return try WireCoding.decoder.decode([PendingTransfer].self, from: data)
        } catch {
            Log.transfer.error("Pending queue unreadable, starting empty: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}

/// WCSession calls its delegate on a background queue. This proxy copies the
/// Sendable bits out of each callback and forwards them to the main actor.
final class SessionDelegateProxy: NSObject, WCSessionDelegate, Sendable {
    enum Event: Sendable {
        case activated(WCSessionActivationState, error: String?)
        case finished(UUID?, error: String?)
    }

    private let forward: @Sendable (Event) -> Void

    init(forward: @escaping @Sendable (Event) -> Void) {
        self.forward = forward
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        forward(.activated(activationState, error: error?.localizedDescription))
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?) {
        let id = WireCoding.transferId(of: fileTransfer.file.metadata ?? [:])
        forward(.finished(id, error: error?.localizedDescription))
    }

    func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: (any Error)?) {
        let id = WireCoding.transferId(of: userInfoTransfer.userInfo)
        forward(.finished(id, error: error?.localizedDescription))
    }
}
