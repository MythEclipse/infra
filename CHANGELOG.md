# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Removed

- **Retired stacks dropped from the repo to match what actually runs on orangevps.** Removed Caddy site blocks for dead upstreams (`dashboard` :4013, `wiki`/`mcpedia` :4016/:4020, `mcp` :4021, `hamc` :4024, `dev` :3000 — all answering 502), the dead `hermyhq` systemd units, the stale `Caddyfile.prod.bak-hindsight-pre` backup, the misplaced `99-ssh-optimization.conf` (an sshd snippet, not sysctl), the legacy ADR archive about Docker/submodules, and Prometheus targets for retired services (`gmw-discord-gateway` :4018, `mcpedia-api` :4020).
- **Rusttel retired completely.** Deleted the `MythEclipse/Rusttel` repo and removed its orangevps deployment: `rusttel.service` + `rusttel-scheduler.service`, `/opt/rusttel`, `/var/lib/rusttel`, the `rusttel` user/group and PostgreSQL database/role, its 40 BWS secrets, and the `otel.asepharyana.my.id` → `:8000` Caddy route. Dropped the route from the deploy probe and routing tests, and removed Rusttel from the docs.
- **Docs rewritten for the current stack.** `README.md`, `infra/README.md`, `CONTRIBUTING.md`, `docs/troubleshooting.md`, `docs/tailscale-networking.md`, `docs/add-new-app.md` now describe Caddy + native systemd + bws-exec + Tailscale as it runs today, instead of the old monorepo/Docker/Dapr/NATS/Traefik setup.
- **CI route check no longer probes removed sites.** The `wiki` probe was what failed the last deploy run; the deploy workflow now probes only live routes (hub, scraper, upload, dcbot, gmw/imphnen).
- **`scraper-otel.conf` is synced as a real drop-in.** Moved to `infra/systemd/scraper.service.d/otel.conf`; the workflow preserves the relative path instead of writing an ignored `/etc/systemd/system/scraper-otel.conf`.

### Fixed

- **`Caddyfile.prod` synced with the live `relay.asepharyana.my.id` reverse_proxy** to `https://127.0.0.1:18443`, so the infra deploy no longer reverts the live relay route back to a static responder.
- **The `gmw` and `imphnen` sites serve the SPA again.** The Rust rewrite retired the Node `serve.mjs` on `:4017`, but Caddy still sent the SPA fall-through and the asset handler there, so every page returned 502 while `/api/health` stayed 200 — which is why the deploy's own health probe reported success. Both now proxy `:4001`, and the asset matcher covers `/build/assets/*`, the path the Rust app's HTML actually references.
- **The infra deploy's route check covers `gmw`/`imphnen`.** It probed only `/api/health`, so a dead SPA upstream shipped green. It now checks `/dashboard` and `/moderation` on both hosts.
- **`caddyfile-routing-test.sh` covers the `gmw`/`imphnen` block**, and its block extractor handles a shared multi-host site address (`imphnen…, gmw… {`), which it previously could not parse at all.

### Added

- **`docs/unified-rust-cicd-plan.md` documents the unified CI/CD pipeline for the 12 Rust repositories.** Includes exact `ci.yml`, `release.yml`, `deploy.yml` and single-stage `alpine:3.21` `Dockerfile.release` templates (dual-arch static musl builds, GHCR multi-arch images, host-pull SSH deploy), per-repo customization notes, migration order, and verification checks.
- **`relay.asepharyana.my.id` gets a Caddy-managed certificate and public port `18443`.** Caddy holds only a static responder so it can issue and renew the Let's Encrypt cert; the Rust `fastvpnrelay` serves the HTTPS CONNECT proxy directly on `:18443` (reverse_proxy cannot tunnel CONNECT) and hot-reloads the cert/key from Caddy's ACME storage. `infra/firewall/firewall.sh` accepts inbound tcp/18443 alongside SSH and HTTP(S).
- **A password-gated Hindsight reverse proxy** at `hindsight.asepharyana.my.id`, serving the control-plane dashboard at `/` with the API kept on `/v1`.
- **An hourly `/tmp` reaper** with a denylist-first design, so a sweep cannot take out a path a service is still holding open.
- **The Dependabot auto-merge workflow**, plus `.github/dependabot.yml` synced from the ops template.

### Changed

