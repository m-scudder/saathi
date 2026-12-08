import Foundation
import Observation

/// User preferences (UserDefaults-backed). Secrets are in `Keychain`.
@MainActor
@Observable
final class AppSettings {
    enum TranscriptionEngineKind: String, CaseIterable, Identifiable, Sendable {
        case appleOnDevice
        case whisperOnDevice
        case cloud
        var id: String { rawValue }
        var title: String {
            switch self {
            case .appleOnDevice: "Apple (on this iPhone)"
            case .whisperOnDevice: "Whisper (on this iPhone)"
            case .cloud: "Cloud (Whisper-compatible API)"
            }
        }
    }

    enum SpeechLanguage: String, CaseIterable, Identifiable, Sendable {
        /// Run Hindi and English (India) recognizers and keep the more confident result per segment.
        case auto
        case hindi
        case englishIndia
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "Hindi + English (auto)"
            case .hindi: "Hindi"
            case .englishIndia: "English (India)"
            }
        }
        /// Whisper language code; nil lets Whisper detect it (works for Hinglish).
        var whisperLanguage: String? {
            switch self {
            case .auto: nil
            case .hindi: "hi"
            case .englishIndia: "en"
            }
        }
        var localeIdentifiers: [String] {
            switch self {
            case .auto: ["hi-IN", "en-IN"]
            case .hindi: ["hi-IN"]
            case .englishIndia: ["en-IN"]
            }
        }
    }

    enum ClaudeModel: String, CaseIterable, Identifiable, Sendable {
        case opus = "claude-opus-5-5"
        case sonnet = "claude-sonnet-5-5"
        case haiku = "claude-haiku-5-5"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .opus: "Claude Opus 5.5 (best)"
            case .sonnet: "Claude Sonnet 5.5 (balanced)"
            case .haiku: "Claude Haiku 5.5 (cheapest)"
            }
        }
    }

    /// What writes summaries and answers questions.
    enum AssistantEngine: String, CaseIterable, Identifiable, Sendable {
        case claude
        case onDevice
        var id: String { rawValue }
        var title: String {
            switch self {
            case .claude: "Claude (cloud)"
            case .onDevice: "Qwen (on this iPhone)"
            }
        }
    }

    private let defaults = UserDefaults.standard

    var hasCompletedOnboarding: Bool { didSet { defaults.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding") } }
    var transcriptionEngine: TranscriptionEngineKind {
        didSet {
            defaults.set(transcriptionEngine.rawValue, forKey: "transcriptionEngine")
            // Whisper is heavy on battery; default it to overnight-on-charger work.
            if transcriptionEngine == .whisperOnDevice && oldValue != .whisperOnDevice {
                transcribeOnlyWhileCharging = true
            }
        }
    }
    var whisperModel: WhisperModelChoice { didSet { defaults.set(whisperModel.rawValue, forKey: "whisperModel") } }
    var speechLanguage: SpeechLanguage { didSet { defaults.set(speechLanguage.rawValue, forKey: "speechLanguage") } }
    /// Apple engine only: refuse server-based recognition so audio never leaves the phone.
    var requireOnDeviceSpeech: Bool { didSet { defaults.set(requireOnDeviceSpeech, forKey: "requireOnDeviceSpeech") } }
    var cloudBaseURL: String { didSet { defaults.set(cloudBaseURL, forKey: "cloudBaseURL") } }
    var cloudModel: String { didSet { defaults.set(cloudModel, forKey: "cloudModel") } }
    var claudeModel: ClaudeModel { didSet { defaults.set(claudeModel.rawValue, forKey: "claudeModel") } }
    var assistantEngine: AssistantEngine { didSet { defaults.set(assistantEngine.rawValue, forKey: "assistantEngine") } }
    var localModel: LocalModelChoice { didSet { defaults.set(localModel.rawValue, forKey: "localModel") } }
    /// Refresh a day's summary automatically when enough new transcript has arrived.
    var autoSummarize: Bool { didSet { defaults.set(autoSummarize, forKey: "autoSummarize") } }
    /// Only transcribe while the phone is charging (overnight background processing).
    var transcribeOnlyWhileCharging: Bool { didSet { defaults.set(transcribeOnlyWhileCharging, forKey: "transcribeOnlyWhileCharging") } }

    /// Bumped when keys change so views re-read `Keychain`.
    private(set) var keysVersion = 0

    init() {
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        transcriptionEngine = defaults.string(forKey: "transcriptionEngine").flatMap(TranscriptionEngineKind.init) ?? .appleOnDevice
        whisperModel = defaults.string(forKey: "whisperModel").flatMap(WhisperModelChoice.init) ?? .auto
        speechLanguage = defaults.string(forKey: "speechLanguage").flatMap(SpeechLanguage.init) ?? .auto
        requireOnDeviceSpeech = defaults.object(forKey: "requireOnDeviceSpeech") as? Bool ?? true
        cloudBaseURL = defaults.string(forKey: "cloudBaseURL") ?? "https://api.openai.com/v1"
        cloudModel = defaults.string(forKey: "cloudModel") ?? "whisper-1"
        claudeModel = defaults.string(forKey: "claudeModel").flatMap(ClaudeModel.init) ?? .opus
        assistantEngine = defaults.string(forKey: "assistantEngine").flatMap(AssistantEngine.init) ?? .claude
        localModel = defaults.string(forKey: "localModel").flatMap(LocalModelChoice.init) ?? .auto
        autoSummarize = defaults.object(forKey: "autoSummarize") as? Bool ?? true
        transcribeOnlyWhileCharging = defaults.bool(forKey: "transcribeOnlyWhileCharging")
    }

    var anthropicKey: String? {
        _ = keysVersion
        return Keychain.get(.anthropic)
    }

    var cloudTranscriptionKey: String? {
        _ = keysVersion
        return Keychain.get(.cloudTranscription)
    }

    func setKey(_ value: String?, for key: Keychain.Key) {
        Keychain.set(value, for: key)
        keysVersion += 1
    }

    /// Snapshot handed to background (non-main) transcription work.
    var transcriptionConfig: TranscriptionConfig {
        TranscriptionConfig(
            engine: transcriptionEngine,
            localeIdentifiers: speechLanguage.localeIdentifiers,
            requireOnDevice: requireOnDeviceSpeech,
            cloudBaseURL: cloudBaseURL,
            cloudModel: cloudModel,
            cloudKey: Keychain.get(.cloudTranscription),
            whisperVariant: whisperModel.variant,
            whisperModelFolder: WhisperModelStore.folder(for: whisperModel.variant),
            whisperLanguage: speechLanguage.whisperLanguage
        )
    }
}

struct TranscriptionConfig: Sendable, Equatable {
    var engine: AppSettings.TranscriptionEngineKind
    var localeIdentifiers: [String]
    var requireOnDevice: Bool
    var cloudBaseURL: String
    var cloudModel: String
    var cloudKey: String?
    var whisperVariant: String
    var whisperModelFolder: URL?
    var whisperLanguage: String?
}
