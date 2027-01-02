# Unified CI/CD Plan — 12 Rust Repositories

**Scope:** `9router`, `fastvpnrelay`, `GitFerrum`, `GMW`, `hub`, `laravel-rust-app`,
`MythEclipse-Bot-Collections`, `mytheclipse-crates`, `pr-agent-server`, `Rusttel`,
`scraper`, `TeleUploader` in `/home/asephs/Projects/`.

**Source of truth for the audit:** all 55 copied workflow / Dockerfile / Cargo.toml files in
`/home/asephs/.hermes/cache/scratch/ci-audit/` plus `manifest.json`, cross-checked against
each repository's live `Cargo.toml`, `package.json`, `.cargo/config.toml`, `.releaserc.json`,
`.github/docker-images.json`, deploy scripts, systemd units and `.git/config`.

**Goal:** every repo runs the same 3-workflow + 1-Dockerfile pipeline:

| File | Trigger | Responsibility |
|---|---|---|
| `.github/workflows/ci.yml` | PR / push | `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test`, frontend typecheck/lint/build |
| `.github/workflows/release.yml` | `push: tags: ['v*']` / `workflow_dispatch` | tag↔manifest validation → frontend build → **one musl build per arch** (amd64 + arm64) → tar.gz + sha256 upload to GitHub Release → **multi-arch** alpine:3.21 GHCR image from prebuilt binaries → crates.io (only `mytheclipse-crates`) |
| `.github/workflows/deploy.yml` | push to default branch | musl release build → workflow artifact → SSH deploy (host pulls artifact from GitHub) |
| `Dockerfile.release` | invoked by `release.yml` | single-stage `alpine:3.21`, `COPY ${TARGETARCH}/<bin>`, ca-certificates, non-root user, HEALTHCHECK, `<50MB` |

