import Foundation
import os

// MARK: - Speaker Identifier

struct SpeakerIdentifier: Sendable {
    struct Result: Sendable { let label: String; let isLocalUser: Bool }
    private var micBuffer: [(offset: Int, samples: [Float])] = []
    private var sysBuffer: [(offset: Int, samples: [Float])] = []
    private var localUserLabel: String?

    mutating func feedMicBuffer(_ samples: [Float], at offset: Int) {
        micBuffer.append((offset, samples)); trimBuffer(&micBuffer, maxSamples: 60 * 16000)
    }
    mutating func feedSystemBuffer(_ samples: [Float], at offset: Int) {
        sysBuffer.append((offset, samples)); trimBuffer(&sysBuffer, maxSamples: 60 * 16000)
    }
    mutating func identifySpeaker(label: String, from s: Int, to e: Int) -> Result {
        if let l = localUserLabel { return Result(label: label, isLocalUser: label == l) }
        let m = rms(from: micBuffer, start: s, end: e)
        let y = rms(from: sysBuffer, start: s, end: e)
        if m > y * 2.0 && m > 0.01 { localUserLabel = label; return Result(label: label, isLocalUser: true) }
        return Result(label: label, isLocalUser: false)
    }
    private func rms(from buf: [(offset: Int, samples: [Float])], start: Int, end: Int) -> Float {
        var sum: Float = 0; var c = 0
        for e in buf { let ee = e.offset + e.samples.count; guard ee > start && e.offset < end else { continue }
            let lo = max(0, start - e.offset); let hi = min(e.samples.count, end - e.offset)
            for i in lo..<hi { sum += e.samples[i] * e.samples[i]; c += 1 } }
        guard c > 0 else { return 0 }; return sqrt(sum / Float(c))
    }
    private func trimBuffer(_ b: inout [(offset: Int, samples: [Float])], maxSamples: Int) {
        var t = b.reduce(0) { $0 + $1.samples.count }
        while t > maxSamples, !b.isEmpty { t -= b.removeFirst().samples.count }
    }
}

// MARK: - AssemblyAI Backend (Python Bridge)

/// Cloud transcription backend using a Python subprocess bridge to AssemblyAI's
/// Universal-Streaming v3 WebSocket API. URLSessionWebSocketTask has a known issue
/// where the socket disconnects after the second send; the Python `websockets` library
/// handles this correctly.
///
/// Architecture:
/// - `prepare()` spawns `assemblyai-ws-bridge.py` as a subprocess
/// - `transcribe()` writes raw PCM16 to the subprocess's stdin
/// - A background thread reads JSON transcript lines from stdout
/// - `disconnect()` closes stdin which triggers a clean shutdown
final class AssemblyAIBackend: TranscriptionBackend, @unchecked Sendable {
    let displayName = "AssemblyAI"
    var localUserName = "You"

    private let apiKey: String
    private let logger = Logger(subsystem: "com.openoats", category: "AssemblyAIBackend")

    private var process: Process?
    private var stdinPipe: Pipe?
    private var isPrepared = false
    private var totalSamplesSent: Int = 0

    private let speakerLock = NSLock()
    private var speakerIdentifier = SpeakerIdentifier()

    private let transcriptLock = NSLock()
    private var pendingTranscripts: [String] = []

    /// Path to the bridge script
    private static let bridgeScriptPath = NSString("~/.claude/scripts/assemblyai-ws-bridge.py").expandingTildeInPath

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func checkStatus() -> BackendStatus {
        apiKey.isEmpty ? .needsDownload(prompt: "AssemblyAI requires an API key. Set it in Settings → Transcription.") : .ready
    }

    func prepare(onStatus: @Sendable (String) -> Void, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onStatus("Connecting to AssemblyAI...")
        diagLog("[AAI] starting bridge subprocess...")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [Self.bridgeScriptPath, "--api-key", apiKey]

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr

        self.stdinPipe = stdin
        self.process = proc

        try proc.run()
        diagLog("[AAI] bridge process started (pid: \(proc.processIdentifier))")

        // Read stderr in background for diagnostics
        DispatchQueue.global(qos: .utility).async {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                for line in text.split(separator: "\n") {
                    diagLog("[AAI-bridge] \(line)")
                }
            }
        }

