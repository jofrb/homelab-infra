# Homelab TODO

Persistent backlog so context can be closed/reopened without losing momentum.
When picking up work, scan the **In progress** and **Next up** sections.

## Current setup

- **Server:** Ubuntu 24.04.4 LTS, 32 GB RAM, ZFS pool `data` (3.51T, single 4TB NVMe)
- **VPN:** WireGuard on router, Mac, and phone
- **Ansible & GitOps:** Split-repo GitHub Actions + containerized reconciler on
  `homeserver` (`playbooks/gitops.yml` + `playbooks/github-runner.yml`) — PRs on
  public `jofrb/homelab-infra` run `ansible-lint` + `site.yml --syntax-check` on
  `ubuntu-latest`; merges to `main` dispatch `repository_dispatch` (from a
  `main`-only `deploy-trigger` environment) to the **private** companion repo
  `jofrb/homelab-deploy`, whose sandboxed self-hosted runner on `homeserver`
  invokes a zero-argument root wrapper (`ansible-gitops-trigger`) to pull
  `origin/main`, build the repo's pinned `Dockerfile` (`python:3.14-slim`
  digest, `ansible==15.1.0`, Galaxy collections pinned in `requirements.yml`)
  via Podman, and apply `site.yml` with private deploy logs, `ntfy.sh` alerts,
  boot catch-up (`ansible-gitops.timer`), and a daily drift check
  (`ansible-gitops-drift.timer`). Server-side apt packages (`podman`,
  `zfsutils-linux`, `restic`) stay unpinned on purpose — Ubuntu's archive only
  keeps the latest revision per release, so hardcoding a version there risks
  breaking a from-scratch reprovision later; the OS layer tracks Ubuntu's own
  update cadence instead. Renovate (`renovate.json`) keeps the client-side pins
  current. Real applies now run inside the pinned Linux container on the server
  itself, resolving the Darwin-vs-Linux controller-runtime parity question.
- **Immich:** Running via Podman Quadlets (`v4.0.1`, PostgreSQL 19 + VectorChord, Valkey 9), bound to `127.0.0.1:2283` behind Traefik (`https://foto.froeb.se`: full access on LAN/WireGuard via `websecure`, admin UI/APIs blocked externally via Cloudflare Tunnel `tunnel` entrypoint), wired to Apprise over `apprise.network` for notifications
  - ZFS datasets: `data/photos` → `/data/photos` (library), `data/immich` → `/data/immich` (postgres + server/ML cache)
  - Podman rootless + Quadlets (systemd `.container` units)
  - Vault credentials in `group_vars/homelab/vault.yml` (ansible-vault encrypted)
- **Apprise:** Running via Podman Quadlet (`caronc/apprise:2.5.0`) on `apprise.network` (`http://apprise:8000` internally) and `127.0.0.1:8000` behind Traefik (`https://apprise.froeb.se` on LAN/WireGuard) with built-in authentication and Ansible-managed tagged `ntfy.sh` routing (`data/apprise` → `/data/apprise`)

## Done

- [x] Ansible bootstrap working end-to-end (`make bootstrap REMOTE_USER=u1frob PRIVATE_KEY=~/.ssh/<key>`)
- [x] `make ping` succeeds against `homeserver` (192.168.88.6) as the `ansible` user
- [x] Immich deployed and reachable at http://192.168.88.6:2283
- [x] Restic + Backblaze B2 backup for `/data/photos`, restore verified end-to-end
      (97.6 GiB restored to `/data/restic-restore-test`, `diff` against live data clean)
- [x] Server-down heartbeat: `heartbeat.timer` pings healthchecks.io every 10 min,
      which alerts via ntfy.sh when pings stop (`playbooks/heartbeat.yml`)
- [x] Ansible GitOps (`playbooks/gitops.yml` + `playbooks/github-runner.yml`):
      merges to `main` dispatch to private `jofrb/homelab-deploy`, whose
      sandboxed self-hosted runner on `homeserver` deploys via the pinned Podman
      container with private logs, boot catch-up, daily drift checks, and `ntfy.sh` alerts
- [x] Automated OS updates (`playbooks/updates.yml`): unattended-upgrades for
      `-security` + `-updates` with kernel/dependency cleanup, non-interactive
      `needrestart`, `apt-daily-upgrade.service` failure alerts, daily reboot
      reminders, weekly notify-only `fwupdmgr` checks, and Renovate tracking for
      pinned host binaries

## In progress

_(nothing yet — pick from Next up)_

## Next up

_(nothing yet — pick from the Roadmap)_

## Roadmap

### 1. Restic + Backblaze B2 — integrity checks

Base backup/restore done (see Done section). Follow-up hardening:

**Context — single-disk ZFS pool, no ECC RAM (both accepted risks):**
`data` pool is one NVMe (`host_vars/homeserver.yml`), no mirror/raidz — confirmed via
`zpool create` in `playbooks/zfs.yml` (single disk arg, no `mirror` keyword) and `lsblk`
showing only one `zfs_member` device. No ECC means a RAM bit-flip before a file is
checksummed can't be caught by anything (ZFS, restic, or manual diffing) — already
accepted, not actionable. Everything below is about the *catchable* corruption: bits
rotting on disk after being written correctly.

**The plan — detect via ZFS, repair via restic (self-healing without a mirror):**
ZFS checksums every block at write time regardless of redundancy; scrub re-verifies
those checksums by reading the whole pool. On a single disk it can't auto-repair (no
second copy locally) — but restic in B2 *is* that second copy, one manual/scripted
step away instead of instant. That's the loop to build:

1. **Detect:** `zpool scrub data`, **weekly**. This is a drive-class call, not an
   NVMe-vs-spinning one: OpenZFS's own guidance is weekly for consumer-grade disks,
   monthly for enterprise-grade — this is a single consumer NVMe, so weekly is the
   correct default, and scrubs are read-only so there's no wear-cost reason to
   stretch the interval.
2. **Identify:** after scrub finishes (`zpool wait -t scrub data`), check
   `zpool status -v data` for a `errors: Permanent errors have been detected in the
   following files:` section — this lists the exact damaged file paths, no manual
   hunting needed.
3. **Repair:** for each flagged path, `restic restore latest --target / --include
   <path>` — restores just that file from B2, not a full 97GB restore.
4. Wrap 1–3 in a script + systemd service/timer (mirrors the `restic-backup` pattern:
   script in `playbooks/templates/`, deployed + enabled via a playbook). Report to
   healthchecks.io like the restic jobs do (slug `zfs-scrub`) — that alerts via
   ntfy.sh on failure *and* on a scrub that never ran.

**Current state on the server (checked 2026-10-23):**
- Scrub only runs via Ubuntu's stock `/etc/cron.d/zfsutils-linux`: **2nd Sunday
  of the month** at 00:24 (server is UTC). TRIM runs the 1st Sunday. No `zfs-*`
  systemd timers exist.
