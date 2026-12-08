import SwiftUI

/// Chat with Claude about anything in your recorded days.
struct AskView: View {
    @Environment(AppServices.self) private var services
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @ScaledMetric(relativeTo: .title) private var introIconSize: CGFloat = 36
    @ScaledMetric(relativeTo: .title) private var sendSize: CGFloat = 32

    private let suggestions = [
        "What did I talk about today?",
        "What did I promise to do this week?",
        "Summarize yesterday in 5 bullet points",
        "When did someone last mention money or payments?",
        "Who did I spend the most time talking with today?",
    ]

    var body: some View {
        let ask = services.ask
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if ask.items.isEmpty {
                        intro
                    }
                    ForEach(ask.items) { item in
                        row(item).id(item.id)
                    }
                    if ask.isWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Thinking…").font(.caption).foregroundStyle(.secondary)
                        }
                        .id("working")
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: ask.items) { _, items in
                withAnimation {
                    if ask.isWorking {
                        proxy.scrollTo("working", anchor: .bottom)
                    } else if let id = items.last?.id {
                        proxy.scrollTo(id, anchor: .bottom)
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom) { inputBar }
        .navigationTitle("Ask")
        .toolbar {
            if !ask.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { ask.reset() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                }
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "sparkles")
                .font(.system(size: introIconSize))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Ask anything about your days")
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text("Saathi searches your transcripts and summaries, then answers with links to the exact moments. Answers are written by AI and can be wrong, so tap a time to hear what was really said.")
                .foregroundStyle(.secondary)
            if !services.ask.isReady {
                Button(services.settings.assistantEngine == .claude ? "Add Claude API Key to Start" : "Download Model to Start") { services.router.showSettings = true }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentFill)
            } else {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button {
                        services.ask.ask(suggestion)
                    } label: {
                        Text(suggestion)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 20)
    }

    @ViewBuilder
    private func row(_ item: AskEngine.Item) -> some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .padding(12)
                    .background(Color.accentFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }
        case .assistant:
            AnswerText(text: item.text)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        case .activity:
            Label(item.text, systemImage: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
        case .error:
            WarningText(text: item.text)
        }
    }

    private var inputBar: some View {
        let ask = services.ask
        return HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask about your day…", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .focused($inputFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .onSubmit(send)
            if ask.isWorking {
                Button { ask.stop() } label: { Image(systemName: "stop.circle.fill").font(.system(size: sendSize)) }
                    .accessibilityLabel("Stop")
            } else {
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: sendSize)) }
                    .accessibilityLabel("Send")
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func send() {
        services.ask.ask(draft)
        draft = ""
    }
}
