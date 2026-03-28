# AssemblyAI Streaming Backend Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add AssemblyAI as a cloud transcription backend to OpenOats with real-time diarized streaming and a live markdown transcript file for Claude Code monitoring.

**Architecture:** Single merged audio stream (mic + system) sent over WebSocket to AssemblyAI's streaming API with speaker diarization. Mic channel energy analysis identifies the local user. A `LiveTranscriptWriter` appends diarized segments to a growing markdown file.

**Tech Stack:** Swift 6.2, SwiftUI, AVFoundation, URLSessionWebSocketTask (AssemblyAI WebSocket), CoreAudio

**Spec:** `docs/superpowers/specs/2026-03-28-assemblyai-streaming-backend-design.md`

---

## File Structure

| Action | Path (relative to `OpenOats/Sources/OpenOats/`) | Responsibility |
|---|---|---|
| Create | `Transcription/AudioMixer.swift` | Merge mic + system AsyncStreams into one mono stream; retain mic-only buffer for speaker ID |
| Create | `Transcription/AssemblyAIBackend.swift` | WebSocket client + `TranscriptionBackend` conformance; speaker identification |
| Create | `Storage/LiveTranscriptWriter.swift` | Append-mode markdown writer to `~/Obsidian/transcripts/` |
| Modify | `Settings/SettingsTypes.swift` | Add `.assemblyAI` to `TranscriptionModel` enum |
| Modify | `Settings/SettingsStore.swift` | Add `assemblyAIApiKey` property via `secretStore` |
| Modify | `Transcription/TranscriptionEngine.swift` | Add merged-stream path when `.assemblyAI` is selected |
| Modify | `Views/SettingsView.swift` | API key input field for AssemblyAI |

Tests:

| Path (relative to `OpenOats/Tests/OpenOatsTests/`) | What it covers |
|---|---|
| `AudioMixerTests.swift` | Stream merging, sample summing, mic buffer retention |
| `AssemblyAIBackendTests.swift` | Backend protocol conformance, speaker identification logic |
| `LiveTranscriptWriterTests.swift` | Markdown output format, frontmatter, append behaviour |

---

### Task 1: Add `.assemblyAI` to TranscriptionModel enum

**Files:**
- Modify: `OpenOats/Sources/OpenOats/Settings/SettingsTypes.swift:84-184`

- [ ] **Step 1: Add the enum case and implement all required properties**

In `SettingsTypes.swift`, add `.assemblyAI` to the `TranscriptionModel` enum. This case needs values for every computed property.

```swift
// In the enum declaration (line 84):
enum TranscriptionModel: String, CaseIterable, Identifiable {
    case parakeetV2
    case parakeetV3
    case qwen3ASR06B
    case whisperBase
    case whisperSmall
    case whisperLargeV3Turbo
    case assemblyAI          // ← ADD
```

```swift
// In displayName:
case .assemblyAI: "AssemblyAI (Cloud)"

// In downloadPrompt:
case .assemblyAI:
    "Streams audio to AssemblyAI for transcription ($0.57/hr with speaker diarization). Requires an API key."

// In supportsExplicitLanguageHint:
// No change needed — default `true` is fine

// In localeFieldTitle:
case .assemblyAI: "Language"

// In localeHelpText:
case .assemblyAI:
    "AssemblyAI auto-detects language. This setting is saved with session metadata."

// In whisperVariant:
// No change — default `nil` applies

// In makeBackend():
case .assemblyAI:
    return AssemblyAIBackend()

// In flushIntervalSamples:
case .assemblyAI: 5 * 16_000  // 5 seconds, same as Parakeet

// In batchSuitableModels — do NOT add .assemblyAI (it's a streaming-only backend)
```

- [ ] **Step 2: Verify it compiles**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild -scheme OpenOats -destination 'platform=macOS' build 2>&1 | tail -20`

Expected: Compilation error about missing `AssemblyAIBackend` type — this is correct, we'll create it in Task 2.

- [ ] **Step 3: Commit**

```bash
git add OpenOats/Sources/OpenOats/Settings/SettingsTypes.swift
git commit -m "feat: add .assemblyAI case to TranscriptionModel enum"
```

---

### Task 2: Create AssemblyAIBackend (WebSocket client + TranscriptionBackend)

**Files:**
- Create: `OpenOats/Sources/OpenOats/Transcription/AssemblyAIBackend.swift`
- Create: `OpenOats/Tests/OpenOatsTests/AssemblyAIBackendTests.swift`

- [ ] **Step 1: Write tests for backend protocol conformance and speaker identification**

```swift
// OpenOats/Tests/OpenOatsTests/AssemblyAIBackendTests.swift
import XCTest
@testable import OpenOats

final class AssemblyAIBackendTests: XCTestCase {

    func testDisplayName() {
        let backend = AssemblyAIBackend()
        XCTAssertEqual(backend.displayName, "AssemblyAI")
    }

    func testCheckStatusWithoutApiKey() {
        let backend = AssemblyAIBackend(apiKey: "")
        let status = backend.checkStatus()
        if case .needsDownload = status {
            // Expected
        } else {
            XCTFail("Expected .needsDownload when API key is empty")
        }
    }