- Last scrub: **2026-09-13**, 0 errors, 32 s (~100 GiB on NVMe). The **2026-10-11
  scrub never happened** because the server was off: `journalctl --list-boots`
  shows boot `254b44d7…` ending 2026-10-04 08:02 and the next boot starting
  2026-10-18 11:44. Cron has no catch-up for missed runs (unlike a systemd timer
  with `Persistent=true`), so the scrub was simply lost.
- `zpool history data` also has **no June scrub** (2026-06-14). Boot history only
  goes back to 2026-06-17, so the cause can't be confirmed, but it fits the same
  pattern.
- `zfs-zed` is active but has no notification target configured, so a scrub that
  *finds* errors (or a degraded pool) alerts no one today. OpenZFS on the server
  is **2.2.2** (`zfs-2.2.2-0ubuntu9.5`), and its `zed.rc` has no `ZED_NTFY_*`
  settings — ZED can't push to ntfy natively.

Caveat (not a blocker): this only works if a restic snapshot *older than the
corruption event* still exists. In practice this is rarely an issue — ZFS returns an
I/O error instead of silently serving corrupted data, so `restic backup` would itself
have errored trying to read an already-corrupted file rather than faithfully backing
up garbage. Common case is "B2 already has a clean copy from before the bit flip."

**Dedup nuance — snapshot count ≠ redundancy:** restic is content-addressed. If a
photo's bytes are unchanged between two snapshots, both point at the *same* stored
blob in B2 — there is one physical copy, not many. Snapshot history gives rollback
for content that *changed* or was deleted; it does **not** give extra copies of
unchanged files to fall back on if that one blob rots. Don't rely on "we have 300
daily snapshots" as redundancy against B2-side bit rot — it isn't.

**The other direction — healing B2 *from* the server, when a B2 blob is the one
that's corrupted:** `restic check --read-data[-subset]` finds it, but a naive
`restic backup` afterwards does **not** fix it — restic's index says that hash
already exists in the repo, so it skips re-uploading without re-verifying the
actual bytes in B2. The real repair sequence:
1. `restic check --read-data` reports the damaged pack ID(s).
2. `restic find --pack <id>` to see which snapshots/files reference it.
3. Remove the bad pack and rebuild the index so restic believes that data is
   genuinely missing (`restic rebuild-index`, possibly after manually deleting the
   corrupt pack object from the bucket).
4. Re-run `restic backup` — now it re-chunks and re-uploads fresh from the
   still-good local copy.

This only works if the local copy is still intact at the time you notice — i.e. it's
mutual healing (B2 heals from server, server heals from B2), not automatic, and it
fails if *both* sides are corrupted for the same file at once. With a single local
disk + single off-site copy (2 copies total, not 3), that joint-failure case has no
recovery path — accepted risk, see risk math below.

**Cadence — final decision: weekly `zpool scrub` + monthly `restic check
--read-data-subset=n/6` (full B2 repo covered every 6 months).**
`--read-data-subset` takes either a random `X%` or a deterministic `n/t` (splits the
repo into `t` equal non-overlapping parts, checks part `n` this run). Cycling `n`
from 1→6 across 6 monthly runs with `t=6` guarantees exactly 100% of the repo
checked every 6 months with zero overlap — better than a random %, which never
guarantees full coverage.

Cost and risk (2026-09, B2 pricing ~$6/TB-month, $0.01/GB egress beyond free tier,
worked for a ~2TB repo):
- ~333GB/month downloaded (1/6 of 2TB) — comfortably under B2's free-egress
  allowance (3× average monthly storage, i.e. ~6TB/month free), so this cadence
  costs **$0** in practice, ~$3.33/month worst-case if ever billed.
- B2 quotes 11 nines annual durability per object (~1e-11/object/year). For a ~2TB
  repo (order 1e5 pack objects) that's roughly a 1-in-100,000 chance of *any*
  single B2-side object loss over 3 years. Requiring the *same* file to *also* be
  corrupted locally in the *same* window multiplies two small independent
  probabilities together — library-wide irreversible-loss risk over a 3-year
  window is comfortably below 1-in-a-million, dominated by B2's durability claim,
  not by how often we check.
- What this math does *not* cover: correlated failures (bad `forget --prune`,
  ransomware hitting both live and backup, lapsed B2 billing, human error) — those
  aren't mitigated by checking more often, they need separate controls (e.g. B2
  Object Lock, currently disabled/accepted).

