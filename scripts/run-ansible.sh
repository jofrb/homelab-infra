#!/usr/bin/env bash
# Run an Ansible command inside the container image with SSH auth wired up.
#
# Supports two modes:
#   1. File-based key: if ~/.ssh/ansible exists as a regular file, mount it.
#   2. SSH agent (e.g. Bitwarden SSH Agent): forward the host agent socket into
#      the container (via an ephemeral reverse SSH tunnel into the Podman VM on
#      macOS, or directly on Linux) and mount the resolved ~/.ssh/ansible.pub so
#      OpenSSH (with IdentitiesOnly=yes) only ever offers the ansible key.
#
# Usage: scripts/run-ansible.sh <image> <command> [args...]
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <image> <command> [args...]" >&2
  exit 2
fi

IMAGE="$1"
shift

DOCKER_ARGS=(--rm -v "$PWD:/ansible" -v "$HOME/.ssh:/root/.ssh:ro")
if [ -t 0 ] && [ -t 1 ]; then
  DOCKER_ARGS+=(-it)
fi

SSH_FWD_PID=""
VM_SOCK=""
VM_PUB=""
VM_USER=""
VM_PORT=""
VM_KEY=""

cleanup() {
  if [ -n "$SSH_FWD_PID" ]; then
    kill "$SSH_FWD_PID" 2>/dev/null || true
    wait "$SSH_FWD_PID" 2>/dev/null || true
  fi
  if [ -n "$VM_USER" ] && [ -n "$VM_PORT" ] && [ -n "$VM_KEY" ] && { [ -n "$VM_SOCK" ] || [ -n "$VM_PUB" ]; }; then
    ssh -F /dev/null \
      -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR \
      -o IdentitiesOnly=yes \
      -i "$VM_KEY" -p "$VM_PORT" \
      "$VM_USER@127.0.0.1" "rm -f '$VM_SOCK' '$VM_PUB'" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

if [ -f "$HOME/.ssh/ansible" ]; then
  KEY_REAL="$(realpath "$HOME/.ssh/ansible")"
  DOCKER_ARGS+=(-v "$KEY_REAL:/root/.ssh/ansible:ro" -e ANSIBLE_PRIVATE_KEY_FILE=/root/.ssh/ansible)
else
  AGENT_SOCK="${SSH_AUTH_SOCK:-}"
  if [ -z "$AGENT_SOCK" ] && [ -S "$HOME/.bitwarden-ssh-agent.sock" ]; then
    AGENT_SOCK="$HOME/.bitwarden-ssh-agent.sock"
  fi

  if [ -n "$AGENT_SOCK" ] && [ -S "$AGENT_SOCK" ]; then
    if [ "$(uname -s)" = "Darwin" ] && command -v podman >/dev/null 2>&1; then
      VM_USER="$(podman machine inspect --format '{{.SSHConfig.RemoteUsername}}')"
      VM_PORT="$(podman machine inspect --format '{{.SSHConfig.Port}}')"
      VM_KEY="$(podman machine inspect --format '{{.SSHConfig.IdentityPath}}')"
      VM_SOCK="/tmp/homelab-ssh-agent-$$.sock"

      if [ -f "$HOME/.ssh/ansible.pub" ]; then
        VM_PUB="/tmp/homelab-ansible-$$.pub"
        ssh -F /dev/null \
          -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null \
          -o LogLevel=ERROR \
          -o IdentitiesOnly=yes \
          -i "$VM_KEY" -p "$VM_PORT" \
          "$VM_USER@127.0.0.1" "umask 077 && cat > '$VM_PUB'" < "$HOME/.ssh/ansible.pub"
        DOCKER_ARGS+=(-v "$VM_PUB:/run/ansible.pub:ro" -e ANSIBLE_PRIVATE_KEY_FILE=/run/ansible.pub)
      fi

      ssh -F /dev/null -N \
        -o ExitOnForwardFailure=yes \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o IdentitiesOnly=yes \
        -i "$VM_KEY" -p "$VM_PORT" \
        -R "$VM_SOCK:$AGENT_SOCK" \
        "$VM_USER@127.0.0.1" &
      SSH_FWD_PID=$!

      ready=0
      for _ in $(seq 1 30); do
        if ! kill -0 "$SSH_FWD_PID" 2>/dev/null; then
          echo "Error: failed to forward SSH agent socket into Podman machine." >&2
          exit 1
        fi
        if ssh -F /dev/null \
          -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null \
          -o LogLevel=ERROR \
          -o IdentitiesOnly=yes \
          -i "$VM_KEY" -p "$VM_PORT" \
          "$VM_USER@127.0.0.1" "test -S '$VM_SOCK'" 2>/dev/null; then
          ready=1
          break
        fi
        sleep 0.1
      done
      if [ "$ready" -ne 1 ]; then
        echo "Error: timed out waiting for forwarded SSH agent socket in Podman machine." >&2
        exit 1
      fi

      DOCKER_ARGS+=(--security-opt label=disable -v "$VM_SOCK:/run/ssh-agent.sock" -e SSH_AUTH_SOCK=/run/ssh-agent.sock)
    else
      if [ -f "$HOME/.ssh/ansible.pub" ]; then
        PUB_REAL="$(realpath "$HOME/.ssh/ansible.pub")"
        DOCKER_ARGS+=(-v "$PUB_REAL:/run/ansible.pub:ro" -e ANSIBLE_PRIVATE_KEY_FILE=/run/ansible.pub)
      fi
      DOCKER_ARGS+=(-v "$AGENT_SOCK:/run/ssh-agent.sock" -e SSH_AUTH_SOCK=/run/ssh-agent.sock)
    fi
  fi
fi

docker run "${DOCKER_ARGS[@]}" "$IMAGE" "$@"
