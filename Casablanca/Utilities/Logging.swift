import Foundation
import OSLog

/// Centralized loggers, one per functional area, all under the app subsystem.
/// Mirrors the pattern already used by the Updates subsystem
/// (`UpdateService`'s `Logger(subsystem: "app.casablanca", category: "update")`).
enum Log {
    private static let subsystem = "app.casablanca"

    static let recording = Logger(subsystem: subsystem, category: "recording")
    static let transcription = Logger(subsystem: subsystem, category: "transcription")
    static let summarization = Logger(subsystem: subsystem, category: "summarization")
    static let export = Logger(subsystem: subsystem, category: "export")
    static let persistence = Logger(subsystem: subsystem, category: "persistence")
    static let calendar = Logger(subsystem: subsystem, category: "calendar")
    static let search = Logger(subsystem: subsystem, category: "search")
}

/// Milliseconds from `start` to `end`, rounded to the nearest whole one, for
/// timing log lines (`… took 812 ms`). Take `start` with `ContinuousClock.now`,
/// as the transcription timings do.
func elapsedMilliseconds(
    since start: ContinuousClock.Instant,
    until end: ContinuousClock.Instant = .now
) -> Int {
    Int(((end - start) / .milliseconds(1)).rounded())
}

/// Runs `body`, logging any thrown error at `.warning` instead of propagating it.
/// Use for best-effort cleanup (removing temp files, closing file handles,
/// deleting stale sessions) where a failure must not abort the surrounding
/// operation but should still leave a trace in the log.
func bestEffort(_ label: StaticString, _ log: Logger, _ body: () throws -> Void) {
    do {
        try body()
    } catch {
        log.warning("\(String(describing: label), privacy: .public) failed: \(error.localizedDescription)")
    }
}
