#!/usr/bin/env bash
# Checks the pull-based Ansible GitOps reconciler end to end:
#   1. Dry-run of playbooks/gitops.yml from this workstation (must report 0 changed).
#   2. Server-side verification of file permissions, IP-restricted SSH key,
#      systemd timers, state file, pinned container image, and no-op poll.
#
# Run from the repo root after `make playbook PLAYBOOK=playbooks/gitops.yml`
# has been applied and at least one sync has completed:
#   scripts/gitops-test.sh
set -euo pipefail

echo "== dry run: playbooks/gitops.yml (idempotency check)"
CHECK_OUT="$(make playbook PLAYBOOK=playbooks/gitops.yml ARGS="--check --diff")"
printf '%s\n' "$CHECK_OUT"
if ! grep -Eq 'homeserver\s*:\s*ok=[0-9]+\s+changed=0\s+unreachable=0\s+failed=0' <<<"$CHECK_OUT"; then
  echo "FAIL: playbooks/gitops.yml --check was not clean (expected changed=0 failed=0)" >&2
  exit 1
fi
echo "ok    playbooks/gitops.yml dry-run reported 0 changed, 0 failed"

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

bash -n /usr/local/bin/ansible-gitops || fail "syntax error in /usr/local/bin/ansible-gitops"
ok "reconciler script passes bash -n"

PUBKEY="$(cat /etc/ansible-gitops/id_ed25519.pub)"
AUTH_LINE="$(grep -F "$PUBKEY" /home/ansible/.ssh/authorized_keys || true)"
[[ -n "$AUTH_LINE" ]] || fail "GitOps pubkey missing from /home/ansible/.ssh/authorized_keys"
grep -q "from=\"127.0.0.1,::1," <<<"$AUTH_LINE" || fail "GitOps authorized_key missing host-local from= restriction"
ok "GitOps SSH key authorized with host-local from= restriction"

for timer in ansible-gitops.timer ansible-gitops-drift.timer; do
  systemctl is-enabled --quiet "$timer" || fail "$timer is not enabled"
  systemctl is-active --quiet "$timer" || fail "$timer is not active"
  ok "$timer enabled and active"
done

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

echo "all gitops checks passed"
'
