import Foundation
import Observation
import os
@preconcurrency import WhisperKit

// MARK: - Model choice

/// Which open-weight Whisper model runs on the phone. Models come from
/// Argmax's Core ML conversions on Hugging Face (`argmaxinc/whisperkit-coreml`)
/// and are downloaded once; after that transcription needs no network.
enum WhisperModelChoice: String, CaseIterable, Identifiable, Sendable {
    /// Large v3 Turbo where this iPhone can run it, otherwise Small.
    case auto
    case small
    case largeTurbo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Best for this iPhone"
        case .small: "Small (faster)"
        case .largeTurbo: "Large v3 Turbo (most accurate)"
        }
    }

    static let smallVariant = "openai_whisper-small"
    /// Large v3 Turbo (Sept 2024 release), quantized to ~630 MB.
    static let largeTurboVariant = "openai_whisper-large-v3-v20240930_626MB"

    /// The WhisperKit model folder name. English-only and tiny/base models
    /// are never picked: they handle Hindi poorly.
    var variant: String {
        switch self {
        case .small: Self.smallVariant
        case .largeTurbo: Self.largeTurboVariant
        case .auto: Self.recommendedVariant
        }
    }

    /// WhisperKit's device table says which models each chip runs well.
    static let recommendedVariant: String = {
        let supported = WhisperKit.recommendedModels().supported
        return supported.contains(largeTurboVariant) ? largeTurboVariant : smallVariant
    }()
}

// MARK: - Downloads

/// Downloads, prepares and deletes Whisper models. The model lives in
/// Application Support (not backed up) and its folder is remembered per variant.
@MainActor
@Observable
final class WhisperModelStore {
    enum Phase: Equatable {
        case downloading(Double)
        /// First load: Core ML compiles the model for this chip.
        case preparing
        case failed(String)
    }

    /// Variants with work in progress or a failed attempt. A ready model has no entry.
    private(set) var phases: [String: Phase] = [:]
    /// Bumped when models are added or removed so views re-check disk.
    private(set) var version = 0
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// Called after a model becomes ready (e.g. to restart the transcription queue).
    @ObservationIgnored var onReady: (@MainActor () -> Void)?

    nonisolated static var downloadBase: URL {
        let base = URL.applicationSupportDirectory.appending(path: "WhisperModels", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = base
            try? url.setResourceValues(values)
        }
        return base
    }

    private nonisolated static func defaultsKey(_ variant: String) -> String { "whisperModelPath.\(variant)" }

    /// The local model folder, if this variant is downloaded and prepared.
    nonisolated static func folder(for variant: String) -> URL? {
        guard let relative = UserDefaults.standard.string(forKey: defaultsKey(variant)) else { return nil }
        // Stored relative: the app container path changes between installs.
        let url = downloadBase.appending(path: relative, directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func isReady(_ variant: String) -> Bool {
        _ = version
        return Self.folder(for: variant) != nil
    }

    func phase(_ variant: String) -> Phase? { phases[variant] }

    func sizeOnDisk(_ variant: String) -> Int64? {
        _ = version
        guard let folder = Self.folder(for: variant) else { return nil }
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])?.allObjects as? [URL] ?? []
        return files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
    }

