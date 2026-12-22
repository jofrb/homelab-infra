#!/usr/bin/env bash
# Managed by Ansible (playbooks/updates.yml).
#
# Checks /var/run/reboot-required and pushes a reminder to ntfy.sh listing the
# packages that triggered the reboot requirement. Reboots remain manual so
# kernel/libc/systemd/ZFS updates are applied at a convenient time.
#
# Usage:
#   os-reboot-reminder            Send ntfy.sh reminder if reboot is required
#   os-reboot-reminder --status   Print current reboot status and exit
#   os-reboot-reminder --dry-run  Print reminder that would be sent without sending
set -euo pipefail

ENV_FILE="/etc/os-updates/updates.env"
REBOOT_FLAG="/var/run/reboot-required"
REBOOT_PKGS="/var/run/reboot-required.pkgs"
HOST_NAME="$(hostname -s 2>/dev/null || hostname)"

MODE="notify"
case "${1:-}" in
  "")        MODE="notify" ;;
  --status)  MODE="status" ;;
  --dry-run) MODE="dry-run" ;;
  *)
    echo "Usage: $0 [--status | --dry-run]" >&2
    exit 2
    ;;
esac

running_kernel="$(uname -r)"

if [[ ! -f "$REBOOT_FLAG" ]]; then
  if [[ "$MODE" == "status" || "$MODE" == "dry-run" ]]; then
    printf 'Reboot required: no (running kernel: %s)\n' "$running_kernel"
  fi
  exit 0
fi

pending_since="$(date -u -r "$REBOOT_FLAG" '+%Y-%m-%d %H:%M UTC')"
pkg_lines=""
if [[ -r "$REBOOT_PKGS" ]]; then
  pkg_lines="$(sort -u "$REBOOT_PKGS" | sed '/^[[:space:]]*$/d; s/^/- /')"
fi
if [[ -z "$pkg_lines" ]]; then
  pkg_lines="- (package list not recorded)"
fi

if [[ "$MODE" == "status" ]]; then
  printf 'Reboot required: yes\n'
  printf 'Pending since:   %s\n' "$pending_since"
  printf 'Running kernel:  %s\n' "$running_kernel"
  printf 'Packages:\n%s\n' "$pkg_lines"
  exit 0
fi

title="Reboot required on ${HOST_NAME}"
priority="default"
tags="arrows_counterclockwise"
body="Host: ${HOST_NAME}
Pending since: ${pending_since}
Running kernel: ${running_kernel}

Packages requiring reboot:
${pkg_lines}

Reboot when convenient: sudo systemctl reboot"

if [[ "$MODE" == "dry-run" ]]; then
  printf '[dry-run] title=%s | priority=%s | tags=%s\n%s\n' "$title" "$priority" "$tags" "$body"
  exit 0
fi

if [[ -z "${NTFY_TOPIC:-}" && -f "$ENV_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$ENV_FILE"
fi

if [[ -z "${NTFY_TOPIC:-}" ]]; then
  echo "os-reboot-reminder: NTFY_TOPIC is not set" >&2
  exit 1
fi

curl -fsS -m 15 --retry 3 -o /dev/null \
  -H "Title: ${title}" \
  -H "Priority: ${priority}" \
  -H "Tags: ${tags}" \
  --data-raw "$body" \
  --config - <<< "url = \"https://ntfy.sh/${NTFY_TOPIC}\""
