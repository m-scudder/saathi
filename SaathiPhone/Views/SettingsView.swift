import SwiftData
import SwiftUI

struct SettingsView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var claudeKeyDraft = ""
    @State private var cloudKeyDraft = ""
    @State private var speechStatus = SpeechPermission.description
    @State private var keyToRemove: KeyRemoval?
    @Query private var segments: [TranscriptSegment]
    @Query private var chunks: [Chunk]

    var body: some View {
        @Bindable var settings = services.settings
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        DeviceView()
                    } label: {
                        Label("Apple Watch", systemImage: "applewatch")
                    }
                } footer: {
                    Text("Connection, recording sessions, gaps and battery use.")
                }

                Section {
                    Picker("Engine", selection: $settings.assistantEngine) {
                        ForEach(AppSettings.AssistantEngine.allCases) { Text($0.title).tag($0) }
                    }
                    if settings.assistantEngine == .claude {
                        keyRow(
                            title: "Claude API key",
                            isSet: settings.anthropicKey != nil,
                            draft: $claudeKeyDraft,
                            save: { settings.setKey(claudeKeyDraft, for: .anthropic); claudeKeyDraft = "" },
                            clear: { keyToRemove = KeyRemoval(title: "Claude API key", kind: .anthropic) }
                        )
                        Picker("Model", selection: $settings.claudeModel) {
                            ForEach(AppSettings.ClaudeModel.allCases) { Text($0.title).tag($0) }
                        }
                    } else {
                        Picker("Model", selection: $settings.localModel) {
                            ForEach(LocalModelChoice.allCases) { Text($0.title).tag($0) }
                        }
                        localModelRow(repo: settings.localModel.repo)
                    }
                    Toggle("Update summaries automatically", isOn: $settings.autoSummarize)
                } header: {
                    Text("Summaries & Ask")
                } footer: {
                    Text(assistantFooter(settings))
                }

                Section {
                    Picker("Engine", selection: $settings.transcriptionEngine) {
                        ForEach(AppSettings.TranscriptionEngineKind.allCases) { Text($0.title).tag($0) }
                    }
                    if settings.transcriptionEngine == .appleOnDevice {
                        Picker("Language", selection: $settings.speechLanguage) {
                            ForEach(AppSettings.SpeechLanguage.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("Keep audio on this iPhone", isOn: $settings.requireOnDeviceSpeech)
                        LabeledContent("Speech permission", value: speechStatus)
                        if SpeechPermission.status == .notDetermined {
                            Button("Allow Speech Recognition") {
                                Task {
                                    _ = await SpeechPermission.request()
                                    speechStatus = SpeechPermission.description
                                    services.transcription.retryFailed()
                                }
                            }
                        }
                    } else if settings.transcriptionEngine == .whisperOnDevice {
                        Picker("Language", selection: $settings.speechLanguage) {
                            ForEach(AppSettings.SpeechLanguage.allCases) { Text($0.title).tag($0) }
                        }
                        Picker("Model", selection: $settings.whisperModel) {
                            ForEach(WhisperModelChoice.allCases) { Text($0.title).tag($0) }
                        }
                        whisperModelRow(variant: settings.whisperModel.variant)
                    } else {
                        TextField("API base URL", text: $settings.cloudBaseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        TextField("Model", text: $settings.cloudModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        keyRow(
                            title: "API key",
                            isSet: settings.cloudTranscriptionKey != nil,
                            draft: $cloudKeyDraft,
                            save: { settings.setKey(cloudKeyDraft, for: .cloudTranscription); cloudKeyDraft = "" },
                            clear: { keyToRemove = KeyRemoval(title: "transcription API key", kind: .cloudTranscription) }
                        )
                    }
                    Toggle("Only transcribe while charging", isOn: $settings.transcribeOnlyWhileCharging)
                } header: {
                    Text("Transcription")
                } footer: {
                    Text(transcriptionFooter(settings))
                }

                Section("Maintenance") {
                    LabeledContent("Transcript lines", value: "\(segments.count)")
                    LabeledContent("Audio on iPhone", value: audioSize)
                    LabeledContent("Failed clips", value: "\(failedCount)")
                    Button("Retry Failed Transcriptions") { services.transcription.retryFailed() }
                        .disabled(failedCount == 0 && services.transcription.blockingError == nil)
                    if let error = services.transcription.blockingError {
                        WarningText(text: error)
                    }
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    Text("Audio stays on your devices. With the Whisper engine, or the Apple engine with \"Keep audio on this iPhone\", transcription is fully on-device. Only transcript text is sent to Claude, and only for summaries and questions. With the Qwen engine, nothing is sent at all.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Show Welcome Screens Again") {
                        settings.hasCompletedOnboarding = false
                        dismiss()
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onDisappear { services.transcription.kick() }
            .confirmationDialog(
                "Remove the \(keyToRemove?.title ?? "key")?",
                isPresented: Binding(get: { keyToRemove != nil }, set: { if !$0 { keyToRemove = nil } }),
                titleVisibility: .visible,
                presenting: keyToRemove
            ) { removal in
                Button("Remove Key", role: .destructive) { settings.setKey(nil, for: removal.kind) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("It's deleted from this iPhone's keychain. You'll need to paste it again to use this feature.")
            }
        }
    }

    private var failedCount: Int {
        chunks.filter { $0.transcriptState?.hasPrefix("failed") == true }.count
    }

    private var audioSize: String {
        let dir = PhoneStorage.documents.appendingPathComponent("chunks")
        let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
        let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func transcriptionFooter(_ settings: AppSettings) -> String {
        switch settings.transcriptionEngine {
        case .appleOnDevice:
            "Apple's recognizer handles one language at a time. \"Hindi + English (auto)\" runs both and keeps the more confident result, which takes twice as long. For heavily mixed Hinglish, a Whisper-based cloud engine is usually more accurate."
        case .whisperOnDevice:
            "Runs OpenAI's open Whisper model on this iPhone: no API key, and audio never leaves the phone. Handles Hinglish much better than Apple's recognizer. Keep the language on \"Hindi + English (auto)\" unless you only speak one: a fixed language garbles speech in the other. The model is a one-time download (about 500–650 MB, Wi-Fi recommended). It's heavy on battery, so it's best left to transcribe overnight while charging."
        case .cloud:
            "Sends each 5-minute audio clip to the service above (OpenAI-compatible /audio/transcriptions, e.g. OpenAI whisper-1 or Groq whisper-large-v3). Audio leaves your phone. Billed by that provider."
        }
    }

    private func assistantFooter(_ settings: AppSettings) -> String {
        switch settings.assistantEngine {
        case .claude:
            "Create a key at console.anthropic.com. Summaries send that day's transcript text (never audio) to Claude. A full day of speech costs roughly $0.30–$1.50 with Opus 5.5, less with Sonnet or Haiku. Automatic updates run at most every 90 minutes during the day and once overnight."
        case .onDevice:
            "Runs Alibaba's open Qwen 3.5 model on this iPhone: no API key, and your transcripts never leave the phone. It's free but less accurate than Claude, especially for questions across many days. The model is a one-time download (about 1.8 GB for 2B, 3.1 GB for 4B, Wi-Fi recommended). Automatic summaries run only while charging, after transcription finishes."
        }
    }

    @ViewBuilder
    private func localModelRow(repo: String) -> some View {
        let models = services.localModels
        switch models.phase(repo) {
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Downloading model…")
                    Spacer()
                    Button("Cancel") { models.cancel(repo) }
                        .buttonStyle(.borderless)
                }
                ProgressView(value: fraction)
            }
        case .preparing:
            HStack(spacing: 10) {
                ProgressView()
                Text("Checking the model. Keep the app open.")
                    .font(.footnote)
            }
        case .failed(let message):
            Button("Download model again") { models.download(repo) }
            Text(message).font(.caption).foregroundStyle(.orange)
        case nil:
            if models.isReady(repo) {
                LabeledContent("Model", value: models.sizeOnDisk(repo).map { "Ready · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Ready")
                Button("Delete model", role: .destructive) { models.delete(repo) }
            } else {
                Button("Download model") { models.download(repo) }
            }
        }
    }

    @ViewBuilder
    private func whisperModelRow(variant: String) -> some View {
        let models = services.whisperModels
        switch models.phase(variant) {
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Downloading model…")
                    Spacer()
                    Button("Cancel") { models.cancel(variant) }
                        .buttonStyle(.borderless)
                }
                ProgressView(value: fraction)
            }
        case .preparing:
            HStack(spacing: 10) {
                ProgressView()
                Text("Preparing model for this iPhone. The first time can take a few minutes; keep the app open.")
                    .font(.footnote)
            }
        case .failed(let message):
            Button("Download model again") { models.download(variant) }
            Text(message).font(.caption).foregroundStyle(.orange)
        case nil:
            if models.isReady(variant) {
                LabeledContent("Model", value: models.sizeOnDisk(variant).map { "Ready · " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Ready")
                Button("Delete model", role: .destructive) { models.delete(variant) }
            } else {
                Button("Download model") { models.download(variant) }
            }
        }
    }

    @ViewBuilder
    private func keyRow(title: String, isSet: Bool, draft: Binding<String>, save: @escaping () -> Void, clear: @escaping () -> Void) -> some View {
        if isSet {
            HStack {
                Label(title, systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Spacer()
                Button("Remove", role: .destructive, action: clear)
            }
        } else {
            HStack {
                SecureField(title, text: draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(save)
                Button("Save", action: save)
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private struct KeyRemoval {
        var title: String
        var kind: Keychain.Key
    }
}
