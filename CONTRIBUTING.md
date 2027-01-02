# Contributing to Infra

Repo ini berisi config produksi untuk **orangevps** (Caddy, firewall/sysctl,
systemd units/drop-ins, host scripts, Prometheus targets, docs). Tidak ada kode
aplikasi di sini — aplikasi punya repo dan workflow deploy masing-masing.

## Prasyarat

- Git + akses ke `MythEclipse/infra`
- Bash (untuk test offline di `infra/tests/`)
- `caddy` binary (opsional, untuk `caddy validate` lokal — CI juga menjalankannya)

## Local Setup

```bash
git clone https://github.com/MythEclipse/infra.git
cd infra
for t in infra/tests/*-test.sh; do bash "$t"; done
```

## Development Workflow

1. Buat branch dari `main`: `fix/<topik>`, `chore/<topik>`, `docs/<topik>`.
2. Edit config/docs.
3. Jalankan semua test offline dan syntax check:
   ```bash
   for t in infra/tests/*-test.sh; do bash "$t"; done
   bash -n infra/scripts/*.sh infra/firewall/firewall.sh
   ```
4. Push branch, buka PR ke `main`. **Jangan push langsung ke `main`.**
5. Merge lewat PR. Push ke `main` yang menyentuh `infra/**` atau
   `.github/workflows/infra-deploy.yml` memicu `infra-deploy.yml` (validasi →
   test → sync ke orangevps → reload Caddy → verifikasi rute).

## Struktur

| Path | Isi |
|------|-----|
| `infra/caddy/Caddyfile.prod` | source of truth `/etc/caddy/Caddyfile` |
| `infra/firewall/` | `firewall.sh` + sysctl drop-ins (`99-*.conf`) |
| `infra/prometheus/targets.yml` | file_sd targets → `/var/lib/prometheus/targets.yml` |
| `infra/systemd/` | unit + drop-in (`<unit>.service.d/*.conf`) → `/etc/systemd/system/` |
| `infra/scripts/` | host scripts → `/usr/local/bin/` |
| `infra/tests/` | test bash offline, dijalankan CI sebelum sync |
| `docs/` | panduan operasional |

## Commit Message Format

Conventional Commits: `<type>(<scope>): <description>`

- Types: `feat`, `fix`, `chore`, `docs`, `refactor`, `test`, `ci`, `perf`, `style`
- Scopes: `caddy`, `firewall`, `systemd`, `scripts`, `prometheus`, `ci`, `docs`, `deps`, `infra`
- Imperative mood, tanpa titik di akhir subject.

## Menambah Service Baru

Lihat `docs/add-new-app.md`.
