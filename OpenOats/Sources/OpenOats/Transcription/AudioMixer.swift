@preconcurrency import AVFoundation
import os

/// Merges mic and system audio AsyncStreams into a single mono stream.
/// Retains mic-only samples for speaker identification.
final class AudioMixer: @unchecked Sendable {
    private let log = Logger(subsystem: "com.openoats", category: "AudioMixer")

    /// The AssemblyAI backend to feed mic samples to for speaker identification.
    private let backend: AssemblyAIBackend?

    /// Cumulative sample offset for tracking position — guarded by lock.
    private let offsetLock = NSLock()
    private var _sampleOffset: Int = 0
    var sampleOffset: Int {
        get { offsetLock.lock(); defer { offsetLock.unlock() }; return _sampleOffset }
        set { offsetLock.lock(); defer { offsetLock.unlock() }; _sampleOffset = newValue }
    }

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

    /// Wraps a non-Sendable AsyncStream so it can cross concurrency boundaries.
    private struct StreamBox: @unchecked Sendable {
        let stream: AsyncStream<AVAudioPCMBuffer>
    }

    /// Create a merged AsyncStream from mic and system audio streams.
    /// Both streams are expected to produce buffers that will be processed
    /// by StreamingTranscriber (which handles resampling to 16kHz mono).
    ///
    /// The mixer forwards buffers from both sources to a single output stream.
    /// Mic-only samples are forwarded to the backend for speaker identification.
    func mergedStream(
        mic: AsyncStream<AVAudioPCMBuffer>,
        system: AsyncStream<AVAudioPCMBuffer>
    ) -> AsyncStream<AVAudioPCMBuffer> {
        let (output, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        let micBox = StreamBox(stream: mic)
        let sysBox = StreamBox(stream: system)
        let mixer = self

        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await buffer in micBox.stream {
                        if let channelData = buffer.floatChannelData {
                            let count = Int(buffer.frameLength)
                            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: count))
                            mixer.backend?.feedMicBuffer(samples, at: mixer.sampleOffset)
                        }
                        nonisolated(unsafe) let b = buffer
                        continuation.yield(b)
                    }
                }
                group.addTask {
                    for await buffer in sysBox.stream {
                        nonisolated(unsafe) let b = buffer
                        continuation.yield(b)
                        mixer.sampleOffset += Int(buffer.frameLength)
                    }
                }
            }
            continuation.finish()
        }

        return output
    }
}
