#!/usr/bin/env bash
# Managed by Ansible (playbooks/updates.yml).
#
# Triggered by os-updates-failure.service (OnFailure= on
# apt-daily-upgrade.service). Sends a high-priority ntfy.sh alert with dpkg,
# disk usage, and recent unattended-upgrades log context.
#
# Usage:
#   os-updates-notify-failure            Send failure notification to ntfy.sh
#   os-updates-notify-failure --dry-run  Print notification without sending
set -euo pipefail

ENV_FILE="/etc/os-updates/updates.env"
LOG_FILE="/var/log/unattended-upgrades/unattended-upgrades.log"
HOST_NAME="$(hostname -s 2>/dev/null || hostname)"

DRY_RUN=0
case "${1:-}" in
  "")        DRY_RUN=0 ;;
  --dry-run) DRY_RUN=1 ;;
  *)
    echo "Usage: $0 [--dry-run]" >&2
    exit 2
    ;;
esac

if [[ -z "${NTFY_TOPIC:-}" && -f "$ENV_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

unit_result="$(systemctl show -p Result --value apt-daily-upgrade.service 2>/dev/null || echo 'unknown')"
dpkg_audit="$(dpkg --audit 2>&1 || true)"

# Avoid duplicate lines when /boot is on the root filesystem.
if [[ "$(stat -c %d / 2>/dev/null || echo 1)" == "$(stat -c %d /boot 2>/dev/null || echo 2)" ]]; then
  disk_usage="$(df -h / 2>/dev/null || true)"
else
  disk_usage="$(df -h / /boot 2>/dev/null || true)"
fi

recent_log=""
if [[ -r "$LOG_FILE" ]]; then
  recent_log="$(tail -n 15 "$LOG_FILE" 2>/dev/null || true)"
fi
if [[ -z "$recent_log" ]]; then
  recent_log="$(journalctl -u apt-daily-upgrade.service -n 15 --no-pager --output=short-iso 2>/dev/null || true)"
fi

title="OS unattended-upgrade FAILED on ${HOST_NAME}"
priority="high"
tags="rotating_light"

body="Host: ${HOST_NAME}
Unit: apt-daily-upgrade.service (result: ${unit_result})
Inspect: journalctl -u apt-daily-upgrade -n 50"

if [[ -n "$dpkg_audit" ]]; then
  body="${body}

dpkg --audit:
${dpkg_audit}"
fi

if [[ -n "$disk_usage" ]]; then
  body="${body}

Disk usage:
${disk_usage}"
fi

if [[ -n "$recent_log" ]]; then
  body="${body}

Recent log:
${recent_log}"
fi

if (( DRY_RUN == 1 )); then
  printf '[dry-run] title=%s | priority=%s | tags=%s\n%s\n' "$title" "$priority" "$tags" "$body"
  exit 0
fi

if [[ -z "${NTFY_TOPIC:-}" ]]; then
  echo "os-updates-notify-failure: NTFY_TOPIC is not set" >&2
  exit 1
fi

curl -fsS -m 15 --retry 3 -o /dev/null \
  -H "Title: ${title}" \
  -H "Priority: ${priority}" \
  -H "Tags: ${tags}" \
  --data-raw "$body" \
  --config - <<< "url = \"https://ntfy.sh/${NTFY_TOPIC}\""