- **All markdown documentation aligned with live `orangevps` state.** Rewrote `CLAUDE.md` (replacing the obsolete Docker/Traefik/Dapr/NATS/Nix monorepo guide) and updated `README.md`, `infra/README.md`, `CONTRIBUTING.md`, `docs/*`, and `.github/*` templates to reflect Caddy 2.11.7, `fastvpnrelay` (`:18443`), Laravel-for-Rust `hub`, unified `pr-agent-server.service`, updated `gmw-watchdog` behavior, and the post-audit status in `docs/unified-rust-cicd-plan.md`.
- **The `gmw-watchdog` now watches the two units the Rust build actually installs**, `gmw` and `gmw-reverb`, instead of the retired `gmw-backend`. It also probes the WebSocket server on `:8080`, and its systemd unit is ordered after `gmw.service` rather than a unit that no longer exists.
- **The watchdog reads `/api/discord/status` with `x-mutation-token`.** The endpoint serves a liveness-only view to an unauthenticated caller, in which every diagnostic field (`loginError`, `lastError`, `lastPacketAgoMs`, `monitoredGuilds`) is absent — the checks parsed that shape as healthy. A report without `monitoredGuilds` is now treated as unobservable rather than fine.
- **Caddy replaced nginx for the `gmw` and `imphnen` routes**, and now serves the `dcbot` landing page and dashboard.
- **Hindsight's gate is password-only through `forward_auth`** — matching imrnes — with `basic_auth`'s username dropped; `/login` and `/logout` are exempt from the matcher, which is what stopped the infinite redirect.
- **Prometheus `file_sd` targets are synced to `/var/lib/prometheus`**, not `/etc`, where the exporter could not read them.

### Fixed (watchdog & secrets)

- **`gmw-watchdog` ignores active deploy restarts and avoids duplicate health alerts.** Skips checks when `/run/gmw-deploy.lock` is fresh (< 600s) without calling Bitwarden or touching state, re-checks transient liveness faults (`activating`, `deactivating`, `reloading`, `inactive`, `http:health`, `reverb:unreachable`) for up to `RESTART_GRACE_SEC` (30s), and skips `http:health` when `gmw.service` is already non-active.
- **The `gmw-watchdog` posts one message per failure and stays quiet while it persists.** A still-broken service no longer re-alerts every run; a fault open past `REMINDER_SEC` (6h) gets a single message labelled a reminder, one per window rather than one per run.
- **The `gmw-watchdog` no longer records an undelivered alert as sent.** `send_content` discarded the HTTP status and always returned success, so one webhook failure (Discord 400, transport error, deleted webhook) silenced the fault permanently — every later run matched the state it had just written. It now propagates the status and writes state only on a delivered post.
- **The `gmw-watchdog` no longer re-posts one open fault on every run.** The dedup fingerprint hashed the problem text, which carries a growing "after N min up", so a single open fault produced a new fingerprint almost every run. It now hashes a stable fault code: six consecutive runs against the live fault produced one post.
- **The `gmw-watchdog` reports a dead Discord client task**, which is how the Rust build surfaces a refused gateway intent (`4014 Disallowed intent(s).`): the process and HTTP stay up, `state` remains `unknown`, and the old script reported "never connected, no login error recorded" indefinitely while the real reason sat unread in `lastError`.
- **`bws-env` no longer reports a CDN stall as an unreachable Bitwarden.** A stalled edge is a different failure from a dead endpoint, and calling it unreachable sent the operator to rotate a token that was fine.
- **The `gmw-watchdog` reads the gateway's own status instead of probing `/users/@me`**, so its alert is readable and its all-clear actually says something.
- **Bitwarden rate limits are no longer reported as a dead token**, and the unit no longer needs `DISCORD_TOKEN`.
- **The auto-merge gate no longer reads its own check run**, which had it waiting on itself.

## [2026-08-02]

### Changed

- **Infra overhaul**: Docker + Traefik dihapus dari produksi → Caddy 2.11.4 (reverse proxy, auto-TLS LE, HTTP/3) + native systemd services.
- **Port migration**: semua service pindah ke port 4000-an (hub 4003, scraper 4091, dst).
- **Secrets**: Bitwarden Secrets Manager (BWS) sebagai central secret store, wrapper `bws-exec` / `bws-env`.
