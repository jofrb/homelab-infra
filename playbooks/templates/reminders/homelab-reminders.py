#!/usr/bin/env python3
"""homelab-reminders: check scheduled due dates and push alerts to ntfy.sh.

Reads reminder definitions from /etc/homelab-reminders/reminders.json (managed
by Ansible via playbooks/reminders.yml), tracks sent milestones in
/var/lib/homelab-reminders/state.json, and sends notifications to ntfy.sh using
NTFY_TOPIC from the environment or /etc/homelab-reminders/reminders.env.

Commands / flags:
  homelab-reminders              Check reminders and send any due alerts
  homelab-reminders --status     Print configured reminders and next alert dates
  homelab-reminders --dry-run    Show alerts that would be sent without sending
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import socket
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

DEFAULT_CONFIG = "/etc/homelab-reminders/reminders.json"
DEFAULT_ENV = "/etc/homelab-reminders/reminders.env"
DEFAULT_STATE = "/var/lib/homelab-reminders/state.json"
NTFY_BASE_URL = "https://ntfy.sh"
HTTP_TIMEOUT_SEC = 15
HTTP_RETRIES = 3


def fail(message: str) -> SystemExit:
    return SystemExit(f"homelab-reminders: {message}")


def parse_iso_date(raw: str, label: str) -> datetime.date:
    try:
        return datetime.date.fromisoformat(raw)
    except (TypeError, ValueError) as exc:
        raise fail(f"invalid ISO date for {label}: {raw!r}") from exc


def parse_warn_days(raw: Any, label: str) -> list[int]:
    if not isinstance(raw, list):
        raise fail(f"{label} must be a list of non-negative integers")
    days: set[int] = set()
    for val in raw:
        if isinstance(val, bool) or not isinstance(val, int) or val < 0:
            raise fail(f"invalid warn_days value in {label}: {val!r}")
        days.add(val)
    return sorted(days)


def parse_positive_int(raw: Any, label: str) -> int:
    if isinstance(raw, bool) or not isinstance(raw, int) or raw < 1:
        raise fail(f"{label} must be a positive integer, got {raw!r}")
    return raw


def load_config(path: Path) -> tuple[list[int], int, list[dict[str, Any]]]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise fail(f"missing config file: {path}") from exc
    except (OSError, json.JSONDecodeError) as exc:
        raise fail(f"failed to read config {path}: {exc}") from exc

    if not isinstance(data, dict):
        raise fail(f"config {path} must be a JSON object")

    default_warn_days = parse_warn_days(
        data.get("default_warn_days", [14, 5, 2, 1]),
        "default_warn_days",
    )
    overdue_interval_days = parse_positive_int(
        data.get("overdue_interval_days", 2),
        "overdue_interval_days",
    )
    raw_items = data.get("items", [])
    if not isinstance(raw_items, list):
        raise fail("items must be a list")

    items: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    for idx, item in enumerate(raw_items):
        if not isinstance(item, dict):
            raise fail(f"items[{idx}] must be an object")
        item_id = str(item.get("id", "")).strip()
        title = str(item.get("title", "")).strip()
        due_str = str(item.get("due", "")).strip()
        message = str(item.get("message", "")).strip()
        if not item_id:
            raise fail(f"items[{idx}] is missing id")
        if item_id in seen_ids:
            raise fail(f"duplicate reminder id: {item_id!r}")
        seen_ids.add(item_id)
        if not title:
            raise fail(f"reminder {item_id!r} is missing title")
        due_date = parse_iso_date(due_str, f"reminder {item_id!r} due")
        if not message:
            raise fail(f"reminder {item_id!r} is missing message")
        warn_days = (
            parse_warn_days(item["warn_days"], f"reminder {item_id!r} warn_days")
            if "warn_days" in item and item["warn_days"] is not None
            else default_warn_days
        )
        items.append(
            {
                "id": item_id,
                "title": title,
                "due": due_date.isoformat(),
                "due_date": due_date,
                "message": message,
                "warn_days": warn_days,
            }
        )

    return default_warn_days, overdue_interval_days, items


def load_ntfy_topic(env_path: Path) -> str:
    topic = os.environ.get("NTFY_TOPIC", "").strip()
    if topic:
        return topic
    if not env_path.is_file():
        return ""
    try:
        for line in env_path.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith("#") or "=" not in stripped:
                continue
            key, val = stripped.split("=", 1)
            if key.strip() == "NTFY_TOPIC":
                return val.strip().strip('"').strip("'")
    except OSError as exc:
        raise fail(f"failed to read env file {env_path}: {exc}") from exc
    return ""


def load_state(path: Path) -> dict[str, dict[str, Any]]:
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise fail(f"failed to read state file {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise fail(f"state file {path} must contain a JSON object")
    return data


def save_state(path: Path, state: dict[str, dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".state.", dir=path.parent)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(state, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.chmod(tmp_path, 0o640)
        os.replace(tmp_path, path)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def plural_days(count: int) -> str:
    return f"{count} day" if count == 1 else f"{count} days"


def evaluate_reminder(
    item: dict[str, Any],
    today: datetime.date,
    prev_entry: dict[str, Any] | None,
    overdue_interval_days: int = 2,
) -> tuple[dict[str, str] | None, dict[str, Any] | None]:
    """Return (notification_payload_or_None, next_state_entry_or_None)."""
    due_date: datetime.date = item["due_date"]
    due_str: str = item["due"]
    warn_days: list[int] = item["warn_days"]
    days_left = (due_date - today).days
    today_str = today.isoformat()

    # Ignore previous state if the reminder's due date was updated.
    prev = prev_entry if (prev_entry and prev_entry.get("due") == due_str) else None

    if days_left < 0:
        if prev and prev.get("last_sent") and (
            prev.get("last_milestone") == -1 or prev["last_sent"] >= due_str
        ):
            last_sent = parse_iso_date(prev["last_sent"], f"state {item['id']} last_sent")
            if (today - last_sent).days < overdue_interval_days:
                return None, prev
        status_label = f"OVERDUE by {plural_days(-days_left)}"
        payload = {
            "title": f"{item['title']} ({status_label})",
            "priority": "high",
            "tags": "rotating_light",
            "status_label": status_label,
        }
        next_state = {
            "due": due_str,
            "last_milestone": -1,
            "last_sent": today_str,
        }
        return payload, next_state

    if not warn_days or days_left > max(warn_days):
        return None, None

    milestone = min(d for d in warn_days if days_left <= d)
    last_milestone = prev.get("last_milestone") if prev else None
    if last_milestone is not None and milestone >= last_milestone:
        return None, prev

    if days_left == 0:
        status_label = "due TODAY"
        priority = "high"
        tags = "rotating_light"
    else:
        status_label = f"due in {plural_days(days_left)}"
        priority = "high" if days_left <= 7 else "default"
        tags = "warning" if days_left <= 7 else "calendar"

    payload = {
        "title": f"{item['title']} ({status_label})",
        "priority": priority,
        "tags": tags,
        "status_label": status_label,
    }
    next_state = {
        "due": due_str,
        "last_milestone": milestone,
        "last_sent": today_str,
    }
    return payload, next_state


def next_alert_label(
    item: dict[str, Any],
    today: datetime.date,
    prev_entry: dict[str, Any] | None,
    overdue_interval_days: int = 2,
) -> str:
    due_date: datetime.date = item["due_date"]
    due_str: str = item["due"]
    warn_days: list[int] = item["warn_days"]
    days_left = (due_date - today).days
    today_str = today.isoformat()
    prev = prev_entry if (prev_entry and prev_entry.get("due") == due_str) else None

    if days_left < 0:
        if prev and prev.get("last_sent") and (
            prev.get("last_milestone") == -1 or prev["last_sent"] >= due_str
        ):
            last_sent = parse_iso_date(prev["last_sent"], f"state {item['id']} last_sent")
            next_due = last_sent + datetime.timedelta(days=overdue_interval_days)
            if next_due > today:
                return next_due.isoformat()
        return today_str

    last_milestone = prev.get("last_milestone") if prev else None
    remaining = [
        d for d in warn_days if last_milestone is None or d < last_milestone
    ]
    if remaining:
        next_threshold = max(remaining)
        if days_left <= next_threshold:
            return today_str
        return (due_date - datetime.timedelta(days=next_threshold)).isoformat()

    if prev and prev.get("last_sent") and prev["last_sent"] >= due_str:
        last_sent = parse_iso_date(prev["last_sent"], f"state {item['id']} last_sent")
        return (last_sent + datetime.timedelta(days=overdue_interval_days)).isoformat()
    return (due_date + datetime.timedelta(days=1)).isoformat()


def format_body(host: str, item: dict[str, Any], status_label: str) -> str:
    return (
        f"Host: {host}\n"
        f"Due: {item['due']} ({status_label})\n\n"
        f"{item['message']}\n"
    )


def send_ntfy(topic: str, title: str, priority: str, tags: str, body: str) -> None:
    url = f"{NTFY_BASE_URL}/{topic}"
    headers = {
        "Title": title,
        "Priority": priority,
        "Tags": tags,
        "Content-Type": "text/plain; charset=utf-8",
    }
    data = body.encode("utf-8")

    last_err = "unknown error"
    for attempt in range(1, HTTP_RETRIES + 1):
        req = urllib.request.Request(url, data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT_SEC) as resp:
                resp.read()
                return
        except urllib.error.HTTPError as exc:
            # Never include the URL (which contains the secret ntfy topic).
            last_err = f"HTTP {exc.code} {exc.reason}"
        except urllib.error.URLError as exc:
            last_err = str(exc.reason)
        except OSError as exc:
            last_err = str(exc)

        if attempt < HTTP_RETRIES:
            time.sleep(2 * attempt)

    raise RuntimeError(f"ntfy.sh delivery failed after {HTTP_RETRIES} attempts: {last_err}")


def print_status(
    items: list[dict[str, Any]],
    state: dict[str, dict[str, Any]],
    today: datetime.date,
    overdue_interval_days: int = 2,
) -> None:
    if not items:
        print("No reminders configured.")
        return

    rows: list[tuple[str, str, str, str, str]] = [
        ("ID", "DUE", "DAYS LEFT", "NEXT ALERT", "LAST SENT")
    ]
    for item in items:
        prev = state.get(item["id"])
        matched_prev = prev if (prev and prev.get("due") == item["due"]) else None
        days_left = (item["due_date"] - today).days
        last_sent = matched_prev.get("last_sent", "never") if matched_prev else "never"
        rows.append(
            (
                item["id"],
                item["due"],
                str(days_left),
                next_alert_label(item, today, prev, overdue_interval_days),
                str(last_sent),
            )
        )

    widths = [max(len(row[i]) for row in rows) for i in range(len(rows[0]))]
    for row in rows:
        print("  ".join(col.ljust(widths[i]) for i, col in enumerate(row)).rstrip())


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="homelab-reminders",
        description="Check scheduled homelab reminders and notify via ntfy.sh.",
    )
    parser.add_argument(
        "--status",
        action="store_true",
        help="print configured reminders and exit without sending alerts",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="show notifications that would be sent without sending or updating state",
    )
    parser.add_argument(
        "--today",
        help="override today's UTC date (YYYY-MM-DD) for testing",
    )
    parser.add_argument("--config", default=DEFAULT_CONFIG, help="path to reminders.json")
    parser.add_argument("--env-file", default=DEFAULT_ENV, help="path to reminders.env")
    parser.add_argument("--state-file", default=DEFAULT_STATE, help="path to state.json")
    args = parser.parse_args(argv)

    today = (
        parse_iso_date(args.today, "--today")
        if args.today
        else datetime.datetime.now(datetime.timezone.utc).date()
    )
    _, overdue_interval_days, items = load_config(Path(args.config))
    state_path = Path(args.state_file)
    state = load_state(state_path)

    if args.status:
        print_status(items, state, today, overdue_interval_days)
        return 0

    topic = "" if args.dry_run else load_ntfy_topic(Path(args.env_file))
    if not args.dry_run and not topic:
        raise fail("NTFY_TOPIC is not set in environment or env file")

    host = socket.gethostname().split(".")[0] or "homelab"
    new_state: dict[str, dict[str, Any]] = {}
    failures = 0

    for item in items:
        item_id = item["id"]
        prev = state.get(item_id)
        payload, next_entry = evaluate_reminder(
            item, today, prev, overdue_interval_days
        )
        if payload is None:
            if next_entry is not None:
                new_state[item_id] = next_entry
            continue

        body = format_body(host, item, payload["status_label"])
        if args.dry_run:
            print(
                f"[dry-run] {item_id} | priority={payload['priority']} | "
                f"tags={payload['tags']} | title={payload['title']}"
            )
            print(body, end="")
            continue

        try:
            send_ntfy(
                topic=topic,
                title=payload["title"],
                priority=payload["priority"],
                tags=payload["tags"],
                body=body,
            )
        except RuntimeError as exc:
            failures += 1
            print(f"homelab-reminders: failed to notify {item_id}: {exc}", file=sys.stderr)
            if prev is not None and prev.get("due") == item["due"]:
                new_state[item_id] = prev
            continue

        print(f"Notified {item_id}: {payload['title']}")
        if next_entry is not None:
            new_state[item_id] = next_entry

    if not args.dry_run and new_state != state:
        save_state(state_path, new_state)

    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
