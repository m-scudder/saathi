import RecorderCore
import SwiftData
import SwiftUI

/// Full-text search across every transcript, grouped by day.
struct SearchView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.modelContext) private var context
    @State private var query = ""
    @State private var results: [TranscriptSegment] = []
    @State private var searched = ""

    private struct DayGroup: Identifiable {
        var day: String
        var lines: [TranscriptSegment]
        var id: String { day }
    }

    private var grouped: [DayGroup] {
        Dictionary(grouping: results, by: \.dayKey)
            .map { DayGroup(day: $0.key, lines: $0.value.sorted { $0.startedAt < $1.startedAt }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        List {
            if !query.isEmpty {
                Section {
                    Button {
                        services.router.tab = .ask
                        services.ask.ask(query)
                    } label: {
                        Label("Ask Saathi about “\(query)”", systemImage: "sparkles")
                    }
                }
            }
            ForEach(grouped) { group in
                Section(Fmt.dayTitle(group.day)) {
                    ForEach(group.lines) { line in
                        Button {
                            services.router.moment = .init(dayKey: line.dayKey, date: line.startedAt)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.startedAt.formatted(date: .omitted, time: .shortened))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(highlighted(line.text, query: searched))
                                    .foregroundStyle(.primary)
                                    .lineLimit(4)
                            }
                        }
                    }
                }
            }
        }
        .overlay {
            if query.isEmpty {
                ContentUnavailableView {
                    Label("Search your days", systemImage: "magnifyingglass")
                } description: {
                    Text("Find any word that was said — names, places, numbers. Hindi works in Devanagari or romanized, depending on how it was transcribed.")
                }
            } else if results.isEmpty && searched == query {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "Words, names, places…")
        .navigationTitle("Search")
        .task(id: query) {
            // Debounce typing.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            runSearch()
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else {
            results = []
            searched = q
            return
        }
        var descriptor = FetchDescriptor<TranscriptSegment>(
            predicate: #Predicate { $0.text.localizedStandardContains(q) },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 300
        results = (try? context.fetch(descriptor)) ?? []
        searched = q
    }
}
