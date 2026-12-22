#!/usr/bin/env bash
# Managed by Ansible (playbooks/updates.yml).
#
# Post-run health check for apt-daily-upgrade.service.
# /usr/lib/apt/apt.systemd.daily catches non-zero exit codes from
# unattended-upgrade and still exits 0. Running this as ExecStartPost ensures
# genuine failures fail apt-daily-upgrade.service and trigger
# OnFailure=os-updates-failure.service.
#
# Usage:
#   os-updates-verify           Exit non-zero if dpkg or unattended-upgrades failed
#   os-updates-verify --status  Print current health details without failing
set -euo pipefail

LOG_FILE="/var/log/unattended-upgrades/unattended-upgrades.log"
STAMP_FILE="/var/lib/apt/periodic/upgrade-stamp"
MAX_STAMP_AGE_SEC=$((36 * 3600))

MODE="verify"
case "${1:-}" in
  "")       MODE="verify" ;;
  --status) MODE="status" ;;
  *)
    echo "Usage: $0 [--status]" >&2
    exit 2
    ;;
esac

failures=()

# 1. Broken/interrupted dpkg state.
dpkg_audit="$(dpkg --audit 2>&1 || true)"
if [[ -n "$dpkg_audit" ]]; then
  failures+=("dpkg --audit reported issues:
${dpkg_audit}")
fi

# 2. Errors logged in the latest unattended-upgrades run.
# Normal phased updates are logged as INFO (kept back), never ERROR.
latest_run=""
latest_errors=""
if [[ -r "$LOG_FILE" ]]; then
  latest_run="$(awk '
    /Starting unattended upgrades script/ { buf = $0 "\n"; next }
    { buf = buf $0 "\n" }
    END { printf "%s", buf }
  ' "$LOG_FILE")"
  latest_errors="$(printf '%s\n' "$latest_run" | grep -E ' (ERROR|CRITICAL) ' || true)"
  if [[ -n "$latest_errors" ]]; then
    failures+=("unattended-upgrades logged errors in latest run:
${latest_errors}")
  fi
fi

# 3. Periodic upgrade stamp freshness. apt.systemd.daily only updates
# upgrade-stamp when unattended-upgrade exits 0.
stamp_status="missing"
if [[ -e "$STAMP_FILE" ]]; then
  now_epoch="$(date +%s)"
  stamp_epoch="$(stat -c %Y "$STAMP_FILE")"
  stamp_age="$((now_epoch - stamp_epoch))"
  stamp_utc="$(date -u -d "@${stamp_epoch}" '+%Y-%m-%d %H:%M UTC')"
  stamp_status="${stamp_utc} (${stamp_age}s ago)"
  if (( stamp_age > MAX_STAMP_AGE_SEC )); then
    failures+=("upgrade stamp ${STAMP_FILE} is stale (last updated ${stamp_utc}, >36h ago)")
  fi
else
  failures+=("upgrade stamp ${STAMP_FILE} does not exist")
fi

if [[ "$MODE" == "status" ]]; then
  printf 'dpkg --audit:   %s\n' "$([[ -z "$dpkg_audit" ]] && echo 'clean' || echo 'ISSUES FOUND')"
  printf 'Upgrade stamp:  %s\n' "$stamp_status"
  printf 'Latest errors:  %s\n' "$([[ -z "$latest_errors" ]] && echo 'none' || echo 'FOUND')"
  if (( ${#failures[@]} > 0 )); then
    printf '\nDetails:\n'
    for msg in "${failures[@]}"; do
      printf -- '- %s\n' "$msg"
    done
  fi
  exit 0
fi

if (( ${#failures[@]} > 0 )); then
  for msg in "${failures[@]}"; do
    printf 'os-updates-verify: %s\n' "$msg" >&2
  done
  exit 1
fi
