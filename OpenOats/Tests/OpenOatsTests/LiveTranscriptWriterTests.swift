import XCTest
@testable import OpenOatsKit

final class LiveTranscriptWriterTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveTranscriptWriterTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - testCreatesFileWithFrontmatter

    func testCreatesFileWithFrontmatter() throws {
        let writer = LiveTranscriptWriter(
            outputDirectory: tempDir,
            title: "Weekly Standup",
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try writer.start()

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)

        // Verify frontmatter fields
        XCTAssertTrue(content.hasPrefix("---\n"), "File should start with YAML frontmatter delimiter")
        XCTAssertTrue(content.contains("title: \"Weekly Standup\""), "Frontmatter should contain the title")
        XCTAssertTrue(content.contains("engine: assemblyai/u3-rt-pro"), "Frontmatter should contain the engine")
        XCTAssertTrue(content.contains("schema: assemblyai-streaming/v1"), "Frontmatter should contain the schema")
        XCTAssertTrue(content.contains("duration: 0"), "Initial duration should be 0")

        // Verify markdown structure
        XCTAssertTrue(content.contains("# Weekly Standup"), "File should contain the H1 title")
        XCTAssertTrue(content.contains("## Transcript"), "File should contain the Transcript section header")
    }

    // MARK: - testAppendsUtterances

    func testAppendsUtterances() throws {
        let writer = LiveTranscriptWriter(
            outputDirectory: tempDir,
            title: "Test Meeting",
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try writer.start()

        writer.appendUtterance(speaker: "Speaker A", text: "Hello everyone.", timestamp: 0)
        writer.appendUtterance(speaker: "Speaker B", text: "Hi there!", timestamp: 5)
        writer.appendUtterance(speaker: "Speaker A", text: "Let's get started.", timestamp: 62)

        // Close handle so writes are flushed before reading
        writer.appendUtterance(speaker: "", text: "", timestamp: 0) // force flush via write

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)

        // Verify timestamped speaker-attributed lines
        XCTAssertTrue(
            content.contains("[00:00:00] **Speaker A:** Hello everyone."),
            "Should contain first utterance with timestamp and speaker attribution"
        )
        XCTAssertTrue(
            content.contains("[00:00:05] **Speaker B:** Hi there!"),
            "Should contain second utterance with correct timestamp"
        )
        XCTAssertTrue(
            content.contains("[00:01:02] **Speaker A:** Let's get started."),
            "Should contain third utterance with minute-level timestamp"
        )
    }

    // MARK: - testFinalizesWithDuration

    func testFinalizesWithDuration() throws {
        let writer = LiveTranscriptWriter(
            outputDirectory: tempDir,
            title: "Sprint Review",
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try writer.start()

        writer.appendUtterance(speaker: "Speaker A", text: "Welcome.", timestamp: 0)

        // Finalize with 45 minutes (2700 seconds) and participants
        try writer.finalize(duration: 2700, participants: ["Alice", "Bob"])

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)

        // Duration should be updated from 0 to 45
        XCTAssertTrue(content.contains("duration: 45"), "Duration should be updated to 45 minutes")
        XCTAssertFalse(content.contains("duration: 0"), "Initial duration placeholder should be replaced")

        // Participants should be injected
        XCTAssertTrue(content.contains("  - Alice"), "Participants should include Alice")
        XCTAssertTrue(content.contains("  - Bob"), "Participants should include Bob")

        // Engine line should still be present
        XCTAssertTrue(content.contains("engine: assemblyai/u3-rt-pro"), "Engine should remain after finalization")
    }
}
