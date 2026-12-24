#!/usr/bin/env bash
# Run an Ansible command inside the container image with SSH auth and vault
# password wired up.
#
# Modes:
#   --no-ssh  Skip SSH key / agent wiring (for local commands like ansible-lint
#             and ansible-vault).
#
# SSH auth (unless --no-ssh):
#   1. File-based key: if ~/.ssh/ansible exists as a regular file, mount it.
#   2. SSH agent (e.g. Bitwarden SSH Agent): forward the host agent socket into
#      the container (via an ephemeral reverse SSH tunnel into the Podman VM on
#      macOS, or directly on Linux) and mount the resolved ~/.ssh/ansible.pub so
#      OpenSSH (with IdentitiesOnly=yes) only ever offers the ansible key.
#
# Vault password resolution (mounted read-only at /run/vault-password when
# outside $PWD):
#   1. $ANSIBLE_VAULT_PASSWORD_FILE (if set on the host)
#   2. $PWD/.vault_password (used directly in /ansible unless it is a symlink)
#   3. Main git worktree's .vault_password (via `git rev-parse --git-common-dir`)
#   4. ${XDG_CONFIG_HOME:-$HOME/.config}/homelab-infra/vault_password
#
# Usage: scripts/run-ansible.sh [--no-ssh] <image> <command> [args...]
set -euo pipefail

USE_SSH=1
if [ "${1:-}" = "--no-ssh" ]; then
  USE_SSH=0
  shift
fi

if [ "$#" -lt 2 ]; then
  echo "Usage: $0 [--no-ssh] <image> <command> [args...]" >&2
  exit 2
fi

IMAGE="$1"
shift

DOCKER_ARGS=(--rm -v "$PWD:/ansible")
if [ "$USE_SSH" -eq 1 ]; then
  DOCKER_ARGS+=(-v "$HOME/.ssh:/root/.ssh:ro")
fi
if [ -t 0 ] && [ -t 1 ]; then
  DOCKER_ARGS+=(-it)
fi

VAULT_PASS_HOST=""
if [ -n "${ANSIBLE_VAULT_PASSWORD_FILE:-}" ]; then
  if [ ! -f "$ANSIBLE_VAULT_PASSWORD_FILE" ]; then
    echo "Error: ANSIBLE_VAULT_PASSWORD_FILE does not exist: $ANSIBLE_VAULT_PASSWORD_FILE" >&2
    exit 1
  fi
  VAULT_PASS_HOST="$(realpath "$ANSIBLE_VAULT_PASSWORD_FILE")"
elif [ -f "$PWD/.vault_password" ]; then
  # A regular file inside $PWD is already visible at /ansible/.vault_password.
  # Mount explicitly only when it is a symlink whose target may lie outside $PWD.
  if [ -L "$PWD/.vault_password" ]; then
    VAULT_PASS_HOST="$(realpath "$PWD/.vault_password")"
  fi
else
  GIT_COMMON_DIR="$(git rev-parse --git-common-dir 2>/dev/null || true)"
  if [ -n "$GIT_COMMON_DIR" ]; then
    MAIN_REPO_DIR="$(dirname "$(realpath "$GIT_COMMON_DIR")")"
    if [ -f "$MAIN_REPO_DIR/.vault_password" ]; then
      VAULT_PASS_HOST="$(realpath "$MAIN_REPO_DIR/.vault_password")"
    fi
  fi
  if [ -z "$VAULT_PASS_HOST" ]; then
    XDG_VAULT_PASS="${XDG_CONFIG_HOME:-$HOME/.config}/homelab-infra/vault_password"
    if [ -f "$XDG_VAULT_PASS" ]; then
      VAULT_PASS_HOST="$(realpath "$XDG_VAULT_PASS")"
    fi
  fi
fi

if [ -n "$VAULT_PASS_HOST" ]; then
  DOCKER_ARGS+=(-v "$VAULT_PASS_HOST:/run/vault-password:ro" -e ANSIBLE_VAULT_PASSWORD_FILE=/run/vault-password)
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

if [ "$USE_SSH" -eq 1 ]; then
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
fi

docker run "${DOCKER_ARGS[@]}" "$IMAGE" "$@"
