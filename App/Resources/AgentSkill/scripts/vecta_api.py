#!/usr/bin/env python3
"""Minimal zero-dependency CLI for Vecta's localhost HTTP API (127.0.0.1)."""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

DEFAULT_CONFIG = Path.home() / "Library/Application Support/Vecta/api.json"


def load_config(path: Path) -> tuple[str, str]:
    env_url = os.environ.get("VECTA_API_URL", "").strip().rstrip("/")
    env_token = os.environ.get("VECTA_API_TOKEN", "").strip()
    if env_url and env_token:
        return env_url, env_token
    if not path.exists():
        sys.exit(
            f"Error: Vecta API config not found ({path}). "
            "Open Vecta and enable 'Local API for AI Agents' in Settings."
        )
    data = json.loads(path.read_text(encoding="utf-8"))
    if not data.get("enabled"):
        sys.exit(
            "Error: Vecta local API is disabled (enabled=false in api.json). "
            "Open Vecta -> Settings -> AI Agents and enable it."
        )
    url = str(data.get("url", "")).rstrip("/")
    token = str(data.get("token", "")).strip()
    if not url or not token:
        sys.exit(f"Error: incomplete API config in {path}.")
    return url, token


def api_request(
    base_url: str,
    token: str,
    method: str,
    endpoint: str,
    params: dict[str, str] | None = None,
    payload: dict | None = None,
    expect_text: bool = False,
):
    url = base_url + endpoint
    if params:
        clean = {k: v for k, v in params.items() if v is not None and v != ""}
        if clean:
            url += "?" + urllib.parse.urlencode(clean)
    body = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if body is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8")
            return raw if expect_text else json.loads(raw)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        sys.exit(f"HTTP {exc.code} from Vecta API ({endpoint}): {detail}")
    except urllib.error.URLError as exc:
        sys.exit(
            f"Could not connect to Vecta API ({base_url}): {exc.reason}. "
            "Make sure Vecta.app is running."
        )


def fmt_duration(seconds: float) -> str:
    s = max(0, int(round(seconds or 0)))
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    return f"{h}:{m:02d}:{sec:02d}" if h else f"{m:02d}:{sec:02d}"


def parse_clock(raw: str | None) -> float | None:
    if raw is None:
        return None
    s = raw.strip()
    if not s:
        return None
    parts = s.split(":")
    try:
        if len(parts) == 1:
            return float(parts[0])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
    except ValueError:
        pass
    sys.exit(f"Error: invalid timestamp '{raw}'. Use MM:SS, HH:MM:SS, or seconds.")


def filter_segments(
    segments: list[dict],
    from_sec: float | None,
    to_sec: float | None,
    speaker: str | None,
) -> list[dict]:
    sp_needle = (speaker or "").strip().casefold()
    out = []
    for seg in segments:
        start = float(seg.get("start", 0) or 0)
        end = float(seg.get("end", start) or start)
        if from_sec is not None and end < from_sec:
            continue
        if to_sec is not None and start > to_sec:
            continue
        if sp_needle and sp_needle not in str(seg.get("speaker", "")).casefold():
            continue
        out.append(seg)
    return out


def render_transcript(
    data: dict,
    fmt: str,
    from_sec: float | None,
    to_sec: float | None,
    speaker: str | None,
) -> None:
    segments = data.get("segments") or []
    filtered = filter_segments(segments, from_sec, to_sec, speaker)
    if fmt == "json":
        out = dict(data)
        if from_sec is not None or to_sec is not None or speaker:
            out["segments"] = filtered
            out["transcript_text"] = "\n".join(
                f"[{fmt_duration(s.get('start', 0))}] {s.get('speaker', 'Speaker')}: {s.get('text', '')}"
                for s in filtered
            )
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return

    title = data.get("title", data.get("id", "Recording"))
    created = data.get("created_at", "")
    dur = fmt_duration(data.get("duration_seconds", 0))
    speakers = [s.get("name", "") for s in (data.get("speakers") or []) if s.get("name")]
    print(f"# {title}")
    print(f"ID: {data.get('id', '')} | Date: {created} | Duration: {dur}")
    if speakers:
        print("Speakers: " + ", ".join(speakers))
    print()
    if filtered:
        for seg in filtered:
            print(f"[{fmt_duration(seg.get('start', 0))}] {seg.get('speaker', 'Speaker')}: {seg.get('text', '')}")
    elif not segments and (data.get("transcript_text") or "").strip():
        print(data["transcript_text"])
    else:
        print("(No matching transcript segments.)")


