# Infra

Reverse-proxy & infrastructure config for orangevps (45.127.35.244, Tailscale
100.79.111.61).

Repo ini **murni infra**: Caddy reverse proxy (source of truth), firewall +
sysctl, systemd units/drop-ins, Prometheus targets, host scripts, dan docs.
Build + deploy tiap aplikasi ada di repo masing-masing — repo ini tidak berisi
kode aplikasi.

## Repositori Aplikasi

| Repo | Deskripsi | Host → port |
|------|-----------|-------------|
| [`MythEclipse/hub`](https://github.com/MythEclipse/hub) | Portfolio SPA + live infra monitor (Laravel for Rust) | `asepharyana.my.id`, `hub.asepharyana.my.id`, `asepharyana.web.id` → 4003 |
| [`MythEclipse/GMW`](https://github.com/MythEclipse/GMW) | Discord guild moderation watcher (Laravel for Rust) | `gmw.asepharyana.my.id`, `imphnen.asepharyana.my.id` → 4001 (+ Reverb `:8080`) |
| [`MythEclipse/scraper`](https://github.com/MythEclipse/scraper) | Rust scraper & image proxy API | `scraper.asepharyana.my.id` → 4091 |
| [`MythEclipse/TeleUploader`](https://github.com/MythEclipse/TeleUploader) | S3-compatible object store backed by Telegram | `upload.asepharyana.my.id` → 4000 |
| [`MythEclipse/pr-agent-server`](https://github.com/MythEclipse/pr-agent-server) | GitHub App for automated PR review, security autofix & worker automation (single unified systemd unit) | `pr-agent.asepharyana.my.id` → 4023 |
| [`MythEclipse/fastvpnrelay`](https://github.com/MythEclipse/fastvpnrelay) | FastVPN public HTTPS CONNECT relay (Rust) | `relay.asepharyana.my.id` → 18443 |
| [`MythEclipse/zeavis-edu`](https://github.com/MythEclipse/zeavis-edu) | ZeaVis Edu — corn-leaf disease detection app | `zeavisedu.` → 4011, `api-zeavisedu.` → 4006, `ml-zeavisedu.` → 4012 |
| [`MythEclipse/MythEclipse-Bot-Collections`](https://github.com/MythEclipse/MythEclipse-Bot-Collections) | Laravel for Rust Discord bot collection (Booster Role, ...) | `dcbot.asepharyana.my.id` → 4025 |
| [`MythEclipse/9router`](https://github.com/MythEclipse/9router) | Self-hosted AI routing gateway | `9router.asepharyana.my.id` → 4014 (alias `ai.asepharyana.my.id`) |
| Hindsight | Memory API + control-plane dashboard (gate `:8891`) | `hindsight.asepharyana.my.id` → 9999 / API `:8890` |

Tiap repo aplikasi punya workflow deploy sendiri; Caddy hanya meneruskan per port.

## Infra di Repo Ini

| Path | Isi |
|------|-----|
| `infra/caddy/Caddyfile.prod` | **Source of truth** `/etc/caddy/Caddyfile` (auto-deploy via CI) |
| `infra/firewall/firewall.sh` | deny-by-default iptables (SSH/80/443/18443/Tailscale/TCPShield) |
| `infra/firewall/99-*.conf` | sysctl drop-ins (`hardening`, `caddy-network`, `tailscale-network`) |
| `infra/prometheus/targets.yml` | file_sd targets → `/var/lib/prometheus/targets.yml` |
| `infra/systemd/` | unit + drop-in (`gmw-watchdog`, `tmp-reaper`, `scraper.service.d/otel.conf`) |
| `infra/scripts/` | host scripts (`bws-env`, `bws-exec`, `gmw-watchdog.sh`, `tmp-reaper.sh`) |
| `infra/tests/` | offline tests untuk host script dan routing Caddyfile |
| `docs/` | operasional VPS (`troubleshooting`, `tailscale-networking`, `add-new-app`, `unified-rust-cicd-plan`) |

## CI/CD

| Workflow | Trigger | Aksi |
|----------|---------|------|
| `infra-deploy.yml` | push `main` menyentuh `infra/**` atau `.github/workflows/infra-deploy.yml`, atau manual | validasi Caddyfile, jalankan test host script, sync Caddyfile / systemd units+drop-ins / host scripts / Prometheus targets ke VPS, arm timer, reload Caddy, verifikasi rute |
| `codeql.yml` | push / PR / terjadwal (managed by `pr-agent-server` ops sync) | analisis keamanan CodeQL |
| `dependabot-auto-merge.yml` | PR Dependabot | auto-merge PR dependensi yang lolos check |

Push ke `main` dilakukan lewat PR (lihat `CONTRIBUTING.md`).

## Local Setup / Snapshot VPS

```bash
# Clone infra repo
git clone https://github.com/MythEclipse/infra.git
# Diff config live vs repo
diff /etc/caddy/Caddyfile infra/caddy/Caddyfile.prod
# Koneksi VPS (public)
ssh code@45.127.35.244
```

## Menambahkan Service Baru / Subdomain

1. Aplikasi punya repo sendiri + workflow deploy sendiri.
2. Registrasi unit systemd di VPS → app jalan di port lokal.
3. Tambah site block di `infra/caddy/Caddyfile.prod` (pola `import proxy <port>`) → buka PR.
4. Tambah test rute di `infra/tests/caddyfile-routing-test.sh`.
5. Tambah rute verifikasi di `.github/workflows/infra-deploy.yml` bila perlu.

Lihat `docs/add-new-app.md` untuk detail.
