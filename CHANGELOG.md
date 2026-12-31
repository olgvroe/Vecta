# Changelog

## 1.1.0 — 2026-12-31

### Highlights

- **Native Sber GigaAM v4 (Zapformer E2E RNN-T) on MLX:** Upgraded Vecta's native Swift/MLX Russian speech engine from GigaAM v3 Conformer to the new **GigaAM v4 Zapformer** (`aystream/GigaAM-v4-e2e-rnnt-mlx`, MIT) with inline SentencePiece protobuf parsing and programmatic HTK mel filterbanks (zero external tokenizer dependencies).
- **Russian + English code-switching & sharper accuracy:** GigaAM v4 handles both Russian and English/IT terminology with punctuation in a single pass, verified for 100% character-for-character parity with Python `gigaam-mlx`.
- **Native FP16 execution (~0.7 GB peak RAM, ~200× real-time):** Encoder weights stay in native FP16 with per-layer graph evaluation and bounded MLX cache limits — transcribing a 16.5-minute recording in **4.8 s** at **684 MB peak memory footprint** (down from ~1.2 GB in v3) and returning to **0 MB idle** immediately after completion.
- **Backward-compatible runtime & isolated checkpoints:** Legacy GigaAM v3 Conformer checkpoints remain decodable in `GigaAM.swift`, while new v4 jobs use a dedicated `gigaam-v4-e2e-rnnt-v1` checkpoint policy so v3 and v4 outputs never collide.

## 1.0.4 — 2026-12-18

### Fixes

- **Fixed AirPods / Bluetooth HFP microphone recording crash (`err -12651`):** `NativeSystemAudioSink` now normalizes captured audio tracks to 48 kHz (1–2 ch) before AAC encoding so 8/16/24 kHz mono Bluetooth headsets (such as AirPods HFP) and 96 kHz / multi-channel USB interfaces record reliably at 64, 128, and 192 kbps.
- **Seamless mid-call audio device & format switching:** Putting AirPods in or taking them out mid-recording now rotates the track segment cleanly instead of aborting the recording, and duplicate/non-monotonic timestamps or zero-sample buffers are safely skipped.
- **Clear auto-stop status & reduced main-thread overhead:** Reaching the configured recording time limit or low disk space now displays the exact reason in the Conferences view and menu bar popover, disk-space checks run every 30 s instead of every second, and empty staging folders from aborted starts are cleaned up automatically.

## 1.0.3 — 2026-12-18

### Fixes

- **Prevented false transcription queue stalls under routine macOS Yellow memory pressure:** `LocalAIResourceManager` now reads the live kernel VM pressure level (`kern.memorystatus_vm_pressure_level`) instead of relying on coalesced `DispatchSourceMemoryPressure` bitmasks, and only pauses the queue under `.warning` (Yellow) pressure when reclaimable RAM is genuinely tight (`< 1 GB`). Critical (Red) pressure, constrained headroom, and thermal limits remain strictly enforced.
- **Instant queue recovery & clearer status:** `LocalAIHost` now marks the queue dirty whenever paused by resource pressure so transcription resumes immediately once pressure clears instead of waiting up to 30 seconds, and the Library batch status bar displays the exact wait reason when a queued job is paused.

## 1.0.2 — 2026-12-18

### Highlights

- **Video drag-and-drop & import (`.mp4`, `.mov`, `.m4v`):** Drop meeting or screen recordings directly onto Vecta or import them from disk; Vecta extracts the audio track locally via `AVAssetExportSession` and queues transcription automatically.
- **Strictly raw-timeline Local Agent API (4 ms response time):** Removed local Qwen summaries from Agent API responses so agents always work from exact `[MM:SS]` speaker-attributed transcripts. Replaced O(S×W) speaker alignment with prefix-max binary search + off-MainActor alignment and pagination early-stop, cutting `/v1/recordings` latency from >30 s timeouts down to ~4 ms.
- **Upgraded bundled Agent Skill & CLI (`vecta_api.py`):** Added `latest`, `--from MM:SS`, `--to MM:SS`, and `--speaker` filters, plus mandatory raw-timeline Decision Check rules citing confirmed agreements, raised-and-dropped ideas, and open items with exact timestamps.

## 1.0.1 — 2026-12-17

### Highlights

- **Bundled Agent Skill Decision Check:** Updated `SKILL.md` so AI agents verify raw speaker-attributed timelines and cite both confirmed decisions and rejected ideas with `[MM:SS]` timestamps before acting on a meeting.

## 1.0.0 — 2026-12-17

First full 1.0 release of Vecta for Apple Silicon Macs (macOS 15+).

### Highlights

- **Built-in Local HTTP API & Bundled Agent Skill (`127.0.0.1`):** Connect any AI agent (Codex, OpenCode, Antigravity, local or CLI agents) to your Vecta library in one click. Copy the setup prompt in **Settings → AI Agents** to install the bundled skill and access recordings, speaker-attributed transcripts, full-text search, and transcription queuing over authenticated localhost HTTP (`api.json`, mode `0600`).
- **NVIDIA Parakeet TDT 0.6B v3 (MLX) replaces Whisper:** FastConformer + TDT decoder running natively in `VectaMLX` for English and 24 European languages (~1 s startup, ~1.5 GB peak RAM, **0 MB idle**), sharing full **SpeakerKit** diarization and voice profiles. Legacy Whisper transcripts remain readable.
- **GigaAM v3 (MLX) memory optimization:** Bounded MLX cache/memory limits and per-tensor loading keep peak RAM around ~1.1–1.2 GB with **0 MB idle** after transcription.
- **Resilient multi-file Wi-Fi Fast Transfer:** Added automatic Fast Transfer option for recordings over 1.5 MB, pipelined background MP3 conversion so multi-file transfers keep moving before the recorder closes its AP, proper handling of NotePin S battery/repeated hello packets, dynamic decode timeouts, and reliable previous Wi-Fi restoration.
- **Auto-transcription without summaries:** New 3-mode post-sync workflow (*Download only*, *Transcription & speakers*, *Transcription & summary*), plus dedicated **Transcribe recording** / **Transcribe and create summary** / **Retranscribe** actions inside recordings and a batch **`•••`** menu (*Transcribe all* / *Transcribe & summarize all*) in **All Recordings**.
- **Drag & drop audio import:** Drop MP3, M4A, WAV, AIFF, CAF, OGG, or Opus files directly onto the Vecta window to import and queue transcription automatically.
- **Optional background indexing:** Toggle background semantic library indexing on or off in **Settings → Processing** while keeping the local Agent API active.
- **Redesigned Settings & Conferences:** Clean tabbed navigation across *General*, *Sync*, *Processing*, *Speakers*, and *AI Agents*, plus a *"Don't show again"* checkbox on delete-to-trash confirmations.
- **Diarization reliability fixes:** Properly handles SpeakerKit overlapping speaker intervals (`.multiple`), unmatched segments (`.noMatch`), and very short voice notes (< 5 s) without failing transcription; deduplicated speaker names in API listings.

## 0.1.0 — developer previews (builds 65–80)

- Native macOS recording library, independent BLE and Wi-Fi Fast Transfer, local audio import/playback/conversion/export, and historical-library migration.
- Local speech recognition (WhisperKit and optional GigaAM v3 MLX), SpeakerKit diarization, voice identity confirmation/merge, processing history, cancellation, and checkpoint recovery.
- MLX-only Qwen3.5 4B/9B text and visual summaries, recording assistant, library search, custom summary formats, and PDF/TXT export.
- Opt-in Mac conference & microphone capture, bilingual Russian/English UI, and automated release/relink/DMG verification pipeline.