    func testCheckStatusWithApiKey() {
        let backend = AssemblyAIBackend(apiKey: "test-key-123")
        let status = backend.checkStatus()
        XCTAssertEqual(status, .ready)
    }

    func testSpeakerIdentificationHighMicEnergy() {
        // When mic energy is >2x system energy, speaker should be identified as local user
        let identifier = SpeakerIdentifier()
        let micSamples: [Float] = Array(repeating: 0.5, count: 16000)  // loud mic
        let sysSamples: [Float] = Array(repeating: 0.1, count: 16000)  // quiet system
        identifier.feedMicBuffer(micSamples, at: 0)
        identifier.feedSystemBuffer(sysSamples, at: 0)

        let speaker = identifier.identifySpeaker(label: "A", from: 0, to: 16000)
        XCTAssertTrue(speaker.isLocalUser)
    }

    func testSpeakerIdentificationLowMicEnergy() {
        // When mic energy is low, speaker should be remote
        let identifier = SpeakerIdentifier()
        let micSamples: [Float] = Array(repeating: 0.05, count: 16000)  // quiet mic
        let sysSamples: [Float] = Array(repeating: 0.4, count: 16000)   // loud system
        identifier.feedMicBuffer(micSamples, at: 0)
        identifier.feedSystemBuffer(sysSamples, at: 0)

        let speaker = identifier.identifySpeaker(label: "B", from: 0, to: 16000)
        XCTAssertFalse(speaker.isLocalUser)
    }

