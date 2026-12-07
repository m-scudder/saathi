import Speech
import SwiftUI

/// First-launch walkthrough: what Saathi does, permissions, optional Claude key.
struct OnboardingView: View {
    @Environment(AppServices.self) private var services
    @State private var page = 0
    @State private var keyDraft = ""
    @State private var speechStatus = SpeechPermission.status

    var body: some View {
        VStack {
            TabView(selection: $page) {
                welcome.tag(0)
                howItWorks.tag(1)
                permissions.tag(2)
                claude.tag(3)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))

            Button {
                if page < 3 {
                    withAnimation { page += 1 }
                } else {
                    finish()
                }
            } label: {
                Text(page < 3 ? "Continue" : "Get started")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func pageView(icon: String, title: String, text: String) -> some View {
        pageView(icon: icon, title: title, text: text) { EmptyView() }
    }

    private func pageView<Extra: View>(icon: String, title: String, text: String, @ViewBuilder extra: () -> Extra) -> some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(Color.accentColor)
                .symbolRenderingMode(.hierarchical)
            Text(title)
                .font(.largeTitle.weight(.bold))
                .multilineTextAlignment(.center)
            if !text.isEmpty {
                Text(text)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            extra()
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 28)
    }

    private var welcome: some View {
        pageView(icon: "waveform.circle.fill", title: "Your day, remembered",
             text: "Saathi records on your Apple Watch, transcribes on your iPhone, and turns your day into summaries, to-dos and answers.")
    }

    private var howItWorks: some View {
        pageView(icon: "applewatch.and.arrow.forward", title: "How it works", text: "") {
            VStack(alignment: .leading, spacing: 16) {
                step("applewatch", "Tap Start on your Watch", "It records in the background in 5-minute pieces and skips silence.")
                step("iphone", "Audio syncs to this iPhone", "Every few minutes, over Bluetooth. Nothing goes to a server.")
                step("text.bubble", "Transcribed on-device", "Hindi, English, or both. Usually overnight while charging.")
                step("sparkles", "Summaries & answers", "Claude reads the transcript text to summarise your day and answer questions.")
            }
            .padding(.top, 8)
        }
    }

    private func step(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .frame(width: 34)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var permissions: some View {
        pageView(icon: "lock.shield", title: "Transcription permission",
             text: "Saathi uses Apple's speech recognition to turn recordings into text on this iPhone.") {
            switch speechStatus {
            case .authorized:
                Label("Speech recognition allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .notDetermined:
                Button("Allow speech recognition") {
                    Task { speechStatus = await SpeechPermission.request() }
                }
                .buttonStyle(.bordered)
            default:
                Text("Speech recognition is off. You can enable it in iOS Settings › Saathi, or use a cloud engine later.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var claude: some View {
        pageView(icon: "sparkles", title: "Connect Claude",
             text: "Optional. Add an Anthropic API key to get daily summaries and ask questions about your days. Only transcript text is sent, never audio.") {
            if services.settings.anthropicKey != nil {
                Label("Claude connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                SecureField("sk-ant-…", text: $keyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                Text("Get one at console.anthropic.com. You can also add it later in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func finish() {
        if !keyDraft.trimmingCharacters(in: .whitespaces).isEmpty {
            services.settings.setKey(keyDraft, for: .anthropic)
        }
        services.settings.hasCompletedOnboarding = true
        services.transcription.kick()
    }
}
