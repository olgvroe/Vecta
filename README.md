# Vecta 1.1.0

**I accidentally invented Meat Proxy 2.0.**

Clip a smart voice recorder to your collar, walk into a meeting, nod thoughtfully, say *"great point"* twice, and walk back to your Mac. Vecta pulls the recording over Wi-Fi or Bluetooth automatically, transcribes it offline on Apple Silicon, figures out who said what, and hands the whole conversation straight to your AI agent. By the time you pour a coffee, your agent is already opening the PR. You are now a hardware-accelerated flesh relay for real-life conversations.

[Download Latest Vecta (.dmg)](https://github.com/olgvroe/Vecta/releases/latest)
· [Download 1080p Film](https://github.com/olgvroe/Vecta/releases/download/v1.0.0/Vecta-1.0-EN-3D.mp4)
· [Changelog](CHANGELOG.md)

https://github.com/user-attachments/assets/88f0bef5-6193-4b90-8ad5-984c588a479f

> Free and open source for Apple Silicon Macs (macOS 15+). No cloud servers, no subscriptions, no bots joining your calls.

---

## Install in 30 seconds (no Terminal, no `sudo`)

1. Download the latest **`Vecta-*-macOS-arm64.dmg`** from [GitHub Releases](https://github.com/olgvroe/Vecta/releases/latest).
2. Double-click the `.dmg` and drag **Vecta** into **Applications**.
3. Open **Vecta** from Applications.

That's it. No Homebrew, no `sudo`, no accounts, no config files.

*(Quick macOS note: Vecta is independent open-source software and isn't Apple-notarized yet. On first launch, macOS may pause and ask for confirmation: open **System Settings → Privacy & Security**, click **Open Anyway**, and confirm **Open**. Full details and checksums are in [docs/INSTALL.md](docs/INSTALL.md).)*

---

## What it actually does

### 1. Walk back to your laptop. Everything is already there.
Finish a meeting and sit down at your Mac. Vecta detects your recorder over Bluetooth, switches large files to direct local Wi-Fi Fast Transfer, pulls everything onto your drive, and puts your Mac right back on its normal Wi-Fi network.

On a Zoom or Google Meet call instead? Vecta records it right on your Mac: everyone on the call plus your own mic, with zero awkward recording bots joining the room.

![Vecta All Recordings](docs/assets/screenshots/library.png)

### 2. Local transcription in 1 second, 0 MB RAM when idle
No cloud uploads and no 4 GB model hogging your RAM in the background. Vecta runs native Apple Silicon MLX speech models that start in about a second, split every utterance by speaker, and immediately release memory back to **0 MB** the moment a file finishes.

Save a colleague's voice once, and Vecta recognizes them automatically in future meetings. Every voice sample stays strictly on your Mac.

![Transcript with recognized speakers](docs/assets/screenshots/transcript.png)

### 3. You control every switch
Set how often Vecta syncs, turn on automatic Wi-Fi Fast Transfer for big recordings, or pick exactly what happens after sync: just download, transcribe with speakers only (skip summaries completely), or run the full pipeline.

Need to transcribe an existing recording or video? Record in iPhone Voice Memos and AirDrop it to your Mac, or drop MP3, M4A, MP4, MOV, WAV, AIFF, CAF, OGG, or Opus files straight onto the Vecta window (audio is extracted automatically from MP4/MOV) and run the whole queue in one click. You can also turn off background library indexing completely if you prefer zero background load.

![Settings Sync and Post-Sync Automation](docs/assets/screenshots/speakers.png)

### 4. Offline summaries & clean PDFs when people still want a doc
Need to send a brief to teammates? Local **Qwen 3.5** builds structured summaries and visual infographics in your own custom format and exports a clean PDF, 100% offline.

![Visual summary report](docs/assets/screenshots/visual-summary.png)

![Native PDF export](docs/assets/screenshots/pdf-export.png)

[Open sample exported PDF](docs/assets/sample-report.pdf)

### 5. Reports don't write code. Your agents do.
Every Vecta install ships with a built-in localhost API (`127.0.0.1`) and a bundled **Agent Skill** right inside the app.

Open **Settings → AI Agents**, click **Copy agent setup prompt**, and paste it into Claude Code, Codex, Antigravity, OpenCode, or any local agent you use. Your agent installs the skill, connects to your local Vecta API, and verifies access on its own.

![Connect AI Agents in Settings](docs/assets/screenshots/automation.png)

From that point on, you just talk to your agent:

> *"I just talked to my manager about my promotion. Grab the latest transcript from Vecta and start building what we agreed on."*

Your agent pulls the full speaker-attributed transcript straight from your Mac and gets to work. Zero copy-pasting.

> **Don't worry, Vecta won't accidentally rewrite production while you're still in the elevator.**
>
> Vecta is strictly pull-only (read-only for your transcripts). It never pushes commands to your agent, never kicks off background tasks on its own, and won't turn a sarcastic *"what if we rewrite everything in Rust?"* into a rogue PR before lunch. Nothing happens until **you** open your agent and tell it which recording to pull and what to do.
>
> Better yet, the Agent API hands over only the raw `[MM:SS]` speaker-attributed timeline (never compressed Qwen 3.5 summaries), and the bundled skill makes your agent run a **Decision Check** quoting both what was agreed and what got shot down with timestamps before touching a single line of code.

![Vecta and Claude Code local API workflow](docs/assets/screenshots/claude-code.png)

### 6. Built as a local platform for smart recorders
Right out of the box, Vecta works directly with **PLAUD** smart voice recorders (and works completely standalone for local audio files and Mac call recording, with no hardware or PLAUD account required). The architecture is built as an open local platform ready for new smart voice hardware.

*(Vecta is independent open-source software, not affiliated with or endorsed by PLAUD.)*

---

## Technical details (for the curious)

If you want to inspect the internals, wire up custom scripts, or audit the privacy model, here is everything under the hood.

### Local HTTP API (`127.0.0.1` only)

When enabled in **Settings → AI Agents**, Vecta listens only on loopback (`http://127.0.0.1:17420`) and stores a random Bearer token in `~/Library/Application Support/Vecta/api.json` (file mode `0600`). The token is never embedded in the setup prompt.

| Endpoint | Description |
| --- | --- |
| `GET /v1/health` | App status, version, and build number |
| `GET /v1/recordings` | List recordings (`q`, `from`, `to`, `has_transcript`, `has_audio`, `limit`, `offset`) with speaker names and status flags |
| `GET /v1/recordings/{id}` | Full recording metadata, speaker list, segments, and raw transcript |
| `GET /v1/recordings/{id}/transcript` | Clean raw transcript (`?format=json`, `text`, or `md`) with `[MM:SS]` timestamps and confirmed speaker names |
| `GET /v1/search?q=...` | Full-text search across recording titles and spoken segments |
| `POST /v1/recordings/{id}/transcribe` | Queue local offline transcription + speaker diarization for any downloaded recording |

Turning off **Library indexing and AI search** in **Settings → Processing** eliminates background indexing overhead while keeping the local Agent API fully operational.

### On-device MLX engines

Models are never bundled inside the `.dmg`. You install only the ones you want inside **Local AI**:

- **NVIDIA Parakeet TDT 0.6B v3 (MLX)** (CC-BY-4.0): default for English and 24 European languages, punctuated with word-level timestamps (~1 s cold start, ~1.5 GB peak RAM, **0 MB idle**).
- **Sber GigaAM v4 (MLX)** (MIT): Russian & English speech recognition (Zapformer E2E RNN-T, native FP16) with punctuation (~1 s cold start, ~0.7 GB peak RAM, **0 MB idle**).
- **SpeakerKit**: global speaker diarization and local voice embedding profiles shared by both engines.
- **Qwen 3.5 4B / 9B (MLX)**: optional local text summaries, visual summaries, and recording Q&A.

### Privacy & sandbox boundaries

- **Zero cloud inference:** audio, transcripts, summaries, voice profiles, and embeddings never leave your Mac for inference. There is no cloud fallback.
- **Network-denied inference workers:** both `VectaMLX` and `VectaSpeech` run inside a macOS `sandbox-exec` profile with `(deny network*)`.
- **Explicit network uses only:** one-time PLAUD Partner device provisioning (using your own authorized Partner credentials stored in macOS Keychain; cached BLE reconnect is local), explicit pinned Hugging Face model downloads verified by file size and SHA-256, and direct local Wi-Fi AP transfer from your recorder.

See [SECURITY.md](SECURITY.md) for responsible disclosure.

### Device support & requirements

- **Mac:** Apple Silicon (M1/M2/M3/M4), macOS 15 or later. Intel Macs and iOS/iPadOS are not supported.
- **Memory:** 8 GB unified memory for transcription + Qwen 3.5 4B; 16 GB recommended for Qwen 3.5 9B.
- **Verified hardware:** PLAUD NotePin S (direct BLE + pipelined multi-file Wi-Fi Fast Transfer, battery telemetry, previous-network restoration). Protocol adapters for Note, NotePin, and Note Pro are also included.
- **Standalone mode:** Drag & drop audio import and Mac conference capture work without any external recorder.

### Build from source

Requires Xcode 26.4+ (Swift 6.3+ and Metal toolchain), Python 3.9+, Git, `make`, and `curl`:

```sh
python3 -I Tools/release.py build dist/Vecta-1.0.0 --version 1.0.0 --build 100
```

This builds and verifies the native app, MLX and Speech workers, native audio codecs, LAME relink kit, and release `.dmg` without installing, downloading model weights, or publishing. See [docs/BUILD.md](docs/BUILD.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [docs/PROVENANCE.md](docs/PROVENANCE.md).

### License

Licensed under [Apache-2.0](LICENSE). Retains adaptations from the Apache-2.0 PinPoint baseline with [NOTICE](NOTICE) and provenance records. Third-party dependencies and model weights keep their own licenses; every release ships matching source, notices, and a working LAME relink kit ([docs/DEPENDENCIES.md](docs/DEPENDENCIES.md)).