def cmd_health(args):
    url, token = load_config(Path(args.config))
    data = api_request(url, token, "GET", "/v1/health")
    print(json.dumps(data, ensure_ascii=False, indent=2))


def cmd_list(args):
    url, token = load_config(Path(args.config))
    params = {
        "q": args.q,
        "from": args.date_from,
        "to": args.date_to,
        "limit": str(args.limit),
        "offset": str(args.offset),
    }
    if args.has_transcript:
        params["has_transcript"] = "true"
    if args.has_audio:
        params["has_audio"] = "true"
    data = api_request(url, token, "GET", "/v1/recordings", params=params)
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    recs = data.get("recordings", [])
    print(f"Total recordings: {data.get('total', len(recs))} (showing {len(recs)})")
    for r in recs:
        flags = []
        if r.get("has_transcript"):
            flags.append("transcript")
        if not r.get("has_audio"):
            flags.append("on-recorder-only")
        speakers = ", ".join(r.get("speakers") or [])
        sp_part = f" | speakers: {speakers}" if speakers else ""
        print(
            f"- [{r['id']}] {r['title']} | {r['created_at']} | "
            f"{fmt_duration(r.get('duration_seconds', 0))} | {', '.join(flags) or 'audio-only'}{sp_part}"
        )


def cmd_latest(args):
    url, token = load_config(Path(args.config))
    params = {"limit": "1", "offset": "0"}
    if not args.any_recording:
        params["has_transcript"] = "true"
    listing = api_request(url, token, "GET", "/v1/recordings", params=params)
    recs = listing.get("recordings") or []
    if not recs:
        sys.exit("No matching recordings found in Vecta.")
    rec = recs[0]
    if not rec.get("has_transcript"):
        if args.format == "json":
            print(json.dumps(rec, ensure_ascii=False, indent=2))
        else:
            print(f"Latest recording has no transcript yet: [{rec['id']}] {rec['title']} ({rec['created_at']})")
            if rec.get("has_audio"):
                print(f"Queue transcription with: python3 {Path(__file__).name} transcribe {rec['id']}")
            else:
                print("Audio is still on the recorder; sync it to Mac in Vecta first.")
        return
    eid = urllib.parse.quote(rec["id"], safe="")
    data = api_request(url, token, "GET", f"/v1/recordings/{eid}/transcript", params={"format": "json"})
    render_transcript(
        data,
        args.format,
        parse_clock(args.slice_from),
        parse_clock(args.slice_to),
        args.speaker,
    )