    func download(_ variant: String) {
        guard tasks[variant] == nil else { return }
        phases[variant] = .downloading(0)
        tasks[variant] = Task { [weak self] in
            do {
                let base = Self.downloadBase
                let folder = try await WhisperKit.download(variant: variant, downloadBase: base) { [weak self] progress in
                    let fraction = progress.fractionCompleted
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.phases[variant] { self?.phases[variant] = .downloading(fraction) }
                    }
                }
                try Task.checkCancellation()
                self?.phases[variant] = .preparing
                // Loading once fetches the tokenizer and lets Core ML specialize
                // the model now, while the user is watching, not mid-transcription.
                try await WhisperRuntime.shared.prepare(folder: folder)
                let relative = folder.path.replacingOccurrences(of: base.path + "/", with: "")
                UserDefaults.standard.set(relative, forKey: Self.defaultsKey(variant))
                Log.transcription.info("Whisper model ready: \(variant, privacy: .public)")
                self?.finish(variant, phase: nil)
                self?.onReady?()
            } catch is CancellationError {
                self?.finish(variant, phase: nil)
            } catch {
                Log.transcription.error("Whisper model download failed: \(error.localizedDescription, privacy: .public)")
                self?.finish(variant, phase: .failed(error.localizedDescription))
            }
        }
    }

    func cancel(_ variant: String) {
        tasks[variant]?.cancel()
    }

    func delete(_ variant: String) {
        cancel(variant)
        if let folder = Self.folder(for: variant) {
            try? FileManager.default.removeItem(at: folder)
        }
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey(variant))
        phases[variant] = nil
        version += 1
        Task { await WhisperRuntime.shared.unload() }
    }

    private func finish(_ variant: String, phase: Phase?) {
        tasks[variant] = nil
        phases[variant] = phase
        version += 1
    }
}

// MARK: - Runtime

/// Holds the loaded model between chunks. Loading the large model takes a few
/// seconds, so it stays in memory while the queue drains and is released after.
actor WhisperRuntime {
    static let shared = WhisperRuntime()

    private var kit: WhisperKit?
    private var loadedFolder: URL?

    private func load(folder: URL) async throws -> WhisperKit {
        if let kit, loadedFolder == folder { return kit }
        kit = nil
        loadedFolder = nil
        let config = WhisperKitConfig(
            modelFolder: folder.path,
            tokenizerFolder: WhisperModelStore.downloadBase,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        )
        let loaded = try await WhisperKit(config)
        kit = loaded
        loadedFolder = folder
        return loaded
    }

    func prepare(folder: URL) async throws {
        _ = try await load(folder: folder)
        unload()
    }

    func unload() {
        kit = nil
        loadedFolder = nil
    }

    func transcribe(folder: URL, samples: [Float], language: String?, prompt: String) async throws -> [TranscriptionSegment] {
        let kit: WhisperKit
        do {
            kit = try await load(folder: folder)
        } catch {
            throw TranscriptionError.whisperLoadFailed(error.localizedDescription)
        }
        var options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperatureFallbackCount: 3,
            // Always prefill the task token: without it Whisper detects Hindi
            // and then often *translates* to English instead of transcribing.
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            chunkingStrategy: .vad
        )
        if let tokenizer = kit.tokenizer {
            options.promptTokens = tokenizer.encode(text: " " + prompt)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        return results.flatMap(\.segments)
    }
}

// MARK: - Engine

/// OpenAI's Whisper running on the iPhone's Neural Engine via WhisperKit.
/// Handles Hindi-English mixing like the cloud Whisper engine, without an API
/// key and without audio leaving the phone.
struct WhisperOnDeviceEngine: TranscriptionEngine {
    let modelFolder: URL
    let variant: String
    /// ISO code ("hi", "en"), or nil to detect per 30-second window.
    let language: String?

    func transcribe(fileURL: URL) async throws -> [TranscriptLine] {
        // 16 kHz mono floats, as Whisper expects.
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: fileURL.path)
        try Task.checkCancellation()
        let segments = try await WhisperRuntime.shared.transcribe(
            folder: modelFolder,
            samples: samples,
            language: language,
            prompt: CloudTranscriptionEngine.prompt
        )
        let source = "whisper:\(variant)"
        return segments.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            // Likely silence that Whisper filled with invented text.
            if segment.noSpeechProb > 0.6 && segment.avgLogprob < -1 { return nil }
            return TranscriptLine(
                offset: Double(segment.start),
                duration: max(0.1, Double(segment.end - segment.start)),
                text: text,
                confidence: exp(Double(segment.avgLogprob)),
                source: source
            )
        }
    }
}