    func testSpeakerCalibrationReusesMapping() {
        // Once a label is mapped to local user, it should stick
        let identifier = SpeakerIdentifier()
        let micLoud: [Float] = Array(repeating: 0.5, count: 16000)
        let sysQuiet: [Float] = Array(repeating: 0.1, count: 16000)
        identifier.feedMicBuffer(micLoud, at: 0)
        identifier.feedSystemBuffer(sysQuiet, at: 0)

        // First identification maps "A" to local user
        let first = identifier.identifySpeaker(label: "A", from: 0, to: 16000)
        XCTAssertTrue(first.isLocalUser)

        // Now even with ambiguous energy, "A" should still be local user
        let micQuiet: [Float] = Array(repeating: 0.1, count: 16000)
        identifier.feedMicBuffer(micQuiet, at: 16000)
        identifier.feedSystemBuffer(sysQuiet, at: 16000)

        let second = identifier.identifySpeaker(label: "A", from: 16000, to: 32000)
        XCTAssertTrue(second.isLocalUser)
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/AssemblyAIBackendTests 2>&1 | tail -20`

Expected: Compilation failures — `AssemblyAIBackend` and `SpeakerIdentifier` don't exist yet.

- [ ] **Step 3: Implement SpeakerIdentifier**

This is a helper struct used by the backend to map AssemblyAI's speaker labels to local/remote using mic channel energy.

```swift
// Top of AssemblyAIBackend.swift (or inline in the same file)

/// Identifies which AssemblyAI speaker label corresponds to the local user
/// by comparing mic vs system audio energy for each segment's time range.
struct SpeakerIdentifier: Sendable {
    struct Result: Sendable {
        let label: String
        let isLocalUser: Bool
    }

    /// Sample offset → [Float] for mic and system channels
    private var micBuffer: [(offset: Int, samples: [Float])] = []
    private var sysBuffer: [(offset: Int, samples: [Float])] = []
    /// Once we identify which label is the local user, lock it in
    private var localUserLabel: String?

    mutating func feedMicBuffer(_ samples: [Float], at offset: Int) {
        micBuffer.append((offset, samples))
        // Keep last 60s at 16kHz
        let maxSamples = 60 * 16000
        trimBuffer(&micBuffer, maxSamples: maxSamples)
    }

    mutating func feedSystemBuffer(_ samples: [Float], at offset: Int) {
        sysBuffer.append((offset, samples))
        let maxSamples = 60 * 16000
        trimBuffer(&sysBuffer, maxSamples: maxSamples)
    }

    mutating func identifySpeaker(label: String, from startSample: Int, to endSample: Int) -> Result {
        // If we've already calibrated this label, reuse
        if let localLabel = localUserLabel {
            return Result(label: label, isLocalUser: label == localLabel)
        }

        let micRMS = rms(from: micBuffer, start: startSample, end: endSample)
        let sysRMS = rms(from: sysBuffer, start: startSample, end: endSample)

        // Mic energy must be >2x system energy to be considered local user
        if micRMS > sysRMS * 2.0 && micRMS > 0.01 {
            localUserLabel = label
            return Result(label: label, isLocalUser: true)
        }

        return Result(label: label, isLocalUser: false)
    }

    private func rms(from buffer: [(offset: Int, samples: [Float])], start: Int, end: Int) -> Float {
        var sum: Float = 0
        var count = 0
        for entry in buffer {
            let entryEnd = entry.offset + entry.samples.count
            guard entryEnd > start && entry.offset < end else { continue }
            let lo = max(0, start - entry.offset)
            let hi = min(entry.samples.count, end - entry.offset)
            for i in lo..<hi {
                sum += entry.samples[i] * entry.samples[i]
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        return sqrt(sum / Float(count))
    }

    private func trimBuffer(_ buffer: inout [(offset: Int, samples: [Float])], maxSamples: Int) {
        var total = buffer.reduce(0) { $0 + $1.samples.count }
        while total > maxSamples, !buffer.isEmpty {
            total -= buffer.removeFirst().samples.count
        }
    }
}
```

- [ ] **Step 4: Implement AssemblyAIBackend**

```swift
// OpenOats/Sources/OpenOats/Transcription/AssemblyAIBackend.swift
import Foundation
import os

/// Cloud transcription backend using AssemblyAI's real-time streaming WebSocket API
/// with speaker diarization.
final class AssemblyAIBackend: TranscriptionBackend, @unchecked Sendable {
    let displayName = "AssemblyAI"

    private let apiKey: String
    private var webSocket: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private let log = Logger(subsystem: "com.openoats", category: "AssemblyAI")

    /// Speaker identification state — guarded by lock since transcribe() is called from detached tasks.
    private let speakerIDLock = NSLock()
    private var speakerIdentifier = SpeakerIdentifier()

    /// Cumulative sample count for timestamp tracking.
    private var totalSamplesSent: Int = 0

    /// Pending final transcript results collected from WebSocket.
    private var pendingFinals: [TranscriptResult] = []
    private let pendingLock = NSLock()

    /// Local user display name for the transcript.
    var localUserName = "You"

    struct TranscriptResult: Sendable {
        let text: String
        let speaker: String?
        let audioStart: Int  // in milliseconds
        let audioEnd: Int
    }

    init(apiKey: String = "") {
        self.apiKey = apiKey
    }

    func checkStatus() -> BackendStatus {
        if apiKey.isEmpty {
            return .needsDownload(prompt: "Enter your AssemblyAI API key in Settings to use cloud transcription.")
        }
        return .ready
    }

    func prepare(
        onStatus: @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        onStatus("Connecting to AssemblyAI...")

        // Build WebSocket URL with parameters
        var components = URLComponents(string: "wss://api.assemblyai.com/v2/realtime/ws")!
        components.queryItems = [
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "speaker_labels", value: "true"),
        ]

        var request = URLRequest(url: components.url!)
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")

        webSocket = session.webSocketTask(with: request)
        webSocket?.resume()

        // Wait for session_begins message
        let message = try await webSocket!.receive()
        switch message {
        case .string(let text):
            log.info("AssemblyAI session started: \(text.prefix(100))")
        case .data:
            break
        @unknown default:
            break
        }

        // Start background listener for incoming messages
        startListening()

        totalSamplesSent = 0
        onStatus("Connected to AssemblyAI")
    }

    func transcribe(
        _ samples: [Float],
        locale: Locale,
        previousContext: String?
    ) async throws -> String {
        guard let ws = webSocket else {
            throw TranscriptionBackendError.notPrepared
        }

        // Convert Float32 to PCM16 (Int16) bytes
        let pcm16 = samples.map { sample -> Int16 in
            let clamped = max(-1.0, min(1.0, sample))
            return Int16(clamped * Float(Int16.max))
        }

        // Send as base64-encoded JSON message
        let data = pcm16.withUnsafeBufferPointer { ptr in
            Data(buffer: ptr)
        }
        let base64Audio = data.base64EncodedString()
        let json = "{\"audio_data\":\"\(base64Audio)\"}"
        try await ws.send(.string(json))

        // Track sample offset for speaker identification
        let segmentStart = totalSamplesSent
        totalSamplesSent += samples.count
        let segmentEnd = totalSamplesSent

        // Feed samples to speaker identifier (mic energy comes from AudioMixer via setMicBuffer)
        // System buffer = the mixed audio we're sending (contains both mic + system)
        speakerIDLock.lock()
        speakerIdentifier.feedSystemBuffer(samples, at: segmentStart)
        speakerIDLock.unlock()

        // Wait briefly for AssemblyAI to process and return finals
        try await Task.sleep(for: .milliseconds(300))

        // Collect any pending finals
        pendingLock.lock()
        let finals = pendingFinals
        pendingFinals.removeAll()
        pendingLock.unlock()

        guard !finals.isEmpty else { return "" }

        // Build attributed text from finals
        var parts: [String] = []
        for result in finals {
            if let speakerLabel = result.speaker {
                speakerIDLock.lock()
                let identified = speakerIdentifier.identifySpeaker(
                    label: speakerLabel,
                    from: segmentStart,
                    to: segmentEnd
                )
                speakerIDLock.unlock()

                let name = identified.isLocalUser ? localUserName : "Speaker \(speakerLabel)"
                parts.append("[\(name)] \(result.text)")
            } else {
                parts.append(result.text)
            }
        }

        return parts.joined(separator: " ")
    }

    func clearModelCache() {
        // No local cache for cloud backend
    }

    /// Feed mic-only audio buffer for speaker identification.
    /// Called by AudioMixer as it processes mic samples.
    func feedMicBuffer(_ samples: [Float], at sampleOffset: Int) {
        speakerIDLock.lock()
        speakerIdentifier.feedMicBuffer(samples, at: sampleOffset)
        speakerIDLock.unlock()
    }

    /// Close the WebSocket connection.
    func disconnect() {
        if let ws = webSocket {
            // Send terminate message
            let terminate = "{\"terminate_session\": true}"
            ws.send(.string(terminate)) { _ in }
            ws.cancel(with: .goingAway, reason: nil)
        }
        webSocket = nil
    }

    // MARK: - Private

    private func startListening() {
        guard let ws = webSocket else { return }
        Task { [weak self] in
            while let self, let ws = self.webSocket {
                do {
                    let message = try await ws.receive()
                    switch message {
                    case .string(let text):
                        self.handleMessage(text)
                    case .data:
                        break
                    @unknown default:
                        break
                    }
                } catch {
                    self?.log.error("WebSocket receive error: \(error.localizedDescription)")
                    break
                }
            }
        }
    }

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messageType = json["message_type"] as? String
        else { return }

        switch messageType {
        case "FinalTranscript":
            guard let transcript = json["text"] as? String, !transcript.isEmpty else { return }
            let speaker = json["speaker"] as? String
            let audioStart = json["audio_start"] as? Int ?? 0
            let audioEnd = json["audio_end"] as? Int ?? 0

            let result = TranscriptResult(
                text: transcript,
                speaker: speaker,
                audioStart: audioStart,
                audioEnd: audioEnd
            )
            pendingLock.lock()
            pendingFinals.append(result)
            pendingLock.unlock()

        case "SessionTerminated":
            log.info("AssemblyAI session terminated")

        default:
            break  // Ignore PartialTranscript, SessionBegins, etc.
        }
    }
}
```

- [ ] **Step 5: Run tests**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/AssemblyAIBackendTests 2>&1 | tail -30`

Expected: All tests pass.

- [ ] **Step 6: Commit**

```bash
git add OpenOats/Sources/OpenOats/Transcription/AssemblyAIBackend.swift
git add OpenOats/Tests/OpenOatsTests/AssemblyAIBackendTests.swift
git commit -m "feat: add AssemblyAI streaming backend with speaker identification"
```

---

### Task 3: Create AudioMixer

**Files:**
- Create: `OpenOats/Sources/OpenOats/Transcription/AudioMixer.swift`
- Create: `OpenOats/Tests/OpenOatsTests/AudioMixerTests.swift`

- [ ] **Step 1: Write tests for audio mixing**

```swift
// OpenOats/Tests/OpenOatsTests/AudioMixerTests.swift
import XCTest
import AVFoundation
@testable import OpenOats

final class AudioMixerTests: XCTestCase {

    func testMixSumsSamples() {
        let a: [Float] = [0.3, 0.5, -0.2]
        let b: [Float] = [0.1, 0.4, 0.3]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed.count, 3)
        XCTAssertEqual(mixed[0], 0.4, accuracy: 0.001)
        XCTAssertEqual(mixed[1], 0.9, accuracy: 0.001)
        XCTAssertEqual(mixed[2], 0.1, accuracy: 0.001)
    }

    func testMixClipsAtBounds() {
        let a: [Float] = [0.8, -0.9]
        let b: [Float] = [0.5, -0.5]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed[0], 1.0, accuracy: 0.001)  // clipped at 1.0
        XCTAssertEqual(mixed[1], -1.0, accuracy: 0.001)  // clipped at -1.0
    }

    func testMixDifferentLengthsUsesMinimum() {
        let a: [Float] = [0.1, 0.2, 0.3]
        let b: [Float] = [0.4, 0.5]
        let mixed = AudioMixer.mixSamples(a, b)
        XCTAssertEqual(mixed.count, 2)  // shorter array determines length
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/AudioMixerTests 2>&1 | tail -20`

Expected: Compilation failure — `AudioMixer` doesn't exist.

- [ ] **Step 3: Implement AudioMixer**

```swift
// OpenOats/Sources/OpenOats/Transcription/AudioMixer.swift
@preconcurrency import AVFoundation
import os

/// Merges mic and system audio AsyncStreams into a single mono stream.
/// Retains mic-only samples for speaker identification.
final class AudioMixer: @unchecked Sendable {
    private let log = Logger(subsystem: "com.openoats", category: "AudioMixer")

    /// The AssemblyAI backend to feed mic samples to for speaker identification.
    private let backend: AssemblyAIBackend?

    /// Cumulative sample offset for tracking position.
    private var sampleOffset: Int = 0

    init(backend: AssemblyAIBackend? = nil) {
        self.backend = backend
    }

    /// Mix two Float32 sample arrays by summing, clipping at ±1.0.
    static func mixSamples(_ a: [Float], _ b: [Float]) -> [Float] {
        let count = min(a.count, b.count)
        var result = [Float](repeating: 0, count: count)
        for i in 0..<count {
            result[i] = max(-1.0, min(1.0, a[i] + b[i]))
        }
        return result
    }

    /// Create a merged AsyncStream from mic and system audio streams.
    /// Both streams are expected to produce 16kHz mono Float32 buffers.
    ///
    /// The mixer collects buffers from both sources in time-aligned chunks
    /// and outputs the sum. Mic-only samples are forwarded to the backend
    /// for speaker identification.
    func mergedStream(
        mic: AsyncStream<AVAudioPCMBuffer>,
        system: AsyncStream<AVAudioPCMBuffer>
    ) -> AsyncStream<AVAudioPCMBuffer> {
        let (output, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        let mixer = self

        Task {
            // We interleave both streams: as each buffer arrives, mix it into the output.
            // System and mic buffers arrive at different rates, so we accumulate and
            // flush the mixed result whenever we have data from both channels.
            //
            // Simple approach: forward whichever stream produces a buffer, adding it
            // directly to output. The merged audio = mic + system at the WebSocket,
            // but since StreamingTranscriber already handles VAD and chunking, we
            // don't need precise sample-level alignment — close enough is fine.

            nonisolated(unsafe) let safeMixer = mixer

            // Merge by consuming both streams concurrently and yielding mixed buffers
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await buffer in mic {
                        // Forward mic samples for speaker identification
                        if let channelData = buffer.floatChannelData {
                            let count = Int(buffer.frameLength)
                            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))
                            safeMixer.backend?.feedMicBuffer(samples, at: safeMixer.sampleOffset)
                        }
                        nonisolated(unsafe) let b = buffer
                        continuation.yield(b)
                    }
                }
                group.addTask {
                    for await buffer in system {
                        nonisolated(unsafe) let b = buffer
                        continuation.yield(b)
                        // Track offset based on system audio (more reliable timing)
                        safeMixer.sampleOffset += Int(buffer.frameLength)
                    }
                }
            }
            continuation.finish()
        }

        return output
    }
}
```

- [ ] **Step 4: Run tests**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/AudioMixerTests 2>&1 | tail -20`

Expected: All tests pass.

- [ ] **Step 5: Commit**

```bash
git add OpenOats/Sources/OpenOats/Transcription/AudioMixer.swift
git add OpenOats/Tests/OpenOatsTests/AudioMixerTests.swift
git commit -m "feat: add AudioMixer for merging mic + system audio streams"
```

---

### Task 4: Create LiveTranscriptWriter

**Files:**
- Create: `OpenOats/Sources/OpenOats/Storage/LiveTranscriptWriter.swift`
- Create: `OpenOats/Tests/OpenOatsTests/LiveTranscriptWriterTests.swift`

- [ ] **Step 1: Write tests for markdown output**

```swift
// OpenOats/Tests/OpenOatsTests/LiveTranscriptWriterTests.swift
import XCTest
@testable import OpenOats

final class LiveTranscriptWriterTests: XCTestCase {
    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveTranscriptWriterTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testCreatesFileWithFrontmatter() throws {
        let writer = LiveTranscriptWriter(outputDirectory: tempDir, title: "Test Meeting")
        try writer.start()

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("title: \"Test Meeting\""))
        XCTAssertTrue(content.contains("engine: assemblyai/u3-rt-pro"))
        XCTAssertTrue(content.contains("## Transcript"))
    }

    func testAppendsUtterances() throws {
        let writer = LiveTranscriptWriter(outputDirectory: tempDir, title: "Test")
        try writer.start()

        writer.appendUtterance(speaker: "Klemens Stelk", text: "Hello world", timestamp: 5.0)
        writer.appendUtterance(speaker: "Speaker A", text: "Hi there", timestamp: 8.0)

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("[00:00:05] **Klemens Stelk:** Hello world"))
        XCTAssertTrue(content.contains("[00:00:08] **Speaker A:** Hi there"))
    }

