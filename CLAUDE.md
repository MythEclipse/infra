# CLAUDE.md

Guidance for AI agents working in `MythEclipse/infra`.

## Repository Overview

Pure infrastructure repository for **orangevps** (`45.127.35.244`, Tailscale
`100.79.111.61`). There is **no application code** and **no Git submodules**
here — every application lives in its own repository with its own build/deploy
workflow.

```text
infra/
├── .github/workflows/
│   ├── infra-deploy.yml           # Validate → test → sync → reload Caddy → verify routes
│   ├── codeql.yml                 # Managed by pr-agent-server ops sync (do not hand-edit)
│   └── dependabot-auto-merge.yml
├── docs/
│   ├── add-new-app.md
│   ├── tailscale-networking.md
│   ├── troubleshooting.md
│   └── unified-rust-cicd-plan.md
└── infra/
    ├── caddy/Caddyfile.prod       # Source of truth for /etc/caddy/Caddyfile
    ├── firewall/
    │   ├── firewall.sh            # Deny-by-default iptables/ip6tables
    │   └── 99-*.conf              # sysctl drop-ins (/etc/sysctl.d/)
    ├── prometheus/targets.yml     # file_sd → /var/lib/prometheus/targets.yml
    ├── scripts/                   # Installed to /usr/local/bin/
    │   ├── bws-env
    │   ├── bws-exec
    │   ├── gmw-watchdog.sh
    │   └── tmp-reaper.sh
    ├── systemd/                   # Installed to /etc/systemd/system/
    │   ├── gmw-watchdog.{service,timer}
    │   ├── tmp-reaper.{service,timer}
    │   └── scraper.service.d/otel.conf
    └── tests/
        ├── bws-env-test.sh
        ├── caddyfile-routing-test.sh
        └── gmw-watchdog-test.sh
```

## Production Stack

- **Caddy 2.11.7** — reverse proxy, auto-TLS (Let's Encrypt), HTTP/3, zstd+gzip (`/etc/caddy/Caddyfile`).
- **Native systemd services + BWS (`bws-exec` / `bws-env`)** — apps listen on loopback ports:
  - `hub` (`:4003`), `gmw` (`:4001`) + `gmw-reverb` (`:8080`), `scraper` (`:4091`), `teleuploader` (`:4000`)
  - `pr-agent-server` (`:4023`, single unified unit), `dcbot-web` (`:4025`) + `booster-role`
  - `9router` (`:4014`), `fastvpnrelay` (`:18443` public HTTPS CONNECT proxy)
  - `zeavis-web` (`:4011`), `zeavis-api` (`:4006`), `zeavis-ml-service` (`:4012`)
  - `hindsight` (`:8890`), `hindsight-gate` (`:8891`), `hindsight-ui` (`:9999`)
- **Data & Observability**:
  - PostgreSQL 18 (`pg-internal.service`, `:5432` on loopback + Tailscale)
  - Redis 8 (`redis-internal.service`, `:6380` loopback)
  - Prometheus (`:9090`, `file_sd` at `/var/lib/prometheus/targets.yml`), node-exporter (`:9100`), OTel collector (`:4317`/`:4318`)
- **Firewall & Networking**:
  - Deny-by-default iptables (`infra/firewall/firewall.sh`): public `22`, `80`, `443`, `18443`, `25565` (TCPShield only); Tailscale CGNAT `100.64.0.0/10` and ULA `fd7a:115c::/48` allowed.
  - Sysctl drop-ins: `99-hardening.conf`, `99-caddy-network.conf`, `99-tailscale-network.conf`.
  - Tailscale mesh connects `orangevps` (`100.79.111.61`) ↔ `imrnes` (`100.114.80.3`).

## Local Validation Commands

```bash
for t in infra/tests/*-test.sh; do bash "$t"; done
bash -n infra/scripts/*.sh infra/firewall/firewall.sh
caddy validate --config infra/caddy/Caddyfile.prod --adapter caddyfile
```

## CI/CD & Deploy Mechanics

- **`infra-deploy.yml`**: triggers on push to `main` touching `infra/**` or `.github/workflows/infra-deploy.yml` (or `workflow_dispatch`). Validates Caddyfile, runs offline tests, syncs Caddyfile, systemd units/drop-ins (preserving relative paths like `scraper.service.d/otel.conf`), `/usr/local/bin` host scripts (`*.sh`, `bws-env`, `bws-exec` only), arms `*.timer` units (`enable --now`), syncs `/var/lib/prometheus/targets.yml`, reloads Caddy, and probes live routes.
- **`codeql.yml`**: managed by `pr-agent-server` ops sync — edit the upstream template, not this file.
- **`dependabot-auto-merge.yml`**: auto-merges qualifying Dependabot PRs.
- **Secrets**: `SSH_PRIVATE_KEY`, `VPS_HOST`, `VPS_USER`.

## Guardrails

- Always update `infra/tests/caddyfile-routing-test.sh` (and `Verify routes` in `infra-deploy.yml` if applicable) when adding or retiring Caddy routes.
- Keep `bws-env` and `bws-exec` extensionless — systemd units invoke them directly without `.sh`.
- Never commit dead upstreams to `infra/caddy/Caddyfile.prod`: a `502` fails the `Verify routes` gate.
- `gmw-watchdog.sh` skips deploys when `/run/gmw-deploy.lock` is fresh and waits up to `RESTART_GRACE_SEC` (30s) for transient restart states before alerting.

## Commit Convention

Conventional Commits: `<type>(<scope>): <description>`

- Types: `feat`, `fix`, `chore`, `docs`, `refactor`, `test`, `ci`, `perf`, `style`
- Scopes: `caddy`, `firewall`, `systemd`, `scripts`, `prometheus`, `ci`, `docs`, `deps`, `infra`
- Imperative mood, no trailing period.
