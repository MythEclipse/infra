# Troubleshooting

Kumpulan solusi untuk masalah umum di infrastruktur `MythEclipse/infra` (orangevps).
Semua service produksi berjalan native via systemd; tidak ada Docker Compose,
Traefik, Dapr, atau NATS di stack ini. Container Docker `9router-vpn-proxy`
(gluetun untuk 9Router) bersifat opsional/legacy di luar jalur Caddy (saat ini
tidak berjalan).

## Daftar Isi

- [Deployment (CI)](#deployment-ci)
- [Caddy](#caddy)
- [systemd / Service](#systemd--service)
- [Host Scripts (bws, watchdog, tmp-reaper)](#host-scripts-bws-watchdog-tmp-reaper)
- [Tailscale / Networking](#tailscale--networking)
- [Database & Redis](#database--redis)
- [Prometheus / Observability](#prometheus--observability)
- [Hindsight](#hindsight)
- [Disk & /tmp](#disk--tmp)

---

## Deployment (CI)

Workflow: `.github/workflows/infra-deploy.yml` — trigger push ke `main` yang
menyentuh `infra/**` atau `.github/workflows/infra-deploy.yml`, atau
`workflow_dispatch`.

Langkah: validasi Caddyfile → test `infra/tests/*-test.sh` → sync Caddyfile →
sync `infra/systemd/**` → sync `infra/scripts/*` → arm timer → sync Prometheus
targets → reload Caddy → verify routes.

### Workflow gagal di "Setup SSH key" / "Secrets not configured"

Cek secrets repo di Settings → Secrets and variables → Actions:

| Secret | Nilai |
|--------|-------|
| `SSH_PRIVATE_KEY` | private key untuk user SSH di orangevps |
| `VPS_HOST` | `45.127.35.244` |
| `VPS_USER` | user SSH (mis. `code`) |

`FLAKEHUB_TOKEN` tidak dipakai workflow ini.

### Workflow gagal di "Verify routes"

Salah satu host di daftar `routes` mengembalikan 000/502/503/504. Cek upstream:

```bash
ssh code@45.127.35.244
systemctl status <service>
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<port>/
```

Jangan tambahkan host ke `routes` bila upstream-nya memang sudah tidak ada —
hapus site block-nya dari `Caddyfile.prod` dan test terkait.

### Workflow gagal di "Test host scripts"

Jalankan lokal:

```bash
for t in infra/tests/*-test.sh; do bash "$t"; done
```

### Perubahan belum sampai ke VPS

Push ke `main` harus lewat PR. Cek run terakhir:

```bash
gh run list --repo MythEclipse/infra --limit 5
gh run view <run-id> --log-failed
```

---

## Caddy

- Config live: `/etc/caddy/Caddyfile` (source of truth: `infra/caddy/Caddyfile.prod`).
- Service: `caddy.service`, admin API `127.0.0.1:2019`, log via journal.

```bash
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
sudo journalctl -u caddy -n 100 --no-pager
```

### 502 Bad Gateway

Upstream di `127.0.0.1:<port>` tidak listen. Cek:

```bash
ss -ltnp | grep <port>
systemctl status <service>
```

### Perubahan Caddyfile tidak berefek

Pastikan sudah merge ke `main` (CI yang sync), atau sync manual:

```bash
sudo cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak-previous
sudo cp /tmp/Caddyfile.new /etc/caddy/Caddyfile
sudo systemctl reload caddy
```

### TLS / sertifikat

Caddy mengurus Let's Encrypt otomatis. Cek log `journalctl -u caddy | grep -i acme`.
Pastikan port `80`/`443` terbuka di firewall (`18443` untuk `fastvpnrelay`).

---

## systemd / Service

Daftar unit yang dikelola repo ini: `gmw-watchdog.service` + `.timer`,
`tmp-reaper.service` + `.timer`, drop-in `scraper.service.d/otel.conf`.
Service aplikasi lain (`hub`, `gmw`, `gmw-reverb`, `scraper`, `teleuploader`,
`pr-agent-server` (satu unit terpadu), `fastvpnrelay`, `booster-role`,
`dcbot-web`, `hindsight*`, `zeavis-*`, `9router`) dideploy dari repo
masing-masing.

```bash
systemctl list-units --type=service --state=running
systemctl status <unit> --no-pager
journalctl -u <unit> -n 100 --no-pager
systemctl restart <unit>
```

### Drop-in tidak terbaca

Drop-in harus berada di `/etc/systemd/system/<unit>.service.d/*.conf`.
Repo menyimpan `infra/systemd/scraper.service.d/otel.conf` dan workflow
mempertahankan path relatifnya. Setelah sync, workflow menjalankan
`systemctl daemon-reload`. Cek:

```bash
systemctl cat scraper.service | grep -A5 otel
```

### Service gagal start dengan 203/EXEC

Binary/script yang dirujuk `ExecStart` tidak ada atau tidak executable.
Script host dipasang di `/usr/local/bin/` (mis. `bws-exec`, `bws-env`).

---

## Host Scripts (bws, watchdog, tmp-reaper)

### `bws-env` / `bws-exec`

Wrapper Bitwarden Secrets Manager. `bws-exec <app> <command>` mengambil secret
app tersebut (prefix `<app>_`) dan menjalankannya dengan environment itu.

- Test offline: `bash infra/tests/bws-env-test.sh`
- Error "CDN stall" vs "unreachable": pesan dibedakan supaya tidak salah
  menuduh token mati.
- Rate limit Bitwarden (429) tidak dilaporkan sebagai token mati.

### `gmw-watchdog`

Timer 5 menit; mengecek `gmw.service`, `gmw-reverb.service`, HTTP `:4001`,
WebSocket `:8080`, status Discord gateway terautentikasi (`x-mutation-token`),
dan antrean moderasi. Alert dikirim ke webhook Discord, satu pesan per fault.

- **Deploy lock**: saat `/run/gmw-deploy.lock` ada dan umurnya < 600s
  (`DEPLOY_LOCK_MAX_AGE_SEC`), run di-skip tanpa memanggil Bitwarden atau
  mengubah state. Lock dibuat/dihapus otomatis oleh `GMW/scripts/deploy-direct.sh`.
- **Restart grace**: fault liveness sementara (`activating`, `deactivating`,
  `reloading`, `inactive`, `http:health`, `reverb:unreachable`) di-recheck hingga
  `RESTART_GRACE_SEC=30` detik agar restart singkat tidak memicu alert palsu.
  Saat unit `gmw` sedang non-active, probe `http:health` dilewati agar tidak
  menduplikasi alert.
- Log & state: `/var/log/gmw-watchdog.log` dan `/var/lib/gmw-watchdog/state`.

```bash
systemctl status gmw-watchdog.timer
systemctl start gmw-watchdog.service
journalctl -u gmw-watchdog.service -n 50 --no-pager
bash infra/tests/gmw-watchdog-test.sh
```

### `tmp-reaper`

Timer hourly; membersihkan `/tmp` (tmpfs) dengan denylist-first. Default script
adalah report-only; unit memanggil `--apply`.

```bash
systemctl status tmp-reaper.timer
/usr/local/bin/tmp-reaper.sh          # laporan saja
journalctl -u tmp-reaper.service -n 50 --no-pager
```

---

## Tailscale / Networking

Topologi dan detail: `docs/tailscale-networking.md`.

```bash
tailscale status
ping -c 3 100.114.80.3     # imrnes
tailscale netcheck
```

Firewall mengizinkan seluruh `100.64.0.0/10`. Jika koneksi lambat/timeout,
cek `tailscale ping <peer>` — bila lewat DERP, lihat
`tailscale-restun.service` (restart magicsock path).

---

## Database & Redis

- PostgreSQL 18: `pg-internal.service`, listen `127.0.0.1:5432` dan
  `100.79.111.61:5432`.
- Redis 8: `redis-internal.service`, listen `127.0.0.1:6380`.

```bash
systemctl status pg-internal redis-internal --no-pager
sudo -u postgres psql -c 'SELECT count(*) FROM pg_stat_activity;'
redis-cli -p 6380 ping
ss -ltnp | grep -E ':5432|:6380'
```

### Koneksi ditolak

Pastikan service listen dan firewall tidak memblok (Tailscale diizinkan).
Cek log `journalctl -u pg-internal -n 50`.

---

## Prometheus / Observability

- Prometheus: `127.0.0.1:9090`, config `/etc/prometheus/prometheus.yml`.
- `file_sd` dibaca dari `/var/lib/prometheus/targets.yml` (bukan `/etc`).
- node-exporter `:9100`, OTel collector `:4317`/`:4318` (Rusttel `:8000` sudah dihapus).

```bash
curl -s http://127.0.0.1:9090/api/v1/targets | jq '.data.activeTargets[] | {job:.labels.job, instance:.labels.instance, health}'
systemctl status prometheus node-exporter otel --no-pager
```

Targets yang dikelola repo: `infra/prometheus/targets.yml` → sync ke
`/var/lib/prometheus/targets.yml` → reload Prometheus.

---

## Hindsight

- `hindsight.service` (`:8890`) — API (embedding self-hosted di `imrnes` `100.114.80.3`, PostgreSQL di `orangevps`)
- `hindsight-ui.service` (`:9999`) — dashboard
- `hindsight-gate.service` (`:8891`) — password gate (`forward_auth`)

Caddy meneruskan `/login` dan `/logout` ke gate, path lain lewat `forward_auth`,
`/v1/*` ke API, sisanya ke dashboard. Redirect loop biasanya karena matcher
`/login` hilang dari blok Caddy.

```bash
systemctl status hindsight hindsight-ui hindsight-gate --no-pager
journalctl -u hindsight-gate -n 50 --no-pager
```

---

## Disk & /tmp

`/tmp` adalah tmpfs (~7.8G RAM). Jika penuh, deploy yang staging di `/tmp` bisa
gagal dengan "No space left on device".

```bash
df -h /tmp /
du -sh /tmp/* 2>/dev/null | sort -h | tail -20
systemctl start tmp-reaper.service
```

Jika `/tmp` penuh mendesak, `tmp-reaper.sh --apply` atau hapus manual entry yang
jelas milik sesi lama (jangan hapus socket postgres/systemd-private).