        // Read stdout for transcript lines in background
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handle = stdout.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }  // EOF
                buffer.append(chunk)
                // Process complete lines
                while let newlineRange = buffer.range(of: Data("\n".utf8)) {
                    let lineData = buffer[buffer.startIndex..<newlineRange.lowerBound]
                    buffer.removeSubrange(buffer.startIndex...newlineRange.lowerBound)
                    guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
                    self?.handleOutputLine(line)
                }
            }
            diagLog("[AAI] stdout reader finished")
        }

        // Wait for the "ready" signal from the bridge
        let ready: Bool = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                // Poll for ready signal (timeout 10s)
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    self.transcriptLock.lock()
                    let hasReady = self.pendingTranscripts.contains(where: { $0 == "__READY__" })
                    if hasReady { self.pendingTranscripts.removeAll(where: { $0 == "__READY__" }) }
                    self.transcriptLock.unlock()
                    if hasReady {
                        cont.resume(returning: true)
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                cont.resume(throwing: TranscriptionBackendError.notPrepared)
            }
        }

        self.isPrepared = true
        onStatus("Connected to AssemblyAI")
        onProgress(1.0)
        diagLog("[AAI] bridge ready, prepared=true")
    }

    func transcribe(_ samples: [Float], locale: Locale, previousContext: String? = nil) async throws -> String {
        guard isPrepared, let pipe = stdinPipe else {
            throw TranscriptionBackendError.notPrepared
        }

        // Write raw PCM16 to stdin
        let pcmData = samplesToPCM16(samples)
        pipe.fileHandleForWriting.write(pcmData)

        totalSamplesSent += samples.count
        diagLog("[AAI] wrote \(pcmData.count) bytes to bridge, total: \(totalSamplesSent)")

        // Wait for bridge to process and produce transcripts
        try await Task.sleep(for: .milliseconds(500))

        return drainPendingTranscripts().joined(separator: " ")
    }

    func clearModelCache() {}

    func feedMicBuffer(_ samples: [Float], at offset: Int) {
        speakerLock.lock(); speakerIdentifier.feedMicBuffer(samples, at: offset); speakerLock.unlock()
    }
    func feedSystemBuffer(_ samples: [Float], at offset: Int) {
        speakerLock.lock(); speakerIdentifier.feedSystemBuffer(samples, at: offset); speakerLock.unlock()
    }

    /// Write raw PCM16 data directly to the bridge's stdin.
    func writeToBridge(_ data: Data) {
        stdinPipe?.fileHandleForWriting.write(data)
    }

    /// Close the bridge's stdin to trigger its flush cycle.
    /// The bridge will send silence, wait for final transcripts, then exit.
    func closeBridgeStdin() {
        stdinPipe?.fileHandleForWriting.closeFile()
        diagLog("[AAI] bridge stdin closed — waiting for flush")
    }

    /// Drain pending transcripts — called by the engine's polling loop.
    func drainTranscripts() -> [String] {
        drainPendingTranscripts()
    }

    func disconnect() {
        // Close stdin — bridge will send terminate and exit
        stdinPipe?.fileHandleForWriting.closeFile()
        stdinPipe = nil
        // Give it a moment to clean up, then force-kill if needed
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if let proc = self?.process, proc.isRunning {
                proc.terminate()
            }
        }
        process = nil
        isPrepared = false
        diagLog("[AAI] disconnected")
    }

    // MARK: - Private

    private func handleOutputLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        // Check for ready signal
        if json["type"] as? String == "ready" {
            transcriptLock.lock()
            pendingTranscripts.append("__READY__")
            transcriptLock.unlock()
            return
        }

        // Parse transcript
        guard let text = json["text"] as? String, !text.isEmpty else { return }
        let speaker = json["speaker"] as? String ?? ""

        // Apply speaker identification
        var displayText: String
        if !speaker.isEmpty {
            speakerLock.lock()
            let result = speakerIdentifier.identifySpeaker(
                label: speaker,
                from: max(0, totalSamplesSent - 80000),
                to: totalSamplesSent
            )
            speakerLock.unlock()
            let name = result.isLocalUser ? localUserName : "Speaker \(result.label)"
            displayText = "[\(name)] \(text)"
        } else {
            displayText = text
        }

        transcriptLock.lock()
        pendingTranscripts.append(displayText)
        transcriptLock.unlock()
        diagLog("[AAI] transcript: \(displayText.prefix(80))")
    }

    private nonisolated func drainPendingTranscripts() -> [String] {
        transcriptLock.lock()
        let r = pendingTranscripts.filter { $0 != "__READY__" }
        pendingTranscripts.removeAll()
        transcriptLock.unlock()
        return r
    }

    private func samplesToPCM16(_ samples: [Float]) -> Data {
        var d = Data(capacity: samples.count * 2)
        for s in samples {
            let c = max(-1.0, min(1.0, s))
            var i = Int16(c * Float(Int16.max))
            d.append(Data(bytes: &i, count: 2))
        }
        return d
    }
}
