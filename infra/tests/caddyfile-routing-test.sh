#!/usr/bin/env bash
# Offline regression tests for the production Caddyfile's routing.
#
# No network, no SSH, no credentials: this reads the Caddyfile as text and
# asserts the routes that have each broken a deployment. It runs in CI BEFORE
# anything is copied to a host.
#
#   bash infra/tests/caddyfile-routing-test.sh
#
# Exit 0 = all cases pass.
set -uo pipefail

CADDYFILE="${CADDYFILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/caddy/Caddyfile.prod}"
[[ -f "$CADDYFILE" ]] || { echo "cannot find Caddyfile at $CADDYFILE" >&2; exit 2; }

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

# Extract one site block, from its opening line to the first line that is just
# "}" — which is how this file closes every block. A site address may list
# several hosts on one line (`imphnen…, gmw… {`), so the opening line is split
# on commas and each name compared exactly.
block() {
	awk -v host="$1" '
		!inside {
			line = $0
			if (sub(/[[:space:]]*\{[[:space:]]*$/, "", line)) {
				n = split(line, parts, ",")
				for (i = 1; i <= n; i++) {
					gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[i])
					if (parts[i] == host) { inside = 1; break }
				}
			}
		}
		inside { print }
		inside && $0 == "}" { exit }
	' "$CADDYFILE"
}

# --- retired stacks must not have site blocks anymore ------------------------
# These hosts served services that are no longer running on orangevps (all
# answered 502, and the wiki probe is what failed the deploy workflow).
for host in \
	'dashboard.asepharyana.my.id' \
	'wiki.asepharyana.my.id' \
	'mcpedia.asepharyana.my.id' \
	'mcp.asepharyana.my.id' \
	'hamc.asepharyana.my.id' \
	'dev.asepharyana.my.id'; do
	if [[ -n "$(block "$host")" ]]; then
		no "$host still has a site block — its upstream was retired"
	else
		ok "$host is not routed"
	fi
done

# --- current sites that must be present --------------------------------------
for host in \
	'hub.asepharyana.my.id' \
	'gmw.asepharyana.my.id' \
	'scraper.asepharyana.my.id' \
	'otel.asepharyana.my.id' \
	'upload.asepharyana.my.id' \
	'dcbot.asepharyana.my.id' \
	'hindsight.asepharyana.my.id'; do
	if [[ -n "$(block "$host")" ]]; then
		ok "found the $host block"
	else
		no "could not extract the $host block"
	fi
done

# --- Rusttel / otel goes to :8000 --------------------------------------------
if block 'otel.asepharyana.my.id' | grep -qE '^[[:space:]]*import[[:space:]]+proxy[[:space:]]+8000'; then
	ok "otel routes to Rusttel on :8000"
else
	no "otel no longer routes to :8000"
fi

# --- gmw/imphnen: the Rust app owns every surface, including the SPA ---------
# The rewrite retired the Node serve.mjs on :4017. Any dial to it in this block
# is a route to a port with no listener, which returns 502 while /api/* keeps
# working — so the deploy's health probe looked fine and the site was down.
GMWHOST='imphnen.asepharyana.my.id'
if [[ -n "$(block "$GMWHOST")" ]]; then
	ok "found the gmw/imphnen block"
else
	no "could not extract the gmw/imphnen block — the cases below would pass for the wrong reason"
fi

gmw_block="$(block "$GMWHOST")"
if printf '%s' "$gmw_block" | grep -q '127\.0\.0\.1:4017'; then
	no "the gmw block still dials :4017 — the Rust rewrite retired that listener"
else
	ok "the gmw block dials no retired port"
fi

# The SPA fall-through must reach the app itself.
if printf '%s' "$gmw_block" | awk '/^[[:space:]]*handle \{/{h=1} h&&/reverse_proxy[[:space:]]+127\.0\.0\.1:4001/{f=1} END{exit !f}'; then
	ok "the gmw SPA fall-through reaches :4001"
else
	no "the gmw SPA fall-through does not reach :4001 — every page 502s"
fi

# Assets must be matched where the app serves them, and go to the app.
if printf '%s' "$gmw_block" | grep -qE '@assets path .*/build/assets/\*'; then
	ok "the gmw asset matcher covers /build/assets/*"
else
	no "the gmw asset matcher misses /build/assets/* — the shell loads with no JS"
fi

# And the asset handler must not be a second dead upstream.
if printf '%s' "$gmw_block" | awk '/handle @assets/{h=1} h&&/reverse_proxy/{print; exit}' | grep -q '127\.0\.0\.1:4001'; then
	ok "the gmw asset handler proxies :4001"
else
	no "the gmw asset handler does not proxy :4001"
fi

# --- gmw/imphnen: the Reverb websocket must reach :8080 ---------------------
# Laravel Echo's Pusher client opens /app/{key} on this host. Without a handle
# for /app/* the SPA catch-all answered 404 and every realtime refresh died —
# the dashboard looked static until a manual reload.
if printf '%s' "$gmw_block" | grep -qE '@reverb path /app'; then
	ok "the gmw block matches /app for the Reverb socket"
else
	no "the gmw block has no /app matcher — Echo cannot connect, pages look static"
fi

if printf '%s' "$gmw_block" | awk '/handle @reverb/{h=1} h&&/reverse_proxy/{print; exit}' | grep -q '127\.0\.0\.1:8080'; then
	ok "the gmw Reverb handler proxies :8080"
else
	no "the gmw Reverb handler does not proxy :8080 — realtime refreshes never fire"
fi

# --- dcbot: the Rust app owns every surface, pages included ------------------
# The rewrite replaced the static Vite SPA + Hono API split. The app serves the
# pages, assets and /api/* on :4025; a block that still serves static pages from
# apps/web/dist after the swap answers 404 for every page while /api/* stays 200.
dcbot_block="$(block 'dcbot.asepharyana.my.id')"
if printf '%s' "$dcbot_block" | grep -qE '@assets path .*/build/assets/\*'; then
	ok "the dcbot asset matcher covers /build/assets/*"
else
	no "the dcbot asset matcher misses /build/assets/* — the shell loads with no JS"
fi

if printf '%s' "$dcbot_block" | awk '/handle @assets/{h=1} h&&/reverse_proxy/{print; exit}' | grep -q '127\.0\.0\.1:4025'; then
	ok "the dcbot asset handler proxies :4025"
else
	no "the dcbot asset handler does not proxy :4025"
fi

if printf '%s' "$dcbot_block" | awk '/^[[:space:]]*handle \{/{h=1} h&&/reverse_proxy[[:space:]]+127\.0\.0\.1:4025/{f=1} END{exit !f}'; then
	ok "the dcbot page fall-through reaches :4025"
else
	no "the dcbot page fall-through does not reach :4025 — every page 404s or 502s"
fi

# --- hindsight: gate routes stay exempt, API stays on /v1 --------------------
hindsight_block="$(block 'hindsight.asepharyana.my.id')"
if printf '%s' "$hindsight_block" | grep -qE 'forward_auth @protected 127\.0\.0\.1:8891'; then
	ok "hindsight gates protected paths via forward_auth"
else
	no "hindsight lost its forward_auth gate"
fi
if printf '%s' "$hindsight_block" | grep -qE '@gate_paths path /login /logout'; then
	ok "hindsight exempts /login and /logout from the gate"
else
	no "hindsight no longer exempts /login and /logout — redirect loop"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
