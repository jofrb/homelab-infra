#!/usr/bin/env python3
"""Diff or pull the live AdGuard Home config into the vault-encrypted repo copy.

Intended to be invoked via the Makefile inside the homelab-ansible container:
  make adguard-diff   # show plaintext diff between live server and repo (read-only)
  make adguard-pull   # fetch live config, show diff, and vault-encrypt if changed
"""

from __future__ import annotations

import argparse
import difflib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
VARS_FILE = REPO_ROOT / "group_vars" / "homelab" / "vars.yml"
LOCAL_CONFIG = REPO_ROOT / "playbooks" / "files" / "adguard" / "AdGuardHome.yaml"
VAULT_HEADER = b"$ANSIBLE_VAULT;"
PASSWORD_LINE_RE = re.compile(r"^([ \t]+password:[ \t]*)\S+([ \t]*)$")


def load_remote_config_path() -> str:
    app_dir = "/data/adguard"
    if VARS_FILE.exists():
        data = yaml.safe_load(VARS_FILE.read_text(encoding="utf-8")) or {}
        if isinstance(data, dict) and isinstance(data.get("adguard_app_dir"), str):
            app_dir = data["adguard_app_dir"].rstrip("/")
    return f"{app_dir}/conf/AdGuardHome.yaml"


def mask_sensitive_lines(text: str) -> list[str]:
    return [
        PASSWORD_LINE_RE.sub(r"\1<redacted>\2", line)
        for line in text.splitlines(keepends=True)
    ]


def fetch_live_config(host: str, remote_path: str, dest: Path) -> bytes:
    cmd = [
        "ansible",
        host,
        "-b",
        "-m",
        "ansible.builtin.fetch",
        "-a",
        f"src={remote_path} dest={dest} flat=yes",
    ]
    result = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
    if result.returncode != 0 or not dest.is_file():
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        sys.exit(result.returncode or 1)
    return dest.read_bytes()


def validate_adguard_yaml(raw: bytes) -> str:
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        sys.stderr.write(f"Error: live AdGuardHome.yaml is not valid UTF-8: {exc}\n")
        sys.exit(1)

    try:
        parsed = yaml.safe_load(text)
    except yaml.YAMLError as exc:
        sys.stderr.write(f"Error: live AdGuardHome.yaml is not valid YAML: {exc}\n")
        sys.exit(1)

    if not isinstance(parsed, dict) or "http" not in parsed or "dns" not in parsed:
        sys.stderr.write(
            "Error: fetched file does not look like an AdGuardHome.yaml config "
            "(missing top-level 'http'/'dns' keys).\n"
        )
        sys.exit(1)

    return text


def read_repo_config() -> bytes | None:
    if not LOCAL_CONFIG.exists():
        return None

    raw = LOCAL_CONFIG.read_bytes()
    if not raw.startswith(VAULT_HEADER):
        sys.stderr.write(
            f"Error: {LOCAL_CONFIG.relative_to(REPO_ROOT)} is not ansible-vault encrypted.\n"
        )
        sys.exit(1)

    result = subprocess.run(
        ["ansible-vault", "view", str(LOCAL_CONFIG)],
        cwd=REPO_ROOT,
        capture_output=True,
    )
    if result.returncode != 0:
        sys.stderr.write(result.stderr.decode("utf-8", errors="replace"))
        sys.exit(result.returncode)
    return result.stdout


def encrypt_to_repo(live_file: Path, tmp_dir: Path) -> None:
    encrypted_tmp = tmp_dir / "AdGuardHome.yaml.vault"
    result = subprocess.run(
        [
            "ansible-vault",
            "encrypt",
            "--output",
            str(encrypted_tmp),
            str(live_file),
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        sys.stderr.write(result.stdout)
        sys.stderr.write(result.stderr)
        sys.exit(result.returncode)

    if not encrypted_tmp.read_bytes().startswith(VAULT_HEADER):
        sys.stderr.write("Error: ansible-vault encrypt did not produce a vault file.\n")
        sys.exit(1)

    LOCAL_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    # Write to a sibling temp file first so replacement stays atomic across filesystems.
    staged = LOCAL_CONFIG.parent / f".{LOCAL_CONFIG.name}.tmp.{os.getpid()}"
    try:
        shutil.copyfile(encrypted_tmp, staged)
        os.chmod(staged, 0o644)
        os.replace(staged, LOCAL_CONFIG)
    finally:
        if staged.exists():
            staged.unlink()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "action",
        choices=("diff", "pull"),
        help="'diff' compares live vs repo read-only; 'pull' updates the encrypted repo file",
    )
    parser.add_argument("--host", default="homeserver", help="Ansible target host")
    parser.add_argument(
        "--remote-path",
        default=None,
        help="Remote AdGuardHome.yaml path (defaults to <adguard_app_dir>/conf/AdGuardHome.yaml)",
    )
    args = parser.parse_args()

    remote_path = args.remote_path or load_remote_config_path()

    with tempfile.TemporaryDirectory(prefix="adguard-sync-") as tmp_name:
        os.chmod(tmp_name, 0o700)
        tmp_dir = Path(tmp_name)
        live_file = tmp_dir / "AdGuardHome.yaml"

        live_bytes = fetch_live_config(args.host, remote_path, live_file)
        live_text = validate_adguard_yaml(live_bytes)
        repo_bytes = read_repo_config()

        if repo_bytes == live_bytes:
            print("AdGuardHome.yaml is already in sync with homeserver (no changes).")
            return 0

        if repo_bytes is None:
            line_count = len(live_text.splitlines())
            rel = LOCAL_CONFIG.relative_to(REPO_ROOT)
            if args.action == "diff":
                print(
                    f"Local file {rel} does not exist yet "
                    f"(live config has {line_count} lines)."
                )
                return 0
            print(f"Initial pull: {line_count} lines from {args.host}:{remote_path}")
        else:
            repo_text = repo_bytes.decode("utf-8")
            diff_lines = list(
                difflib.unified_diff(
                    mask_sensitive_lines(repo_text),
                    mask_sensitive_lines(live_text),
                    fromfile="a/AdGuardHome.yaml (repo)",
                    tofile=f"b/AdGuardHome.yaml ({args.host})",
                )
            )
            if diff_lines:
                sys.stdout.writelines(diff_lines)
            else:
                print(
                    "AdGuardHome.yaml differs only in masked sensitive fields "
                    "(e.g. password hash)."
                )

        if args.action == "pull":
            encrypt_to_repo(live_file, tmp_dir)
            print(
                f"Updated vault-encrypted {LOCAL_CONFIG.relative_to(REPO_ROOT)}."
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
