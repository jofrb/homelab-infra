#!/usr/bin/env bash
# Checks the Ansible GitOps reconciler and private GitHub Actions runner end to end:
#   1. Dry-run of playbooks/gitops.yml and playbooks/github-runner.yml (must report 0 changed).
#   2. Server-side verification of file permissions, IP-restricted SSH key,
#      zero-argument sudoers rule, sandboxed github-runner.service, timers,
#      state file, pinned container image, and no-op poll.
#
# Run from the repo root after `make bootstrap-runner` and at least one sync:
#   scripts/gitops-test.sh
set -euo pipefail

for pb in playbooks/gitops.yml playbooks/github-runner.yml; do
  echo "== dry run: ${pb} (idempotency check)"
  CHECK_OUT="$(make playbook PLAYBOOK="$pb" ARGS="--check --diff")"
  printf '%s\n' "$CHECK_OUT"
  if ! grep -Eq 'homeserver\s*:\s*ok=[0-9]+\s+changed=0\s+unreachable=0\s+failed=0' <<<"$CHECK_OUT"; then
    echo "FAIL: ${pb} --check was not clean (expected changed=0 failed=0)" >&2
    exit 1
  fi
  echo "ok    ${pb} dry-run reported 0 changed, 0 failed"
done

echo "== server checks on homeserver"
scripts/run-ansible.sh homelab-ansible ansible homeserver -b -m ansible.builtin.shell -a '
set -euo pipefail
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok    $*"; }

check_mode() {
  local path="$1" expected="$2" actual
  actual="$(stat -c %a "$path")"
  [[ "$actual" == "$expected" ]] || fail "$path has mode $actual (expected $expected)"
  ok "$path mode $expected"
}

check_mode /etc/ansible-gitops 700
check_mode /etc/ansible-gitops/id_ed25519 600
check_mode /etc/ansible-gitops/vault-password 600
check_mode /etc/ansible-gitops/gitops.env 600
check_mode /usr/local/bin/ansible-gitops 750
check_mode /usr/local/bin/ansible-gitops-trigger 750
check_mode /etc/sudoers.d/github-runner 440

bash -n /usr/local/bin/ansible-gitops || fail "syntax error in /usr/local/bin/ansible-gitops"
bash -n /usr/local/bin/ansible-gitops-trigger || fail "syntax error in /usr/local/bin/ansible-gitops-trigger"
ok "reconciler and trigger scripts pass bash -n"

# Trigger wrapper must reject any arguments.
if /usr/local/bin/ansible-gitops-trigger --bad-arg >/dev/null 2>&1; then
  fail "ansible-gitops-trigger accepted unexpected arguments"
fi
ok "ansible-gitops-trigger rejects arguments"

# Verify github-runner sudoers rule permits only zero-arg trigger.
grep -Fq "github-runner ALL=(root) NOPASSWD: /usr/local/bin/ansible-gitops-trigger \"\"" /etc/sudoers.d/github-runner \
  || fail "sudoers rule missing zero-argument restriction"
ok "sudoers enforces zero-argument ansible-gitops-trigger"

PUBKEY="$(cat /etc/ansible-gitops/id_ed25519.pub)"
AUTH_LINE="$(grep -F "$PUBKEY" /home/ansible/.ssh/authorized_keys || true)"
[[ -n "$AUTH_LINE" ]] || fail "GitOps pubkey missing from /home/ansible/.ssh/authorized_keys"
grep -q "from=\"127.0.0.1,::1," <<<"$AUTH_LINE" || fail "GitOps authorized_key missing host-local from= restriction"
ok "GitOps SSH key authorized with host-local from= restriction"

for unit in ansible-gitops.timer ansible-gitops-drift.timer github-runner.service; do
  systemctl is-enabled --quiet "$unit" || fail "$unit is not enabled"
  systemctl is-active --quiet "$unit" || fail "$unit is not active"
  ok "$unit enabled and active"
done

# Verify github-runner.service has systemd sandboxing enabled.
systemctl show -p ProtectSystem --value github-runner.service | grep -qx strict || fail "ProtectSystem not strict"
systemctl show -p ProtectHome --value github-runner.service | grep -qx yes || fail "ProtectHome not yes"
ok "github-runner.service systemd sandboxing verified"

podman image exists localhost/homelab-ansible:latest || fail "localhost/homelab-ansible:latest image not built"
ok "pinned container image localhost/homelab-ansible:latest exists"

[[ -f /var/lib/ansible-gitops/state ]] || fail "state file missing"
grep -Eq "^LAST_APPLIED_SHA=[0-9a-f]{40}$" /var/lib/ansible-gitops/state || fail "LAST_APPLIED_SHA missing or invalid"
grep -Eq "^LAST_STATUS=ok$" /var/lib/ansible-gitops/state || fail "LAST_STATUS is not ok"
ok "state file records successful applied SHA"

/usr/local/bin/ansible-gitops --status >/dev/null || fail "--status failed"
ok "ansible-gitops --status succeeded"

# Poll should exit 0 quickly as a no-op when already at origin/main.
/usr/local/bin/ansible-gitops || fail "poll no-op failed"
ok "ansible-gitops poll no-op succeeded"

echo "all gitops and runner checks passed"
'
