# Infra

Reverse-proxy & infrastructure config for orangevps (45.127.35.244).

Repo ini **murni infra**: Caddy reverse proxy (source of truth), firewall, systemd
units/drop-ins, Prometheus targets, host scripts, dan docs. Build + deploy tiap
aplikasi ada di repo masing-masing (self-contained CI) — repo ini tidak berisi
kode aplikasi.

## Repositori Aplikasi

| Repo | Deskripsi | Host → port |
|------|-----------|-------------|
| [`MythEclipse/hub`](https://github.com/MythEclipse/hub) | Portfolio SPA + live infra monitor (Hono/oRPC + Vite/React) | `asepharyana.my.id` → 4003 |
| [`MythEclipse/GMW`](https://github.com/MythEclipse/GMW) | Discord guild moderation watcher (Rust) | `gmw.asepharyana.my.id`, `imphnen.asepharyana.my.id` → 4001 |
| [`MythEclipse/scraper`](https://github.com/MythEclipse/scraper) | Rust scraper & image proxy API | `scraper.asepharyana.my.id` → 4091 |
| [`MythEclipse/TeleUploader`](https://github.com/MythEclipse/TeleUploader) | S3-compatible object store backed by Telegram | `upload.asepharyana.my.id` → 4000 |
| [`MythEclipse/pr-agent-server`](https://github.com/MythEclipse/pr-agent-server) | GitHub App for automated PR review + auto-merge | `pr-agent.asepharyana.my.id` → 4023 |
| [`MythEclipse/zeavis-edu`](https://github.com/MythEclipse/zeavis-edu) | ZeaVis Edu — corn-leaf disease detection app | `zeavisedu.asepharyana.my.id` → 4011 |
| [`MythEclipse/MythEclipse-Bot-Collections`](https://github.com/MythEclipse/MythEclipse-Bot-Collections) | Discord bot monorepo (Booster Role, ...) | `dcbot.asepharyana.my.id` → 4025 |
| [`MythEclipse/9router`](https://github.com/MythEclipse/9router) | Self-hosted AI routing gateway | `9router.asepharyana.my.id` → 4014 |

Tiap repo aplikasi punya workflow deploy sendiri; Caddy hanya meneruskan per port.

## Infra di Repo Ini

| Path | Isi |
|------|-----|
| `infra/caddy/Caddyfile.prod` | **Source of truth** `/etc/caddy/Caddyfile` (auto-deploy via CI) |
| `infra/firewall/firewall.sh` | deny-by-default iptables (SSH/80/443/4013/Tailscale/TCPShield) |
| `infra/firewall/99-*.conf` | sysctl hardenings |
| `infra/prometheus/targets.yml` | file_sd targets |
| `infra/systemd/` | unit + drop-in (`gmw-watchdog`, `hermyhq`, `tmp-reaper`, `scraper-otel.conf`) |
| `infra/scripts/` | host scripts (`bws-env`, `bws-exec`, `gmw-watchdog.sh`, `tmp-reaper.sh`) |
| `infra/tests/` | offline tests untuk host script dan routing Caddyfile |
| `docs/` | arsitektur + operasional (VPS), ADR, troubleshooting |

## CI/CD

| Workflow | Trigger | Aksi |
|----------|---------|------|
| `infra-deploy.yml` | push main menyentuh `infra/**`, atau manual | validasi Caddyfile, jalankan test host script, sync Caddyfile / systemd drop-in / host scripts / Prometheus targets ke VPS, reload Caddy, verifikasi rute |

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
3. Tambah site block di `infra/caddy/Caddyfile.prod` (pola `import proxy <port>`) → push → CI reload Caddy.
4. Tambah test rute di `infra/tests/caddyfile-routing-test.sh`.

Lihat `docs/add-new-app.md` untuk detail.
