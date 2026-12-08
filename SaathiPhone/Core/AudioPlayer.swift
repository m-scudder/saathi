@preconcurrency import AVFoundation
import Foundation
import Observation
import os
import SwiftData

/// App-wide player: plays a day's audio from any moment and continues into
/// the following chunks, so a conversation plays through chunk boundaries.
@MainActor
@Observable
final class AudioPlayer: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying = false
    private(set) var currentChunkId: UUID?
    private(set) var dayKey: String?
    /// Wall-clock time of the audio being played (updated a few times a second).
    private(set) var currentDate: Date?

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var queue: [Chunk] = []
    @ObservationIgnored private var currentChunkStart: Date?
    @ObservationIgnored private var ticker: Timer?

    init(container: ModelContainer) {
        self.container = container
        super.init()
    }

    var isActive: Bool { currentChunkId != nil }

    /// Plays `dayKey` starting at `date` (or the nearest audio after it).
    func play(dayKey: String, at date: Date) {
        let onDay = #Predicate<Chunk> { chunk in chunk.dayKey == dayKey }
        let descriptor = FetchDescriptor<Chunk>(predicate: onDay, sortBy: [SortDescriptor(\Chunk.startedAt)])
        let all: [Chunk] = (try? container.mainContext.fetch(descriptor)) ?? []
        let chunks = all.filter { $0.relativePath != nil && !$0.isSilent }
        guard let index = chunks.firstIndex(where: { $0.endedAt > date }) else {
            Log.playback.notice("No audio at or after \(date.formatted(), privacy: .public)")
            return
        }
        self.dayKey = dayKey
        queue = Array(chunks[(index + 1)...])
        let chunk = chunks[index]
        start(chunk, offset: max(0, date.timeIntervalSince(chunk.startedAt)))
    }

    func togglePause() {
        guard let player else { return }
        if player.isPlaying { player.pause() } else { player.play() }
        isPlaying = player.isPlaying
    }

    func skip(_ seconds: Double) {
        guard let player else { return }
        player.currentTime = min(max(0, player.currentTime + seconds), player.duration)
        tick()
    }

    func stop() {
        player?.stop()
        player = nil
        queue = []
        ticker?.invalidate()
        ticker = nil
        isPlaying = false
        currentChunkId = nil
        currentDate = nil
        dayKey = nil
    }

    private func start(_ chunk: Chunk, offset: Double) {
        guard let url = chunk.fileURL else { return advance() }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.currentTime = min(offset, max(0, player.duration - 0.5))
            player.play()
            self.player = player
            currentChunkId = chunk.chunkId
            currentChunkStart = chunk.startedAt
            isPlaying = true
            startTicker()
            Log.playback.info("Playing \(url.lastPathComponent, privacy: .public) from \(offset)s")
        } catch {
            Log.playback.error("Playback failed: \(error.localizedDescription, privacy: .public)")
            advance()
        }
    }

    private func advance() {
        guard !queue.isEmpty else { return stop() }
        start(queue.removeFirst(), offset: 0)
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
        tick()
    }

    private func tick() {
        guard let player, let start = currentChunkStart else { return }
        currentDate = start.addingTimeInterval(player.currentTime)
        isPlaying = player.isPlaying
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.advance() }
    }
}

/// Navigation requests that can come from anywhere (citations in answers, search results…).
@MainActor
@Observable
final class Router {
    struct Moment: Identifiable, Equatable {
        var dayKey: String
        var date: Date
        var id: String { "\(dayKey)-\(date.timeIntervalSince1970)" }
    }

    enum Tab: Hashable { case today, search, ask, device }

    var tab: Tab = .today
    /// Presented as a transcript sheet scrolled to this moment.
    var moment: Moment?
    var showSettings = false

    /// Handles `saathi://moment/YYYY-MM-DDTHH:mm`.
    func open(_ url: URL) -> Bool {
        guard url.scheme == "saathi", url.host == "moment" else { return false }
        let value = url.lastPathComponent
        let parts = value.split(separator: "T")
        guard parts.count == 2, let date = DayDigest.date(String(parts[1]), on: String(parts[0])) else { return false }
        moment = Moment(dayKey: String(parts[0]), date: date)
        return true
    }

    /// Rewrites "[YYYY-MM-DD HH:mm]" citations in Claude's answer as markdown links.
    static func linkCitations(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\[(\d{4}-\d{2}-\d{2})[ T](\d{1,2}:\d{2})(?::\d{2})?\]"#) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[$2](saathi://moment/$1T$2)")
    }
}
