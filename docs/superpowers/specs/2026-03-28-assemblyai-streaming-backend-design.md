# AssemblyAI Real-Time Streaming Backend for OpenOats

**Date:** 2026-03-28
**Status:** Approved
**Author:** Klemens Stelk + Claude
**Base version:** v1.34.1 (commit ce0eddb)

## Summary

Add AssemblyAI as a cloud transcription backend to OpenOats, enabling real-time diarized transcription during meetings. Audio from both mic and system capture is merged into a single mono stream and sent to AssemblyAI's streaming WebSocket API with speaker diarization enabled. The growing transcript is written to a markdown file that Claude Code can monitor for live meeting assistance.

## Motivation

- OpenOats' local models (Parakeet, Whisper, Qwen3) produce lower-quality transcription, especially for accented English and multi-speaker meetings
- AssemblyAI's Universal-3 has significantly better accuracy (6.23% avg WER) and best-in-class speaker diarization
- Real-time transcription enables Claude Code to monitor meetings and provide live input (answering questions, pulling references, surfacing ADO items)
- Local m4a recording is always preserved for batch re-processing if needed

## Architecture

### Current OpenOats Flow (unchanged for local models)

```
MicCapture ──→ StreamingTranscriber (mic backend) ──→ onFinal → Utterance → TranscriptStore
SystemAudio ──→ StreamingTranscriber (sys backend) ──→ onFinal → Utterance → TranscriptStore
                                                        ↑
                                              DiarizationManager (optional, local LS-EEND)
```

Key types in current architecture:
- `TranscriptionBackend` protocol: `transcribe(_ samples: [Float], locale: Locale, previousContext: String?) → String`
- `TranscriptionModel` enum (in SettingsTypes.swift): `.parakeetV2`, `.parakeetV3`, `.qwen3ASR06B`, `.whisperBase`, `.whisperSmall`, `.whisperLargeV3Turbo` — each has `makeBackend()` factory
- `StreamingTranscriber`: consumes `AsyncStream<AVAudioPCMBuffer>`, runs VAD (Silero), sends speech segments (1–5s) to backend
- `TranscriptionEngine`: creates dual StreamingTranscribers, manages audio capture lifecycle
- `LiveSessionController`: orchestrates session state, polling, UI sync

### New AssemblyAI Flow

```
MicCapture ──────┐
                 ├→ AudioMixer → StreamingTranscriber → AssemblyAIBackend ──→ onFinal → Utterance
SystemAudio ─────┘                                          ↑                    (with speaker labels)
                 (mic-only buffer retained                  │
                  for speaker identification)          WebSocket to AssemblyAI
                                                       (speaker_labels: true)
```

When `.assemblyAI` is selected as the transcription model, `TranscriptionEngine` uses a merged-stream path:
1. Both capture sources feed into an `AudioMixer` that produces a single `AsyncStream<AVAudioPCMBuffer>`
2. One `StreamingTranscriber` processes the merged stream (VAD, chunking)
3. One `AssemblyAIBackend` handles the WebSocket connection and returns diarized text
4. Speaker identification maps the mic-dominant speaker to "Klemens Stelk"

All existing local backends remain untouched. The dual-transcriber path is still used for local models.

## Components

### 1. AudioMixer

New file: `OpenOats/Sources/OpenOats/Transcription/AudioMixer.swift`

- Receives two `AsyncStream<AVAudioPCMBuffer>` (mic and system)
- Resamples both to 16kHz mono Float32 (reuses same conversion logic as StreamingTranscriber lines 201–281)
- Sums samples with clipping at ±1.0
- Keeps a rolling buffer of **mic-only** audio indexed by sample offset, for speaker identification
- Produces a single merged `AsyncStream<AVAudioPCMBuffer>` consumed by one StreamingTranscriber
- Rolling buffer retention: ~60 seconds (960,000 samples at 16kHz), FIFO eviction

### 2. AssemblyAIBackend

New file: `OpenOats/Sources/OpenOats/Transcription/AssemblyAIBackend.swift`

Conforms to `TranscriptionBackend`:

