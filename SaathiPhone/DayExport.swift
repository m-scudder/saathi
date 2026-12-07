import CoreTransferable
import Foundation
import os
import RecorderCore
import UniformTypeIdentifiers

/// A day's chunks + telemetry, zipped on demand when the share sheet asks.
///
/// Zip layout:
/// ```
/// saathi-YYYY-MM-DD/
///   chunks/<chunkId>.m4a      (non-silent chunks)
///   chunks.json               (metadata for every chunk incl. silent)
///   sessions.json
///   telemetry.json            (that day's telemetry lines)
///   summary.json
/// ```
struct DayExport: Transferable, Sendable {
    struct SessionRecord: Codable, Sendable {
        var sessionId: UUID
        var startedAt: Date
        var endedAt: Date?
        var stopReason: String?
    }

    struct Summary: Codable, Sendable {
        var day: String
        var totalRecordedSec: Double
        var keptSec: Double
        var silentChunks: Int
        var gapCount: Int
        var gapTotalSec: Double
        var drainRecordingPctPerHour: Double?
        var drainIdlePctPerHour: Double?
    }

    let dayKey: String
    let chunkFiles: [URL]
    let chunksJSON: Data
    let sessionsJSON: Data
    let telemetryJSON: Data
    let summaryJSON: Data

    /// Snapshot of SwiftData values (must be taken on the main actor).
    @MainActor
    static func make(summary: DaySummary) -> DayExport {
        let encoder = WireCoding.encoder
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sessions = summary.sessions.map {
            SessionRecord(sessionId: $0.sessionId, startedAt: $0.startedAt, endedAt: $0.endedAt, stopReason: $0.stopReason)
        }
        let info = Summary(
            day: summary.dayKey,
            totalRecordedSec: summary.totalRecorded,
            keptSec: summary.keptDuration,
            silentChunks: summary.silentCount,
            gapCount: summary.gaps.count,
            gapTotalSec: summary.gapTotal,
            drainRecordingPctPerHour: summary.drain.recordingPercentPerHour,
            drainIdlePctPerHour: summary.drain.idlePercentPerHour
        )
        return DayExport(
            dayKey: summary.dayKey,
            chunkFiles: summary.chunks.compactMap(\.fileURL),
            chunksJSON: (try? encoder.encode(summary.chunks.map(\.metadata))) ?? Data(),
            sessionsJSON: (try? encoder.encode(sessions)) ?? Data(),
            telemetryJSON: (try? encoder.encode(summary.samples.map(\.entry))) ?? Data(),
            summaryJSON: (try? encoder.encode(info)) ?? Data()
        )
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .zip) { export in
            SentTransferredFile(try export.makeZip())
        }
    }

    enum ExportError: Error {
        case zipFailed(String)
    }

    /// Builds a staging folder and lets NSFileCoordinator zip it (the
    /// `.forUploading` option produces a zip of a directory — no third-party zip code).
    func makeZip() throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString)", isDirectory: true)
        let folder = work.appendingPathComponent("saathi-\(dayKey)", isDirectory: true)
        let chunksDir = folder.appendingPathComponent("chunks", isDirectory: true)
        try fm.createDirectory(at: chunksDir, withIntermediateDirectories: true)

        for file in chunkFiles where fm.fileExists(atPath: file.path) {
            try fm.copyItem(at: file, to: chunksDir.appendingPathComponent(file.lastPathComponent))
        }
        try chunksJSON.write(to: folder.appendingPathComponent("chunks.json"))
        try sessionsJSON.write(to: folder.appendingPathComponent("sessions.json"))
        try telemetryJSON.write(to: folder.appendingPathComponent("telemetry.json"))
        try summaryJSON.write(to: folder.appendingPathComponent("summary.json"))

        let output = work.appendingPathComponent("saathi-\(dayKey).zip")
        var coordinatorError: NSError?
        var copyError: (any Error)?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordinatorError) { zipURL in
            do {
                try fm.copyItem(at: zipURL, to: output)
            } catch {
                copyError = error
            }
        }
        var failure: (any Error)? = copyError
        if let coordinatorError { failure = coordinatorError }
        if let error = failure {
            Log.export.error("Zip failed: \(error.localizedDescription, privacy: .public)")
            throw ExportError.zipFailed(error.localizedDescription)
        }
        try? fm.removeItem(at: folder)
        Log.export.info("Exported \(output.lastPathComponent, privacy: .public) with \(chunkFiles.count) chunk files")
        return output
    }
}
