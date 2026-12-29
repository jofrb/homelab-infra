#!/usr/bin/env bash
# Run an OpenTofu command inside the pinned homelab-ansible container image with
# backend and provider credentials decrypted in memory from ansible-vault.
# Delegates container/vault-password resolution to scripts/run-ansible.sh --no-ssh.
#
# Usage: scripts/run-tofu.sh <image> <stack> <tofu-args...>
set -euo pipefail

if [ "$#" -lt 3 ]; then
  echo "Usage: $0 <image> <stack> <tofu-args...>" >&2
  exit 2
fi

IMAGE="$1"
STACK="$2"
shift 2

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
exec "${SCRIPT_DIR}/run-ansible.sh" --no-ssh "$IMAGE" python3 /ansible/scripts/tofu-exec.py "$STACK" "$@"
