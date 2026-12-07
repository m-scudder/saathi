import Foundation

enum PhoneStorage {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Documents/chunks/YYYY-MM-DD/
    static func chunkDirectory(dayKey: String) -> URL {
        documents.appendingPathComponent("chunks", isDirectory: true).appendingPathComponent(dayKey, isDirectory: true)
    }

    /// Raw telemetry logs exactly as received, for debugging.
    static var telemetryDirectory: URL {
        documents.appendingPathComponent("telemetry", isDirectory: true)
    }

    static func relativeToDocuments(_ url: URL) -> String {
        let base = documents.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base) else { return path }
        return String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
