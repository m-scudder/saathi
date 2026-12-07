import RecorderCore
import SwiftData
import SwiftUI

/// A day's transcript, scrolled to a moment. Tap a line to play from there;
/// the playing line is highlighted.
struct TranscriptView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    let dayKey: String
    let focus: Date?

    @Query private var segments: [TranscriptSegment]
    @State private var filter = ""

    init(dayKey: String, focus: Date?) {
        self.dayKey = dayKey
        self.focus = focus
        _segments = Query(filter: #Predicate<TranscriptSegment> { $0.dayKey == dayKey }, sort: \TranscriptSegment.startedAt)
    }

    private var visible: [TranscriptSegment] {
        filter.isEmpty ? segments : segments.filter { $0.text.localizedStandardContains(filter) }
    }

    private var focusId: PersistentIdentifier? {
        guard let focus else { return nil }
        return (segments.first { $0.endedAt >= focus } ?? segments.last)?.persistentModelID
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(visible) { segment in
                    TranscriptRow(segment: segment, isPlaying: isPlaying(segment), query: filter)
                        .id(segment.persistentModelID)
                        .contentShape(Rectangle())
                        .onTapGesture { services.player.play(dayKey: dayKey, at: segment.startedAt) }
                        .listRowBackground(isPlaying(segment) ? Color.accentColor.opacity(0.12) : nil)
                }
                .listStyle(.plain)
                .overlay {
                    if segments.isEmpty {
                        ContentUnavailableView("No transcript yet", systemImage: "text.bubble", description: Text("This day's audio hasn't been transcribed yet."))
                    }
                }
                .onAppear {
                    if let id = focusId {
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) }
                    }
                }
                .onChange(of: services.player.currentDate) { _, date in
                    guard services.player.dayKey == dayKey, filter.isEmpty, let date,
                          let playing = segments.last(where: { $0.startedAt <= date }) else { return }
                    withAnimation { proxy.scrollTo(playing.persistentModelID, anchor: .center) }
                }
            }
            .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find in transcript")
            .navigationTitle(Fmt.dayTitle(dayKey))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        services.player.play(dayKey: dayKey, at: focus ?? segments.first?.startedAt ?? Date.distantPast)
                    } label: { Image(systemName: "play.fill") }
                    ShareLink(item: plainText) { Image(systemName: "square.and.arrow.up") }
                }
            }
            .safeAreaInset(edge: .bottom) { MiniPlayerBar() }
        }
    }

    private func isPlaying(_ segment: TranscriptSegment) -> Bool {
        guard services.player.dayKey == dayKey, let now = services.player.currentDate else { return false }
        return now >= segment.startedAt && now < segment.endedAt.addingTimeInterval(1)
    }

    private var plainText: String {
        "Saathi transcript — \(dayKey)\n\n" + TranscriptFormatter.lines(segments).joined(separator: "\n")
    }
}

private struct TranscriptRow: View {
    let segment: TranscriptSegment
    let isPlaying: Bool
    let query: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(segment.startedAt.formatted(date: .omitted, time: .shortened))
                .font(.caption.monospacedDigit())
                .foregroundStyle(isPlaying ? Color.accentColor : Color.secondary)
                .frame(width: 64, alignment: .leading)
            Text(query.isEmpty ? AttributedString(segment.text) : highlighted(segment.text, query: query))
                .font(.body)
                .opacity(segment.confidence < 0.3 ? 0.6 : 1)
        }
        .padding(.vertical, 2)
    }
}