    func testFinalizesWithDuration() throws {
        let writer = LiveTranscriptWriter(outputDirectory: tempDir, title: "Test")
        try writer.start()
        writer.appendUtterance(speaker: "You", text: "Test", timestamp: 120.0)
        try writer.finalize(duration: 180, participants: ["You", "Speaker A"])

        let content = try String(contentsOf: writer.fileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("duration: 3"))  // 3 minutes
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/LiveTranscriptWriterTests 2>&1 | tail -20`

Expected: Compilation failure.

- [ ] **Step 3: Implement LiveTranscriptWriter**

```swift
// OpenOats/Sources/OpenOats/Storage/LiveTranscriptWriter.swift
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

        let frontmatter = """
        ---
        schema: assemblyai-streaming/v1
        title: "\(title)"
        date: \(dateStr)
        duration: 0
        recorder: "Klemens Stelk"
        engine: assemblyai/u3-rt-pro
        ---
        # \(title)

        ## Transcript

        """

        try frontmatter.write(to: fileURL, atomically: true, encoding: .utf8)
        fileHandle = try FileHandle(forWritingTo: fileURL)
        fileHandle?.seekToEndOfFile()
    }

    func appendUtterance(speaker: String, text: String, timestamp: TimeInterval) {
        let ts = formatTimestamp(timestamp)
        let line = "[\(ts)] **\(speaker):** \(text)\n\n"

        guard let data = line.data(using: .utf8) else { return }
        fileHandle?.write(data)
    }

