# Infra — Reverse Proxy & VPS Config

Config produksi untuk **orangevps** (Caddy reverse proxy + firewall + systemd units/scripts + Prometheus targets).

## Caddy (`caddy/`)

- `Caddyfile.prod` — **source of truth** untuk `/etc/caddy/Caddyfile`.
- Site pattern: `<service>.asepharyana.my.id` / `.web.id` → `import proxy <port>`.
- Auto-TLS Let's Encrypt; HTTP/3 default.
- Deploy: push `infra/**` ke `main` → workflow `infra-deploy.yml` (validasi Caddyfile, test host script, sync + reload + verifikasi rute).

### Update site baru
```caddyfile
myservice.asepharyana.my.id {
	import proxy 4022
}
```
Commit di branch → PR → merge → CI reload caddy → cek `curl -sI https://myservice.asepharyana.my.id`.

## Firewall (`firewall/`)

- `firewall.sh` — deny-by-default iptables:
  - Public: 22 (SSH), 80/443 (Caddy), 18443 (fastvpnrelay HTTPS proxy), 25565 (Minecraft via TCPShield only)
  - Tailscale CGNAT `100.64.0.0/10`: semua port
  - Localhost: semua; sisanya DROP + logged.
- `99-hardening.conf`, `99-caddy-network.conf`, `99-tailscale-network.conf` — sysctl drop-ins (`/etc/sysctl.d/`).

## Prometheus (`prometheus/`)

- `targets.yml` — file_sd targets untuk Prometheus (`/var/lib/prometheus/targets.yml`). Saat ini: GMW backend `:4001/api/metrics`.

## systemd (`systemd/`) & scripts (`scripts/`)

- `systemd/` — unit/drop-in yang dipasang ke `/etc/systemd/system/`:
  - `gmw-watchdog.service` + `.timer` (5 menit; skip saat `/run/gmw-deploy.lock` aktif & grace re-check `RESTART_GRACE_SEC=30`)
  - `tmp-reaper.service` + `.timer` (hourly; dijalankan dengan `--apply`)
  - `scraper.service.d/otel.conf` (drop-in OTEL untuk scraper)
- `scripts/` — host scripts yang dipasang ke `/usr/local/bin` (`bws-env`, `bws-exec`, `gmw-watchdog.sh`, `tmp-reaper.sh`).

## Deployment Model

Repo `MythEclipse/infra` TIDAK build aplikasi. Aplikasi deploy dari repo masing-masing
(`hub`, `GMW`, `scraper`, `TeleUploader`, `pr-agent-server`, `fastvpnrelay`, `MythEclipse-Bot-Collections`, `9router`, `zeavis-edu`, ...)
lewat workflow deploy masing-masing (build di GitHub Actions → host-pull artifact / SSH ke VPS → `systemctl restart`).
Repo ini hanya mengelola config yang di-sync ke VPS lewat `infra-deploy.yml`.