```swift
struct AssemblyAIBackend: TranscriptionBackend {
    var displayName: String { "AssemblyAI" }

    func checkStatus() -> BackendStatus
    // Returns .ready if API key present, .needsDownload(prompt:) if missing

    func prepare(onStatus:onProgress:) async throws
    // Opens WebSocket to AssemblyAI streaming endpoint
    // Configures: model u3-rt-pro, speaker_labels: true
    // Validates API key with a lightweight ping

    func transcribe(_ samples: [Float], locale: Locale, previousContext: String?) async throws -> String
    // Sends PCM16 samples over the open WebSocket
    // Collects final transcript results (blocks until AssemblyAI returns finals for this chunk)
    // Returns text with speaker attribution prefix: "[Speaker A] text" or "[Klemens Stelk] text"
    // Speaker identification done inline using AudioMixer's mic energy buffer
}
```

**WebSocket lifecycle:**
- Opened in `prepare()`, stays open for the entire session
- Each `transcribe()` call sends audio and collects results
- Closed when TranscriptionEngine calls cleanup (session end)

**Speaker label handling:**
- AssemblyAI returns speaker labels (e.g., "A", "B", "C") on each final segment
- The backend queries the AudioMixer's mic energy buffer for the segment's time range
- If mic energy > 2× system energy → map that speaker label to "Klemens Stelk"
- One-time calibration: once mapped, the label sticks for the session
- Returns formatted text that the `onFinal` callback can pass through to TranscriptStore

### 3. Live Transcript Writer

New file: `OpenOats/Sources/OpenOats/Storage/LiveTranscriptWriter.swift`

- Appends each final segment to a markdown file in `~/Obsidian/transcripts/`
- Format: `[HH:MM:SS] **Klemens Stelk:** text` or `[HH:MM:SS] **Speaker A:** text`
- File grows throughout the meeting — this is what Claude monitors
- Frontmatter written at file creation (title, date, engine: assemblyai/u3-rt-pro)
- Frontmatter updated on recording stop (duration, participant list, cost estimate)
- Filename: `YYYY-MM-DD_HH-MM-assemblyai-live.md`

### 4. Model Selection

**Modify:** `SettingsTypes.swift` — add `.assemblyAI` case to `TranscriptionModel` enum:
- `displayName`: "AssemblyAI (Cloud)"
- `downloadPrompt`: "Requires an AssemblyAI API key. Streams audio to AssemblyAI for transcription ($0.57/hr with speaker diarization)."
- `flushIntervalSamples`: 80_000 (5 seconds, same as Parakeet)
- `makeBackend()`: returns `AssemblyAIBackend(apiKey: loadFromKeychain())`

**Modify:** `SettingsStore.swift` — add `assemblyAIApiKey` property stored in Keychain via existing `secretStore` pattern

**Modify:** `SettingsView.swift` — show API key field when AssemblyAI model is selected

### 5. TranscriptionEngine Changes

**Modify:** `TranscriptionEngine.swift` — add merged-stream path:

When `settings.transcriptionModel == .assemblyAI`:
- Create one `AudioMixer` instead of two StreamingTranscribers
- Feed both mic and system capture streams into the mixer
- Create one `StreamingTranscriber` with one `AssemblyAIBackend`
- Feed merged stream to the single transcriber
- Audio recording (m4a) continues unchanged via existing tap mechanism
- Instantiate `LiveTranscriptWriter` alongside the normal TranscriptStore pipeline

## Data Flow

1. User selects "AssemblyAI (Cloud)" in settings, enters API key
2. User clicks Start, enters meeting label
3. OpenOats starts MicCapture + SystemAudioCapture (as today)
4. TranscriptionEngine detects `.assemblyAI` model, creates AudioMixer + single StreamingTranscriber
5. AudioMixer merges both streams to 16kHz mono, retains mic-only buffer
6. StreamingTranscriber runs VAD, sends speech segments (1–5s) to AssemblyAIBackend
7. Backend sends PCM16 over WebSocket, receives diarized finals
8. Speaker Identifier maps mic-dominant speaker to "Klemens Stelk"
9. LiveTranscriptWriter appends labeled, timestamped lines to the markdown file
10. Claude (monitoring the file) reads new lines and provides input
11. User clicks Stop → WebSocket closes, transcript frontmatter updated, file finalized

