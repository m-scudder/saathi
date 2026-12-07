import Foundation
import os
import RecorderCore
import WatchKit

/// Battery helper. `WKInterfaceDevice` is main-actor bound.
@MainActor
enum Battery {
    static func enableMonitoring() {
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
    }

    /// 0...1, or -1 when the level is unknown.
    static var level: Double {
        let device = WKInterfaceDevice.current()
        guard device.isBatteryMonitoringEnabled, device.batteryState != .unknown else { return -1 }
        return Double(device.batteryLevel)
    }

    static var isCharging: Bool {
        let state = WKInterfaceDevice.current().batteryState
        return state == .charging || state == .full
    }
}

/// Appends one JSON line every `telemetryInterval` while the app is running,
/// plus one on every state transition (launch, foreground, start, stop) so
/// the phone can attribute the time between lines to recording or idle.
///
/// When the app is not recording, watchOS suspends it and the timer does not
/// fire; the idle drain is then measured between the "stop" line and the next
/// "launch"/"active"/"start" line.
@MainActor
final class TelemetryLogger {
    struct Snapshot {
        var isRecording: Bool
        var pendingTransfers: Int
    }

    /// Set by the app model; read on every append.
    var snapshotProvider: (@MainActor () -> Snapshot)?

    private var timer: Timer?

    func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: RecorderConstants.telemetryInterval, repeats: true) { [weak self] _ in
            // Scheduled on the main run loop, so we are on the main thread.
            MainActor.assumeIsolated { self?.append(trigger: "timer") }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Log.telemetry.info("Telemetry timer started (\(RecorderConstants.telemetryInterval)s)")
    }

    func append(trigger: String) {
        let snapshot = snapshotProvider?() ?? Snapshot(isRecording: false, pendingTransfers: 0)
        let entry = TelemetryEntry(
            timestamp: Date(),
            batteryLevel: Battery.level,
            isRecording: snapshot.isRecording,
            pendingTransfers: snapshot.pendingTransfers,
            trigger: trigger
        )
        do {
            let line = try WireCoding.jsonLine(entry)
            let url = WatchStorage.currentTelemetryLog
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: url, options: .atomic)
            }
            Log.telemetry.info("Telemetry [\(trigger, privacy: .public)] battery=\(entry.batteryLevel) recording=\(entry.isRecording) pending=\(entry.pendingTransfers)")
        } catch {
            Log.telemetry.error("Telemetry append failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Moves the current log into the outbox and returns it for transfer.
    /// New lines go to a fresh file. Returns nil if there is nothing to send.
    func rollForTransfer() -> URL? {
        let current = WatchStorage.currentTelemetryLog
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: current.path),
              (attrs[.size] as? NSNumber)?.intValue ?? 0 > 0
        else { return nil }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let destination = WatchStorage.telemetryOutbox.appendingPathComponent("telemetry-\(stamp).jsonl")
        do {
            try FileManager.default.moveItem(at: current, to: destination)
            Log.telemetry.info("Rolled telemetry log for transfer: \(destination.lastPathComponent, privacy: .public)")
            return destination
        } catch {
            Log.telemetry.error("Rolling telemetry failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
