---
name: lite-vecta
description: "Read local Vecta recordings on macOS (Plaud recorders, local audio imports, and Mac calls) via Vecta's 127.0.0.1 HTTP API: list recordings, search transcripts, pull raw speaker-attributed transcripts with timestamps, and queue local offline transcription. RU triggers: «посмотри записи в Векте», «достань расшифровку из Vecta», «найди в моих записях Plaud», «что было на встрече в Vecta», «забери транскрипт со спикерами». For cloud Plaud accounts use plaud-*."
---

# Vecta Local API (`lite-vecta`)

Read local recordings from Vecta on this Mac (raw transcripts with speaker labels and timestamps, search, and local offline transcription) over Vecta's localhost-only HTTP API (`127.0.0.1`).

## Quick start

Use the bundled zero-dependency script `scripts/vecta_api.py`. It reads the base URL and Bearer token at runtime from `~/Library/Application Support/Vecta/api.json` (`chmod 600`).

```bash
CLI="$HOME/.agents/skills/lite-vecta/scripts/vecta_api.py"

# 1. Verify that Vecta's local API is running
python3 "$CLI" health

# 2. List recent recordings (with transcript and speaker flags)
python3 "$CLI" list --limit 20

# 3. Filter by date or transcript availability
python3 "$CLI" list --from 2026-12-10 --has-transcript

# 4. Search across transcripts and titles
python3 "$CLI" search "roadmap"

# 5. Fetch the full raw transcript with speaker names and [MM:SS] timestamps (primary source of truth)
python3 "$CLI" transcript "<recording_id>" --format text

# 6. Fetch structured JSON segments (exact start/end seconds, speaker_id, speaker, text)
python3 "$CLI" transcript "<recording_id>" --format json

# 7. Queue local transcription + speaker diarization only (no summary)
python3 "$CLI" transcribe "<recording_id>"
```

## Source-of-truth & decision guardrails (mandatory)

Follow these rules whenever turning a meeting or recording into code, a plan, a branch, a PR, tickets, or action items:

1. **Raw timeline is the single source of truth.** Always fetch the full raw transcript via `transcript <id> --format text` (or `--format json` when you need exact second offsets). Never code, plan, or open a branch from a compressed local summary (such as a local Qwen 3.5 recap); local summaries exist only for quick casual reading inside the app, never as an engineering spec.
2. **Cite both agreements AND rejected/dropped ideas with exact timestamps and speakers.** Before proposing a plan, editing code, or opening a branch from a conversation, include a short **Decision Check** block grounded in the transcript:
   - **Agreed:** quote the speaker and `[MM:SS]` timestamp where each decision was actually confirmed (e.g., `Agreed at [14:32] (Alex): ship SQLite cache first`).
   - **Raised & Dropped / Rejected:** explicitly list ideas that were floated and later rejected, replaced, or deferred, citing BOTH timestamps (e.g., `Rust rewrite raised at [09:10] (Sam), dropped at [09:14] (Alex)`).
3. **Chronology wins.** Later timestamps override earlier brainstorming. Never resurrect a rejected or superseded option in the plan, code, or PR.
4. **No bluffing on timestamps.** Every `[MM:SS]` timestamp and speaker name you cite must match an actual line returned by Vecta's API so a human can verify it against the audio or diff it against the transcript in seconds.

## Workflow

1. **Check API health (`health`).** If `~/Library/Application Support/Vecta/api.json` is missing, `enabled: false`, or the port does not respond, tell the user to open `/Applications/Vecta.app` and enable **Local API for AI Agents** in Settings. Never invent recording contents.
2. **Locate the recording** with `list` (by date/title) or `search` (by spoken words). If multiple recordings match, show their ID, date, and duration or pick the clearest match from context.
3. **Read the raw speaker timeline** via `transcript <id> --format text` (or `transcript <id> --format json` for exact segment bounds). Only use `get <id> --json` if you explicitly need recording metadata (`stage`, `duration_seconds`, `speakers`).
4. **If not yet transcribed (`has_transcript: false`) and audio is on Mac (`has_audio: true`):** ask or run `transcribe <id>` (defaults to transcription + speaker diarization only, with `summary: false`). Poll `get <id> --json` until `stage == "completed"`, then read the raw transcript.
5. **If audio is still only on the recorder (`has_audio: false`):** tell the user to sync the recording to Mac in Vecta first.

## HTTP contract (direct curl reference)

Read `url` and `token` at runtime from `~/Library/Application Support/Vecta/api.json` (never print the token or commit it anywhere):

- `GET /v1/health`: app status, version, build (no auth required).
- `GET /v1/recordings?q=&from=&to=&has_transcript=&has_audio=&limit=50&offset=0`: list recordings.
- `GET /v1/recordings/{id}/transcript?format=text|json`: raw speaker-attributed transcript with timestamps (preferred endpoint for agents).
- `GET /v1/recordings/{id}`: recording metadata, raw `transcript_text`, `segments`, `speakers` (and optional casual local `summary` if generated in-app).
- `GET /v1/search?q=...&limit=20`: search across recordings and spoken segments.
- `POST /v1/recordings/{id}/transcribe` with `{"summary": false}`: queue local transcription + speaker diarization only.

All endpoints except `/v1/health` require `Authorization: Bearer <token>`.

## Boundaries & security

- Never print the Bearer `token` in chat responses or save it into any repository, prompt, or note.
- The API listens strictly on `127.0.0.1` and does not expose file deletion or recorder management.
- If the user asks about cloud Plaud recordings (not local Vecta), hand off to the `plaud-*` skills.
- A task is complete only when grounded in real API output with verifiable speaker/timestamp citations or a confirmed transcription queue response (`queued: true`).
