import Foundation
import os

/// Writes a growing markdown transcript file that external tools (Claude Code) can monitor.
/// Each utterance is appended as it arrives during live transcription.
final class LiveTranscriptWriter: @unchecked Sendable {
    private let outputDirectory: URL
    private let title: String
    private let log = Logger(subsystem: "com.openoats", category: "LiveTranscriptWriter")

    private var fileHandle: FileHandle?
    private(set) var fileURL: URL
    private let startDate: Date

    init(outputDirectory: URL, title: String, date: Date = .now) {
        self.outputDirectory = outputDirectory
        self.title = title
        self.startDate = date

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        let dateStr = formatter.string(from: date)
        self.fileURL = outputDirectory.appendingPathComponent("\(dateStr)-assemblyai-live.md")
    }

    func start() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let isoFormatter = ISO8601DateFormatter()
        let dateStr = isoFormatter.string(from: startDate)

        let frontmatter = "---\n"
            + "schema: assemblyai-streaming/v1\n"
            + "title: \"\(title)\"\n"
            + "date: \(dateStr)\n"
            + "duration: 0\n"
            + "recorder: \"Klemens Stelk\"\n"
            + "engine: assemblyai/u3-rt-pro\n"
            + "---\n"
            + "# \(title)\n"
            + "\n"
            + "## Transcript\n"
            + "\n"

        try frontmatter.write(to: fileURL, atomically: true, encoding: .utf8)
        fileHandle = try FileHandle(forWritingTo: fileURL)
        fileHandle?.seekToEndOfFile()
    }

    func appendUtterance(speaker: String, text: String, timestamp: TimeInterval) {
        let ts = formatTimestamp(timestamp)
        let line = "[\(ts)] **\(speaker):** \(text)\n\n"

        guard let data = line.data(using: .utf8) else { return }
        fileHandle?.write(data)
        fileHandle?.synchronizeFile()  // Flush to disk immediately for live monitoring
    }

    func finalize(duration: TimeInterval, participants: [String]) throws {
        fileHandle?.closeFile()
        fileHandle = nil

        var content = try String(contentsOf: fileURL, encoding: .utf8)
        let durationMinutes = Int(duration) / 60
        content = content.replacingOccurrences(of: "duration: 0", with: "duration: \(durationMinutes)")

        if !participants.isEmpty {
            let participantYAML = participants.map { "  - \($0)" }.joined(separator: "\n")
            content = content.replacingOccurrences(
                of: "engine: assemblyai/u3-rt-pro",
                with: "participants:\n\(participantYAML)\nengine: assemblyai/u3-rt-pro"
            )
        }

        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        log.info("Live transcript finalized: \(self.fileURL.lastPathComponent)")
    }

    private func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
}
