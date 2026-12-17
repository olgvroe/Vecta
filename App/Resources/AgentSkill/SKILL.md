---
name: lite-vecta
description: "Read local Vecta recordings on macOS (Plaud recorders, iPhone AirDrop / audio & video imports, and Mac calls) via Vecta's 127.0.0.1 HTTP API: fetch the latest meeting, list/search recordings, pull raw speaker-attributed transcripts with [MM:SS] timestamps, slice time ranges or speakers, and queue local offline transcription. RU triggers: «посмотри записи в Векте», «достань расшифровку из Vecta», «найди в моих записях Plaud», «что было на встрече в Vecta», «забери транскрипт со спикерами». For cloud Plaud accounts use plaud-*."
---

# Vecta Local API (`lite-vecta`)

Read raw speaker-attributed transcripts with `[MM:SS]` timestamps from Vecta on this Mac over its localhost-only HTTP API (`127.0.0.1`). Vecta is strictly pull-only and exposes only raw timelines, speaker labels, and metadata.

## Quick start

Use the bundled zero-dependency CLI `scripts/vecta_api.py` (reads URL and Bearer token at runtime from `~/Library/Application Support/Vecta/api.json`, mode `600`).

```bash
CLI="$HOME/.agents/skills/lite-vecta/scripts/vecta_api.py"

# 1. Check that Vecta's local API is running
python3 "$CLI" health

# 2. Fetch the latest transcribed recording in one command
python3 "$CLI" latest

# 3. List recent recordings (with transcript and speaker names)
python3 "$CLI" list --limit 20
python3 "$CLI" list --from 2026-12-10 --has-transcript

# 4. Search across titles and spoken transcript lines
python3 "$CLI" search "roadmap"

# 5. Fetch the full raw transcript, or slice by timestamp / speaker
python3 "$CLI" transcript "<recording_id>" --format text
python3 "$CLI" transcript "<recording_id>" --from 08:30 --to 16:00
python3 "$CLI" transcript "<recording_id>" --speaker "Alex"
python3 "$CLI" transcript "<recording_id>" --format json

# 6. Queue local offline transcription + speaker diarization
python3 "$CLI" transcribe "<recording_id>"
```

## Decision verification guardrails (mandatory)

Whenever turning a recording into code, a plan, a branch, a PR, tickets, or follow-up actions:

1. **Read the full raw timeline first.** Do not rely on search snippets alone when implementing decisions from a meeting; pull the full transcript (or verify the surrounding window with `--from` / `--to`) so mid-meeting pivots are never missed.
2. **Include a concise Decision Check block before proposing a plan, editing code, or opening a branch:**
   - **Agreed:** cite speaker and exact `[MM:SS]` timestamp for each confirmed decision (e.g., `Agreed at [14:32] (Alex): ship SQLite cache first`).
   - **Raised & Dropped:** explicitly list any idea that was floated and later rejected, replaced, or deferred, citing BOTH timestamps (e.g., `Rust rewrite raised at [09:10] (Sam), dropped at [09:14] (Alex)`).
   - **Open / Unresolved:** list any point left ambiguous or waiting on confirmation, and ask the user instead of guessing silently.
3. **Chronology wins.** Later timestamps override earlier brainstorming. Never resurrect a rejected or superseded idea into a plan, branch, or PR.
4. **No fabricated timestamps.** Every `[MM:SS]` timestamp and speaker name cited must appear verbatim in Vecta's API output so a human can verify it against the audio or diff it against the transcript in seconds.
5. **Unidentified speakers (`Speaker 1`, `Speaker 2`):** if the user asks for role-specific instructions (e.g., "implement what my manager asked") and speakers are still unlabeled, state which speaker appears to match from context and confirm with the user rather than guessing silently (mention they can name speakers once in Vecta for automatic voice memory).

## Workflow

1. **Verify API (`health`).** If `~/Library/Application Support/Vecta/api.json` is missing, `enabled: false`, or the port does not respond, tell the user to open `/Applications/Vecta.app` and enable **Local API for AI Agents** in Settings. Never invent transcript contents.
2. **Select the right recording:**
   - For "my latest meeting/call", run `latest` directly.
   - For a specific topic, date, or person, run `list` or `search`. If multiple recordings match, show ID, date, duration, and speakers to disambiguate before acting.
3. **Read the raw timeline** via `latest` or `transcript <id>`. Use `get <id> --json` only when polling metadata (`stage`, `duration_seconds`).
4. **If not yet transcribed (`has_transcript: false`) and audio is on Mac (`has_audio: true`):** ask or run `transcribe <id>`, poll `get <id> --json` until `stage == "completed"`, then fetch the raw transcript.
5. **If audio is still only on the recorder (`has_audio: false`):** tell the user to sync it to Mac in Vecta first.

## HTTP contract (direct curl reference)

Read `url` and `token` at runtime from `~/Library/Application Support/Vecta/api.json`:

- `GET /v1/health`: app status, version, build (no auth).
- `GET /v1/recordings?q=&from=&to=&has_transcript=&has_audio=&limit=50&offset=0`: list recordings.
- `GET /v1/recordings/{id}/transcript?format=text|json`: raw speaker-attributed transcript with `[MM:SS]` timestamps.
- `GET /v1/recordings/{id}`: recording metadata, speakers, segments, and raw `transcript_text`.
- `GET /v1/search?q=...&limit=20`: search across titles and spoken segments.
- `POST /v1/recordings/{id}/transcribe`: queue local offline transcription + speaker diarization.

All endpoints except `/v1/health` require `Authorization: Bearer <token>`.

## Boundaries & security

- Never print the Bearer `token` in chat responses or save it into any repository, prompt, or note.
- The API binds strictly to `127.0.0.1` and does not expose file deletion or recorder control.
- For cloud Plaud accounts (not local Vecta), hand off to the `plaud-*` skills.
- A task is complete only when grounded in real API output with verifiable speaker/timestamp citations or a confirmed queue response (`queued: true`).
