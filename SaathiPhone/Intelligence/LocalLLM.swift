import Foundation
import MLX
import MLXGuidedGeneration
import MLXLLM
import MLXLMCommon
import Observation
import os
import Tokenizers

// All MLX code lives in this file. MLXLMCommon declares its own `JSONValue`,
// `ModelContainer` and `Tokenizer`, which clash with the app's and SwiftData's,
// so nothing else imports it.

// MARK: - Model choice

/// Which open-weight language model writes summaries and answers questions on
/// the phone. Qwen 3.5 handles Hindi, English and Hinglish, and its hybrid
/// attention keeps memory low on long transcripts. Weights are MLX 4-bit
/// conversions from Hugging Face (`mlx-community`), downloaded once.
enum LocalModelChoice: String, CaseIterable, Identifiable, Sendable {
    /// 4B on iPhones with 8 GB of memory or more, otherwise 2B.
    case auto
    case small
    case large

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Best for this iPhone"
        case .small: "Qwen 3.5 2B (faster)"
        case .large: "Qwen 3.5 4B (better)"
        }
    }

    static let smallRepo = "mlx-community/Qwen3.5-2B-4bit"
    static let largeRepo = "mlx-community/Qwen3.5-4B-4bit"

    var repo: String {
        switch self {
        case .small: Self.smallRepo
        case .large: Self.largeRepo
        case .auto: Self.recommendedRepo
        }
    }

    /// The 4B model needs about 3 GB while running; leave headroom for the system.
    static let recommendedRepo: String = {
        ProcessInfo.processInfo.physicalMemory >= 7_500_000_000 ? largeRepo : smallRepo
    }()

    /// Short name stored with each summary.
    static func displayName(repo: String) -> String {
        repo == largeRepo ? "Qwen 3.5 4B (on device)" : "Qwen 3.5 2B (on device)"
    }
}

// MARK: - Downloads

/// Downloads, checks and deletes on-device language models. A model lives in
/// Application Support (not backed up) and counts as ready once its folder
/// exists: files land in a `.partial` folder that is renamed only after the
/// model has loaded once.
@MainActor
@Observable
final class LocalModelStore {
    enum Phase: Equatable {
        case downloading(Double)
        /// First load, to check the download.
        case preparing
        case failed(String)
    }

    private(set) var phases: [String: Phase] = [:]
    /// Bumped when models are added or removed so views re-check disk.
    private(set) var version = 0
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    nonisolated static var base: URL {
        let base = URL.applicationSupportDirectory.appending(path: "LanguageModels", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: base.path) {
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = base
            try? url.setResourceValues(values)
        }
        return base
    }

    private nonisolated static func folderName(_ repo: String) -> String {
        repo.replacingOccurrences(of: "/", with: "--")
    }

    /// The local model folder, if this model is downloaded and checked.
    nonisolated static func folder(for repo: String) -> URL? {
        let url = base.appending(path: folderName(repo), directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func isReady(_ repo: String) -> Bool {
        _ = version
        return Self.folder(for: repo) != nil
    }

    func phase(_ repo: String) -> Phase? { phases[repo] }

    func sizeOnDisk(_ repo: String) -> Int64? {
        _ = version
        guard let folder = Self.folder(for: repo) else { return nil }
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])?.allObjects as? [URL] ?? []
        return files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
    }

    func download(_ repo: String) {
        guard tasks[repo] == nil else { return }
        phases[repo] = .downloading(0)
        tasks[repo] = Task { [weak self] in
            let final = Self.base.appending(path: Self.folderName(repo), directoryHint: .isDirectory)
            let partial = Self.base.appending(path: Self.folderName(repo) + ".partial", directoryHint: .isDirectory)
            do {
                try await HubDownload.snapshot(repo: repo, into: partial) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.phases[repo] { self?.phases[repo] = .downloading(fraction) }
                    }
                }
                try Task.checkCancellation()
                self?.phases[repo] = .preparing
                try await LocalLLMRuntime.shared.prepare(folder: partial)
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: partial, to: final)
                Log.digest.info("Language model ready: \(repo, privacy: .public)")
                self?.finish(repo, phase: nil)
            } catch is CancellationError {
                self?.finish(repo, phase: nil)
            } catch {
                Log.digest.error("Language model download failed: \(error.localizedDescription, privacy: .public)")
                self?.finish(repo, phase: .failed(error.localizedDescription))
            }
        }
    }

    func cancel(_ repo: String) {
        tasks[repo]?.cancel()
    }

    func delete(_ repo: String) {
        cancel(repo)
        let name = Self.folderName(repo)
        for suffix in ["", ".partial"] {
            try? FileManager.default.removeItem(at: Self.base.appending(path: name + suffix, directoryHint: .isDirectory))
        }
        phases[repo] = nil
        version += 1
        Task { await LocalLLMRuntime.shared.unload() }
    }

    private func finish(_ repo: String, phase: Phase?) {
        tasks[repo] = nil
        phases[repo] = phase
        version += 1
    }
}