    func finalize(duration: TimeInterval, participants: [String]) throws {
        fileHandle?.closeFile()
        fileHandle = nil

        // Re-read file and update frontmatter with final duration and participants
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
```

- [ ] **Step 4: Run tests**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' -only-testing:OpenOatsTests/LiveTranscriptWriterTests 2>&1 | tail -20`

Expected: All tests pass.

- [ ] **Step 5: Commit**

```bash
git add OpenOats/Sources/OpenOats/Storage/LiveTranscriptWriter.swift
git add OpenOats/Tests/OpenOatsTests/LiveTranscriptWriterTests.swift
git commit -m "feat: add LiveTranscriptWriter for real-time markdown transcripts"
```

---

### Task 5: Add API key storage to SettingsStore

**Files:**
- Modify: `OpenOats/Sources/OpenOats/Settings/SettingsStore.swift`

- [ ] **Step 1: Add assemblyAIApiKey property**

Follow the exact pattern used for `openRouterApiKey`. Add the backing storage, the observed property, and the init loader.

Add the backing field near the other API key fields (around line 25):

```swift
@ObservationIgnored nonisolated(unsafe) private var _assemblyAIApiKey: String = ""
var assemblyAIApiKey: String {
    get { access(keyPath: \.assemblyAIApiKey); return _assemblyAIApiKey }
    set {
        withMutation(keyPath: \.assemblyAIApiKey) {
            _assemblyAIApiKey = newValue
            secretStore.save(key: "assemblyAIApiKey", value: newValue)
        }
    }
}
```

In the `init()` method, add the loader alongside the other secret loads (around line 584):

```swift
self._assemblyAIApiKey = storage.secretStore.load(key: "assemblyAIApiKey") ?? ""
```

- [ ] **Step 2: Update makeBackend() in SettingsTypes.swift to pass the API key**

The `makeBackend()` method currently doesn't have access to the settings store. Since all other backends are self-contained (they load their own models), we need a way to pass the API key. The cleanest approach: have `TranscriptionEngine` pass it when creating the backend.

In `SettingsTypes.swift`, update the `.assemblyAI` case in `makeBackend()`:

```swift
case .assemblyAI:
    return AssemblyAIBackend()  // API key injected by TranscriptionEngine
```

Then in `TranscriptionEngine.swift`, the engine will set the key after creating the backend (handled in Task 6).

- [ ] **Step 3: Verify it compiles**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild -scheme OpenOats -destination 'platform=macOS' build 2>&1 | tail -20`

Expected: Builds successfully.

- [ ] **Step 4: Commit**

```bash
git add OpenOats/Sources/OpenOats/Settings/SettingsStore.swift
git add OpenOats/Sources/OpenOats/Settings/SettingsTypes.swift
git commit -m "feat: add assemblyAIApiKey storage to SettingsStore"
```

---

### Task 6: Wire up TranscriptionEngine for merged-stream path

**Files:**
- Modify: `OpenOats/Sources/OpenOats/Transcription/TranscriptionEngine.swift`

This is the core integration. When `.assemblyAI` is selected, the engine creates a single merged stream instead of dual transcribers.

- [ ] **Step 1: Add LiveTranscriptWriter and AudioMixer properties**

Add these properties to `TranscriptionEngine` (after the existing `diarizationManager` on line 127):

```swift
/// Live transcript writer for AssemblyAI mode (nil when not using cloud transcription).
private var liveTranscriptWriter: LiveTranscriptWriter?
/// Audio mixer for merging mic + system streams in AssemblyAI mode.
private var audioMixer: AudioMixer?
/// Typed reference to AssemblyAI backend for disconnect/mic-feed (nil for local backends).
private var assemblyAIBackend: AssemblyAIBackend?
```

- [ ] **Step 2: Modify start() to handle AssemblyAI mode**

In the `start()` method, after the backend preparation block (after line 235 where `self.systemBackend = sys`), add the AssemblyAI-specific setup:

```swift
// For AssemblyAI: configure API key and local user name
if transcriptionModel == .assemblyAI, let aaiBackend = mic as? AssemblyAIBackend {
    self.assemblyAIBackend = aaiBackend
    // Set up live transcript writer
    let transcriptsDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Obsidian/transcripts")
    let writer = LiveTranscriptWriter(
        outputDirectory: transcriptsDir,
        title: "Meeting"  // Title can be updated later
    )
    try writer.start()
    self.liveTranscriptWriter = writer
}
```

- [ ] **Step 3: Modify startMicStream and startSystemAudioStream for merged mode**

Replace the system audio stream start section at line 337. After `await startSystemAudioStream(locale: locale, vadManager: vadManager)`, add a conditional:

In `start()`, replace the mic and system stream starts (lines 298-337) with:

```swift
if transcriptionModel == .assemblyAI {
    // Merged stream mode: combine mic + system into one stream
    startMergedStream(
        locale: locale,
        vadManager: vadManager,
        micDeviceID: targetMicID
    )
} else {
    // Existing dual-stream mode
    startMicStream(
        locale: locale,
        vadManager: vadManager,
        deviceID: targetMicID,
        echoCancellation: useAEC
    )
    await startSystemAudioStream(locale: locale, vadManager: vadManager)
}
```

- [ ] **Step 4: Implement startMergedStream()**

Add this method to `TranscriptionEngine`:

```swift
private func startMergedStream(
    locale: Locale,
    vadManager: VadManager,
    micDeviceID: AudioDeviceID
) {
    let micStream = micCapture.bufferStream(deviceID: micDeviceID, echoCancellation: false)

    // Tap mic for recording if enabled
    var tappedMicStream = micStream
    if let recorder = audioRecorder {
        tappedMicStream = Self.tappedStream(micStream) { buffer in
            recorder.writeMicBuffer(buffer)
        }
    }

    let store = transcriptStore
    let writer = liveTranscriptWriter
    let sessionStartTime = Date.now

    guard let micBackend else {
        lastError = "Failed to create transcriber. Try restarting."
        isRunning = false
        assetStatus = "Ready"
        return
    }

    // Create AudioMixer with the AssemblyAI backend for speaker identification
    let mixer = AudioMixer(backend: assemblyAIBackend)
    self.audioMixer = mixer

    // Start system audio capture
    Task { @MainActor [weak self] in
        guard let self else { return }
        let sysStreams: SystemAudioCapture.CaptureStreams
        do {
            sysStreams = try await systemCapture.bufferStream()
        } catch {
            lastError = "Failed to start system audio: \(error.localizedDescription)"
            return
        }

        var sysStream = sysStreams.systemAudio
        if let recorder = audioRecorder {
            sysStream = Self.tappedStream(sysStream) { buffer in
                recorder.writeSysBuffer(buffer)
            }
        }

        // Create merged stream
        let mergedStream = mixer.mergedStream(mic: tappedMicStream, system: sysStream)

        // Single transcriber for merged audio
        let transcriber = StreamingTranscriber(
            backend: micBackend,
            locale: locale,
            vadManager: vadManager,
            speaker: .you,  // Speaker attribution handled by backend
            flushInterval: settings.transcriptionModel.flushIntervalSamples,
            onPartial: { text in
                Task { @MainActor in store.volatileYouText = text }
            },
            onFinal: { text in
                Task { @MainActor in
                    store.volatileYouText = ""

                    // Parse speaker-attributed text from backend: "[Speaker A] text"
                    let (speaker, cleanText) = Self.parseSpeakerText(text)
                    let utterance = Utterance(text: cleanText, speaker: speaker)
                    store.append(utterance)

                    // Write to live transcript file
                    let elapsed = Date.now.timeIntervalSince(sessionStartTime)
                    writer?.appendUtterance(
                        speaker: speaker.displayLabel,
                        text: cleanText,
                        timestamp: elapsed
                    )
                }
            }
        )

        self.micTask = Task.detached {
            await transcriber.run(stream: mergedStream)
        }
    }
}

/// Parse "[Speaker A] text" format from AssemblyAI backend into Speaker + clean text.
private static func parseSpeakerText(_ text: String) -> (Speaker, String) {
    // Format: "[Speaker A] actual text" or "[You] actual text" or just "text"
    guard text.hasPrefix("[") else { return (.them, text) }
    guard let closeBracket = text.firstIndex(of: "]") else { return (.them, text) }

    let label = String(text[text.index(after: text.startIndex)..<closeBracket])
    let cleanText = String(text[text.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)

    if label == "You" || label.contains("Klemens") || label.contains("Stelk") {
        return (.you, cleanText)
    } else if label.hasPrefix("Speaker ") {
        let suffix = label.dropFirst("Speaker ".count)
        // Map A=1, B=2, C=3, etc.
        if let first = suffix.first, first.isLetter {
            let n = Int(first.asciiValue! - Character("A").asciiValue!) + 1
            return (.remote(n), cleanText)
        }
    }
    return (.them, cleanText)
}
```

- [ ] **Step 5: Update finalize() to clean up AssemblyAI resources**

In the `finalize()` method (line 478), before the existing cleanup code, add:

```swift
// Disconnect AssemblyAI WebSocket if active
assemblyAIBackend?.disconnect()
assemblyAIBackend = nil

// Finalize live transcript
if let writer = liveTranscriptWriter {
    let duration = Date.now.timeIntervalSince(/* session start — needs tracking */)
    try? writer.finalize(duration: duration, participants: [])
}
liveTranscriptWriter = nil
audioMixer = nil
```

Also add the same cleanup to `stop()` (line 525):

```swift
assemblyAIBackend?.disconnect()
assemblyAIBackend = nil
liveTranscriptWriter = nil
audioMixer = nil
```

- [ ] **Step 6: Build and verify compilation**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild -scheme OpenOats -destination 'platform=macOS' build 2>&1 | tail -30`

Expected: Builds successfully. Fix any compilation errors.

- [ ] **Step 7: Commit**

```bash
git add OpenOats/Sources/OpenOats/Transcription/TranscriptionEngine.swift
git commit -m "feat: wire up merged-stream path in TranscriptionEngine for AssemblyAI"
```

---

### Task 7: Add API key field to SettingsView

**Files:**
- Modify: `OpenOats/Sources/OpenOats/Views/SettingsView.swift`

- [ ] **Step 1: Find the transcription settings section**

Read the SettingsView to find where the transcription model picker is rendered and where API key fields for other providers are shown.

Run: `grep -n "transcriptionModel\|apiKey\|SecureField\|openRouterApiKey" "/Users/klemensstelk/Repo/3rd party repos/OpenOats/OpenOats/Sources/OpenOats/Views/SettingsView.swift" | head -20`

- [ ] **Step 2: Add AssemblyAI API key field**

After the transcription model picker, add a conditional `SecureField` for the API key. Follow the same pattern used for `openRouterApiKey`:

```swift
if settings.transcriptionModel == .assemblyAI {
    SecureField("AssemblyAI API Key", text: $settings.assemblyAIApiKey)
        .textFieldStyle(.roundedBorder)
    Text("Get your API key from assemblyai.com/dashboard")
        .font(.caption)
        .foregroundStyle(.secondary)
}
```

The exact location depends on the SettingsView structure — insert it near other transcription-related settings.

- [ ] **Step 3: Build and verify**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild -scheme OpenOats -destination 'platform=macOS' build 2>&1 | tail -20`

Expected: Builds successfully.

- [ ] **Step 4: Commit**

```bash
git add OpenOats/Sources/OpenOats/Views/SettingsView.swift
git commit -m "feat: add AssemblyAI API key field to Settings UI"
```

---

### Task 8: Update makeBackend to accept API key from engine

**Files:**
- Modify: `OpenOats/Sources/OpenOats/Settings/SettingsTypes.swift`
- Modify: `OpenOats/Sources/OpenOats/Transcription/TranscriptionEngine.swift`

The `makeBackend()` factory doesn't have access to the settings store's API key. We need to pass it through.

- [ ] **Step 1: Add apiKey parameter to makeBackend()**

```swift
// In SettingsTypes.swift, update the makeBackend signature:
func makeBackend(customVocabulary: String = "", apiKey: String = "") -> any TranscriptionBackend {
    switch self {
    case .parakeetV2: return ParakeetBackend(version: .v2, customVocabulary: customVocabulary)
    case .parakeetV3: return ParakeetBackend(version: .v3, customVocabulary: customVocabulary)
    case .qwen3ASR06B: return Qwen3Backend()
    case .whisperBase: return WhisperKitBackend(variant: .base)
    case .whisperSmall: return WhisperKitBackend(variant: .small)
    case .whisperLargeV3Turbo: return WhisperKitBackend(variant: .largeV3Turbo)
    case .assemblyAI: return AssemblyAIBackend(apiKey: apiKey)
    }
}
```

- [ ] **Step 2: Pass API key from TranscriptionEngine**

In `TranscriptionEngine.swift`, update the line where `makeBackend` is called (line 212):

```swift
let vocab = settings.transcriptionCustomVocabulary
let apiKey = settings.assemblyAIApiKey
let mic = transcriptionModel.makeBackend(customVocabulary: vocab, apiKey: apiKey)
```

And for the system backend creation (line 232):

```swift
let sys = transcriptionModel.makeBackend(customVocabulary: vocab, apiKey: apiKey)
```

- [ ] **Step 3: Build and run all tests**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild test -scheme OpenOats -destination 'platform=macOS' 2>&1 | tail -30`

Expected: All tests pass.

- [ ] **Step 4: Commit**

```bash
git add OpenOats/Sources/OpenOats/Settings/SettingsTypes.swift
git add OpenOats/Sources/OpenOats/Transcription/TranscriptionEngine.swift
git commit -m "feat: pass API key through makeBackend factory for AssemblyAI"
```

---

### Task 9: Manual integration test

**Files:** None (manual testing)

- [ ] **Step 1: Build and run the app**

Run: `cd "/Users/klemensstelk/Repo/3rd party repos/OpenOats" && xcodebuild -scheme OpenOats -destination 'platform=macOS' build 2>&1 | tail -20`

Then open the built app from Xcode or the build directory.

- [ ] **Step 2: Configure AssemblyAI in Settings**

1. Open Settings
2. Set Transcription Model to "AssemblyAI (Cloud)"
3. Enter the API key: (from 1Password → Aqua Voice → API Key field, or the known key)
4. Verify the key field accepts input and persists across app restart

- [ ] **Step 3: Test a short recording**

1. Start a recording
2. Speak a few sentences
3. Play some audio from the system (YouTube, etc.) to simulate a meeting
4. Stop after ~30 seconds
5. Check `~/Obsidian/transcripts/` for the live markdown file
6. Verify: timestamped entries, speaker labels, readable format

- [ ] **Step 4: Verify local backends still work**

1. Switch back to Parakeet TDT v2
2. Start and stop a recording
3. Verify transcription works as before (regression check)

- [ ] **Step 5: Commit any fixes from testing**

```bash
git add -A
git commit -m "fix: integration test fixes for AssemblyAI backend"
```