def cmd_get(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    data = api_request(url, token, "GET", f"/v1/recordings/{eid}")
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    render_transcript(data, "text", None, None, None)


def cmd_transcript(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    from_sec = parse_clock(args.slice_from)
    to_sec = parse_clock(args.slice_to)
    if args.format == "text" and from_sec is None and to_sec is None and not args.speaker:
        text = api_request(
            url,
            token,
            "GET",
            f"/v1/recordings/{eid}/transcript",
            params={"format": "text"},
            expect_text=True,
        )
        print(text)
        return
    data = api_request(url, token, "GET", f"/v1/recordings/{eid}/transcript", params={"format": "json"})
    render_transcript(data, args.format, from_sec, to_sec, args.speaker)


def cmd_search(args):
    url, token = load_config(Path(args.config))
    data = api_request(
        url,
        token,
        "GET",
        "/v1/search",
        params={"q": args.query, "limit": str(args.limit)},
    )
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    results = data.get("results", [])
    print(f"Matches for '{args.query}': {len(results)}")
    for item in results:
        print(f"\n- [{item['id']}] {item['title']} ({item['created_at']})")
        for m in item.get("matches") or []:
            print(f"  [{fmt_duration(m.get('start', 0))}] {m.get('speaker', 'Speaker')}: {m.get('text', '')}")


def cmd_transcribe(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    data = api_request(
        url,
        token,
        "POST",
        f"/v1/recordings/{eid}/transcribe",
        payload={},
    )
    print(json.dumps(data, ensure_ascii=False, indent=2))


def main():
    parser = argparse.ArgumentParser(description="CLI for Vecta's localhost API")
    parser.add_argument("--config", default=str(DEFAULT_CONFIG), help="Path to api.json")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_health = sub.add_parser("health", help="Check Vecta API availability")
    p_health.set_defaults(func=cmd_health)

    p_list = sub.add_parser("list", help="List recordings")
    p_list.add_argument("--q", help="Filter by recording title")
    p_list.add_argument("--from", dest="date_from", help="Start date (YYYY-MM-DD or ISO-8601)")
    p_list.add_argument("--to", dest="date_to", help="End date (YYYY-MM-DD or ISO-8601)")
    p_list.add_argument("--has-transcript", action="store_true", help="Only transcribed recordings")
    p_list.add_argument("--has-audio", action="store_true", help="Only recordings downloaded on Mac")
    p_list.add_argument("--limit", type=int, default=30)
    p_list.add_argument("--offset", type=int, default=0)
    p_list.add_argument("--json", action="store_true")
    p_list.set_defaults(func=cmd_list)

    p_latest = sub.add_parser("latest", help="Fetch the latest transcribed recording in one command")
    p_latest.add_argument("--any", dest="any_recording", action="store_true", help="Include untranscribed recordings")
    p_latest.add_argument("--from", dest="slice_from", help="Start timestamp filter (MM:SS or HH:MM:SS)")
    p_latest.add_argument("--to", dest="slice_to", help="End timestamp filter (MM:SS or HH:MM:SS)")
    p_latest.add_argument("--speaker", help="Filter lines by speaker name substring")
    p_latest.add_argument("--format", choices=["text", "json"], default="text")
    p_latest.set_defaults(func=cmd_latest)

    p_get = sub.add_parser("get", help="Get recording metadata, speakers, and raw transcript")
    p_get.add_argument("id", help="Recording ID from list/search")
    p_get.add_argument("--json", action="store_true")
    p_get.set_defaults(func=cmd_get)

    p_tr = sub.add_parser("transcript", help="Fetch raw speaker-attributed transcript with timestamps")
    p_tr.add_argument("id", help="Recording ID")
    p_tr.add_argument("--from", dest="slice_from", help="Start timestamp filter (MM:SS or HH:MM:SS)")
    p_tr.add_argument("--to", dest="slice_to", help="End timestamp filter (MM:SS or HH:MM:SS)")
    p_tr.add_argument("--speaker", help="Filter lines by speaker name substring")
    p_tr.add_argument("--format", choices=["text", "json"], default="text")
    p_tr.set_defaults(func=cmd_transcript)

    p_search = sub.add_parser("search", help="Search recording titles and spoken segments")
    p_search.add_argument("query", help="Search query")
    p_search.add_argument("--limit", type=int, default=20)
    p_search.add_argument("--json", action="store_true")
    p_search.set_defaults(func=cmd_search)

    p_run = sub.add_parser("transcribe", help="Queue local offline transcription + speaker diarization")
    p_run.add_argument("id", help="Recording ID (audio must already be on Mac)")
    p_run.set_defaults(func=cmd_transcribe)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
