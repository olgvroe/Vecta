# Changelog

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
