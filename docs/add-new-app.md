# Menambahkan Service Baru / Subdomain

Panduan menambahkan service baru di ekosistem `MythEclipse/infra` (orangevps).

## Prinsip

- **Aplikasi hidup di repo sendiri** (`hub`, `GMW`, `scraper`, ...)
  dengan workflow deploy mandiri. Repo infra TIDAK berisi kode app.
- Repo infra (`MythEclipse/infra`) hanya mengatur **reverse proxy & config VPS**:
  Caddy, firewall/sysctl, systemd units/drop-ins, host scripts, Prometheus targets.

## Langkah

1. **Buat repo aplikasi** (contoh pola: `MythEclipse/scraper`).
2. **Siapkan build + deploy** di repo app (GitHub Actions → host-pull release
   artifact ke `/opt/<app>/releases/<sha>` → update symlink `/opt/<app>/current`
   → `systemctl restart <app>`).
   Secrets yang dibutuhkan: `SSH_PRIVATE_KEY`, `VPS_HOST`, `VPS_USER`.
3. **Di VPS**: buat unit systemd `/etc/systemd/system/<app>.service`, jalankan
   lewat `ExecStart=/usr/local/bin/bws-exec <app> <path-binary>` (secrets dari
   Bitwarden), pastikan app listen di `127.0.0.1:<port>`.
   Jika service membuka port publik langsung (mis. `18443` untuk `fastvpnrelay`),
   tambahkan juga aturannya di `infra/firewall/firewall.sh`.
4. **Tambah site block** di `infra/caddy/Caddyfile.prod` (pola `import proxy <port>`).
5. **Tambah test rute** di `infra/tests/caddyfile-routing-test.sh` (blok host
   harus ada; host yang sudah pensiun harus tidak ada).
6. **(Opsional)** Tambah rute verifikasi di `.github/workflows/infra-deploy.yml`
   bagian `Verify routes`.
7. Jalankan `for t in infra/tests/*-test.sh; do bash "$t"; done`, lalu buka PR
   ke `main`; setelah merge, CI `infra-deploy.yml` sync Caddyfile ke VPS, reload
   Caddy, dan verifikasi rute.

## Contoh site block Caddy

```caddyfile
nama-app.asepharyana.my.id {
	import proxy <PORT>
}
```

## Verifikasi

```bash
# Dari local
curl -s -o /dev/null -w '%{http_code}\n' https://nama-app.asepharyana.my.id/

# Dari VPS
systemctl status <app>
```

Jangan menambah site block untuk service yang belum jalan di VPS: upstream mati
mengembalikan 502 dan menggagalkan langkah `Verify routes` di CI.
