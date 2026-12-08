import Speech
import SwiftUI

/// First-launch walkthrough: what Saathi does, permissions, optional Claude key.
struct OnboardingView: View {
    @Environment(AppServices.self) private var services
    @State private var page = 0
    @State private var keyDraft = ""
    @State private var speechStatus = SpeechPermission.status
    @ScaledMetric(relativeTo: .largeTitle) private var iconSize: CGFloat = 64
    @ScaledMetric(relativeTo: .title2) private var stepIconWidth: CGFloat = 34
    private let lastPage = 3

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if page < lastPage {
                    Button("Skip", action: finish)
                        .padding(.horizontal, 20)
                        .frame(minHeight: 44)
                }
            }
            .frame(minHeight: 44)

            TabView(selection: $page) {
                welcome.tag(0)
                howItWorks.tag(1)
                permissions.tag(2)
                claude.tag(3)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))

            Button {
                if page < lastPage {
                    withAnimation { page += 1 }
                } else {
                    finish()
                }
            } label: {
                Text(page < lastPage ? "Continue" : "Get Started")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.accentFill)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func pageView(icon: String, title: String, text: String) -> some View {
        pageView(icon: icon, title: title, text: text) { EmptyView() }
    }

    private func pageView<Extra: View>(icon: String, title: String, text: String, @ViewBuilder extra: () -> Extra) -> some View {
        let extraContent = extra()
        // Scrolls so the largest text sizes never cut a page off; centered when it fits.
        return GeometryReader { geo in
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: icon)
                        .font(.system(size: iconSize, weight: .light))
                        .foregroundStyle(Color.accentColor)
                        .symbolRenderingMode(.hierarchical)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.largeTitle.weight(.bold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    if !text.isEmpty {
                        Text(text)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    extraContent
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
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
                .frame(width: stepIconWidth)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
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
                Button("Allow Speech Recognition") {
                    Task { speechStatus = await SpeechPermission.request() }
                }
                .buttonStyle(.bordered)
            default:
                WarningText(text: "Speech recognition is off. You can turn it on in iOS Settings › Saathi, or use a cloud engine later.")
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
