#!/usr/bin/env python3
"""os-firmware-check: notify-only check for available BIOS/UEFI/NVMe firmware updates.

Queries fwupdmgr for pending firmware updates and sends an ntfy.sh reminder
without installing anything automatically. Firmware installation stays manual
(`sudo fwupdmgr update`).

Commands / flags:
  os-firmware-check              Refresh metadata, check updates, and notify if any exist
  os-firmware-check --status     Print pending firmware updates without refreshing or notifying
  os-firmware-check --dry-run    Show notification that would be sent without sending
  os-firmware-check --no-refresh Skip `fwupdmgr refresh` before checking updates
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

DEFAULT_ENV = "/etc/os-updates/updates.env"
NTFY_BASE_URL = "https://ntfy.sh"
HTTP_TIMEOUT_SEC = 15
HTTP_RETRIES = 3
# fwupdmgr returns exit code 2 (EXIT_NOTHING_TO_DO) when metadata is fresh or
# when no updates are available.
FWUPD_EXIT_NOTHING_TO_DO = 2


def fail(message: str) -> SystemExit:
    return SystemExit(f"os-firmware-check: {message}")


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


def refresh_metadata() -> None:
    proc = subprocess.run(
        ["fwupdmgr", "refresh"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode not in (0, FWUPD_EXIT_NOTHING_TO_DO):
        detail = (proc.stderr or proc.stdout).strip()
        print(
            f"os-firmware-check: warning: fwupdmgr refresh exited {proc.returncode}: {detail}",
            file=sys.stderr,
        )


def query_updates() -> list[dict[str, str]]:
    proc = subprocess.run(
        ["fwupdmgr", "get-updates", "--no-unreported-check", "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode == FWUPD_EXIT_NOTHING_TO_DO:
        return []
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise fail(f"fwupdmgr get-updates failed (rc={proc.returncode}): {detail}")

    try:
        payload: dict[str, Any] = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise fail(f"failed to parse fwupdmgr JSON output: {exc}") from exc

    updates: list[dict[str, str]] = []
    for device in payload.get("Devices", []):
        if not isinstance(device, dict):
            continue
        releases = device.get("Releases") or []
        if not isinstance(releases, list) or not releases:
            continue
        latest = releases[0] if isinstance(releases[0], dict) else {}
        updates.append(
            {
                "name": str(device.get("Name") or "unknown device").strip(),
                "current": str(device.get("Version") or "unknown").strip(),
                "target": str(latest.get("Version") or "unknown").strip(),
                "urgency": str(latest.get("Urgency") or "").strip(),
                "summary": str(latest.get("Summary") or "").strip(),
            }
        )
    return updates


def format_update_lines(updates: list[dict[str, str]]) -> str:
    lines: list[str] = []
    for item in updates:
        line = f"- {item['name']}: {item['current']} -> {item['target']}"
        if item["urgency"]:
            line += f" (urgency: {item['urgency']})"
        if item["summary"]:
            line += f" — {item['summary']}"
        lines.append(line)
    return "\n".join(lines)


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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="os-firmware-check",
        description="Notify-only check for available firmware updates via fwupdmgr.",
    )
    parser.add_argument(
        "--status",
        action="store_true",
        help="print available firmware updates and exit without refreshing or notifying",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="print notification that would be sent without sending",
    )
    parser.add_argument(
        "--no-refresh",
        action="store_true",
        help="skip `fwupdmgr refresh` before checking for updates",
    )
    parser.add_argument(
        "--env-file",
        default=DEFAULT_ENV,
        help="path to updates.env containing NTFY_TOPIC",
    )
    args = parser.parse_args(argv)

    if not args.status and not args.no_refresh:
        refresh_metadata()

    updates = query_updates()
    if not updates:
        if args.status or args.dry_run:
            print("Firmware updates available: none")
        return 0

    update_lines = format_update_lines(updates)
    if args.status:
        print(f"Firmware updates available: {len(updates)}")
        print(update_lines)
        return 0

    host = socket.gethostname().split(".")[0] or "homelab"
    count = len(updates)
    noun = "update" if count == 1 else "updates"
    title = f"Firmware {noun} available on {host} ({count})"
    priority = "default"
    tags = "wrench"
    body = (
        f"Host: {host}\n\n"
        f"Available firmware updates (manual install only):\n"
        f"{update_lines}\n\n"
        f"Review: fwupdmgr get-updates\n"
        f"Install when ready: sudo fwupdmgr update\n"
    )

    if args.dry_run:
        print(f"[dry-run] title={title} | priority={priority} | tags={tags}")
        print(body, end="")
        return 0

    topic = load_ntfy_topic(Path(args.env_file))
    if not topic:
        raise fail("NTFY_TOPIC is not set in environment or env file")

    try:
        send_ntfy(topic=topic, title=title, priority=priority, tags=tags, body=body)
    except RuntimeError as exc:
        raise fail(str(exc)) from exc

    return 0


if __name__ == "__main__":
    sys.exit(main())