## Output File Format

```markdown
---
schema: assemblyai-streaming/v1
title: "NEU Sprint Planning"
date: 2026-03-28T14:30:00Z
duration: 45
participants:
  - Klemens Stelk
  - Speaker A
  - Speaker B
recorder: "Klemens Stelk"
engine: assemblyai/u3-rt-pro
source: 2026-03-28_14-30.m4a
cost_estimate: "£0.43"
---
# NEU Sprint Planning

## Transcript

[00:00:03] **Speaker A:** Right, shall we get started?

[00:00:05] **Klemens Stelk:** Yeah let me share my screen.

[00:00:12] **Speaker B:** Can everyone see the board?
```

## Error Handling

**Network interruption:** Buffer audio locally, attempt reconnect with exponential backoff. If reconnection succeeds within 30s, send buffered audio (no gap). If it fails, fall back to local transcription and log a warning in the transcript file (`> Network lost at 00:15:32, switched to local`). The m4a recording is never affected.

**API key missing/invalid:** `checkStatus()` returns `.needsDownload` — UI shows prompt. Recording cannot start in AssemblyAI mode without a valid key.

**Speaker identification ambiguity:** If mic energy is similar on both channels (e.g., speaker on laptop in same room without headphones), don't rename — keep AssemblyAI's label. Threshold: mic energy must be >2× system energy.

**Very long meetings:** No documented WebSocket session limit. Transcript file keeps growing.

**Key principle:** The local m4a recording always works regardless of cloud connection state.

## Cost

| Mode | Cost/hr | When to use |
|---|---|---|
| Local (Parakeet/Whisper/Qwen3) | Free | Routine meetings, privacy-sensitive |
| AssemblyAI real-time + diarization | $0.57 | Meetings where Claude monitoring or high-quality transcription is needed |
| AssemblyAI batch (existing script) | $0.39 | Post-meeting processing of archived m4a files |

## Scope

### In scope
- AudioMixer component (merge two async streams to mono)
- AssemblyAIBackend conforming to TranscriptionBackend protocol
- Speaker identification via mic energy analysis
- LiveTranscriptWriter (appending markdown file to ~/Obsidian/transcripts/)
- `.assemblyAI` case in TranscriptionModel enum + makeBackend() factory
- API key storage in Keychain via SettingsStore
- TranscriptionEngine merged-stream path (conditional on model selection)
- Settings UI: API key field for AssemblyAI

### Out of scope (future)
- Per-recording UI toggle for real-time vs batch
- Renaming Speaker A/B to real names in the UI
- Claude monitoring integration (separate concern — reads the file)
- Post-meeting summary generation (existing script handles this)
- Custom vocabulary/key terms prompting
- Multi-language support

## Files to Create/Modify

| Action | File | Purpose |
|---|---|---|
| **Create** | `Transcription/AudioMixer.swift` | Merge mic + system streams to mono |
| **Create** | `Transcription/AssemblyAIBackend.swift` | WebSocket client + TranscriptionBackend conformance |
| **Create** | `Storage/LiveTranscriptWriter.swift` | Append-mode markdown writer for Claude monitoring |
| **Modify** | `Settings/SettingsTypes.swift` | Add `.assemblyAI` to TranscriptionModel enum |
| **Modify** | `Settings/SettingsStore.swift` | Add `assemblyAIApiKey` property |
| **Modify** | `Transcription/TranscriptionEngine.swift` | Add merged-stream path for AssemblyAI mode |
| **Modify** | `Views/SettingsView.swift` | API key input field |

All paths relative to `OpenOats/Sources/OpenOats/`.

## Technical Notes

- AssemblyAI streaming model: `u3-rt-pro`
- Audio format sent: 16kHz mono PCM16 (matches OpenOats' existing target format)
- WebSocket endpoint: AssemblyAI Universal-Streaming (legacy `/v2/realtime/ws` deprecated Jan 2026)
- Speaker diarization: $0.12/hr add-on on top of $0.45/hr base streaming
- Latency: ~300ms P50 for transcript results
- License: OpenOats is MIT — no restrictions on this extension
- Swift concurrency: Backend must be `Sendable`; WebSocket state managed via actor or lock
