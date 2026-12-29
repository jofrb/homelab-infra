#!/usr/bin/env python3
"""Run OpenTofu for a stack under tofu/<stack> with secrets loaded from ansible-vault.

Decrypts group_vars/homelab/vault.yml in memory and injects the required
environment variables before exec'ing `tofu`. No plaintext secrets are written
to disk or printed to stdout/stderr.

Usage: tofu-exec.py <stack> [--with-init] [tofu args...]
"""

import os
import subprocess
import sys
import yaml

REPO_ROOT = "/ansible"
VAULT_PATH = os.path.join(REPO_ROOT, "group_vars/homelab/vault.yml")

# Common remote state + client-side state encryption credentials shared by all stacks.
COMMON_SECRET_MAP = {
    "AWS_ACCESS_KEY_ID": "tofu_b2_key_id",
    "AWS_SECRET_ACCESS_KEY": "tofu_b2_app_key",
    "TF_VAR_state_encryption_passphrase": "tofu_state_passphrase",
}

# Per-stack provider credentials loaded from vault.yml.
STACK_SECRET_MAP = {
    "cloudflare": {
        "CLOUDFLARE_API_TOKEN": "tofu_cloudflare_api_token",
        "TF_VAR_cloudflare_account_id": "tofu_cloudflare_account_id",
    },
}


def main() -> int:
    if len(sys.argv) < 3:
        print("Usage: tofu-exec.py <stack> [--with-init] <tofu-args...>", file=sys.stderr)
        return 2

    stack = sys.argv[1]
    tofu_args = sys.argv[2:]
    with_init = False
    if tofu_args and tofu_args[0] == "--with-init":
        with_init = True
        tofu_args = tofu_args[1:]
        if not tofu_args:
            print("Usage: tofu-exec.py <stack> [--with-init] <tofu-args...>", file=sys.stderr)
            return 2

    stack_dir = os.path.join(REPO_ROOT, "tofu", stack)
    if not os.path.isdir(stack_dir):
        print(f"Error: OpenTofu stack directory not found: {stack_dir}", file=sys.stderr)
        return 2

    raw = subprocess.check_output(["ansible-vault", "view", VAULT_PATH])
    vault = yaml.safe_load(raw) or {}

    env = os.environ.copy()
    # Backblaze B2's S3-compatible API requires checksum calculation only when required.
    env.setdefault("AWS_REQUEST_CHECKSUM_CALCULATION", "when_required")
    env.setdefault("AWS_RESPONSE_CHECKSUM_VALIDATION", "when_required")

    required = dict(COMMON_SECRET_MAP)
    required.update(STACK_SECRET_MAP.get(stack, {}))

    missing = []
    for env_var, vault_key in required.items():
        val = vault.get(vault_key)
        if val is None or str(val).strip() == "":
            missing.append(vault_key)
        else:
            env[env_var] = str(val).strip()

    if missing:
        print(
            "Error: missing required key(s) in group_vars/homelab/vault.yml: "
            + ", ".join(missing),
            file=sys.stderr,
        )
        return 1

    if with_init:
        init_cmd = [
            "tofu",
            f"-chdir={stack_dir}",
            "init",
            "-input=false",
            "-lockfile=readonly",
            "-no-color",
        ]
        init_rc = subprocess.run(init_cmd, env=env).returncode
        if init_rc != 0:
            return init_rc

    os.execvpe("tofu", ["tofu", f"-chdir={stack_dir}", *tofu_args], env)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
