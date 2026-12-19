# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- **The `gmw` and `imphnen` sites serve the SPA again.** The Rust rewrite retired the Node `serve.mjs` on `:4017`, but Caddy still sent the SPA fall-through and the asset handler there, so every page returned 502 while `/api/health` stayed 200 — which is why the deploy's own health probe reported success. Both now proxy `:4001`, and the asset matcher covers `/build/assets/*`, the path the Rust app's HTML actually references.
- **The infra deploy's route check covers `gmw`/`imphnen`.** It probed only `/api/health`, so a dead SPA upstream shipped green. It now checks `/dashboard` and `/moderation` on both hosts.
- **`caddyfile-routing-test.sh` covers the `gmw`/`imphnen` block**, and its block extractor handles a shared multi-host site address (`imphnen…, gmw… {`), which it previously could not parse at all.

### Added

- **Rusttel is routed at `otel.asepharyana.my.id`.** Caddy proxies the host to `:8000` for the Rusttel dashboard and OTLP/HTTP ingest.
- **A password-gated Hindsight reverse proxy** at `hindsight.asepharyana.my.id`, serving the control-plane dashboard at `/` with the API kept on `/v1`.
- **An hourly `/tmp` reaper** with a denylist-first design, so a sweep cannot take out a path a service is still holding open.
- **The Dependabot auto-merge workflow**, plus `.github/dependabot.yml` synced from the ops template.

### Changed

- **The `gmw-watchdog` now watches the two units the Rust build actually installs**, `gmw` and `gmw-reverb`, instead of the retired `gmw-backend`. It also probes the WebSocket server on `:8080`, and its systemd unit is ordered after `gmw.service` rather than a unit that no longer exists.
- **The watchdog reads `/api/discord/status` with `x-mutation-token`.** The endpoint serves a liveness-only view to an unauthenticated caller, in which every diagnostic field (`loginError`, `lastError`, `lastPacketAgoMs`, `monitoredGuilds`) is absent — the checks parsed that shape as healthy. A report without `monitoredGuilds` is now treated as unobservable rather than fine.
- **Caddy replaced nginx for the `gmw` and `imphnen` routes**, and now serves the `dcbot` landing page and dashboard.
- **`/dashboard` is served by the SPA**, not by the API's branded page, and `/api/auth` routes to the API so `better-auth` is reachable.
- **Hindsight's gate is password-only through `forward_auth`** — matching imrnes — with `basic_auth`'s username dropped; `/login` and `/logout` are exempt from the matcher, which is what stopped the infinite redirect.
- **Prometheus `file_sd` targets are synced to `/var/lib/prometheus`**, not `/etc`, where the exporter could not read them.

- Restructured the repository into a lightweight hub repo with standalone app submodules.
- Simplified root tooling to plain `package.json` scripts and per-service commands.
- Kept infrastructure, deployment workflows, and documentation in the root hub repo.
- Cleaned up Traefik SSL config: removed legacy `asephstech`/`asephscloud` cert references, synced volume mounts, fixed `api.insecure`.
- Pruned `.env.example` from 145 legacy vars (Firebase, Discord, Coolify, Portainer, YouTube, etc.) to 30 focused vars.
- Optimized `scraper.Dockerfile`: removed Node.js and Chromium from runtime image.
- Simplified CI/CD workflows: removed orphan container reference, commented code blocks.
- Cleaned up scripts: removed stale MySQL config, fixed package references, simplified update-deps.
- Added NATS + JetStream message broker infrastructure (`infra/compose/nats.yml`).
- Added Dapr runtime infrastructure: placement service, sidecar pattern, pub/sub + state store components.
- Integrated Dapr sidecar into scraper service (`infra/compose/scraper.yml`).
- Updated deployment order: shared → NATS → Dapr → Traefik → apps.
- Added `docs/add-dapr-service.md` guide for adding Dapr to new services.

### Fixed

- **The `gmw-watchdog` posts one message per failure and stays quiet while it persists.** A still-broken service no longer re-alerts every run; a fault open past `REMINDER_SEC` (6h) gets a single message labelled a reminder, one per window rather than one per run.
- **The `gmw-watchdog` no longer records an undelivered alert as sent.** `send_content` discarded the HTTP status and always returned success, so one webhook failure (Discord 400, transport error, deleted webhook) silenced the fault permanently — every later run matched the state it had just written. It now propagates the status and writes state only on a delivered post.
- **The `gmw-watchdog` no longer re-posts one open fault on every run.** The dedup fingerprint hashed the problem text, which carries a growing "after N min up", so a single open fault produced a new fingerprint almost every run. It now hashes a stable fault code: six consecutive runs against the live fault produced one post.
- **The `gmw-watchdog` reports a dead Discord client task**, which is how the Rust build surfaces a refused gateway intent (`4014 Disallowed intent(s).`): the process and HTTP stay up, `state` remains `unknown`, and the old script reported "never connected, no login error recorded" indefinitely while the real reason sat unread in `lastError`.
- **`bws-env` no longer reports a CDN stall as an unreachable Bitwarden.** A stalled edge is a different failure from a dead endpoint, and calling it unreachable sent the operator to rotate a token that was fine.
- **The `gmw-watchdog` reads the gateway's own status instead of probing `/users/@me`**, so its alert is readable and its all-clear actually says something.
- **Bitwarden rate limits are no longer reported as a dead token**, and the unit no longer needs `DISCORD_TOKEN`.
- **The auto-merge gate no longer reads its own check run**, which had it waiting on itself.

### Removed

- Removed deprecated services from apps, compose files, Dockerfiles, Traefik routes, and workflows.
- Removed stale monorepo orchestration configs and hook tooling from the root repo.
- Removed `.nvmrc` (duplicate of `.node-version`), `renovate.json` (using dependabot).
- Removed stale documentation: `dependency-map.md`, `observability.md`, `handoff-log.jsonl`, `quality-gates.json`, `workflow-state.json`.
- Removed deprecated `docs/superpowers/` design docs.
- Removed `infra/config/mysql/` (no active MySQL service) and `docs/config/squid.conf.archived`.
- Removed the `llm-api` service (retired from prod), the `lidm` site blocks (project decommissioned), and the retired `tools` targets; route verification was repaired alongside.
- Removed the inert auto-merge workflow copy that duplicated `.github/workflows/`, and the `npm` entry, since this repo has no `package.json`.

## [2026-08-02]

### Changed

- **Infra overhaul**: Docker + Traefik dihapus dari produksi → Caddy 2.11.4 (reverse proxy, auto-TLS LE, HTTP/3) + Nix/systemd services.
- **Port migration**: semua service pindah ke port 4000-an (hub 4003, tools 4007/4008, scraper 4091, llm-api 4010, dll).
- **DB via PgBouncer pool**: semua service konek ke imrnes 100.121.180.82:6432 (bukan :5432 langsung).
- **Secrets**: Bitwarden Secrets Manager (BWS) sebagai central secret store, wrapper bws-exec.
- **Flake**: dibatasi x86_64-linux (nixpkgs 26.11 drop darwin).

