import os

/// Filter in Console.app with `subsystem:app.saathi.phone`.
enum Log {
    static let subsystem = "app.saathi.phone"
    static let app = Logger(subsystem: subsystem, category: "app")
    static let receiver = Logger(subsystem: subsystem, category: "receiver")
    static let store = Logger(subsystem: subsystem, category: "store")
    static let playback = Logger(subsystem: subsystem, category: "playback")
    static let export = Logger(subsystem: subsystem, category: "export")
    static let transcription = Logger(subsystem: subsystem, category: "transcription")
    static let claude = Logger(subsystem: subsystem, category: "claude")
    static let digest = Logger(subsystem: subsystem, category: "digest")
    static let ask = Logger(subsystem: subsystem, category: "ask")
    static let background = Logger(subsystem: subsystem, category: "background")
}