> **Post-Audit Status (2027-01-02):** Changes landed since the original audit snapshot:
> - **`Rusttel` retired & deleted** (`infra` PR #9) — active rollout scope is now **11 repositories**; `Rusttel` entries below remain as historical audit records.
> - **`GMW`** migrated to musl host-pull `deploy.yml` (Node 24, `upload-artifact@v4`), serialized DB tests (`GMW` PR #64), and holds `/run/gmw-deploy.lock` during restarts (`scripts/deploy-direct.sh`) so `gmw-watchdog` skips deploys cleanly.
> - **`pr-agent-server`** consolidated all systemd units into a single `pr-agent-server.service` (PR #83), with `ci/unified-cicd` migration in progress.

---

## 1. Audit Findings

### 1.1 Current-state matrix

| Repo | Default branch / remote owner | Cargo pkg / bin / version | Frontend (PM) | PostgreSQL in tests | Existing workflows | Docker | Deploy target | Notes |
|---|---|---|---|---|---|---|---|---|
| `9router` | `master` / `MythEclipse` | `nine-router` / `9router` / `38.22.4` | yes (pnpm 12, `pnpm run build`, `types:check`, `check`) | no (sqlite) | `release.yml`, `image.yml`, `codeql.yml`, `dependabot-auto-merge.yml` — **no `ci.yml`** | `Dockerfile` (3-stage debian), `Dockerfile.release` (alpine, **amd64 only**) | orange (`VPS_*`) + imrnes (`IMRNES_*`), npm `@asepharyana` | `release.yml` auto-bumps version on `master` push, builds amd64 musl manually and arm64 via `taiki-e`, publishes npm, deploys both VPSs |
| `fastvpnrelay` | `main` / `MythEclipse` | `fastvpnrelay` / `fastvpnrelay` / `0.2.0` | yes (npm) | no (`sqlite::memory:`, `APP_KEY`) | `ci.yml`, `deploy.yml` | none | orangevps via forced command `deploy <run-id> <sha>` (`DEPLOY_*`) | no `release.yml`, no Dockerfile |
| `GitFerrum` | `main` / `MythEclipse` | `GitFerrum` / `GitFerrum` / `0.1.0` | yes (npm) | yes (`postgres:18-alpine`, `laravel`) | `ci.yml`, `deploy.yml` | none | imrnes via forced command `deploy <run-id> <sha>`, `vars.DEPLOY_URL` | pinned action SHAs in ci/deploy; glibc build |
| `GMW` | `main` / `MythEclipse` | `gmw` / `gmw` / `2.0.0` (**`package.json` = 1.32.2 — drift**) | yes (npm, node **22**) | yes (`postgres:18`, `gmw_test`, `***` password bug) | `ci.yml`, `deploy.yml`, `release.yml` (semantic-release, version-only), `prod-logs.yml` | **no Dockerfile** (only `.dockerignore`) | VPS via `scp scripts/deploy-direct.sh` + `scp gmw-release.tar.gz` (`VPS_*`, `SSH_PRIVATE_KEY`) | `serenity` uses `native_tls_backend` → OpenSSL risk for musl |
| `hub` | `main` / `MythEclipse` | `hub` / `hub` / `1.7.11` | yes (npm, `npm test`) | no (in-memory fakes) | `ci.yml`, `deploy.yml`, `release.yml` (semantic-release + `docker-images.json` matrix) | `Dockerfile` (3-stage debian, source build) | VPS host-pull artifact + `/healthz` and public URL checks (`VPS_*`, `SSH_PRIVATE_KEY`) | release builds image from source, amd64 only, uses `docker/*@v4/v7` |
| `laravel-rust-app` | `0.x` / `laravel` (upstream skeleton) | `laravel-rust-skeleton` / `laravel-rust-skeleton` / `0.1.0` | yes (npm) | yes (`postgres:18-alpine`, `laravel`) | `ci.yml` only | none | none | no `Cargo.lock`, no release/deploy, upstream `laravel/rust` remote — do **not** publish GHCR/crates.io |
| `MythEclipse-Bot-Collections` | `main` / `MythEclipse` | `mytheclipse-bot-collections` / `booster-role` / `1.12.4` | yes (npm, `npm test`) | yes (`postgres:18-alpine`, `laravel`) | `ci.yml`, `deploy.yml`, `release.yml` (tag-driven `docker-images.json` matrix) | `Dockerfile` (3-stage rust:1-bookworm / node:24 / debian:bookworm-slim) | orangevps (`environment: orangevps`, `VPS_*`, `VPS_SSH_KEY`) + `scp` | bot default CMD `discord:gateway` (no HTTP listener); web `dcbot-web` on 4025 |
| `mytheclipse-crates` | `main` / `MythEclipse` | workspace, **no binary**, 5 crates all `5.1.0` | no | no | `release.yml` (semantic-release), `publish.yml` (`cargo publish`) | none | none (crates.io only) | `checkout@v5`, `setup-node@v5`; `CARGO_REGISTRY_TOKEN`; publish loop with `sleep 15` |
| `pr-agent-server` | `main` / `MythEclipse` | `pr-agent-server` / `pr-agent-server` / `1.17.3` (**`package.json` = 1.31.1 — drift**) | yes (npm) | yes (`postgres:16-alpine`, `pr_agent_test`, 20 env vars) | `ci.yml` (378 lines: `frontend`, `verify`, `build` musl amd64+arm64, `deploy`), `release.yml` (278 lines: semantic-release + musl matrix + multi-arch image) | `Dockerfile` (source build), `Dockerfile.release` (alpine, `${TARGETARCH}`) | production VPS (`VPS_*`, `SSH_PRIVATE_KEY`, `vars.DEPLOY_URL`), `bws-exec` secret env | `verify` check-run name is load-bearing for worker CI gate; deploy currently lives in `ci.yml` |
| `Rusttel` | `main` / `MythEclipse` | `rusttel` / `rusttel` / `0.1.0` | yes (npm, `npm test`) | yes (`postgres:18-alpine`, `laravel`) | `ci.yml`, `deploy.yml` | `Dockerfile` (3-stage debian) | orangevps host-pull artifact, `/up`, `DEPLOY_URL` (`VPS_*`, `SSH_PRIVATE_KEY`) | ports 8000, 4317, 4318; systemd web + scheduler |
| `scraper` | `main` / `MythEclipse` | `scraper` / `scraper` / `7.2.3` | yes (npm; `bun.lock` also present) | yes (`postgres:18-alpine`, `laravel`) | `ci.yml`, `deploy.yml`, `release.yml` (tag-driven `docker-images.json` matrix) | `Dockerfile` (192 lines, `ubuntu:26.04` glibc runtime, `python3`, `tini`) | VPS host-pull artifact with sha256 verification (`VPS_*`, `SSH_PRIVATE_KEY`) | test-count assertion, `cargo doc -D warnings`; runtime needs `scrape_media.py` + Python/Playwright fallback |
| `TeleUploader` | `main` / `MythEclipse` | `teleuploader` / `teleuploader` / `2.5.4` | yes (npm, `bun test`) | yes (`postgres:17-alpine`, `filedrop_test`) | `ci.yml` (migration assertions via `psql`), `deploy.yml` (`gate` + `build-and-deploy`), `release.yml` (tag-driven `docker-images.json` matrix) | `Dockerfile` (108-line debian fallback, **no HEALTHCHECK**) | `./deploy.sh --no-build` via `VPS_*`, `SSH_PRIVATE_KEY` | `oven-sh/setup-bun@v2` needed for `npm test`; `database/sql/` migrations |

### 1.2 Cross-repo drift identified (what standardization removes)

1. **Action versions are inconsistent.** `actions/checkout@v5` + `setup-node@v5` in `mytheclipse-crates`;
   `dtolnay/rust-toolchain@<sha>` + `Swatinem/rust-cache@<sha>` in `GitFerrum`;
   `actions/upload-artifact@v7` and `actions/download-artifact@v8` in most repos;
   `docker/setup-buildx-action@v4`, `login-action@v4`, `build-push-action@v7` in `hub`, `MythEclipse-Bot-Collections`, `scraper`, `TeleUploader`, `pr-agent-server`;
   `docker/*@v3/v6` only in `9router/image.yml`.
   → Standardize to the exact versions in §2.
2. **Two competing version strategies.** `9router` auto-bumps on `master` push; `GMW`, `hub`, `pr-agent-server`, `mytheclipse-crates` run `semantic-release` on push to main; `MythEclipse-Bot-Collections`, `scraper`, `TeleUploader` use local pre-push bump scripts + `v*` tag; others have no release workflow at all.
   → Unified `release.yml` is **tag-driven** (`push: tags: ['v*']` + `workflow_dispatch` with `tag` input). §7.1 covers the `GITHUB_TOKEN` suppression constraint and migration of semantic-release repos.
3. **Only `pr-agent-server` and `9router` build both musl architectures**, and `9router`'s arm64 leg uses `taiki-e` with a different archive layout from its amd64 leg. Every other binary build is glibc (`cargo build --release --locked`).
4. **Docker images are amd64-only source builds** (except `pr-agent-server/Dockerfile.release`), typically `debian:bookworm-slim`, none with non-root user + HEALTHCHECK consistently, and none `<50MB` guaranteed.
5. **Duplicate CI gates inside `deploy.yml`** (`GitFerrum`, `GMW`, `hub`, `Rusttel`, `scraper`, `TeleUploader`, `pr-agent-server`, `MythEclipse-Bot-Collections`): fmt/clippy/test repeated verbatim in deploy workflows. → `deploy.yml` relies on branch protection / `ci.yml` as the gate; deploy only builds, uploads, and ships.
6. **Node version drift:** `GMW` uses Node 22; all others Node 24. → Node 24 everywhere.
7. **Version drift in manifests:** `GMW` (`Cargo.toml` 2.0.0 vs `package.json` 1.32.2) and `pr-agent-server` (`Cargo.toml` 1.17.3 vs `package.json` 1.31.1). → Unified tag validation fails until manifests are reconciled (§5).
8. **`GMW/.github/workflows/ci.yml:40` has a literal `***` password in `DATABASE_URL`** while the Postgres service sets `POSTGRES_PASSWORD: postgres`. → Fix to `postgres` during migration.
9. **Deploy transport inconsistency:** forced-command host-pull (`fastvpnrelay`, `GitFerrum`), GitHub API artifact host-pull (`hub`, `Rusttel`, `scraper`), `scp` push (`GMW`, `MythEclipse-Bot-Collections`, `TeleUploader`, `pr-agent-server`), GitHub Release download (`9router`). → Standardize on GitHub artifact/Release host-pull (§3.4).

### 1.3 Maven-independent pins: `.cargo/config.toml`

Every Laravel-for-Rust app except `mytheclipse-crates` has `.cargo/config.toml` containing
`include = [{ path = "config.local.toml", optional = true }]`, and their CI sets
`CARGO_BUILD_BUILD_DIR: '{workspace-root}/target'` to stop a shared local build dir from
confusing `Swatinem/rust-cache@v2`. **Keep this env var in every workflow that uses rust-cache.**

All app `Cargo.toml` files declare `rust-version = "1.99"` → `dtolnay/rust-toolchain@stable`
(≥1.99) satisfies them, but the runner image must not be older than `ubuntu-24.04`.

---

## 2. Standardized Toolchain & Action Baseline

| Capability | Pinned version | Notes |
|---|---|---|
| Checkout | `actions/checkout@v7` | `fetch-depth: 1` in release (tag checkout), `0` only if a version-derivation workflow is retained |
| Node | `actions/setup-node@v7`, `node-version: 24` | `cache: npm` (or `pnpm` for `9router` with `pnpm/action-setup@v4` version 12) |
| Rust | `dtolnay/rust-toolchain@stable` | `components: rustfmt, clippy` in CI; `targets: ${{ matrix.target }}` in release/deploy |
| Rust cache | `Swatinem/rust-cache@v2` | `key: ci-linux` in CI, **`key: musl-${{ matrix.arch }}`** in release/deploy |
| Artifact upload | `actions/upload-artifact@v4` | v4 is the last v4-compatible release line; do **not** use v7 here |
| Artifact download | `actions/download-artifact@v4` | matches upload-artifact@v4 |
| Buildx / QEMU | `docker/setup-qemu-action@v3`, `docker/setup-buildx-action@v3` | QEMU needed to execute `RUN apk add` for foreign arch during multi-arch build |
| GHCR login | `docker/login-action@v3` | `registry: ghcr.io`, `username: ${{ github.actor }}`, `password: ${{ secrets.GITHUB_TOKEN }}` |
| Image build | `docker/build-push-action@v6` | `platforms: linux/amd64,linux/arm64`, prebuilt-binary context |
| Cross-compile (optional) | `taiki-e/upload-rust-binary-action@v1` | only for binary-only simple releases; unified template uses direct `cargo build --target` because payload includes `public/`, migrations, deploy files and requires explicit `strip` per arch |
| Extra (repo-specific) | `pnpm/action-setup@v4`, `oven-sh/setup-bun@v2` | `9router` (pnpm), `TeleUploader` (`bun test`) |

**Runners:** `ubuntu-24.04` for `amd64` / `x86_64-unknown-linux-musl`,
`ubuntu-24.04-arm` for `arm64` / `aarch64-unknown-linux-musl` (native builds, each arch built
**exactly once** in `release.yml`; no QEMU for Rust compilation).

**Common env (all workflows with Rust):**

```yaml
env:
  CARGO_TERM_COLOR: always
  CARGO_INCREMENTAL: 0
  CARGO_BUILD_BUILD_DIR: '{workspace-root}/target'
```

**Musl toolchain step (all release/deploy builds):**

```yaml
- name: Install musl build tools
  run: |
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends musl-tools cmake pkg-config
```

**Permissions:**
- `ci.yml` / `deploy.yml`: `contents: read` (`deploy.yml` deploy job also needs `actions: read` to resolve the artifact id via the GitHub API).
- `release.yml`: `contents: write` (GitHub Release upload), `packages: write` (GHCR push).

---

## 3. Exact Unified Templates

Placeholders are written as `<REPO>`, `<BIN>`, `<IMAGE>`, `<GHCR_OWNER>`, `<PORT>`, `<HEALTH_PATH>`,
`<DEFAULT_BRANCH>`; §4.1 gives the exact value for each repository.
Optional blocks are marked `# [BLOCK: ...]` — include or omit per §4.1/§4.2.

### 3.1 `.github/workflows/ci.yml`

```yaml
name: CI

on:
  pull_request:
  push:
    branches: [main, master, 0.x]
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: ci-${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

env:
  CARGO_TERM_COLOR: always
  CARGO_INCREMENTAL: 0
  # .cargo/config.toml sets a shared local build-dir; override it so rust-cache
  # caches the runner's target/ directory rather than a moving path.
  CARGO_BUILD_BUILD_DIR: '{workspace-root}/target'

jobs:
  rust:
    name: Rust (fmt, clippy, test)
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    # [BLOCK: POSTGRES] — include services + DATABASE_URL only in repos that need PG tests.
    services:
      postgres:
        image: postgres:18-alpine
        env:
          POSTGRES_PASSWORD: password
          POSTGRES_DB: laravel
        ports:
          - 5432:5432
        options: >-
          --health-cmd "pg_isready -U postgres"
          --health-interval 5s
          --health-timeout 5s
          --health-retries 10
    env:
      DATABASE_URL: postgres://postgres:password@127.0.0.1:5432/laravel
    # [/BLOCK: POSTGRES]
    steps:
      - uses: actions/checkout@v7

      # [BLOCK: FRONTEND-ASSETS-FOR-RUST] — include when Rust tests read public/build
      # (fastvpnrelay, hub, pr-agent-server). Omit when the frontend job already covers it.
      - uses: actions/setup-node@v7
        with:
          node-version: 24
          cache: npm
      - name: Install frontend dependencies
        run: npm ci
      - name: Build frontend assets
        run: npm run build
      # [/BLOCK: FRONTEND-ASSETS-FOR-RUST]

      - uses: dtolnay/rust-toolchain@stable
        with:
          components: rustfmt, clippy

      - uses: Swatinem/rust-cache@v2
        with:
          key: ci-linux
          cache-on-failure: true

      - name: Check formatting
        run: cargo fmt --check

      - name: Clippy
        run: cargo clippy --all-targets -- -D warnings

      - name: Test
        run: cargo test --locked --all-targets
        # [BLOCK: EXTRA-RUST-CHECKS] — per-repo additions, see §4.2:
        #   scraper: cargo doc --all-features --no-deps --locked (RUSTDOCFLAGS=-D warnings)
        #            + assert 'test result: ok. [1-9][0-9]* passed'
        #   TeleUploader: cargo build --release --locked + migrate --sql-dir database/sql
        #                 + psql assertions (>=11 tables, buckets.organization_id NOT NULL,
        #                   files.public_id varchar(512))
        #   hub: cargo run --locked -- route:list; bash -n scripts/deploy-direct.sh
        #        + bash scripts/tests/prune-release-cap.sh
        # [/BLOCK: EXTRA-RUST-CHECKS]

  # [BLOCK: FRONTEND] — omit entirely for mytheclipse-crates.
  frontend:
    name: Frontend (typecheck, lint, test, build)
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    steps:
      - uses: actions/checkout@v7

      # [BLOCK: PNPM] — 9router only; replaces the setup-node cache: npm line below.
      - uses: pnpm/action-setup@v4
        with:
          version: 12
      # [/BLOCK: PNPM]

      - uses: actions/setup-node@v7
        with:
          node-version: 24
          cache: npm                 # pnpm for 9router
          cache-dependency-path: package-lock.json   # omit for pnpm

      - name: Install dependencies
        run: npm ci                  # pnpm install --frozen-lockfile for 9router

      - name: Lint and format
        run: npm run check           # vp check

      - name: Typecheck
        run: npm run types:check

      # [BLOCK: FRONTEND-TEST] — include where package.json has `test`.
      # [BLOCK: BUN] — TeleUploader only: add `oven-sh/setup-bun@v2` with bun-version: latest
      #   BEFORE this step (`npm test` invokes `bun test resources/js`).
      - name: Tests
        run: npm test
      # [/BLOCK: FRONTEND-TEST]

      - name: Build assets
        run: npm run build
      # [/BLOCK: FRONTEND]
```

**CI env overrides kept from current repo gates (put on the `rust` job when applicable):**
- `fastvpnrelay`: `APP_ENV: testing`, `APP_KEY: base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=`, `DB_CONNECTION: sqlite`, `DATABASE_URL: 'sqlite::memory:'`, no Postgres service.
- `pr-agent-server`: keep the full `verify` env block from its current `ci.yml:85-107` and **keep the job name `verify`** (the worker's CI gate looks for a check named `verify`).
- `TeleUploader` / `GMW` / `GitFerrum` / `MythEclipse-Bot-Collections` / `laravel-rust-app` / `Rusttel` / `scraper`: Postgres service + `DATABASE_URL` as shown.

---

### 3.2 `.github/workflows/release.yml`

```yaml
name: Release

# Tag-driven: the version is decided before the tag is pushed (local bump script
# or a separate version workflow). A tag pushed with GITHUB_TOKEN does NOT trigger
# another workflow, see PLAN.md §7.1.
on:
  push:
    tags: ['v*']
  workflow_dispatch:
    inputs:
      tag:
        description: 'Existing vX.Y.Z tag to (re)publish'
        required: true
        type: string

permissions:
  contents: write
  packages: write

concurrency:
  group: release-${{ github.ref }}
  cancel-in-progress: false

env:
  CARGO_TERM_COLOR: always
  CARGO_INCREMENTAL: 0
  CARGO_BUILD_BUILD_DIR: '{workspace-root}/target'

jobs:
  validate:
    name: Validate tag against Cargo.toml
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    outputs:
      version: ${{ steps.check.outputs.version }}
      tag: ${{ steps.check.outputs.tag }}
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ inputs.tag || github.ref }}
          fetch-depth: 1

      - id: check
        env:
          RELEASE_TAG: ${{ inputs.tag || github.ref_name }}
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          set -Eeuo pipefail
          # Docker-safe semver: reject '1', 'latest', and build metadata '+'.
          if ! [[ "$RELEASE_TAG" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$ ]]; then
            echo "::error::'$RELEASE_TAG' is not a semver tag like v1.4.0"
            exit 1
          fi
          version="${RELEASE_TAG#v}"

          cargo_version=$(sed -n '/^\[package\]/,/^\[/p' Cargo.toml \
            | sed -n 's/^version = "\(.*\)"/\1/p' | head -1)
          if [[ "$cargo_version" != "$version" ]]; then
            echo "::error::tag $RELEASE_TAG does not match Cargo.toml ($cargo_version)"
            exit 1
          fi

          # [BLOCK: PACKAGE-JSON-CHECK] — for repos with a root package.json version
          # (see §4.1). Omit for mytheclipse-crates / 9router / rusttel / fastvpnrelay
          # / GitFerrum where package.json has no version field.
          package_version=$(node -p "require('./package.json').version")
          if [[ "$package_version" != "$version" ]]; then
            echo "::error::tag $RELEASE_TAG does not match package.json ($package_version)"
            exit 1
          fi
          # [/BLOCK: PACKAGE-JSON-CHECK]

          # Ensure the GitHub Release exists before matrix legs upload to it.
          gh release view "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1 \
            || gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
                 --title "<REPO> $RELEASE_TAG" \
                 --notes "Release $RELEASE_TAG"

          echo "version=$version" >> "$GITHUB_OUTPUT"
          echo "tag=$RELEASE_TAG" >> "$GITHUB_OUTPUT"
          echo "Releasing $version from $RELEASE_TAG"

  # [BLOCK: FRONTEND] — omit for mytheclipse-crates.
  frontend:
    name: Build frontend assets
    needs: validate
    runs-on: ubuntu-24.04
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.validate.outputs.tag }}

      # [BLOCK: PNPM] — 9router only.
      - uses: pnpm/action-setup@v4
        with:
          version: 12
      # [/BLOCK: PNPM]

      - uses: actions/setup-node@v7
        with:
          node-version: 24
          cache: npm                 # pnpm for 9router

      - name: Build frontend
        run: |
          npm ci                     # pnpm install --frozen-lockfile for 9router
          npm run build
          rm -f public/hot

      - uses: actions/upload-artifact@v4
        with:
          name: frontend-public
          path: public
          retention-days: 1
          if-no-files-found: error
  # [/BLOCK: FRONTEND]

  # [BLOCK: BUILD-BINARIES] — omit for mytheclipse-crates (library workspace).
  build:
    name: Build static musl (${{ matrix.arch }})
    needs: [validate]                # add ', frontend' when [BLOCK: FRONTEND] is used
    runs-on: ${{ matrix.runner }}
    timeout-minutes: 45
    strategy:
      fail-fast: false
      matrix:
        include:
          - arch: amd64
            target: x86_64-unknown-linux-musl
            runner: ubuntu-24.04
          - arch: arm64
            target: aarch64-unknown-linux-musl
            runner: ubuntu-24.04-arm
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.validate.outputs.tag }}

      - uses: dtolnay/rust-toolchain@stable
        with:
          targets: ${{ matrix.target }}

      - uses: Swatinem/rust-cache@v2
        with:
          key: musl-${{ matrix.arch }}
          cache-on-failure: true

      - name: Install musl build tools
        run: |
          sudo apt-get update
          sudo apt-get install -y --no-install-recommends musl-tools cmake pkg-config

      # [BLOCK: DOWNLOAD-FRONTEND] — when [BLOCK: FRONTEND] is included.
      - uses: actions/download-artifact@v4
        with:
          name: frontend-public
          path: public
      # [/BLOCK: DOWNLOAD-FRONTEND]

      - name: Build static musl binary (${{ matrix.target }})
        run: cargo build --release --locked --target ${{ matrix.target }} --bin <BIN>

      - name: Package release archive
        env:
          ARCH: ${{ matrix.arch }}
          TARGET: ${{ matrix.target }}
          TAG: ${{ needs.validate.outputs.tag }}
        run: |
          set -Eeuo pipefail
          rm -rf payload "<REPO>-linux-${ARCH}.tar.gz" "<REPO>-linux-${ARCH}.sha256"
          mkdir -p payload/public payload/database payload/resources payload/deploy
          cp "target/${TARGET}/release/<BIN>" "payload/<BIN>"
          strip "payload/<BIN>"
          chmod 0755 "payload/<BIN>"
          file "payload/<BIN>" | grep -q 'statically linked'
          cp -a public/. payload/public/
          rm -f payload/public/hot
          [ -d resources/views ] && cp -a resources/views payload/resources/views || true
          [ -d database/migrations ] && cp -a database/migrations payload/database/ || true
          [ -d database/sql ] && cp -a database/sql payload/database/ || true
          [ -d deploy ] && cp -a deploy/. payload/deploy/ || true
          [ -f CHANGELOG.md ] && cp CHANGELOG.md payload/ || : > payload/CHANGELOG.md
          echo "$TAG" > payload/.deploy-sha
          # [BLOCK: EXTRA-ASSETS] — repo-specific copies, see §4.2.
          tar -C payload -czf "<REPO>-linux-${ARCH}.tar.gz" .
          sha256sum "<REPO>-linux-${ARCH}.tar.gz" \
            | awk '{print $1}' > "<REPO>-linux-${ARCH}.sha256"
          ls -lh "<REPO>-linux-${ARCH}.tar.gz" "<REPO>-linux-${ARCH}.sha256"

      - name: Upload archive to GitHub Release
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          TAG: ${{ needs.validate.outputs.tag }}
          ARCH: ${{ matrix.arch }}
        run: |
          set -Eeuo pipefail
          gh release upload "$TAG" \
            "<REPO>-linux-${ARCH}.tar.gz" \
            "<REPO>-linux-${ARCH}.sha256" \
            --repo "$GITHUB_REPOSITORY" --clobber

      - uses: actions/upload-artifact@v4
        with:
          name: release-musl-${{ matrix.arch }}
          path: |
            <REPO>-linux-${{ matrix.arch }}.tar.gz
            <REPO>-linux-${{ matrix.arch }}.sha256
          retention-days: 1
          if-no-files-found: error
  # [/BLOCK: BUILD-BINARIES]

  # [BLOCK: DOCKER] — omit for mytheclipse-crates and laravel-rust-app (if no image needed).
  docker:
    name: Publish multi-arch image
    needs: [validate, build]
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.validate.outputs.tag }}

      - uses: actions/download-artifact@v4
        with:
          name: release-musl-amd64
          path: /tmp/release-amd64

      - uses: actions/download-artifact@v4
        with:
          name: release-musl-arm64
          path: /tmp/release-arm64

      - name: Stage multi-arch Docker context
        run: |
          set -Eeuo pipefail
          rm -rf /tmp/docker-ctx /tmp/unpack-amd64 /tmp/unpack-arm64
          mkdir -p /tmp/docker-ctx/amd64 /tmp/docker-ctx/arm64
          for arch in amd64 arm64; do
            (cd "/tmp/release-${arch}" && \
              echo "$(cat "<REPO>-linux-${arch}.sha256")  <REPO>-linux-${arch}.tar.gz" \
              | sha256sum -c -)
            mkdir -p "/tmp/unpack-${arch}"
            tar -xzf "/tmp/release-${arch}/<REPO>-linux-${arch}.tar.gz" -C "/tmp/unpack-${arch}"
            cp "/tmp/unpack-${arch}/<BIN>" "/tmp/docker-ctx/${arch}/<BIN>"
            chmod 0755 "/tmp/docker-ctx/${arch}/<BIN>"
          done
          cp -a /tmp/unpack-amd64/public /tmp/docker-ctx/public
          cp -a /tmp/unpack-amd64/resources /tmp/docker-ctx/resources
          cp -a /tmp/unpack-amd64/database /tmp/docker-ctx/database
          [ -f /tmp/unpack-amd64/CHANGELOG.md ] && cp /tmp/unpack-amd64/CHANGELOG.md /tmp/docker-ctx/
          cp Dockerfile.release /tmp/docker-ctx/Dockerfile.release
          ls -la /tmp/docker-ctx /tmp/docker-ctx/amd64 /tmp/docker-ctx/arm64

      - uses: docker/setup-qemu-action@v3
      - uses: docker/setup-buildx-action@v3

      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Build and push multi-arch image
        id: push
        uses: docker/build-push-action@v6
        with:
          context: /tmp/docker-ctx
          file: Dockerfile.release
          platforms: linux/amd64,linux/arm64
          push: true
          tags: |
            ghcr.io/<GHCR_OWNER>/<IMAGE>:${{ needs.validate.outputs.version }}
            ghcr.io/<GHCR_OWNER>/<IMAGE>:latest
          labels: |
            org.opencontainers.image.source=https://github.com/${{ github.repository }}
            org.opencontainers.image.revision=${{ github.sha }}
            org.opencontainers.image.version=${{ needs.validate.outputs.version }}
            org.opencontainers.image.title=<IMAGE>
          cache-from: type=gha,scope=<IMAGE>
          cache-to: type=gha,mode=max,scope=<IMAGE>

      - name: Verify both platforms and digest in the registry
        env:
          IMAGE: ghcr.io/<GHCR_OWNER>/<IMAGE>:${{ needs.validate.outputs.version }}
          DIGEST: ${{ steps.push.outputs.digest }}
        run: |
          set -Eeuo pipefail
          [[ -n "$DIGEST" ]] || { echo "::error::buildx reported no digest"; exit 1; }
          published=$(docker buildx imagetools inspect "$IMAGE" --format '{{.Manifest.Digest}}')
          [[ "$published" == "$DIGEST" ]] || { echo "::error::digest mismatch"; exit 1; }
          platforms=$(docker buildx imagetools inspect "$IMAGE" \
            --format '{{range .Manifest.Manifests}}{{.Platform.OS}}/{{.Platform.Architecture}} {{end}}')
          echo "$platforms" | grep -q 'linux/amd64' || { echo "::error::amd64 missing"; exit 1; }
          echo "$platforms" | grep -q 'linux/arm64' || { echo "::error::arm64 missing"; exit 1; }
          echo "$IMAGE -> $published ($platforms)"
  # [/BLOCK: DOCKER]

  # [BLOCK: CRATES-IO] — mytheclipse-crates ONLY.
  publish-crates:
    name: Publish workspace crates to crates.io
    needs: validate
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.validate.outputs.tag }}
      - uses: dtolnay/rust-toolchain@stable
      - name: Publish crates in order
        env:
          CARGO_REGISTRY_TOKEN: ${{ secrets.CARGO_REGISTRY_TOKEN }}
        run: |
          set -Eeuo pipefail
          for crate in mytheclipse mytheclipse-cache mytheclipse-event \
                       mytheclipse-queue mytheclipse-tracing; do
            echo "Publishing $crate..."
            cargo publish -p "$crate" --locked
            sleep 15
          done
  # [/BLOCK: CRATES-IO]

  # [BLOCK: NPM] — 9router ONLY (optional legacy publish).
  publish-npm:
    name: Publish npm wrapper
    needs: [validate, build]
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v7
        with:
          ref: ${{ needs.validate.outputs.tag }}
      - uses: actions/setup-node@v7
        with:
          node-version: 24
          registry-url: https://registry.npmjs.org
          scope: "@asepharyana"
      - name: Publish
        working-directory: npm
        env:
          NODE_AUTH_TOKEN: ${{ secrets.NPM_TOKEN }}
        run: npm publish --access public
  # [/BLOCK: NPM]
```

**Important template details:**
- Every arch built **once**: `build` matrix has exactly two legs, each on a native runner, and
  `docker` consumes the two archives via `actions/download-artifact@v4` — no second Rust or Node build in Docker.
- `strip` + `file ... | grep -q 'statically linked'` guarantees the musl artifact before packaging.
- `gh release view ... || gh release create ...` in `validate` makes `gh release upload --clobber` idempotent for `workflow_dispatch` re-runs.
- For prerelease tags (`v1.2.3-rc.1`), replace the `:latest` line in `tags:` with a conditional promote step:
  `if: ${{ !contains(needs.validate.outputs.version, '-') }}` running
  `docker buildx imagetools create --tag ghcr.io/<GHCR_OWNER>/<IMAGE>:latest ghcr.io/<GHCR_OWNER>/<IMAGE>:<version>`.
- `taiki-e/upload-rust-binary-action@v1` remains the standardized cross-compile action for any repo that later wants a simple binary-only release (or as a replacement for `9router`'s legacy arm64 leg), but is not used in the unified payload build because that action's archive layout diverges from the shared Docker/deploy payload.

---

### 3.3 `Dockerfile.release` (unified, single-stage, alpine:3.21, multi-arch)

```dockerfile
# syntax=docker/dockerfile:1
# Single-stage alpine image packaging the prebuilt static musl binary produced by
# .github/workflows/release.yml. Build with the staged context from release.yml.
ARG APP_VERSION=unknown

FROM alpine:3.21 AS runtime
ARG TARGETARCH
ARG APP_VERSION

LABEL org.opencontainers.image.title="<IMAGE>" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.source="https://github.com/<GHCR_OWNER>/<REPO>"

RUN apk add --no-cache ca-certificates curl \
    && addgroup -S app \
    && adduser -S -G app -h /app -s /sbin/nologin app \
    && mkdir -p /app /var/lib/<APP_DATA> \
    && chown -R app:app /var/lib/<APP_DATA>

WORKDIR /app

# ${TARGETARCH} is amd64 or arm64, populated by buildx from the two prebuilt musl binaries.
COPY --chmod=0755 ${TARGETARCH}/<BIN> /usr/local/bin/<BIN>
COPY public /app/public
COPY resources /app/resources
COPY database /app/database
COPY CHANGELOG.md /app/CHANGELOG.md
# [BLOCK: EXTRA-COPY] — e.g. COPY config /app/config, COPY scrape_media.py /usr/local/bin/

ENV APP_ENV=production \
    APP_BASE_PATH=/app \
    PORT=<PORT> \
    SERVER_HOST=0.0.0.0 \
    DATA_DIR=/var/lib/<APP_DATA>

USER app
EXPOSE <PORT>
VOLUME ["/var/lib/<APP_DATA>"]

# BusyBox wget is included in alpine:3.21, no extra package required.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD wget -q -O /dev/null "http://127.0.0.1:<PORT><HEALTH_PATH>" || exit 1

ENTRYPOINT ["/usr/local/bin/<BIN>"]
CMD ["serve", "--host", "0.0.0.0", "--port", "<PORT>"]
```

**Size budget:** `alpine:3.21` ≈ 7.6 MB + `ca-certificates`/`curl` ≈ 1 MB + stripped static
musl binary typically 12–30 MB + `public/build` + migrations + CHANGELOG ≈ **20–45 MB (<50 MB)**.
Add `apk add --no-cache` packages only when strictly required; do **not** add `rust:`, `node:`,
`python3`, or `build-essential` to this image.

**Companion `.dockerignore`** (used for any local builds; the release workflow stages a clean
`/tmp/docker-ctx` so it does not depend on this file):

```dockerignore
.git
.github
.agents
.hermes
node_modules
target
public/hot
.env
.env.*
!.env.example
*.log
.DS_Store
```

**Legacy Dockerfiles:** keep `Dockerfile` only as an opt-in `Dockerfile.source` for local
source builds (`9router`, `hub`, `pr-agent-server`, `Rusttel`, `scraper`, `TeleUploader`,
`MythEclipse-Bot-Collections`), or delete it once `Dockerfile.release` is proven. `image.yml`
in `9router` and the `docker-images.json` matrix releases in `hub`, `MythEclipse-Bot-Collections`,
`scraper`, `TeleUploader`, `pr-agent-server` are retired (all image publishing now happens in `release.yml`).

---

### 3.4 `.github/workflows/deploy.yml`

```yaml
name: Deploy

# Builds the release musl binary once, uploads it as a workflow artifact, then
# instructs the VPS to pull that exact artifact from the GitHub API (short-lived
# token shipped over SSH stdin) and activate it. No Rust/Node toolchain on the host.
on:
  push:
    branches: [<DEFAULT_BRANCH>]
  workflow_dispatch:

permissions:
  contents: read
  actions: read

concurrency:
  group: deploy
  cancel-in-progress: false

env:
  CARGO_TERM_COLOR: always
  CARGO_INCREMENTAL: 0
  CARGO_BUILD_BUILD_DIR: '{workspace-root}/target'
  VPS_HOST: ${{ secrets.VPS_HOST }}
  VPS_USER: ${{ secrets.VPS_USER }}
  DEPLOY_URL: ${{ vars.DEPLOY_URL }}

jobs:
  build:
    name: Build release artifact (${{ matrix.arch }})
    runs-on: ${{ matrix.runner }}
    timeout-minutes: 45
    strategy:
      fail-fast: false
      matrix:
        include:
          - arch: amd64
            target: x86_64-unknown-linux-musl
            runner: ubuntu-24.04
          - arch: arm64
            target: aarch64-unknown-linux-musl
            runner: ubuntu-24.04-arm
    steps:
      - uses: actions/checkout@v7

      # [BLOCK: FRONTEND] — setup-node@v7 (node 24), cache: npm (pnpm for 9router),
      # npm ci && npm run build, then download-artifact@v4 frontend-public into public/.
      # Simpler: build frontend inline here, identical to release.yml's frontend job.
      - uses: actions/setup-node@v7
        with:
          node-version: 24
          cache: npm
      - name: Build frontend assets
        run: |
          npm ci
          npm run build
          rm -f public/hot
      # [/BLOCK: FRONTEND]

      - uses: dtolnay/rust-toolchain@stable
        with:
          targets: ${{ matrix.target }}

      - uses: Swatinem/rust-cache@v2
        with:
          key: musl-${{ matrix.arch }}
          cache-on-failure: true

      - name: Install musl build tools
        run: |
          sudo apt-get update
          sudo apt-get install -y --no-install-recommends musl-tools cmake pkg-config

      - name: Build release binary (${{ matrix.target }})
        run: cargo build --release --locked --target ${{ matrix.target }} --bin <BIN>

      - name: Assemble release artifact
        env:
          ARCH: ${{ matrix.arch }}
          TARGET: ${{ matrix.target }}
        run: |
          set -Eeuo pipefail
          rm -rf payload
          mkdir -p payload/public payload/database payload/resources payload/deploy
          cp "target/${TARGET}/release/<BIN>" "payload/<BIN>"
          strip "payload/<BIN>"
          chmod 0755 "payload/<BIN>"
          file "payload/<BIN>" | grep -q 'statically linked'
          cp -a public/. payload/public/
          rm -f payload/public/hot
          [ -d resources/views ] && cp -a resources/views payload/resources/views || true
          [ -d database/migrations ] && cp -a database/migrations payload/database/ || true
          [ -d database/sql ] && cp -a database/sql payload/database/ || true
          [ -d deploy ] && cp -a deploy/. payload/deploy/ || true
          [ -f CHANGELOG.md ] && cp CHANGELOG.md payload/ || : > payload/CHANGELOG.md
          echo "${{ github.sha }}" > payload/.deploy-sha
          # [BLOCK: EXTRA-ASSETS] — same as release.yml.
          tar -C payload -czf "<REPO>-linux-${ARCH}.tar.gz" .
          sha256sum "<REPO>-linux-${ARCH}.tar.gz" \
            | awk '{print $1}' > "<REPO>-linux-${ARCH}.sha256"

      - uses: actions/upload-artifact@v4
        with:
          name: <REPO>-deploy-${{ matrix.arch }}
          path: |
            <REPO>-linux-${{ matrix.arch }}.tar.gz
            <REPO>-linux-${{ matrix.arch }}.sha256
          retention-days: 14
          if-no-files-found: error

  deploy:
    name: Deploy on VPS
    needs: build
    # Guard on github.ref, NOT event_name: a workflow_dispatch aimed at another
    # branch must never deploy that branch's sha.
    if: ${{ github.ref == 'refs/heads/<DEFAULT_BRANCH>' }}
    runs-on: ubuntu-24.04
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v7

      - uses: actions/download-artifact@v4
        with:
          name: <REPO>-deploy-<DEPLOY_ARCH>
          path: /tmp/release

      - name: Verify artifact checksum
        run: |
          set -Eeuo pipefail
          cd /tmp/release
          echo "$(cat <REPO>-linux-<DEPLOY_ARCH>.sha256)  <REPO>-linux-<DEPLOY_ARCH>.tar.gz" \
            | sha256sum -c -

      - name: Resolve artifact id of this run
        id: artifact
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          set -Eeuo pipefail
          response="$(curl --fail --silent --show-error \
            --retry 3 --retry-delay 2 --retry-all-errors \
            -H "Authorization: Bearer ${GH_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}/artifacts")"
          id="$(printf '%s' "$response" \
            | jq -r '.artifacts[] | select(.name=="<REPO>-deploy-<DEPLOY_ARCH>") | .id' | head -1)"
          [ -n "$id" ] || { echo "::error::artifact not found on this run"; exit 1; }
          echo "id=$id" >> "$GITHUB_OUTPUT"

      - name: Setup SSH key
        env:
          SSH_KEY: ${{ secrets.SSH_PRIVATE_KEY }}
        run: |
          set -Eeuo pipefail
          mkdir -p ~/.ssh && chmod 700 ~/.ssh
          printf '%s\n' "$SSH_KEY" > ~/.ssh/deploy_key
          sed -i 's/\r$//' ~/.ssh/deploy_key
          chmod 600 ~/.ssh/deploy_key
          ssh-keygen -y -f ~/.ssh/deploy_key >/dev/null
          for attempt in 1 2 3 4 5; do
            if ssh-keyscan -H "$VPS_HOST" >> ~/.ssh/known_hosts 2>/dev/null && [ -s ~/.ssh/known_hosts ]; then
              break
            fi
            [ "$attempt" = 5 ] && { echo "::error::ssh-keyscan failed"; exit 1; }
            sleep $((attempt * 3))
          done

      # Both files travel on stdin, never in argv (ps-visible).
      - name: Ship deploy script and short-lived token
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          set -Eeuo pipefail
          ssh -i ~/.ssh/deploy_key -o BatchMode=yes -o ConnectTimeout=20 \
            "$VPS_USER@$VPS_HOST" 'umask 077; cat > /tmp/<repo>-deploy.sh' \
            < scripts/deploy-direct.sh
          printf '%s' "$GH_TOKEN" | ssh -i ~/.ssh/deploy_key -o BatchMode=yes -o ConnectTimeout=20 \
            "$VPS_USER@$VPS_HOST" 'umask 077; cat > /tmp/<repo>-gh-token'

      - name: Pull artifact and deploy on VPS
        env:
          ARTIFACT_ID: ${{ steps.artifact.outputs.id }}
          DEPLOY_SHA: ${{ github.sha }}
        run: |
          set -Eeuo pipefail
          ssh -i ~/.ssh/deploy_key -o BatchMode=yes -o ConnectTimeout=20 \
            "$VPS_USER@$VPS_HOST" bash -s -- "$ARTIFACT_ID" "$GITHUB_REPOSITORY" "$DEPLOY_SHA" <<'REMOTE'
          set -Eeuo pipefail
          artifact="$1"; repo="$2"; sha="$3"
          work=/tmp/<repo>-payload; stage=/tmp/<repo>-artifact
          rm -rf "$work" "$stage" /tmp/<repo>-payload.zip
          mkdir -p "$work" "$stage"
          # -L is required: the artifact endpoint 302s to a signed storage URL.
          curl -L --fail --silent --show-error --retry 3 --retry-delay 2 \
            --max-time 300 --connect-timeout 20 \
            -H "Authorization: Bearer $(cat /tmp/<repo>-gh-token)" \
            -H "Accept: application/vnd.github+json" \
            -o /tmp/<repo>-payload.zip \
            "https://api.github.com/repos/${repo}/actions/artifacts/${artifact}/zip"
          unzip -q /tmp/<repo>-payload.zip -d "$stage"
          echo "$(tr -d '[:space:]' < "$stage/<REPO>-linux-<DEPLOY_ARCH>.sha256")  $stage/<REPO>-linux-<DEPLOY_ARCH>.tar.gz" \
            | (cd "$stage" && sha256sum -c -)
          tar -C "$work" -xzf "$stage/<REPO>-linux-<DEPLOY_ARCH>.tar.gz"
          chmod 0755 "$work/<BIN>"
          ARTIFACT_DIR="$work" bash /tmp/<repo>-deploy.sh "$sha"
          REMOTE

      - name: Verify service and public URL
        if: vars.DEPLOY_URL != ''
        run: |
          set -Eeuo pipefail
          for attempt in $(seq 1 12); do
            code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 \
                     "$DEPLOY_URL<HEALTH_PATH>" || echo 000)
            echo "attempt $attempt: $DEPLOY_URL<HEALTH_PATH> -> $code"
            [ "$code" = 200 ] && exit 0
            sleep 5
          done
          echo "::error::$DEPLOY_URL<HEALTH_PATH> did not return 200"
          exit 1

      - name: Clean up staging and token
        if: always()
        run: |
          ssh -i ~/.ssh/deploy_key -o BatchMode=yes -o ConnectTimeout=20 \
            "$VPS_USER@$VPS_HOST" \
            'rm -rf /tmp/<repo>-deploy.sh /tmp/<repo>-gh-token /tmp/<repo>-payload /tmp/<repo>-artifact /tmp/<repo>-payload.zip' || true
```

**Host-side contract (`scripts/deploy-direct.sh` / `deploy/deploy.sh`):** must accept the
unpacked artifact directory (`ARTIFACT_DIR`), verify checksum before unpacking, run migrations
before restarting, flip `/opt/<app>/current`, restart the systemd unit(s), and probe `/up` or
`/health` locally. Where an existing host script expects a tarball path (`GMW`, `TeleUploader`,
`MythEclipse-Bot-Collections`, `pr-agent-server`), pass the downloaded
`<REPO>-linux-<DEPLOY_ARCH>.tar.gz` path to it instead of `ARTIFACT_DIR` (see §4.2).

**Note on `9router`:** it deploys to **two** VPSs (`orange` and `imrnes`) with different secrets;
parameterize the `deploy` job with a matrix of `{host_var_group, key}` or keep two deploy jobs
using `VPS_*` / `IMRNES_*` respectively.

---

## 4. Per-Repo Customization

### 4.1 Substitution & block matrix

Legend: **PG** = Postgres service in `ci.yml`; **FE** = frontend job in `ci.yml` and `release.yml`;
**PJ** = `package.json` version check in `release.yml`; **FAR** = frontend assets needed in `ci.yml` rust job;
**DOCK** = Docker job in `release.yml`; **DEP** = `deploy.yml` required; **CRATES** = crates.io publish;
**BUN** = `oven-sh/setup-bun@v2`; **PNPM** = pnpm 12; **FT** = frontend `npm test`.

| Repo | `<REPO>` | `<BIN>` | `<IMAGE>` / `<GHCR_OWNER>` | `<DEFAULT_BRANCH>` | `<DEPLOY_ARCH>` | `<PORT>` / `<HEALTH_PATH>` | Blocks |
|---|---|---|---|---|---|---|---|
| `9router` | `9router` | `9router` | `9router` / `mytheclipse` | `master` | `amd64` (both hosts are x86_64) | `20128` / `/up` | FE, PJ?, PNPM, DOCK, DEP (dual-host), NPM |
| `fastvpnrelay` | `fastvpnrelay` | `fastvpnrelay` | `fastvpnrelay` / `mytheclipse` | `main` | `amd64` | `18900` / `/health` | FE, FAR, DOCK, DEP |
| `GitFerrum` | `GitFerrum` | `GitFerrum` | `gitferrum` / `mytheclipse` | `main` | `amd64` | `8000` / `/up` | PG, FE, DOCK, DEP |
| `GMW` | `GMW` | `gmw` | `gmw` / `mytheclipse` | `main` | `amd64` | `4001` / `/health` | PG, FE, PJ, DOCK, DEP |
| `hub` | `hub` | `hub` | `hub` / `mytheclipse` | `main` | `amd64` | `4003` / `/healthz` | FE, FAR, FT, PJ, DOCK, DEP |
| `laravel-rust-app` | `laravel-rust-app` | `laravel-rust-skeleton` | — | `0.x` | — | — | PG, FE (no release/deploy/DOCK) |
| `MythEclipse-Bot-Collections` | `MythEclipse-Bot-Collections` | `booster-role` | `booster-role` / `mytheclipse` | `main` | `amd64` | `4025` / `/up` (web mode only) | PG, FE, FT, PJ, DOCK, DEP |
| `mytheclipse-crates` | `mytheclipse-crates` | *(none)* | *(none)* | `main` | — | — | CRATES (no FE/BUILD/DOCK/DEP) |
| `pr-agent-server` | `pr-agent-server` | `pr-agent-server` | `pr-agent-server` / `mytheclipse` | `main` | `amd64` | `4023` / `/health` | PG, FE, FAR, PJ, DOCK, DEP |
| `Rusttel` | `Rusttel` | `rusttel` | `rusttel` / `mytheclipse` | `main` | `amd64` | `8000` / `/up` | PG, FE, FT, DOCK, DEP |
| `scraper` | `scraper` | `scraper` | `scraper` / `mytheclipse` | `main` | `amd64` | `4091` / `/health` | PG, FE, PJ, DOCK, DEP |
| `TeleUploader` | `TeleUploader` | `teleuploader` | `teleuploader` / `mytheclipse` | `main` | `amd64` | `4000` / `/health` | PG, FE, FT, BUN, PJ, DOCK, DEP |

`<APP_DATA>` in the Dockerfile defaults to `/var/lib/<REPO>`; override for `9router`
(`/var/lib/9router`), `MythEclipse-Bot-Collections` (`/var/lib/booster-role`), `TeleUploader`
(`/var/lib/teleuploader`), `scraper` (`/app`), `Rusttel` (`/app/storage`).

### 4.2 Detailed per-repo notes

#### 1. `9router`
- **Frontend:** pnpm 12 + `pnpm-lock.yaml`, `pnpm-workspace.yaml`; `pnpm install --frozen-lockfile && pnpm run build` produces `public/build/halogen-extensions/*` and `public/build/halogen/theme.css`. Assert those files exist in `release.yml` (current `release.yml` already does).
- **Cargo package vs bin:** `[package] name = "nine-router"`, `[[bin]] name = "9router"`. Version validation must read `[package] version = 38.22.4`, and `npm/package.json` (not root `package.json`, which has no `version`) must equal the tag. Keep the Cargo.lock root-package check from current `release.yml`.
- **Extra assets:** `deploy/imrnes/9router.service`, `deploy/orange/launcher.sh`, `database/migrations`, `CHANGELOG.md` (392 KB). `EXTRA-ASSETS` block copies `deploy/`; current `release.yml` copies only two files — keep those explicit paths if the tar root layout matters to `/opt/9router` on orange.
- **Docker:** `Dockerfile.release` already matches the target (alpine:3.21, `wget /up`, non-root `9router`). Delete `image.yml`; retire the amd64-only `gh release download` flow.
- **Deploy:** must retain two host legs: orange (`VPS_HOST`, `VPS_USER`, `SSH_PRIVATE_KEY`, `/opt/9router`) and imrnes (`IMRNES_HOST`, `IMRNES_USER`, `IMRNES_SSH_KEY`, `ssh ... release`), plus `npm publish` with `NPM_TOKEN`. Under unified model these become post-release jobs in `release.yml` or matrix legs of `deploy.yml`.
- **Version workflow:** current `release.yml` bumps `Cargo.toml`, `Cargo.lock`, `npm/package.json` on `master` via `scripts/release-version.mjs` and pushes the `vX.Y.Z` tag with `GITHUB_TOKEN`. Keep that logic in a dedicated `version.yml` on push to `master` (using a PAT or committing the tag so it triggers `release.yml`; see §7.1) and make `release.yml` tag-driven.
- **Risks:** `aws-lc-rs` + `rusqlite` + `reqwest` on musl — validate static link (`file`) on both arches; `rusqlite` may need `libsqlite3-sys` bundled feature.

#### 2. `fastvpnrelay`
- Add `release.yml` (none today) and `Dockerfile.release`; add `image` build/publish.
- **CI:** no Postgres; keep `APP_ENV`/`APP_KEY`/`DB_CONNECTION`/`DATABASE_URL` env; `FAR` block needed because Rust tests read built Vite assets; frontend `npm run build` also runs `build:halogen` and `build:theme`.
- **Extra assets in archives & image:** `deploy/fastvpnrelay.service`, `config/fastvpnrelay.toml`, `config/profiles`, `resources`, `public` (current deploy packages these explicitly).
- **Deploy:** existing host uses a forced command `deploy <run-id> <sha>` on `DEPLOY_HOST`/`DEPLOY_USER`/`DEPLOY_SSH_KEY` and the host already pulls the artifact via its own `gh` login. Keep this transport intact (it is the "host pulls artifact" model); only change `upload-artifact@v7` → `@v4` and build musl.
- **Risks:** `boringtun`/`wreq` C dependencies — verify musl static build early; if `boringtun` cannot link statically on musl, this repo is the first proof-of-concept gate.

#### 3. `GitFerrum`
- Add `release.yml` + `Dockerfile.release`.
- **CI:** Postgres `postgres:18-alpine` (`POSTGRES_PASSWORD: password`, `POSTGRES_DB: laravel`, `DATABASE_URL: postgres://postgres:password@127.0.0.1:5432/laravel`). Replace pinned SHAs (`dtolnay/rust-toolchain@e3de...`, `Swatinem/rust-cache@d152...`) with `@stable` / `@v2`.
- **Binary:** implicit from package name `GitFerrum`; `--bin GitFerrum` valid. 71 migration files → `database/migrations` must ship in archive and image.
- **Deploy:** forced command `deploy <run-id> <sha>` with `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`, `vars.DEPLOY_URL` (`https://.../up` verification). Existing `deploy/deploy.sh` pulls the artifact itself; keep that script contract and change `upload-artifact@v7` → `@v4` plus musl target.

#### 4. `GMW`
- **Pre-migration fixes:** `Cargo.toml` version `2.0.0` vs `package.json` `1.32.2` must be reconciled before `PJ` validation passes. `ci.yml:40` `DATABASE_URL: postgres://postgres:***@127.0.0.1:5432/gmw_test` has a literal `***` password while the service sets `POSTGRES_PASSWORD: postgres` → change to `postgres`. `setup-node` node 22 → 24.
- **Add `Dockerfile.release`** (none exists today; root `.dockerignore` exists).
- **Release:** retire semantic-release `release.yml` + `.releaserc.json` artifact publishing, adopt tag-driven `release.yml` with `PJ` check (and `scripts/release-notes-writer.cjs` can be kept as a changelog helper).
- **Extra assets:** `resources/views`, `infra/systemd`, `database/migrations`, `database/sql`, `scripts/deploy-direct.sh`.
- **Deploy:** current `scripts/deploy-direct.sh` expects `/tmp/gmw-release.tar.gz` via `scp`; switch to host-pull artifact and pass the downloaded tarball path to the script (or update the script to accept `ARTIFACT_DIR`).
- **Risks (highest):** `serenity` feature `native_tls_backend` pulls OpenSSL (`openssl-sys`), which does not link statically against musl by default. Change to `rustls_backend` (as `MythEclipse-Bot-Collections` already does) or set `OPENSSL_STATIC=1` with a musl OpenSSL build before enabling musl builds.

#### 5. `hub`
- **CI:** no Postgres; `FAR` (`npm ci && npm run build` in rust job), `FT` (`npm test` via `node --test`), keep `cargo run --locked -- route:list`, `bash -n scripts/deploy-direct.sh`, `bash scripts/tests/prune-release-cap.sh`.
- **Release:** adopt tag-driven release; version is currently cut by semantic-release on push to main (`.releaserc.json` already runs `scripts/bump-version.mjs ${nextRelease.version}`), so a tag-creation version workflow or local bump script replaces the semantic-release job. `docker-images.json` matrix and `docker/*@v4/v7` retire.
- **Extra assets:** `deploy/hub.service`, `public/build/manifest.json`, `resources/views/app.html`, `public/favicon.ico`, `public/site.webmanifest` (current deploy asserts these).
- **Deploy:** already host-pull artifact; change `upload-artifact@v7` → `@v4`, `download-artifact@v8` → `@v4`, glibc → musl, and replace `Dockerfile` with `Dockerfile.release`. Verify `/healthz` at `PORT=4003` and `https://asepharyana.my.id/healthz`.

#### 6. `laravel-rust-app`
- **CI only** today; apply unified `ci.yml` with `PG` + `FE`, add `Cargo.lock` (`cargo generate-lockfile --locked` equivalent: `cargo generate-lockfile`) so `--locked` works in release/deploy.
- **Do not** add `release.yml`/`deploy.yml`/`Dockerfile.release` yet: remote is `https://github.com/laravel/rust.git` (upstream skeleton, branch `0.x`), no VPS and no GHCR package. If a fork is later published, use `<BIN> = laravel-rust-skeleton`, `<PORT> = 8000`, `<HEALTH_PATH> = /up`.

#### 7. `MythEclipse-Bot-Collections`
- Already tag-driven (pre-push `scripts/bump-version.mjs` + lefthook creates `vX.Y.Z` locally), so `validate` works without a version workflow. Keep `PJ` check (`Cargo.toml` 1.12.4 == `package.json` 1.12.4).
- **CI:** `PG` (`postgres:18-alpine`, `laravel`), `FE` + `FT` (`vitest run`).
- **Binary:** `booster-role` (explicit `[[bin]]`); package name `mytheclipse-bot-collections`.
- **Docker HEALTHCHECK caveat:** the container's default CMD is `discord:gateway` (a gateway bot with no inbound HTTP listener), so an HTTP `HEALTHCHECK` on 4025 fails in bot mode. Either set the image CMD to `serve` and run the bot as a separate command/service, or make `HEALTHCHECK` check process liveness (e.g. `ps` / pidfile) for the bot mode. This is an explicit deviation from §3.3 for this repo.
- **Extra assets:** `public/` (brand images, favicons, `site.webmanifest`), `resources/views`, `database/migrations`, `deploy/booster-role.service`, `deploy/dcbot-web.service` (current deploy ships all of `deploy/`).
- **Deploy:** change `scp` of `booster-role-release.tar.gz` to host-pull artifact; keep `environment: orangevps` and `scripts/deploy-direct.sh` plus `/api/health`, `/up`, and public-site assertions on `https://dcbot.asepharyana.my.id/`.
- **Retire:** `docker-images.json` matrix release, 3-stage `Dockerfile`, `release.yml` image-build jobs.

#### 8. `mytheclipse-crates`
- **Special-case repo:** workspace of 5 libraries (`mytheclipse`, `mytheclipse-cache`, `mytheclipse-event`, `mytheclipse-queue`, `mytheclipse-tracing`, all `5.1.0`), **no binary, no frontend, no Docker, no deploy**.
- Create a minimal `ci.yml`: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --workspace --locked` (no Postgres, no Node).
- Transform `release.yml` into the unified tag-driven template with **only** `validate` (checking every `crates/*/Cargo.toml` version equals the tag) + `publish-crates` (replacing `publish.yml`, which can be deleted, or retained as `workflow_call` with `checkout@v7` + `cargo publish -p ... --locked`).
- Fix `actions/checkout@v5` → `@v7`, `actions/setup-node@v5` → `@v7` (or drop Node entirely; semantic-release can be replaced by the local bump script). Keep `CARGO_REGISTRY_TOKEN` secret and the 15-second pacing between publishes.
- Keep `--allow-dirty --no-verify` only if crates.io index lag prevents `--locked` verification; prefer `cargo publish -p <crate> --locked` with retry.

#### 9. `pr-agent-server`
- **Highest-value template proof:** its `ci.yml` `build` job and `release.yml` `build` job already implement the target musl amd64+arm64 matrix and `Dockerfile.release` already uses `alpine:3.21` + `${TARGETARCH}` — use this repo as the reference implementation.
- **Reconcile versions:** `Cargo.toml` 1.17.3 vs `package.json` 1.31.1 before `PJ` validation.
- **CI:** keep job name `verify` (load-bearing for the worker's CI gate) and its full Postgres `postgres:16-alpine` + env block; keep `FAR`; add `frontend` job `npm run check`, `types:check`, `build`; remove the inline `deploy` job from `ci.yml` and move it to `deploy.yml` (using `- uses: actions/download-artifact@v4` and musl payload).
- **Deploy:** current deploy uses `scp` of `pr-agent-server-linux-amd64.tar.gz` + `/tmp/pkg-units.tar.gz` to `/opt/pr-agent-server`, `bws-exec` for `DATABASE_URL`/migrations, `NEED_MB=200` disk check, `:4023` + `/health` check and `vars.DEPLOY_URL`. Either keep `scp` as an explicitly documented deviation or switch to host-pull artifact and pass the artifact zip/tar to the same steps.
- **Release:** retire semantic-release on push to main; keep `alpine:3.21` + `apk add --no-cache ca-certificates git openssh-client curl` in `Dockerfile.release` (needed by the review agent), add non-root user + HEALTHCHECK (currently missing both).

#### 10. `Rusttel`
- Add `release.yml` + `Dockerfile.release`.
- **CI:** `PG` (`postgres:18-alpine`, `laravel`), `FE` + `FT` (`vitest run`).
- **Extra assets:** `config/`, `deploy/systemd`, `database/`, `resources/views`, `public`, `storage/app/telemetry`, `storage/cache/blocks`, `storage/logs` (created in image with non-root ownership).
- **Docker:** ports `8000`, `4317`, `4318`; `CMD ["rusttel", "serve"]`; health `/up` on 8000; keep `TELEMETRY_STORAGE=tiered`, `HOT_RETENTION=7d`, `UPLOAD_POLICY=on_close` env.
- **Deploy:** currently host-pull artifact + `deploy/deploy.sh` via `VPS_*`, `SSH_PRIVATE_KEY`, `vars.DEPLOY_URL` (`/up`). Change `upload-artifact@v7` → `@v4`, glibc → musl.

#### 11. `scraper`
- **Extra CI checks (keep):** `cargo fmt --all -- --check`, `cargo clippy --all-targets --all-features --locked -- -D warnings`, `cargo doc --all-features --no-deps --locked` with `RUSTDOCFLAGS: '-D warnings'`, and the non-zero test assertion (`grep -qE '^test result: ok\. [1-9][0-9]* passed'`).
- **Extra assets:** `scrape_media.py` must live **next to** the binary (`downloads/shared.rs` resolves it relative to the running executable) and `resources` (MiniJinja views); `public/build` from Vite.
- **Docker risk (largest):** current 192-line `Dockerfile` deliberately uses `ubuntu:26.04` glibc + `python3` + `tini` because `scrape_media.py` is the Playwright fallback for yt-dlp-blocked URLs and the binary linked `libssl.so.3`/`libzstd.so.1`/`libz.so.1`. Moving to static musl eliminates glibc linking, but **Python/Playwright cannot fit in a `<50MB` alpine image**. Decision required (§7.4): either (a) move the Python fallback to a sidecar/on-host helper and keep `<50MB` alpine, or (b) ship `apk add --no-cache python3 py3-playwright` in `scraper`'s `Dockerfile.release` and accept >50MB for this one repo. Option (a) is the plan default; flag the functional regression in the rollout gate.
- **Deploy:** keep the host-pull artifact + sha256 verification pattern; change `upload-artifact@v7` → `@v4` and glibc → musl. Verify `/health` on port 4091.

#### 12. `TeleUploader`
- **CI:** `PG` (`postgres:17-alpine`, `filedrop`/`filedrop`, `filedrop_test`), `FE` + `FT` + `BUN` (`oven-sh/setup-bun@v2`; `npm test` runs `bun test resources/js`), `PJ` (2.5.4 in both `Cargo.toml` and `package.json`). Keep the migration assertions (`cargo run --release --locked -- migrate --sql-dir database/sql`, `psql` checks for ≥11 tables, `buckets.organization_id NOT NULL`, `files.public_id varchar(512)`).
- **Extra assets:** `database/sql/` (NOT `database/migrations/`), `public/build`, `deploy.sh`, `scripts/verify-migrations.ts`.
- **Docker exit criteria:** current 108-line Debian fallback intentionally has **no HEALTHCHECK** because `PORT` is runtime-injected. The unified `Dockerfile.release` sets `ENV PORT=4000` + `HEALTHCHECK wget ... /health`, resolving that concern; set `APP_BASE_PATH=/app` and non-root `teleuploader` user, and run `teleuploader migrate --sql-dir /app/database/sql` before `serve`.
- **Deploy:** `deploy.sh --no-build` currently expects `/opt/teleuploader/dist/teleuploader` + dashboard bundle on the host; after switching to host-pull artifact, unpack into the staging dir and call `./deploy.sh --no-build` with the artifact root passed through. Keep the documented rollback boundary (no rollback after migrations).

---

## 5. Migration Steps Per Repo

### 5.1 Global prerequisites (once)

1. Confirm GHCR namespace: existing releases push to `ghcr.io/mytheclipse/<image>` while
   `github.repository_owner` is `MythEclipse` (lowercase renders identically). Use
   `<GHCR_OWNER> = mytheclipse` (or `${{ github.repository_owner }}` with `,,` lowercase) consistently.
2. Confirm repository secrets/vars:
   - Universal: `GITHUB_TOKEN` (automatic), `VPS_HOST`, `VPS_USER`, `SSH_PRIVATE_KEY`.
   - `9router`: `IMRNES_HOST`, `IMRNES_USER`, `IMRNES_SSH_KEY`, `NPM_TOKEN`.
   - `fastvpnrelay`: `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`.
   - `GitFerrum`: `DEPLOY_HOST`, `DEPLOY_USER`, `DEPLOY_SSH_KEY`, `vars.DEPLOY_URL`.
   - `mytheclipse-crates`: `CARGO_REGISTRY_TOKEN`.
   - `Rusttel`, `pr-agent-server`, `GitFerrum`: `vars.DEPLOY_URL`.
   - `MythEclipse-Bot-Collections`: `VPS_SSH_KEY` (alias for key), `environment: orangevps`.
3. Verify the pinned actions exist and are accessible on the GitHub Enterprise/organization instance
   (`checkout@v7`, `setup-node@v7`, `upload-artifact@v4`, `download-artifact@v4`,
   `setup-qemu-action@v3`, `setup-buildx-action@v3`, `login-action@v3`, `build-push-action@v6`).
4. Set branch protection so `ci.yml` is a required status check before `deploy.yml` can run.
5. Create a single scratch branch in each repo, apply templates, validate with `actionlint` /
   `yamllint`, then do a `workflow_dispatch` dry run before pushing a tag.

### 5.2 Ordered rollout (de-risk first)

| Wave | Repos | Why |
|---|---|---|
| 1 (reference) | `pr-agent-server`, `hub` | Already have musl dual-arch + alpine `Dockerfile.release` and host-pull deploy; validates template end-to-end |
| 2 (tag-driven already) | `MythEclipse-Bot-Collections`, `scraper`, `TeleUploader` | `validate` works immediately; proves musl on `serenity`, `boringtun`-free, `zstd`/`ring` crates |
| 3 (simple CI/deploy, no release) | `fastvpnrelay`, `GitFerrum`, `Rusttel`, `9router` | Adds `release.yml`/Docker; tests C-dep musl edge cases (`boringtun`, `aws-lc-rs`, `rusqlite`) |
| 4 (version-strategy changes) | `GMW`, `mytheclipse-crates` | Requires manifest reconciliation + semantic-release → tag workflow |
| 5 (CI-only) | `laravel-rust-app` | Add `ci.yml` + `Cargo.lock`; no deploy/Docker |

### 5.3 Per-repo checklist

For **each** of the 12 repos, in order:

1. **Reconcile manifests** so `<version>` agrees across `Cargo.toml`, `package.json` (where it has a version), `Cargo.lock` root package, and the latest `v*` tag. Explicitly fix `GMW` (2.0.0 vs 1.32.2) and `pr-agent-server` (1.17.3 vs 1.31.1). Fix `GMW/ci.yml:40` `***` DB password.
2. **Write `.github/workflows/ci.yml`** from §3.1 with the §4.1 block selections and §4.2 env/extra checks. Delete duplicated `rust`/`frontend` gate jobs from `deploy.yml` and from `pr-agent-server/ci.yml`'s `deploy` job.
3. **Write `Dockerfile.release`** from §3.3 (skip for `mytheclipse-crates`, `laravel-rust-app`) and update `.dockerignore`. Keep legacy `Dockerfile` as `Dockerfile.source` only where a local source build is still needed.
4. **Write `.github/workflows/release.yml`** from §3.2 with §4.1 substitutions. Delete legacy `image.yml` (`9router`), `publish.yml` (`mytheclipse-crates` if folded in), and `docker-images.json`-driven release jobs (`hub`, `MythEclipse-Bot-Collections`, `scraper`, `TeleUploader`, `pr-agent-server`).
   - For repos currently using semantic-release on push to main (`9router`, `GMW`, `hub`, `pr-agent-server`, `mytheclipse-crates`): add a `version.yml` that bumps manifests, commits with `[skip ci]`, and creates/pushes `vX.Y.Z` **with a PAT** (or switch to `scripts/bump-version.mjs` in lefthook as `scraper`/`TeleUploader`/`MythEclipse-Bot-Collections` already do) so `push: tags: ['v*']` actually fires. See §7.1.
5. **Write `.github/workflows/deploy.yml`** from §3.4 (skip `mytheclipse-crates`, `laravel-rust-app`) with `<DEFAULT_BRANCH>`, `<DEPLOY_ARCH>`, host script path, and secrets. For `9router`, add the second `imrnes` deploy job. For forced-command hosts (`fastvpnrelay`, `GitFerrum`), keep `ssh ... "deploy ${{ github.run_id }} ${{ github.sha }}"` and the `upload-artifact@v4` name expected by the host.
6. **Standardize action versions across ALL remaining workflows** (`codeql.yml`, `dependabot-auto-merge.yml`, `prod-logs.yml`) to the §2 baseline; remove pinned SHAs in `GitFerrum`.
7. **Commit to a test branch → PR**: verify `ci.yml` green, then `workflow_dispatch` `release.yml` with an existing tag to verify archives, GH Release assets, GHCR multi-arch manifest and image size, then `workflow_dispatch` `deploy.yml` (guarded by `github.ref`) to verify host pull and health.
8. **Merge**, push a `v*` tag, and verify the complete release + deploy chain once on the default branch.

---

## 6. Verification & Acceptance Criteria

Run these checks on **every** repo after migration:

| Check | Command / method | Pass criterion |
|---|---|---|
| YAML/action syntax | `actionlint .github/workflows/*.yml` (or `yamllint`) | 0 errors, all pinned action refs exist |
| Rust CI | `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test --locked --all-targets` | green on `ubuntu-24.04` |
| Frontend CI | `npm ci && npm run check && npm run types:check && npm run build` (plus `npm test` where present) | green on Node 24 |
| Tag validation | `gh workflow run release.yml -f tag=v<version>` with a deliberately mismatched `Cargo.toml` | `validate` fails with explicit mismatch error |
| musl amd64 | `cargo build --release --locked --target x86_64-unknown-linux-musl --bin <BIN>` | `file target/.../<BIN>` says `statically linked` |
| musl arm64 | `cargo build --release --locked --target aarch64-unknown-linux-musl --bin <BIN>` | `file target/.../<BIN>` says `statically linked` |
| Release assets | inspect GitHub Release for `v<version>` | `<REPO>-linux-amd64.tar.gz`, `<REPO>-linux-arm64.tar.gz`, both `.sha256`, contents include binary + `public/` + `database/migrations` + `CHANGELOG.md` + deploy files |
| Multi-arch image | `docker buildx imagetools inspect ghcr.io/mytheclipse/<IMAGE>:<version>` | both `linux/amd64` and `linux/arm64` present; digest matches `steps.push.outputs.digest` |
| Image size | `docker image inspect` of each arch layer / registry manifest | `<50MB` uncompressed total per arch |
| Image runtime | `docker run --rm -p <PORT>:<PORT> ghcr.io/mytheclipse/<IMAGE>:<version>` | non-root `uid != 0`, `HEALTHCHECK` healthy, `/<HEALTH_PATH>` returns 200 |
| Deploy | push to `<DEFAULT_BRANCH>` / `workflow_dispatch` | workflow artifact has matching sha256, host pull succeeds, systemd active, `<DEPLOY_URL><HEALTH_PATH>` returns 200 |
| crates.io (`mytheclipse-crates`) | `cargo publish --dry-run -p <crate>` for all 5 crates | green before real publish |

---

## 7. Risks, Constraints & Open Decisions

### 7.1 `GITHUB_TOKEN` cannot trigger downstream workflows
GitHub suppresses `push`/`release` events created with the default `GITHUB_TOKEN`. This is
documented in the current `GMW`, `hub`, `pr-agent-server` release workflows. Consequences:
- **Option A (recommended, matches `scraper`/`TeleUploader`/`MythEclipse-Bot-Collections`):**
  version bump + `git tag vX.Y.Z` happen locally in a `lefthook` `pre-push` hook via
  `scripts/bump-version.mjs`, pushed by a human → `push: tags: ['v*']` fires normally. No PAT needed.
- **Option B:** keep `semantic-release` in a separate `version.yml` on push to main, but push the
  tag using a fine-grained PAT secret (e.g. `RELEASE_TAG_PAT`), not `GITHUB_TOKEN`.
- `workflow_dispatch` in `release.yml` takes an explicit `tag` input so any existing release can be re-published without re-tagging.

### 7.2 `taiki-e/upload-rust-binary-action@v1` vs direct cargo build
The action is standardized for cross-compile builds (and remains the chosen tool for simple
binary-only releases), but the unified payload must contain `public/`, `database/migrations/`,
`resources/views/`, `CHANGELOG.md` and deploy files, and must share an identical layout between
`release.yml` (GitHub Release + Docker), `deploy.yml` (VPS) and `Dockerfile.release`. Direct
`cargo build --release --locked --target ${{ matrix.target }}` + explicit `strip` + `tar` on
native `ubuntu-24.04` / `ubuntu-24.04-arm` runners gives that determinism with one build per arch.

### 7.3 Static musl compatibility of C-linked dependencies
Verify in wave order; do not assume all crates link statically on musl:
- `GMW`: `serenity` `native_tls_backend` (OpenSSL) → switch to `rustls_backend`.
- `fastvpnrelay`: `boringtun` + `wreq` (BoringSSL/zstd/brotli) → highest compilation risk.
- `9router`: `rusqlite`, `aws-lc-rs`, `reqwest` → test `rusqlite` bundled SQLite on musl.
- `scraper`, `Rusttel`, `TeleUploader`: `zstd` / `ring` → pure Rust or musl-friendly.
- `apt-get install -y --no-install-recommends musl-tools cmake pkg-config` covers the common
  build tools; add `musl-gcc` wrappers or `PKG_CONFIG_SYSROOT_DIR` only if a specific crate requires it.

### 7.4 `scraper` Python/Playwright fallback vs `<50MB` alpine
`scraper/Dockerfile` intentionally includes `python3` + `scrape_media.py` + `tini` on
`ubuntu:26.04`. A static musl binary works on alpine, but bundling Python + Playwright exceeds
the `<50MB` target. **Decision needed before migrating `scraper`:**
- default: keep `scrape_media.py` next to the binary and move Python/Playwright execution to the
  host/sidecar (accepting the runtime dependency change), preserving `<50MB`;
- alternative: exempt `scraper` from the `<50MB` cap and add `apk add --no-cache python3 py3-pip`
  to its `Dockerfile.release`, documenting the size exception.

### 7.5 `MythEclipse-Bot-Collections` bot-mode HEALTHCHECK
Default CMD is `discord:gateway` (outbound-only gateway connection, no HTTP listener). An HTTP
HEALTHCHECK on 4025 is only valid when the image is started with `serve`. Decide whether to
(a) make `serve` the image default and run the bot via explicit override, or (b) use a process
liveness HEALTHCHECK for the bot mode.

### 7.6 Version drift and upstream remote
- `GMW` and `pr-agent-server` currently have disagreeing `Cargo.toml` / `package.json` versions;
  the unified `validate` job intentionally fails on this drift — fix before enabling release.
- `laravel-rust-app` points to `https://github.com/laravel/rust.git` on branch `0.x`; keep it to
  CI-only until a fork destination is chosen.
- **Upstream change after the audit:** `infra` PR #9 (2026-12-30) retired `MythEclipse/Rusttel`
  entirely (repo deleted; systemd units, Caddy route, secrets and docs removed). Skip `Rusttel`
  in the rollout; its section here remains as the historical audit record.

### 7.7 Action version availability check
The plan standardizes on `actions/checkout@v7`, `actions/setup-node@v7`,
`actions/upload-artifact@v4`, `actions/download-artifact@v4`, `docker/setup-qemu-action@v3`,
`docker/setup-buildx-action@v3`, `docker/login-action@v3`, `docker/build-push-action@v6` as
specified. Current files use `upload-artifact@v7`, `download-artifact@v8`, and
`docker/setup-buildx-action@v4` / `login-action@v4` / `build-push-action@v7` in several repos;
the migration explicitly downgrades/pins them to the standardized versions. Confirm those tags
resolve on the organization's GitHub instance in the global prerequisite step.

---

## 8. Audit Source Index

All files read from `/home/asephs/.hermes/cache/scratch/ci-audit/` (55 files, see `manifest.json`):
- `9router`: `release.yml`, `image.yml`, `Dockerfile`, `Dockerfile.release`, `.dockerignore`, `Cargo.toml`
- `fastvpnrelay`, `GitFerrum`, `GMW`, `hub`, `laravel-rust-app`, `MythEclipse-Bot-Collections`,
  `mytheclipse-crates`, `pr-agent-server`, `Rusttel`, `scraper`, `TeleUploader`: every copied
  `ci.yml`, `deploy.yml`, `release.yml`, `publish.yml`, `Dockerfile*`, `.dockerignore`, `Cargo.toml`.
- Live repository metadata checked: `package.json`, `.cargo/config.toml`, `build.rs`, `.releaserc.json`,
  `.github/docker-images.json`, `lefthook.yml`, `deploy/`, `scripts/`, systemd units,
  `docker-compose.yml`, `.git/config`, `.git/HEAD`.
