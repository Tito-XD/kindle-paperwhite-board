"""Project Agent Screen /v1/status onto the Kindle's public display fields."""

import math
import re
import unicodedata


_SOURCES = frozenset((
    "codex", "claude", "kimi", "workbuddy", "zcode", "opencode", "cursor",
    "mimo", "zed", "gemini", "copilot", "antigravity", "grok", "nowledge",
))
_MODES = ("work", "idle", "quiet", "away", "recap", "paused", "offline")
_PRIORITY = {"approval": 0, "question": 1, "error": 2}
_DETAIL_KIND = {"approval": "approval", "question": "question", "error": "error", "working": "step"}
_GUARDIAN = re.compile(r"Guardian review(?: [a-f0-9-]{4,}){0,2}", re.I)


def _object(value):
    return value if isinstance(value, dict) else {}


def _text(value, limit):
    if not isinstance(value, str):
        return ""
    # Collapse layout whitespace and strip control/bidi marks. Preserve emoji joins.
    line = " ".join(value[:limit * 4].split())
    line = "".join(c for c in line if c == "\u200d" or unicodedata.category(c) not in ("Cc", "Cf", "Cs"))
    return line if len(line) <= limit else line[:limit - 1].rstrip() + "…"


def _number(n, low=0, high=2**31 - 1):
    # bool is an int in Python. Reject it, strings, NaN and infinities alike.
    return type(n) in (int, float) and low <= n <= high


def _count(n):
    return _number(n) and n == int(n)


def _totals(values, completed_key, seconds_key, minutes_key):
    result = {}
    completed = values.get(completed_key)
    seconds = values.get(seconds_key)
    if _count(completed):
        result[completed_key] = int(completed)
    if _number(seconds):
        result[minutes_key] = int(seconds // 60)
    return result


def _pages(rows, show_title):
    pages = []
    if not isinstance(rows, list):
        return pages
    for row in rows[:6]:
        if not isinstance(row, dict):
            continue
        source = _text(row.get("source"), 32).lower()
        title = _text(row.get("title"), 128)
        if source == "codex" and (
            row.get("agent_kind") == "guardian" or row.get("thread_source") == "guardian_review"
            or _GUARDIAN.fullmatch(title)
        ):
            continue
        state = row.get("state")
        if state == "waiting":
            state = "approval"
        if state not in ("approval", "question", "error", "working", "done", "idle", "offline"):
            state = "unknown"
        project = row.get("project")
        if isinstance(project, str):
            project = project.replace("\\", "/").rstrip("/").rsplit("/", 1)[-1]
        detail = ""
        if state in _DETAIL_KIND and row.get("detail_kind") == _DETAIL_KIND[state]:
            detail = _text(row.get("detail"), 256)
        page = {
            "source": source if source in _SOURCES else "unknown",
            "state": state, "project": _text(project, 48),
            "title": title if show_title else "", "detail": detail,
        }
        elapsed = row.get("elapsed_seconds")
        if _number(elapsed):
            page["elapsed_minutes"] = int(elapsed // 60)
        plan = _object(row.get("progress"))
        completed, total = plan.get("completed"), plan.get("total")
        if state in ("working", "done") and plan.get("kind") == "plan" and _count(completed):
            if total is None:
                page["completed"] = int(completed)
            elif _count(total) and total > 0 and completed <= total:
                page.update(completed=int(completed), total=int(total))
        pages.append(page)
    # Keep the bridge's order within a priority, including pinned requests.
    return sorted(pages, key=lambda page: _PRIORITY.get(page["state"], 3))


def _stats(value, private):
    stats = _totals(value, "completed_today", "today_seconds", "today_minutes")
    sources = []
    if not private:
        for source, raw in _object(value.get("per_source")).items():
            if source not in _SOURCES:
                continue
            totals = _totals(_object(raw), "completed", "seconds", "minutes")
            if totals:
                sources.append(dict(source=source, **totals))
        sources.sort(key=lambda s: (-s.get("minutes", -1), -s.get("completed", -1), s["source"]))
    if stats or sources:
        stats["per_source"] = sources
    return stats


def _percentages(sample):
    return {key: math.floor(sample[key] + 0.5) for key in ("cpu", "memory")
            if _number(sample.get(key), 0, 100)}


def _metrics(value, now):
    metrics = _percentages(value)
    rows = value.get("history")
    if not metrics or not isinstance(rows, list) or not _number(now, 1, 253402300799):
        return metrics
    # Twelve 15-second buckets, oldest first. Keep gaps, never invent a zero.
    latest = {}
    for row in rows[:180]:
        sample = _object(row)
        at = sample.get("at")
        if not _number(at, 0, now) or now - at >= 180:
            continue
        index = 11 - int((now - at) // 15)
        point = _percentages(sample)
        if point and (index not in latest or at >= latest[index][0]):
            latest[index] = (at, point)
    if latest:
        metrics["history"] = [latest[i][1] if i in latest else {} for i in range(12)]
    return metrics


def _weather(value):
    if (value.get("enabled") is not True or value.get("usable") is not True
            or value.get("stale") is True or value.get("fresh") is False
            or value.get("status") in ("stale", "unavailable", "disabled")):
        return ""
    current = _object(value.get("current"))
    temp = current.get("temperature_c")
    if not _number(temp, -100, 80):
        return ""
    city = _text(_object(value.get("city")).get("name"), 24)
    condition = _text(current.get("condition"), 16)
    return " ".join(part for part in (city, condition, f"{math.floor(temp + 0.5)}°") if part)


def compact(payload):
    """Return a detached, timestamp-free snapshot. Reject unsupported envelopes."""
    raw = _object(payload)
    view = raw.get("view")
    if not _count(raw.get("version")) or raw["version"] != 1 or not isinstance(view, dict):
        raise ValueError("Expected Agent Screen /v1/status version 1")
    presence = _object(view.get("presence"))
    mode = view.get("mode")
    if mode not in _MODES:
        mode = "unknown"
    fresh = view.get("source_fresh") is True and view.get("display_hold", False) is False
    blocked = (view.get("paused", False) is not False or presence.get("locked", False) is not False
               or presence.get("away", False) is not False or presence.get("available", True) is not True)
    if not fresh:
        mode = "offline"
    elif blocked and mode != "away":
        mode = "paused"
    private = mode in ("paused", "away", "offline", "unknown")
    result = {"mode": mode, "pages": []}
    if mode == "work":
        visible = _object(raw.get("settings")).get("show_title", True) is True
        result["pages"] = _pages(view.get("pages"), visible)
    if mode in ("away", "recap"):
        summary = _object(view.get("summary"))
        result.update(_totals(summary, "done", "away_seconds", "away_minutes"))
        if _count(summary.get("needs_you")):
            result["needs_you"] = int(summary["needs_you"])
    if (fresh and mode != "offline" and view.get("statistics_live") is True
            and view.get("statistics_unavailable", False) is False):
        stats = _stats(_object(view.get("stats")), private)
        if stats:
            result["stats"] = stats
    if not private and len(result["pages"]) <= 1:
        metrics = _metrics(_object(view.get("metrics")), view.get("now"))
        if metrics:
            result["metrics"] = metrics
    weather = _weather(_object(view.get("weather")))
    if weather:
        result["weather"] = weather
    return result