/// Fetches a Hugging Face model repository file by file. Files already in the
/// target folder with the right size are kept, so an interrupted download
/// resumes from the last whole file.
enum HubDownload {
    private struct Entry: Decodable {
        var type: String
        var path: String
        var size: Int64?
    }

    enum DownloadError: LocalizedError {
        case listing(Int)
        case file(String, Int)

        var errorDescription: String? {
            switch self {
            case .listing(let code): "Couldn't list the model's files (HTTP \(code)). Check your connection and try again."
            case .file(let name, let code): "Downloading \(name) failed (HTTP \(code)). Try again."
            }
        }
    }

    /// Weights, configuration, tokenizer and chat template.
    private static func wanted(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard !name.hasPrefix(".") else { return false }
        return [".safetensors", ".json", ".jinja", ".txt", ".model"].contains { name.hasSuffix($0) }
    }

    static func snapshot(repo: String, into folder: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let listURL = URL(string: "https://huggingface.co/api/models/\(repo)/tree/main?recursive=true")!
        let (data, response) = try await URLSession.shared.data(from: listURL)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw DownloadError.listing(status) }
        let files = try JSONDecoder().decode([Entry].self, from: data).filter { $0.type == "file" && wanted($0.path) }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let total = max(1, files.reduce(Int64(0)) { $0 + ($1.size ?? 0) })
        var done: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            let destination = folder.appending(path: file.path)
            let existing = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            if let size = file.size, existing == size {
                done += size
                progress(Double(done) / Double(total))
                continue
            }
            let start = done
            let fileURL = URL(string: "https://huggingface.co/\(repo)/resolve/main/\(file.path)")!
            let temp = try await downloadFile(fileURL) { written in
                progress(Double(start + written) / Double(total))
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temp, to: destination)
            done += file.size ?? 0
            progress(Double(done) / Double(total))
        }
    }

    /// One file to a temporary location, reporting bytes written. Cancelling
    /// the calling task cancels the transfer.
    private static func downloadFile(_ url: URL, written: @escaping @Sendable (Int64) -> Void) async throws -> URL {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let task = URLSession.shared.downloadTask(with: url) { location, response, error in
                    if let error {
                        continuation.resume(throwing: (error as? URLError)?.code == .cancelled ? CancellationError() : error)
                        return
                    }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard let location, status == 200 else {
                        continuation.resume(throwing: DownloadError.file(url.lastPathComponent, status))
                        return
                    }
                    // The system deletes `location` when this handler returns.
                    let kept = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    do {
                        try FileManager.default.moveItem(at: location, to: kept)
                        continuation.resume(returning: kept)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.observation = task.progress.observe(\.completedUnitCount) { progress, _ in
                    written(progress.completedUnitCount)
                }
                box.task = task
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private final class TaskBox: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var observation: NSKeyValueObservation?
    }
}

// MARK: - Runtime

/// Holds the loaded model. Loading takes a few seconds and about 1.5–3 GB of
/// memory, so it stays loaded while summaries run or a chat is open and is
/// released afterwards (and whenever the app goes to the background).
actor LocalLLMRuntime {
    static let shared = LocalLLMRuntime()

    private var container: MLXLMCommon.ModelContainer?
    private var loadedFolder: URL?
    private var chat: ChatSession?
    /// Plain question/answer turns, to rebuild the chat after the model was released.
    private var chatHistory: [Chat.Message] = []

    private func load(folder: URL) async throws -> MLXLMCommon.ModelContainer {
        if let container, loadedFolder == folder { return container }
        unload()
        // Keep MLX's buffer cache small: memory is the constraint on a phone.
        Memory.cacheLimit = 64 * 1024 * 1024
        let loaded = try await LLMModelFactory.shared.loadContainer(from: folder, using: TransformersTokenizerLoader())
        container = loaded
        loadedFolder = folder
        Log.digest.info("Language model loaded from \(folder.lastPathComponent, privacy: .public)")
        return loaded
    }

    /// Loads once to check the download, then releases the memory.
    func prepare(folder: URL) async throws {
        let container = try await load(folder: folder)
        _ = try await container.perform { context in
            try context.tokenizer.applyChatTemplate(
                messages: [["role": "user", "content": "Hi"]], tools: nil, additionalContext: nil)
        }
        unload()
    }

    func unload() {
        container = nil
        loadedFolder = nil
        chat = nil
        Memory.clearCache()
    }

    /// Releases the model unless a chat is using it.
    func unloadIfIdle() {
        if chat == nil { unload() }
    }

    // MARK: Structured output

    /// Generates JSON that is guaranteed to match `schema` (grammar-constrained decoding).
    func generateJSON(folder: URL, system: String, prompt: String, schema: String, maxTokens: Int) async throws -> String {
        let container = try await load(folder: folder)
        return try await container.perform { context in
            let tokenizer = context.tokenizer
            let vocab = TokenizerVocabExtractor.extractForGrammar(from: tokenizer)
            let grammarTokenizer = try GrammarTokenizer(
                vocab: vocab.vocab,
                vocabType: vocab.vocabType,
                eosTokenId: Int32(tokenizer.eosTokenId ?? 0)
            )
            let constraint = try GrammarConstraint(
                tokenizer: grammarTokenizer,
                jsonSchema: schema,
                fastForward: true,
                hostTokenizer: tokenizer
            )
            let input = try await context.processor.prepare(input: UserInput(
                chat: [.system(system), .user(prompt)],
                additionalContext: ["enable_thinking": false]
            ))
            let parameters = GenerateParameters(temperature: 0.3, topP: 0.9, repetitionPenalty: 1.05)
            var output = ""
            try GuidedGenerationLoop.run(
                input: input,
                context: context,
                constraint: constraint,
                maxTokens: maxTokens,
                vocabSize: grammarTokenizer.vocabSize,
                logitProcessor: parameters.processor(),
                logitSampler: parameters.sampler()
            ) { delta in
                output += delta
                return !Task.isCancelled
            }
            try Task.checkCancellation()
            return output
        }
    }

    // MARK: Chat

    /// Answers one question in the ongoing chat, calling tools as the model asks.
    /// - Parameters:
    ///   - tools: OpenAI-style function definitions as JSON.
    ///   - dispatch: runs a tool by name with its JSON arguments and returns the result text.
    ///   - onText: receives the answer as it streams.
    func ask(
        folder: URL,
        instructions: String,
        question: String,
        toolsJSON: Data,
        dispatch: @escaping @Sendable (_ name: String, _ argumentsJSON: String) async throws -> String,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws {
        let container = try await load(folder: folder)
        let session: ChatSession
        if let chat {
            session = chat
        } else {
            let tools = (try? JSONSerialization.jsonObject(with: toolsJSON)).flatMap { $0 as? [Any] }?.compactMap { Self.sendable($0) as? [String: any Sendable] }
            session = ChatSession(
                container,
                instructions: instructions,
                history: chatHistory,
                generateParameters: GenerateParameters(maxTokens: 2048, temperature: 0.6, topP: 0.95),
                additionalContext: ["enable_thinking": false],
                tools: tools,
                toolDispatch: { call in
                    let arguments = (try? JSONEncoder().encode(call.function.arguments)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    return try await dispatch(call.function.name, arguments)
                }
            )
            chat = session
        }
        var answer = ""
        for try await chunk in session.streamResponse(to: question) {
            answer += chunk
            await onText(chunk)
        }
        chatHistory.append(.user(question))
        chatHistory.append(.assistant(answer))
    }

    /// Forgets the conversation and releases the model.
    func endChat() {
        chatHistory = []
        unload()
    }

    /// JSONSerialization output as the `Sendable` values chat templates take.
    private static func sendable(_ value: Any) -> (any Sendable)? {
        switch value {
        case let dict as [String: Any]:
            return dict.compactMapValues { sendable($0) } as [String: any Sendable]
        case let array as [Any]:
            return array.compactMap { sendable($0) } as [any Sendable]
        case let string as String:
            return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            return number.doubleValue.rounded() == number.doubleValue ? number.intValue : number.doubleValue
        default:
            return nil
        }
    }
}

// MARK: - Tokenizer

/// Loads swift-transformers tokenizers and adapts them to MLX's protocol.
private struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
