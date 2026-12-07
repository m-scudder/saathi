import os

/// One subsystem, one category per component. Filter in Console.app with
/// `subsystem:app.saathi.watch`.
enum Log {
    static let subsystem = "app.saathi.watch"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let recorder = Logger(subsystem: subsystem, category: "recorder")
    static let writer = Logger(subsystem: subsystem, category: "chunk-writer")
    static let transfer = Logger(subsystem: subsystem, category: "transfer")
    static let telemetry = Logger(subsystem: subsystem, category: "telemetry")
    static let alerts = Logger(subsystem: subsystem, category: "alerts")
}
