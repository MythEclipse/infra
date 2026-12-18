# Infra — Reverse Proxy & VPS Config

Config produksi untuk **orangevps** (Caddy reverse proxy + firewall + systemd units/scripts).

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
Commit + push → CI reload caddy → cek `curl -sI https://myservice.asepharyana.my.id`.

## Firewall (`firewall/`)

- `firewall.sh` — deny-by-default iptables:
  - Public: 22 (SSH), 80/443 (Caddy), 4013 (hermes dashboard), 25565 (Minecraft via TCPShield only)
  - Tailscale CGNAT `100.64.0.0/10`: semua port
  - Localhost: semua; sisanya DROP + logged.
- `99-hardening.conf`, `99-ssh-optimization.conf` — sysctl drop-ins.

## Prometheus (`prometheus/`)

- `targets.yml` — file_sd targets untuk Prometheus (node-exporter, app /metrics).

## systemd (`systemd/`) & scripts (`scripts/`)

- `systemd/` — unit/drop-in yang dipasang ke VPS (`gmw-watchdog`, `hermyhq`, `tmp-reaper`, `scraper-otel.conf`).
- `scripts/` — host scripts yang dipasang ke `/usr/local/bin` (`bws-env`, `bws-exec`, `gmw-watchdog.sh`, `tmp-reaper.sh`).

## Deployment Model

Repo `MythEclipse/infra` TIDAK build aplikasi. Aplikasi deploy dari repo masing-masing
(`hub`, `GMW`, `scraper`, `TeleUploader`, `pr-agent-server`, `zeavis-edu`, ...) lewat
workflow deploy masing-masing (build di GitHub Actions → SSH ke VPS → `systemctl restart`).
Repo ini hanya mengelola config yang di-sync ke VPS lewat `infra-deploy.yml`.