Tasks:
- [x] Playbook: monthly `restic check --read-data-subset=n/6` timer (cycling `n`
      1→6, restarting every 6 months) to catch B2-side repo corruption before we
      need a restore, not during one — this is a *different* failure mode than ZFS
      scrub (verifies B2's copy, not the local disk)
- [x] Find out why the 2026-10-11 scrub was skipped — server was off 10-04 → 10-18
      (see "Current state" above)
- [x] Check how that boot ended — someone pressed the power button, not a crash
- [x] Playbook: weekly `zpool scrub data` + parse `zpool status -v` + targeted
      restic restore for any flagged files (the detect→identify→repair loop above).
      systemd timer with `Persistent=true` so a missed run catches up after boot;
      ping healthchecks.io check `zfs-scrub` (cron weekly, UTC)
- [x] Decide on the stock cron scrub once the timer exists: comment out only the
      scrub line in `/etc/cron.d/zfsutils-linux` (dpkg conffile — local edit is kept
      on upgrade) and keep the TRIM line, or leave it as a harmless extra run
- [x] ZED → ntfy.sh for pool faults between scrubs (degraded pool, device
      errors). ZED 2.2.2 has no native ntfy support, so deploy a custom zedlet
      (e.g. `/etc/zfs/zed.d/statechange-ntfy.sh`) that curls ntfy.sh with the
      `ZEVENT_*` details. Scrub errors themselves are already covered by the
      scrub script's exit code via healthchecks.io

### 2. AdGuard Home — DNS ad blocking + parental controls

- Runs on the **server** as a Podman Quadlet (`playbooks/adguard.yml`), not the
  router: the MikroTik hEX S is MMIPS, which RouterOS's container package doesn't
  support (check: `/system resource print` → `architecture-name`)
- Per-device scheduling, category blocking, clean dashboard
- Clients get the server as DNS **directly from DHCP**. Going via the router's DNS
  forwarder would make every query look like it came from the router, so per-device
  rules and stats stop working
- Trade-off: DNS depends on server uptime (it was off 2026-10-04 → 10-18). Regular
  devices get `[server, router]` as DNS so they fail open (some OSes query the
  secondary anyway and bypass the filter); kids' devices get the server only
  (fail closed)
- Config lives in git as the ansible-vault encrypted file
  `playbooks/files/adguard/AdGuardHome.yaml` (byte-stable as AdGuard writes it,
  so re-applying is a no-op, while keeping the password hash, clients, schedules,
  and custom rules out of the public repo). `make adguard-diff` inspects live
  UI drift locally, `make adguard-pull` fetches and re-encrypts it into the repo,
  `make edit-adguard` edits it directly, and `make run` writes the repo version
  only on change (stop → write → start) so unchanged runs never interrupt DNS
- [x] Playbook: deploy AdGuard Home (host network on the LAN IP, first-run setup
      via the install API, ufw rules, `data/adguard` dataset)
- [x] Add `adguard_admin_password` to the vault, apply `playbooks/adguard.yml`,
      verify with `dig @192.168.88.6` (2026-10-25). Upstream is Cloudflare Security
      over DoH, set in the UI like on the router; latency is on par with the router
- [x] Router: DHCP `dns-server=192.168.88.6,192.168.88.1` on `192.168.88.0/26`. The
      router's own upstream (1.1.1.2 + DoH) is independent of AdGuard. Fallback to
      the router tested by stopping AdGuard
- [x] Server's own resolver doesn't depend on AdGuard. The server gets its address
      from a DHCP reservation (not netplan), so its lease carries the DHCP option
      `dns-router-only` (code 6, `0xC0A85801` = 192.168.88.1); a per-lease option
      beats the network's `dns-server`. Checked 2026-10-25 with `resolvectl status`.
      Keep the router's upstream DNS independent of AdGuard, or restic, heartbeat
      and ntfy lose DNS when it's down
- [x] PR: config in git — vault-encrypted `playbooks/files/adguard/AdGuardHome.yaml`
      with `make adguard-pull` / `make adguard-diff` / `make edit-adguard`,
      stop → write → start on change only (0 changed on repeat apply), and web UI
      narrowed from `0.0.0.0:3000` to `127.0.0.1:3000` behind Traefik (direct
      port `3000` UFW rules removed)
- [x] ufw: DNS (53) allowed from the WireGuard network `10.0.0.0/24` via
      `adguard_allowed_networks`, not `allowed_networks` (that also opens SSH and
      Immich)
- [ ] Own iPhone (replaces NextDNS): WireGuard profile with `DNS = 192.168.88.6` and
      `AllowedIPs = 192.168.88.6/32` (or `192.168.88.0/24` for router/LAN access),
      On-Demand on Cellular + Wi-Fi except home SSID. Decided against exposing DoH
      (`dns.froeb.se`) over Cloudflare Tunnel — WireGuard keeps DNS completely off
      the public internet. Confirmed 2026-12-05 that MikroTik currently NATs WG→LAN
      (Query Log showed `192.168.88.1`); removing that rule is tracked under item 13.
      Run NextDNS in parallel for a month before cancelling: away from home the phone
      has no DNS if the server or home uplink is down
- [ ] Pause switch (router-side, instant): firewall rules at the top of `forward`
      drop traffic from/to addresses in the `paused` list; scripts
      `pause-phone-1`/`resume-phone-1` (and `pause-phones`/`resume-phones`) add or
      remove the IP and flush its connections. Run from an iPhone Shortcut ("Run
      Script Over SSH") as the restricted router user `pause` (LAN + WG only). It
      only covers Wi-Fi: a phone with mobile data falls back to cellular, so use
      Screen Time Downtime for a full stop. Devices are `phone-1`/`phone-2`, no
      names in the router, AdGuard or this repo
- [ ] The two kids' iPhones: static leases with `address-lists=phones` and the DHCP
      option `dns-adguard-only` (code 6, `0xC0A85806` = 192.168.88.6, same mechanism
      as the server's `dns-router-only`), so they never see the router as DNS.
      Identify them with a unique lookup (`identify-1.example.com` in Safari, read
      the client in the Query Log). Use the Wi-Fi address shown in the phone's Wi-Fi
      details; it can change if the network is forgotten. Router forward rule
      dropping port 53/853 from their IPs except to AdGuard; block
      `mask.icloud.com` + `mask-h2.icloud.com` (makes iOS turn Private Relay off on
      the network); per-client blocked services + schedules in the UI (verify each
      on a device)
- [ ] Kids off home Wi-Fi: WireGuard (DNS-only profile, On-Demand) as soft
      enforcement. iOS can't lock an always-on VPN without MDM/supervision, so they
      *can* switch it off; accepted because they're unlikely to look (iOS shows a
      VPN badge and a Settings toggle, so revisit if that changes). Their
      router-side peers must reach only 192.168.88.6:53 (router forward rule),
      never SSH/Immich. Otherwise use Screen Time's web filter, and lock "Cellular
      Data Changes" if the phone should be Wi-Fi-only
- [ ] Once phones, pause switch, and per-client rules are added in the UI, run
      `make adguard-pull` to commit the updated encrypted `AdGuardHome.yaml`
- [ ] Reminder: progress AdGuard maturity soon. Last touched 2026-10-25; the phone,
      pause switch and kids' items above are what decide when the config is ready
- [x] ~~Add `/data/adguard/conf` to the restic backup~~ — superseded by vault-encrypted
      `AdGuardHome.yaml` in git (`/data/adguard/work` is ephemeral logs/stats/cache)
- [x] Renovate regex manager for `adguard_version` (Quadlet `.container.j2` files
      aren't picked up by default)

### 3. Traefik — reverse proxy

- Clean URLs (`foto.froeb.se`, `adguard.froeb.se`, etc.) instead of raw IPs and ports
- Names are LAN-only for now: AdGuard rewrites `*.froeb.se` to the server. The
  public name for Immich (`foto.froeb.se`) comes with the tunnel, under the same
  wildcard cert
- TLS: one wildcard `*.froeb.se` from Let's Encrypt via Cloudflare DNS-01
  (`playbooks/traefik.yml`, token in vault as `traefik_cf_dns_api_token`). Cert
  state is in `/etc/traefik/acme` and isn't backed up
- Single entry point — do this before adding more services
- [x] Playbook: deploy Traefik container + config (`playbooks/traefik.yml`, routes
      in `playbooks/templates/traefik/routes.yaml.j2`). Wildcard issued 2026-10-31
- [x] AdGuard rewrite: wildcard `*.froeb.se` → `192.168.88.6`. One rule covers
      every Traefik service, so no per-service DNS; captured in the encrypted
      `playbooks/files/adguard/AdGuardHome.yaml` via `make adguard-pull`
- [x] Cloudflare: public wildcard `*.froeb.se` → `192.168.88.6`, DNS only (not
      proxied, since Cloudflare can't reach a private IP). Makes the public answer
      match AdGuard's. Without it, clients that query the router got the proxied
      Cloudflare IPs and bypassed the rewrite. Loopia-parked `froeb.se`, `www` and
      the proxied `*.froeb.se` records were removed
- [x] Router DHCP DNS: `192.168.88.6,192.168.88.1`. The router is the fallback
      again, safe now that its answer for `*.froeb.se` matches AdGuard's. Clients
      that query the router first skip AdGuard filtering. Clients pick up the
      change on lease renewal (Wi-Fi off/on)
- [x] AdGuard web UI behind Traefik at `adguard.froeb.se` (LAN and WireGuard)
- [x] NanoKVM Pro behind Traefik at `kvm.froeb.se` (LAN and WireGuard; keep direct IP bookmarked as out-of-band fallback when `homeserver` is down)
- [x] Manage Cloudflare DNS declaratively via OpenTofu (`tofu/cloudflare/dns.tf`,
      superseded Ansible `community.general.cloudflare_dns` plan — manages wildcard
      `*.froeb.se` → `192.168.88.6`, future tunnel CNAMEs, and the existing iCloud
      Mail / DMARC records via GitOps)
- [x] Migrate Immich to sit behind Traefik (close the direct `:2283` publish — bound
      to `127.0.0.1:2283` in `immich-server.container.j2` and legacy port 2283 UFW
      allow/route rules removed in `playbooks/ufw.yml`)

### 4. Cloudflare Tunnel — external access

- Expose services externally without opening ports on the router (zero UFW changes)
- Family access via shared Immich albums (`foto.froeb.se`)
- **Architecture:**
  - **Remotely-managed tunnel** (`config_src = "cloudflare"`, single `cloudflared_tunnel_token`
    in `group_vars/homelab/vault.yml`), so the server side is fixed once and the entire
    Cloudflare side (ingress config, DNS records, future WAF/Access rules) can be 100%
    GitOps-managed via **OpenTofu** (`cloudflare/cloudflare` provider).
  - **Traefik loopback isolation:** dedicated `tunnel` entrypoint bound to `127.0.0.1:8443`
    with `forwardedHeaders.trustedIPs: ["127.0.0.1/32"]` and `http.tls: {}`. Only public
    routers explicitly attached to `tunnel` are reachable externally; LAN-only services
    (`adguard.froeb.se`, `kvm.froeb.se`, `umami.froeb.se`, `linkwarden.froeb.se`) stay strictly on `websecure` (`:443`), while `foto.froeb.se` splits across `websecure` (full access) and `tunnel` (admin UI/APIs blocked).
  - **Split-horizon DNS:** AdGuard's wildcard `*.froeb.se` → `192.168.88.6` keeps LAN and
    WireGuard traffic local to Traefik (full speed, avoids Cloudflare's 100 MB upload
    limit), while external clients resolve public CNAMEs through the tunnel.
  - **Container hardening:** `docker.io/cloudflare/cloudflared:<pinned>` Quadlet (tracked
    by Renovate), `Network=host`, `ReadOnly=true`, `DropCapability=ALL`,
    `NoNewPrivileges=true`, `--no-autoupdate --metrics 127.0.0.1:20241 run`, `TUNNEL_TOKEN`
    in `/etc/cloudflared/cloudflared.env` (`0600`, `diff: false`, `no_log: true`), QUIC UDP
    buffer sysctls (`net.core.rmem_max` / `wmem_max` = `7500000`), readiness check against
    `http://127.0.0.1:20241/ready`, and `-/etc/cloudflared` in `github-runner.service.j2`
    `InaccessiblePaths`.
- Phase 1 — Tunnel infrastructure (separate PR, no public services exposed yet):
  - [x] Create remotely-managed tunnel in Cloudflare Zero Trust Dashboard (no public
        hostnames yet) and add `cloudflared_tunnel_token` to `group_vars/homelab/vault.yml`
        (separate commit before the playbook so GitOps can deploy cleanly)
  - [x] Traefik: add loopback `tunnel` entrypoint (`127.0.0.1:8443`,
        `forwardedHeaders.trustedIPs: ["127.0.0.1/32"]`, `http.tls: {}`) and `wait_for`
        check in `playbooks/traefik.yml`
  - [x] Playbook: deploy `cloudflared` Quadlet (`playbooks/cloudflared.yml`, imported in
        `site.yml` after Traefik), QUIC sysctls, `/ready` check, `-/etc/cloudflared` in
        `github-runner.service.j2`, and Renovate regex manager for `cloudflared_version`
- Phase 2 — Cloudflare GitOps via OpenTofu:
  - [x] Set up OpenTofu (`1.13.12` pinned in `Dockerfile` + Renovate) with the
        `cloudflare/cloudflare` v5 provider, encrypted remote state in private Backblaze B2
        (`strutserver-tofu-state`, OpenTofu PBKDF2 + AES-GCM client-side encryption),
        PR CI (`tofu fmt` + `tofu validate`), and full `ansible-gitops` reconciliation
        (auto-apply on merge to `main` + daily drift check)
  - [x] Declaratively manage the tunnel (`cloudflare_zero_trust_tunnel_cloudflared`,
        imported existing `homelab` tunnel with `prevent_destroy`), ingress config
        (`cloudflare_zero_trust_tunnel_cloudflared_config` → `https://127.0.0.1:8443`
        with `origin_server_name` + `http_status:404` catch-all), and all `froeb.se`
        DNS records (`cloudflare_dns_record` for wildcard `*.froeb.se`, public CNAMEs,
        and iCloud Mail / DMARC records)
- Phase 3 — Expose Immich (`foto.froeb.se`):
  - [x] Traefik: expose `foto.froeb.se` via split `foto` (`websecure`, full access, owns
        wildcard `*.froeb.se` cert) and `foto-tunnel` (`tunnel`, admin UI/APIs blocked)
        routers pointing to Immich (`http://127.0.0.1:2283`), and remove redundant
        `immich.froeb.se`
  - [x] OpenTofu: route `foto.froeb.se` → `https://127.0.0.1:8443`
        (`origin_server_name: foto.froeb.se`), proxied CNAME
        `foto.froeb.se` → `<tunnel-id>.cfargotunnel.com`, and Cloudflare WAF rules
        (`waf.tf`: geo allowlist `SE` + `/api/auth/login` rate limiting)
  - [ ] Immich Admin UI: set External Domain to `https://foto.froeb.se` so shared album
        links use the public URL (LAN/WireGuard clients also use `foto.froeb.se` via
        AdGuard split-horizon DNS)

### 5. Monitoring stack — Uptime Kuma + Grafana + Prometheus

- **Uptime Kuma:** uptime checks for all services + GitHub Pages
- **Grafana + Prometheus + Node Exporter:** CPU, RAM, disk, network, ZFS health, per-container usage
- [ ] Playbook: deploy Prometheus + Node Exporter
- [ ] Playbook: deploy Grafana with dashboards
- [ ] Playbook: deploy Uptime Kuma
- [ ] Configure monitors for all running services + GitHub Pages

### 6. Ntfy — push notifications

- Self-hosted push notification server
- Used by Uptime Kuma, restic, Healthchecks, Watchtower etc
- [ ] Playbook: deploy Ntfy container
- [ ] Wire up Uptime Kuma + restic alerts to Ntfy (restic already alerts via
      healthchecks.io → ntfy.sh)
- Self-hosting on *this* server is fine for app/service notifications, but
  server-down and backup alerts must keep going to ntfy.sh — a local ntfy dies
  with the server it's supposed to report on

### 7. Umami — website analytics

- Cookieless, GDPR-compliant, no banner needed
- Tracks pageviews, referrers, devices for `frobpartner.se` (and GitHub Pages site)
- Podman Quadlets (`ghcr.io/umami-software/umami` + `postgres:17-alpine`, ZFS dataset
  `data/umami/postgres` with `recordsize=8192`), bound to `127.0.0.1:3001` behind Traefik
- Anti-adblock endpoints: `TRACKER_SCRIPT_NAME=s.js`, `COLLECT_API_ENDPOINT=/api/event`,
  `SKIP_LOCATION_HEADERS=1` (full country/region/city via bundled GeoLite2 DB)
- Admin UI is LAN/WireGuard-only at `https://umami.froeb.se`; public traffic on
  `https://analytics.frobpartner.se` (once Cloudflare Tunnel from item 4 is deployed)
  only exposes `/s.js`, `/api/event`, `/share/*`, `/api/share/*`, `/api/websites/*`,
  `/_next/*`, and `/favicon.ico`
- [x] Playbook: deploy Umami (`playbooks/umami.yml`), ZFS datasets, Traefik admin router,
      Renovate pin tracking, and first-run admin password rotation + website creation
- [ ] Add `umami_db_password`, `umami_app_secret`, and `umami_admin_password` to
      `group_vars/homelab/vault.yml` (separate commit before the playbook commit)
- [ ] After Cloudflare Tunnel (item 4) is deployed: add `umami-public` Traefik router on
      the `tunnel` entrypoint and Cloudflare Tunnel ingress + proxied CNAME for
      `analytics.frobpartner.se`
- [ ] Enable Share URL for `frobpartner.se` in Umami UI (`https://umami.froeb.se`) and
      add the `<script defer src="https://analytics.frobpartner.se/s.js" data-website-id="<UUID>">`
      tag to `frobpartner.se`
- [ ] Add script tag to GitHub Pages site

### 8. Knowledge repository — one store for every LLM interaction

Goal: every interaction with any LLM (Claude, OpenAI, future providers) lands in
one provider-agnostic store on the server, reusable whichever provider is used
that month or year. The store is the product; harnesses and providers are
replaceable clients.

**Constraints:**
- Subscriptions only for the official clients (Claude Code, Codex CLI). No
  subscription OAuth in custom harnesses, and no model calls in the store itself.
  Terms: Claude Pro/Max OAuth is for Claude Code and claude.ai only; Codex sign-in
  reuse by third-party tools isn't clearly allowed. Re-check before adding anything
- Consumer web/mobile apps (claude.ai, ChatGPT) can't reach the LAN store live.
  They get history through exports and manual upload
- Syncthing comes last: sync only once the layout is settled

**Layout** (`/data/knowledge`, own ZFS dataset):
- `projects/<slug>/` — `README.md` (frontmatter), `notes/`, `conversations/`, `sources/`
- `areas/` — ongoing non-project topics (health, finance, reading)
- `_inbox/` — unsorted captures, triaged later
- `_templates/` — project and conversation templates
- `raw/<provider>/` — untouched provider JSON, never edited; Markdown is re-rendered
  from here if the format changes

**Conversation format:** one Markdown file per conversation, `## User` /
`## Assistant` turns, frontmatter: `id`, `provider`, `model`, `project` (null →
`_inbox/`), `started`, `source` (`claude-code` | `codex` | `export`), `raw` (path).

**Search:** SQLite FTS5 index, rebuilt by the watcher on change. Embeddings
(sqlite-vec) only once keyword search isn't enough.

**Access:** `kb` CLI (new project from template, search, read) plus an MCP server
(`search`, `read`, `list_projects`, `create_project`, `append_note`) so Claude Code
and Codex CLI see identical data. Phone access over WireGuard comes in phase 4.

Phase 1 — structure and history
- [x] Create `data/knowledge` ZFS dataset, mount at `/data/knowledge`
- [x] Playbook: layout, templates, and `kb` script (new project from template,
      refuses to overwrite, kebab-case slugs) (`playbooks/knowledge.yml`)
- [ ] Playbook: git auto-commit watcher (`inotify` + debounce, systemd path unit).
      Every change is committed, so there's an audit trail whichever client wrote it
- [ ] Extend restic → B2 to `/data/knowledge` with its own tag (after item 1 is
      done). Consider a tighter retention window than photos; text is cheap to snapshot

Phase 2 — capture
- [ ] Converter: provider data exports (ChatGPT, Claude) from `_inbox/` into
      `raw/` and `conversations/`
- [ ] Capture from Claude Code (hooks writing finished sessions) and Codex CLI
      (session files). Verify current file locations and hook events first
- [ ] Run Claude Code and Codex CLI on the server in `tmux`, signed in with own
      subscriptions. Verify `tmux` persistence over SSH

Phase 3 — search and access
- [ ] FTS5 index, rebuilt on change
- [ ] MCP server; connect Claude Code and Codex CLI to it
- [ ] `kb search` and `kb read` subcommands

Phase 4 — sync and phone
- [ ] Playbook: Syncthing (Mac, phone, server; WireGuard only, discovery and relay off)
- [ ] Obsidian vault sync: Mac, and phone via Möbius Sync (~$10 one-time, since
      Syncthing doesn't run on iOS)
- [ ] HTTP endpoint over WireGuard for phone search and read
- [ ] Semantic search (sqlite-vec), only if FTS isn't enough
- [ ] Evaluate ChatGPT mobile remote relay for phone-initiated sessions. Check
      subscription terms first

### 9. Paperless-ngx — document archive

- OCRs scanned documents, makes PDFs searchable
- Auto-tags by rules (sender, type etc), ML-assisted suggestions
- Self-hosted archive for deklarationer, kvitton, försäkringar
- [ ] Playbook: deploy Paperless-ngx

### 10. Vaultwarden — self-hosted Bitwarden

- Bitwarden app caches passwords locally — works offline if server is down
- Consider keeping Bitwarden subscription as fallback or export vault regularly
- [ ] Playbook: deploy Vaultwarden
- [ ] Migrate Bitwarden account to self-hosted server

### 11. Forgejo — GitHub mirror

- Lightweight self-hosted Git (GitHub-like UI)
- Use push mirrors to auto-sync GitHub repos locally — GitHub stays primary
- [ ] Playbook: deploy Forgejo
- [ ] Configure push mirrors for GitHub repos

### 12. Home Assistant — home automation

- [ ] Playbook: deploy Home Assistant container
- [ ] Future: Frigate (IP cameras + local AI detection) + ESPHome (DIY sensors)
- [ ] Fun project: OpenRGB SDK server (`--server`, port 6742) + Home Assistant
      (`openrgb-ha`) — expose the Corsair RAM and motherboard RGB LEDs as lights
      and drive them as a physical server-health indicator (dark when healthy,
      red/amber on ZFS scrub, restic backup, or service failures)

### 13. Security hardening

- **Fail2ban:** host-level IP banning after repeated failed logins
- **CrowdSec:** intrusion detection, watches logs and auto-bans suspicious IPs — good once services are exposed via Cloudflare Tunnel
- [ ] Playbook: install and configure Fail2ban
- [ ] Playbook: deploy CrowdSec

**Network & WireGuard hardening (checked 2026-12-05):**
- Remote DNS stays strictly over WireGuard — no public `dns.froeb.se` DoH endpoint
  over Cloudflare Tunnel (keeps DNS off the internet; item 4 stays for externally
  shared services like `foto.froeb.se`).
- Confirmed on MikroTik hEX S (`RouterOS 7.25.2`) that `srcnat` rule
  `out-interface=bridge src-address=10.0.0.0/24` masquerades all WG→LAN traffic as
  `192.168.88.1` (verified in AdGuard Query Log). That also makes `ufw` treat WG
  clients as LAN (`192.168.88.0/24`), so SSH (`:22`), direct Immich (`:2283`), and
  direct AdGuard (`:3000`) currently depend on that NAT rule over WG.
- `wg0` (`10.0.0.1/24`) is in `interface-list=LAN`, which grants any WG peer full
  router (`input`) and LAN (`forward`) access (and makes the 4 `(WG)` DNS/DoT/DoQ
  drop rules duplicates of the 4 `(LAN)` rules).
- Apple WireGuard clients (macOS + iOS): staying on the official `WireGuard.app`
  (`1.0.16`, last updated Feb 2023) while it works reliably with `responder=yes`.
  If a future macOS/iOS update breaks On-Demand or wake recovery — or if an
  actively patched `wireguard-go`/Go runtime is wanted — switch to **Passepartout**
  (open-source, self-hosted, no third-party control plane, free for WireGuard on
  macOS + iOS using the same MikroTik `.conf` files).
- [x] Router (MikroTik): set `responder=yes` on roaming WireGuard peers (Mac,
      iPhone) and keep `persistent-keepalive` unset on the router (keep
      `PersistentKeepalive = 25` on the clients only). Stops RouterOS from trying
      to initiate handshakes to stale NAT ports while devices sleep, which caused
      DNS/tunnel stalls on wakeup until WireGuard was restarted — preserve this
      setting when adopting router config as code below
- [x] `ufw` (`group_vars/all.yml`): add only own WireGuard peer `/32` IPs (Mac,
      iPhone — from `/interface wireguard peers print`) to `allowed_networks` before
      disabling WG→LAN NAT, so SSH/admin ports stay restricted to own devices rather
      than all of `10.0.0.0/24`
- [ ] Router (MikroTik): disable and remove `srcnat` masquerade
      `out-interface=bridge src-address=10.0.0.0/24`, then verify AdGuard Query Log
      shows each device's real `10.0.0.x` IP (return traffic already routes via
      `192.168.88.1`)
- [ ] Router (MikroTik): restrict `wg0` access to an address list of own `/32` peer
      IPs instead of adding all of `wg0` to `interface-list=LAN`; clean up the
      duplicate `(WG)` DNS/DoT/DoQ drop rules
- [ ] Router config as code: manage MikroTik declaratively instead of manual
      WinBox/CLI edits — choose between **OpenTofu + `terraform-routeros/routeros`**
      (RouterOS 7 REST API over `www-ssl` restricted to `192.168.88.0/26`; real
      plan/drift detection, `routeros_move_items`, incremental `import`) and
      **Ansible `community.routeros.api_modify`** (API-SSL `8729`, single toolchain).
      Adopt NAT, WireGuard peers, DHCP reservations, and custom firewall rules first;
      leave WAN/bridge/management untouched until verified and keep a `/system backup`
      + MAC-WinBox fallback

### 14. Changedetection.io — website change monitoring

- Monitors any website for changes, notifies via Ntfy
- Useful for price tracking, pages without RSS
- [ ] Playbook: deploy Changedetection.io

### 15. Watchtower — container update notifications

- Watches for new container image versions, notifies via Ntfy
- Set to notify only, not auto-update
- [ ] Playbook: deploy Watchtower

### 16. Renovate — dependency update PRs

- Opens PRs when container image tags or Ansible roles have updates
- Self-hosted bot, works with GitHub or Forgejo — this is about a Renovate
  *instance* for tracking container updates across the whole homelab
  (Immich, future services), a bigger separate project
- For **this repo specifically**, the free GitHub App + `renovate.json` (see
  item 18) already covers it — no need to wait for this item
- [ ] Deploy Renovate bot
- [ ] Configure for this repo

### 17. Healthchecks — cron job monitoring

- Pings via Ntfy if a scheduled job (e.g. restic backup) doesn't check in
- Essential companion to restic
- Currently using hosted healthchecks.io (free tier) → ntfy.sh. Keep it off-box:
  a self-hosted instance on this server can't alert when the server itself is down
- [ ] Playbook: deploy Healthchecks (only if moved to a *different* host)
- [x] Wire up restic backup + check timers to Healthchecks

### 18. GitHub Actions CI + Private Runner Ansible GitOps

Architecture decision (2026-12-05):
- **PR opened on public `jofrb/homelab-infra`** → GitHub-hosted runner
  (`ubuntu-latest`) → `ansible-lint` + `ansible-playbook site.yml --syntax-check`
  (no server access, required by the `Main branch` ruleset).
- **Merge to `main` on `jofrb/homelab-infra`** → `.github/workflows/trigger-deploy.yml`
  (inside the `main`-only `deploy-trigger` GitHub Environment, zero third-party
  Actions) sends `repository_dispatch` (`homelab-infra-main-updated`) to the
  **private** companion repo `jofrb/homelab-deploy`.
- **Private `jofrb/homelab-deploy`** → runs on the hardened self-hosted runner
  (`playbooks/github-runner.yml`) on `homeserver` (`github-runner` unprivileged
  user, systemd sandbox hiding `/data` and all `/etc/*` secret directories,
  zero third-party Actions), invoking `sudo /usr/local/bin/ansible-gitops-trigger`
  (zero-argument sudoers rule) which launches `ansible-gitops-deploy.service` in
  PID 1's clean root namespace to pull `origin/main`, rebuild the pinned
  `Dockerfile` via Podman when inputs change, apply `site.yml` using a
  host-local IP-restricted SSH key and on-host vault password, stream private
  logs back to `jofrb/homelab-deploy`, and push `ntfy.sh` alerts.
- **Boot catch-up & daily drift check** → `ansible-gitops.timer` catches up any
  merge missed while the server was powered off (`OnBootSec=2min`), and
  `ansible-gitops-drift.timer` runs `--check --diff` daily at 05:00 UTC.

Why split-repo private runner instead of alternatives:
- **Not Argo CD:** Argo CD reconciles Kubernetes manifests against a k8s API
  server; this homelab is bare-metal Ubuntu + ZFS + Podman Quadlets. (If apps
  ever move to k3s + Argo CD later, this remains the host-layer GitOps foundation.)
- **Not a self-hosted runner directly on public `jofrb/homelab-infra`:** A
  personal public repo cannot isolate a self-hosted runner from outside fork PRs
  and exposes full deployment logs publicly. Keeping the runner in private
  `jofrb/homelab-deploy` eliminates both risks while keeping `homelab-infra` public.

Security considerations:
- `sha_pinning_required: true` enabled on both `jofrb/homelab-infra` and
  `jofrb/homelab-deploy`; deploy workflows use zero third-party Actions
- Renovate keeps pinned Actions, Dockerfile digest, and Ansible pins current
  with one config file (`renovate.json`)
- Zero inbound ports and zero server credentials in GitHub Secrets (`vault-password`
  and IP-restricted SSH key stay `root:root 0600` on `homeserver`, unreadable even
  by `github-runner`). Only `DEPLOY_DISPATCH_TOKEN` (fine-grained PAT scoped to
  `contents: write` on `jofrb/homelab-deploy` only) lives in the `main`-only
  `deploy-trigger` environment
- Runner registered with a short-lived 1-hour token (`make bootstrap-runner`);
  no persistent GitHub PAT stored on `homeserver`
- "Require approval for all outside collaborators" enabled on `jofrb/homelab-infra`

Tasks:
- [x] Create private companion repo `jofrb/homelab-deploy` with `deploy.yml`
- [x] Enable `sha_pinning_required: true` on both repos and `main`-only
      `deploy-trigger` environment on `jofrb/homelab-infra`
- [x] Playbooks: containerized reconciler (`playbooks/gitops.yml`) + sandboxed
      private self-hosted runner (`playbooks/github-runner.yml`)
- [x] `.github/workflows/ci.yml` (`ansible-lint` + `site.yml --syntax-check`)
      and `.github/workflows/trigger-deploy.yml` (`repository_dispatch`)
- [x] Harden `immich.yml` and `restic.yml` env templates with `diff: false` + `no_log: true`
- [x] Pin all Actions to commit hash (already the case in `ci.yml`)
- [x] Add `renovate.json` (Actions digests, Dockerfile digest, Galaxy collections)
- [x] Install the Renovate GitHub App on this repo (config alone doesn't run it —
      see item 16 note)
- [x] Make repo public
- [x] Add `DEPLOY_DISPATCH_TOKEN` fine-grained PAT (`jofrb/homelab-deploy`
      `contents: write` only) to the `deploy-trigger` environment on `jofrb/homelab-infra`
- [x] Enable "Require approval for all outside collaborators" in GitHub repo
      Settings → Actions → General on `jofrb/homelab-infra`

### 19. SOPS secrets migration

- Replace ansible-vault with SOPS + age key
- age key on YubiKey via PIV slot — hardware-bound, no plaintext key
- SOPS supports multiple recipients — same vault file encrypted for YubiKey + CI key
- [ ] Install `community.sops` Ansible plugin
- [ ] Migrate `group_vars/homelab/vault.yml` to SOPS format
- [ ] Rotate vault password after migration (git history contains old encrypted vault)

### 20. Model routing and budget — for the knowledge router (item 8)

- Route by data class: personal content (family, kids, finance, health, Paperless)
  goes to the paid tier only; non-personal content goes to the Gemini free tier first,
  with paid fallback on quota or 429
- Gemini free tier is available on the account (confirmed 2026-11-07). Unpaid-tier data
  may be used to improve Google products and may be human-reviewed, so no personal
  data goes there
- [ ] Record `data_policy: free | paid` on every enriched item
- [ ] Monthly total spend ceiling in the router ledger (SQLite, tokens × price per call).
      Refuse calls past the ceiling. Total only, no per-provider limits. Counts only
      calls that go through the router
- [ ] Price table in config, checked against provider pricing pages (prices change)
- [ ] No Google Cloud billing kill switch (not needed with the router ledger)

### 21. Remote coding and phone access

- All coding happens on the server, using subscriptions through the official CLIs
- Phase 1, server as dev box:
  - [ ] nix-config on the server (home-manager, Linux). See nix-config TODO
  - [ ] Claude Code and Gemini CLI on the server, signed in with own accounts
        (check Gemini CLI terms first)
  - [ ] Projects directory on the server, convention TBD
- Phase 2, phone:
  - [ ] mosh and tmux on the server; ufw allows UDP 60000–61000 from the WireGuard
        subnet only
  - [ ] Blink Shell (paid, one-time) with a Secure Enclave key:
        `mosh <host> -- tmux new -A -s main`
  - [ ] Verify reattach over cellular and across Wi-Fi switches

### 22. Creality K2 Pro — local control (Mainsail) + WAN isolation

- Printer at `192.168.88.52` continuously polls `api.crealitycloud.com` (`A` + `AAAA`,
  flooding AdGuard Query Log; noted 2026-12-05)
- Stock firmware already runs modified Klipper with Moonraker (`:7125`) and built-in
  Fluidd (`:4408`). Moving off Creality Cloud keeps LAN printing and remote access over
  WireGuard
- [ ] Router (MikroTik): assign `192.168.88.52` a static DHCP lease and add a `forward`
      rule blocking its outbound WAN access (keeps LAN + WireGuard working while
      stopping cloud telemetry and hardcoded fallback DNS)
- [ ] AdGuard Home: block `||crealitycloud.com^$client=192.168.88.52` and quiet retry
      spam via Query Log ignored domains (or disable logging for the printer client)
- [ ] Verify stock Moonraker (`http://192.168.88.52:7125/server/info`) and built-in
      Fluidd (`http://192.168.88.52:4408`) over LAN; test OrcaSlicer local printing
- [ ] Decide on Mainsail deployment:
      - **Server-side (no printer mods):** Podman Quadlet (`ghcr.io/mainsail-crew/mainsail`)
        behind Traefik at `printer.froeb.se`, proxying Moonraker API/WebSocket paths to
        `192.168.88.52:7125` (avoids CORS/mixed-content and leaves printer firmware intact)
      - **On-printer (root):** enable official root on touchscreen (*Settings → Root
        account information*), back up `/usr/data/printer_data/config`, disable Creality
        Cloud daemon, and install Mainsail (`:4409`) via a K2 Pro-compatible script —
        or evaluate `grant0013/K2-OpenKlipper` for full mainline Klipper (verify K2 Pro
        300×300 mm and CFS support first; avoid K1 scripts)

### 23. Automated OS updates + reboot reminders

- **Why:** Ubuntu 24.04's stock `unattended-upgrades` only enables `-security` (leaving
  `-updates` bugfixes, kernel point releases, ZFS, Podman, and systemd updates pending),
  keeps automatic reboots off, and does not prune old kernels. Playbooks intentionally use
  `state: present` so `site.yml` and `ansible-gitops-drift.timer` stay deterministic; OS
  patching should be configured declaratively via Ubuntu's native update tooling rather
  than running `apt upgrade` inside `site.yml`
- **Architecture:**
  - **Unattended upgrades (`playbooks/updates.yml`):** deploy a drop-in at
    `/etc/apt/apt.conf.d/51unattended-upgrades-homelab` (avoids dpkg conffile conflicts on
    `50unattended-upgrades`) enabling both `${distro_id}:${distro_codename}-security` and
    `${distro_id}:${distro_codename}-updates`, plus `Remove-Unused-Kernel-Packages`,
    `Remove-New-Unused-Dependencies`, and `Remove-Unused-Dependencies`. (Ubuntu's phased
    updates may still hold individual packages for a few days — expected safety behavior)
  - **Daemon restarts (`needrestart`):** drop `/etc/needrestart/conf.d/99-homelab.conf`
    with `$nrconf{restart} = 'a';` so daemons using upgraded shared libraries restart
    automatically without interactive prompts
  - **Reboot policy — scheduled reminders (no auto-reboot):** keep
    `Unattended-Upgrade::Automatic-Reboot "false"`. Run a scheduled daily systemd timer
    that checks `/var/run/reboot-required` and pushes a reminder to `ntfy.sh`
    (`ntfy_topic`, including packages listed in `/var/run/reboot-required.pkgs`) so
    kernel/`libc`/`systemd`/ZFS reboots happen manually at a convenient time
  - **Failure alerting:** `OnFailure=` systemd drop-in on `apt-daily-upgrade.service`
    that pushes an `ntfy.sh` alert if an unattended upgrade fails (broken dpkg state,
    held packages, full `/boot`)
  - **Outside `unattended-upgrades` (tracked separately):**
    - Major Ubuntu LTS upgrades (`do-release-upgrade`, e.g. 24.04 → 26.04) stay manual
    - Firmware (UEFI/BIOS, NVMe via `fwupdmgr`) stays manual; `amd64-microcode` is
      covered by `apt`
    - Snaps (if any are installed) auto-refresh via `snapd`
    - Non-apt pinned host binaries (`github_runner_version`, `openrgb_version` in
      `group_vars/homelab/vars.yml`) can be tracked via Renovate regex managers
- Tasks:
  - [x] Playbook (`playbooks/updates.yml`, imported in `site.yml`): install/enable
        `unattended-upgrades`, `apt-daily.timer`, and `apt-daily-upgrade.timer`, and
        deploy `/etc/apt/apt.conf.d/51unattended-upgrades-homelab` (`-security` +
        `-updates`, unused kernel/dependency cleanup, `Automatic-Reboot "false"`)
  - [x] `needrestart`: deploy `/etc/needrestart/conf.d/99-homelab.conf`
        (`$nrconf{restart} = 'a';`) for automatic non-interactive daemon restarts after
        shared-library upgrades
  - [x] Reboot reminder timer: deploy a scheduled daily systemd service/timer (e.g.
        `os-reboot-reminder.timer`) that checks `/var/run/reboot-required` and sends an
        `ntfy.sh` reminder listing pending packages from `/var/run/reboot-required.pkgs`
  - [x] Failure alerting: deploy an `OnFailure=` systemd drop-in for
        `apt-daily-upgrade.service` that notifies via `ntfy.sh` when unattended upgrades
        fail (add any new secret env directory to `github-runner.service.j2`
        `InaccessiblePaths`)
  - [x] Optional: add a periodic notify-only `fwupdmgr get-updates` check for BIOS/NVMe
        firmware (manual install only)
  - [x] Renovate (`renovate.json`): add custom regex managers for `github_runner_version`
        and `openrgb_version` in `group_vars/homelab/vars.yml` (note checksum/commit
        updates needed alongside version bumps)

### 24. Linkwarden — self-hosted bookmark & archive manager

- Backend for decoupled browser bookmarks (Zen Browser via Floccus + Linkwarden
  browser extension) with full-page archiving (screenshots, PDFs, monolith HTML
  snapshots) and Meilisearch full-text search
- Podman Quadlets (`ghcr.io/linkwarden/linkwarden`, `postgres:16-alpine`,
  `getmeili/meilisearch`), pinned to explicit image tags and tracked in
  `renovate.json`, bound to `127.0.0.1:3002` behind Traefik at
  `https://linkwarden.froeb.se` (LAN + WireGuard)
- Persistence & backups: ZFS datasets `data/linkwarden` (`/data/linkwarden/data`
  → `/data/data` archives, `meilisearch/`, `backups/`) and
  `data/linkwarden/postgres` (`recordsize=8192`); daily `restic-backup` dumps
  PostgreSQL via `pg_dump` and snapshots both the dump and `/data/linkwarden/data`
  to Backblaze B2 (`--tag linkwarden`), wired into `zfs-scrub` repair
- [x] Add `linkwarden_db_password`, `linkwarden_nextauth_secret`, and
      `linkwarden_meili_master_key` to `group_vars/homelab/vault.yml`
- [x] Playbook: deploy Linkwarden stack (`playbooks/linkwarden.yml`), ZFS
      datasets, Traefik `websecure` router, restic + ZFS scrub integration,
      runner sandbox isolation, and Renovate pin tracking
- [x] After deploy: create initial admin account at `https://linkwarden.froeb.se`,
      then set `linkwarden_disable_registration: true` in
      `group_vars/homelab/vars.yml` and open a follow-up PR
- [ ] Generate a non-expiring Access Token (*Settings → Access Tokens*) and
      configure Floccus (`https://linkwarden.froeb.se/`) + Linkwarden extension

### 25. Apprise — self-hosted notification gateway

- Self-hosted Apprise Server (`docker.io/caronc/apprise:2.5.0`) providing
  tag-based notification routing to `ntfy.sh` for Immich v4 and future homelab
  services
- Podman Quadlet on dedicated `apprise.network` (joined by `immich-server` so
  Immich reaches `http://apprise:8000` directly), plus loopback `127.0.0.1:8000`
  behind Traefik at `https://apprise.froeb.se` (LAN + WireGuard only)
- Stateful mode (`APPRISE_STATEFUL_MODE=simple`) on ZFS dataset `data/apprise`
  (`/data/apprise/config/homelab.yml` managed by Ansible with tags `photos` →
  dedicated `immich_ntfy_topic` and `homelab` → `ntfy_topic`), protected by
  built-in Apprise authentication (`APPRISE_AUTH_REQUIRED=yes`, HTTP Basic Auth
  for API callers and signed session cookies for the Web UI)
- [x] Add `apprise_admin_password`, `apprise_web_auth_secret`, and
      `immich_ntfy_topic` to `group_vars/homelab/vault.yml` (separate commit
      before the playbook commit)
- [x] Playbook: deploy Apprise (`playbooks/apprise.yml`, imported before
      `playbooks/immich.yml` in `site.yml`), ZFS dataset `data/apprise`,
      Traefik `websecure` router, Immich v4 `IMMICH_CONFIG_NOTIFICATIONS_APPRISE_*`
      wiring + `apprise.network` attachment, runner sandbox isolation
      (`-/etc/apprise`), and Renovate pin tracking
- [x] After deploy: verify `apprise` container is `healthy`, confirm Immich
      **Administration → Settings → Notification Settings → Apprise → Test
      connection** succeeds, and enable server-config tag `photos` under
      **User Settings → Notifications → Apprise** and verify delivery on the
      `immich_ntfy_topic` channel in `ntfy.sh`

## Backlog / polish

- [x] Pin `ansible_python_interpreter: /usr/bin/python3.12` in `group_vars/all.yml` to silence discovery warning
- [x] Update `allowed_networks` in `group_vars/all.yml` — `192.168.88.0/24`
- [x] Disable `PasswordAuthentication` in sshd for u1frob (after confirming key auth works) (`playbooks/sshd.yml`)
- [ ] Save `~/.ssh/ansible` private key to Bitwarden as a secure note (currently only on this Mac)
- [x] Replace `ansible.cfg` `host_key_checking = False` with a checked-in `known_hosts` once server is stable
- [ ] Immich CLI on Mac for bulk photo import (`npm install -g @immich/cli`)
