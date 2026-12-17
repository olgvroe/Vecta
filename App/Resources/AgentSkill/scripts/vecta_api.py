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
            f"Ошибка: конфиг Vecta API не найден ({path}). "
            "Запусти Vecta (build 81+) и включи «Локальный API для ИИ-агентов» в Настройках."
        )
    data = json.loads(path.read_text(encoding="utf-8"))
    if not data.get("enabled"):
        sys.exit(
            "Ошибка: локальный API Vecta сейчас выключен (enabled=false в api.json). "
            "Открой Vecta -> Настройки -> Локальный API для ИИ-агентов."
        )
    url = str(data.get("url", "")).rstrip("/")
    token = str(data.get("token", "")).strip()
    if not url or not token:
        sys.exit(f"Ошибка: неполный конфиг API в {path}.")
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
        sys.exit(f"HTTP {exc.code} от Vecta API ({endpoint}): {detail}")
    except urllib.error.URLError as exc:
        sys.exit(
            f"Не удалось подключиться к Vecta API ({base_url}): {exc.reason}. "
            "Проверь, что приложение Vecta запущено."
        )


def fmt_duration(seconds: float) -> str:
    s = max(0, int(round(seconds or 0)))
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    return f"{h}:{m:02d}:{sec:02d}" if h else f"{m}:{sec:02d}"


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
    print(f"Всего записей: {data.get('total', len(recs))} (показано {len(recs)})")
    for r in recs:
        flags = []
        if r.get("has_transcript"):
            flags.append("транскрипт")
        if r.get("has_summary"):
            flags.append("саммари")
        if not r.get("has_audio"):
            flags.append("только на диктофоне")
        speakers = ", ".join(r.get("speakers") or [])
        sp_part = f" | спикеры: {speakers}" if speakers else ""
        print(
            f"- [{r['id']}] {r['title']} | {r['created_at']} | "
            f"{fmt_duration(r.get('duration_seconds', 0))} | {', '.join(flags) or 'аудио на Mac'}{sp_part}"
        )


def cmd_get(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    data = api_request(url, token, "GET", f"/v1/recordings/{eid}")
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    print(f"# {data.get('title', args.id)}")
    print(f"ID: {data.get('id')} | Дата: {data.get('created_at')} | Длительность: {fmt_duration(data.get('duration_seconds', 0))}")
    speakers = [s.get("name", "") for s in data.get("speakers") or []]
    if speakers:
        print("Спикеры: " + ", ".join(speakers))
    summary = data.get("summary")
    if isinstance(summary, dict) and summary.get("text"):
        print("\n## Саммари\n")
        print(summary["text"])
    transcript = data.get("transcript_text") or ""
    if transcript:
        print("\n## Расшифровка\n")
        print(transcript)
    else:
        print("\n(Расшифровка пока отсутствует.)")


def cmd_transcript(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    if args.format == "json":
        data = api_request(url, token, "GET", f"/v1/recordings/{eid}/transcript", params={"format": "json"})
        print(json.dumps(data, ensure_ascii=False, indent=2))
    else:
        text = api_request(
            url, token, "GET", f"/v1/recordings/{eid}/transcript",
            params={"format": "text"}, expect_text=True
        )
        print(text)


def cmd_search(args):
    url, token = load_config(Path(args.config))
    data = api_request(
        url, token, "GET", "/v1/search",
        params={"q": args.query, "limit": str(args.limit)}
    )
    if args.json:
        print(json.dumps(data, ensure_ascii=False, indent=2))
        return
    results = data.get("results", [])
    print(f"Найдено записей по «{args.query}»: {len(results)}")
    for item in results:
        print(f"\n- [{item['id']}] {item['title']} ({item['created_at']})")
        for m in item.get("matches") or []:
            print(f"  [{fmt_duration(m.get('start', 0))}] {m.get('speaker', 'Спикер')}: {m.get('text', '')}")


def cmd_transcribe(args):
    url, token = load_config(Path(args.config))
    eid = urllib.parse.quote(args.id, safe="")
    data = api_request(
        url, token, "POST", f"/v1/recordings/{eid}/transcribe",
        payload={"summary": bool(args.summary)}
    )
    print(json.dumps(data, ensure_ascii=False, indent=2))


def main():
    parser = argparse.ArgumentParser(description="CLI для локального API Vecta")
    parser.add_argument("--config", default=str(DEFAULT_CONFIG), help="Путь к api.json")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_health = sub.add_parser("health", help="Проверить доступность API")
    p_health.set_defaults(func=cmd_health)

    p_list = sub.add_parser("list", help="Список записей")
    p_list.add_argument("--q", help="Фильтр по заголовку")
    p_list.add_argument("--from", dest="date_from", help="С даты (YYYY-MM-DD или ISO-8601)")
    p_list.add_argument("--to", dest="date_to", help="По дату (YYYY-MM-DD или ISO-8601)")
    p_list.add_argument("--has-transcript", action="store_true", help="Только с расшифровкой")
    p_list.add_argument("--has-audio", action="store_true", help="Только скачанные на Mac")
    p_list.add_argument("--limit", type=int, default=30)
    p_list.add_argument("--offset", type=int, default=0)
    p_list.add_argument("--json", action="store_true")
    p_list.set_defaults(func=cmd_list)

    p_get = sub.add_parser("get", help="Полная карточка записи (транскрипт, спикеры, саммари)")
    p_get.add_argument("id", help="ID записи из list/search")
    p_get.add_argument("--json", action="store_true")
    p_get.set_defaults(func=cmd_get)

    p_tr = sub.add_parser("transcript", help="Только транскрипт со спикерами")
    p_tr.add_argument("id", help="ID записи")
    p_tr.add_argument("--format", choices=["text", "json"], default="text")
    p_tr.set_defaults(func=cmd_transcript)

    p_search = sub.add_parser("search", help="Поиск по транскриптам, заголовкам и саммари")
    p_search.add_argument("query", help="Поисковый запрос")
    p_search.add_argument("--limit", type=int, default=20)
    p_search.add_argument("--json", action="store_true")
    p_search.set_defaults(func=cmd_search)

    p_run = sub.add_parser("transcribe", help="Поставить локальную запись в очередь на расшифровку")
    p_run.add_argument("id", help="ID записи (аудио должно быть на Mac)")
    p_run.add_argument("--summary", action="store_true", help="Сделать также саммари (по умолчанию только расшифровка + спикеры)")
    p_run.set_defaults(func=cmd_transcribe)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
