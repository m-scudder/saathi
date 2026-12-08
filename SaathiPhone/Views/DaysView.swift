import AVFoundation
import RecorderCore
import SwiftData
import SwiftUI

/// All days that have chunks, newest first.
struct DaysView: View {
    @Query(sort: \Chunk.startedAt, order: .reverse) private var chunks: [Chunk]

    private struct DayRow: Identifiable {
        var key: String
        var total: TimeInterval
        var count: Int
        var id: String { key }
    }

    private var days: [DayRow] {
        Dictionary(grouping: chunks, by: \.dayKey)
            .map { DayRow(key: $0.key, total: $0.value.reduce(0) { $0 + $1.durationSec }, count: $0.value.count) }
            .sorted { $0.key > $1.key }
    }

    var body: some View {
        List(days) { day in
            NavigationLink(value: day.key) {
                LabeledContent(day.key, value: "\(day.total.hms) · \(day.count) clips")
            }
        }
        .overlay {
            if chunks.isEmpty {
                ContentUnavailableView("No recordings yet", systemImage: "applewatch", description: Text("Start recording on the Watch. Audio arrives here in 5-minute clips."))
            }
        }
        .navigationTitle("Recordings by Day")
        .navigationDestination(for: String.self) { DayDetailView(dayKey: $0) }
    }
}

/// Chunks of one day with playback and export.
struct DayDetailView: View {
    let dayKey: String

    @Query private var chunks: [Chunk]
    @Query private var allChunks: [Chunk]
    @Query private var sessions: [RecordingSession]
    @Query private var samples: [TelemetrySample]
    @State private var player = PlaybackController()

    init(dayKey: String) {
        self.dayKey = dayKey
        _chunks = Query(filter: #Predicate<Chunk> { $0.dayKey == dayKey }, sort: \Chunk.startedAt)
        _samples = Query(filter: #Predicate<TelemetrySample> { $0.dayKey == dayKey }, sort: \TelemetrySample.timestamp)
    }

    var body: some View {
        List {
            NavigationLink {
                BatteryView(dayKey: dayKey)
            } label: {
                Label("Battery chart", systemImage: "chart.xyaxis.line")
            }
            Section("\(chunks.count) clips") {
                ForEach(chunks) { chunk in
                    ChunkRow(chunk: chunk, isPlaying: player.playingId == chunk.chunkId) {
                        player.toggle(chunk)
                    }
                }
            }
        }
        .navigationTitle(dayKey)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: export, preview: SharePreview("Saathi \(dayKey)")) {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(chunks.isEmpty)
            }
        }
        .onDisappear { player.stop() }
    }

    private var export: DayExport {
        DayExport.make(summary: DaySummary(dayKey: dayKey, allChunks: allChunks, allSessions: sessions, allSamples: samples))
    }
}

private struct ChunkRow: View {
    let chunk: Chunk
    let isPlaying: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack {
                Image(systemName: chunk.isSilent ? "speaker.slash" : (isPlaying ? "stop.circle.fill" : "play.circle"))
                    .font(.title2)
                    .accessibilityLabel(chunk.isSilent ? "Silent" : (isPlaying ? "Stop" : "Play"))
                    .foregroundStyle(chunk.isSilent ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading) {
                    Text("\(chunk.startedAt.formatted(date: .omitted, time: .standard)) – \(chunk.endedAt.formatted(date: .omitted, time: .standard))")
                        .font(.subheadline.monospacedDigit())
                    Text("\(chunk.durationSec.hms) · battery \(chunk.batteryAtStart.batteryPercent) → \(chunk.batteryAtEnd.batteryPercent)" + (chunk.isSilent ? " · silent, not kept" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(chunk.isSilent || chunk.fileURL == nil)
    }
}

/// Plays one chunk at a time with AVAudioPlayer.
@MainActor
@Observable
final class PlaybackController: NSObject, AVAudioPlayerDelegate {
    private(set) var playingId: UUID?
    @ObservationIgnored private var player: AVAudioPlayer?

    func toggle(_ chunk: Chunk) {
        if playingId == chunk.chunkId {
            stop()
            return
        }
        guard let url = chunk.fileURL else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.play()
            self.player = player
            playingId = chunk.chunkId
            Log.playback.info("Playing \(url.lastPathComponent, privacy: .public)")
        } catch {
            Log.playback.error("Playback failed: \(error.localizedDescription, privacy: .public)")
            stop()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingId = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}
