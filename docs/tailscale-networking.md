# Tailscale Networking

Dokumentasi topologi dan troubleshooting Tailscale untuk orangevps dan peer-nya.

## Topologi (per 2027-01-02)

```
orangevps  (VPS)          Tailscale 100.79.111.61   public 45.127.35.244
  ├─ Caddy :80/:443
  ├─ PostgreSQL 18 (:5432 di 127.0.0.1 dan 100.79.111.61)
  ├─ Redis 8 (:6380 loopback)
  ├─ service aplikasi native systemd (hub, gmw, scraper, fastvpnrelay :18443, ...)
  └─ 9router-vpn-proxy (container Docker opsional/legacy: gluetun, saat ini stopped)

imrnes     (bare-metal)   Tailscale 100.114.80.3
  └─ layanan internal (embedding Hindsight, dll)

omarchy    (workstation)  Tailscale 100.94.134.16
android                   Tailscale 100.66.234.75
windows                   Tailscale 100.117.213.41
```

Daftar IP selalu bisa berubah setelah re-auth — cek `tailscale status`
daripada mengandalkan dokumen ini.

## Verifikasi cepat

```bash
tailscale status
tailscale ping 100.114.80.3
tailscale netcheck
ip addr show tailscale0
```

- `tailscale ping` lewat **direct** = jalur normal.
- lewat **via DERP** = jalur relay; latensi naik. `tailscale-restun.service`
  (enabled) me-restart magicsock path untuk membersihkan UDP loss.

## Firewall

`infra/firewall/firewall.sh` mengizinkan seluruh CGNAT Tailscale
(`100.64.0.0/10`) di IPv4 dan ULA Tailscale (`fd7a:115c::/48`) di IPv6, jadi
antar-node Tailscale tidak perlu buka port per-layanan.

`tailscale-routes.service` ada di host tapi **disabled** — dulu dipakai agar
container Docker bisa mencapai IP Tailscale lewat tabel routing `main`. Stack
produksi sekarang native systemd, jadi tidak diperlukan.

## Setup Tailscale di node baru

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up            # node client biasa
sudo systemctl enable --now tailscaled
```

Untuk node yang meng-advertise subnet LAN:

```bash
sudo tailscale up --advertise-routes=<LAN_SUBNET_CIDR>
```

Lalu approve route di [Tailscale Admin Console](https://login.tailscale.com/admin/machines)
dan pastikan ACL mengizinkan traffic yang dibutuhkan.

## Troubleshooting

### Tailscale disconnect

```bash
systemctl status tailscaled
sudo systemctl restart tailscaled
tailscale status
```

### Koneksi lambat / packet loss ke peer

```bash
tailscale ping 100.114.80.3
tailscale netcheck
systemctl status tailscale-restun.service
sudo systemctl restart tailscale-restun.service
```

Sysctl terkait: `/etc/sysctl.d/99-tailscale-network.conf`
(`net.core.netdev_max_backlog = 8192`, `net.core.netdev_budget = 600`),
tersimpan di repo sebagai `infra/firewall/99-tailscale-network.conf`.

### IP Tailscale berubah

Update referensi IP di unit/env yang memakainya (mis. target embedding
Hindsight, konfigurasi 9router), lalu restart service terkait. Jangan hardcode
IP di Caddyfile — Caddy selalu proxy ke `127.0.0.1:<port>`.

### MagicDNS tidak resolve

```bash
tailscale dns status
sudo resolvectl flush-caches
```

## Catatan keamanan

- Interface `tailscale0` hanya bisa diakses node yang terautentikasi di tailnet.
- Jangan expose port database ke interface publik; PostgreSQL hanya listen di
  loopback + `100.79.111.61`.
- Batasi ACL antar node bila perlu; rotate auth key secara berkala.
