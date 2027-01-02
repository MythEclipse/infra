#!/usr/bin/env bash
# gmw-watchdog — health-check GMW and alert a Discord ops webhook when it breaks.
#
# ## The Rust deployment is TWO units, not one
#
# GMW was rewritten from the Node/TypeScript monorepo to a single Rust binary
# (`/opt/gmw/current/gmw`). The old layout ran gmw-backend, gmw-frontend,
# gmw-proxy and two discord-gateway units; `scripts/deploy-direct.sh` now
# retires all of those and installs exactly two:
#
#   gmw.service         the app — HTTP on 127.0.0.1:4001 and the Discord gateway
#   gmw-reverb.service  `gmw reverb:start` — WebSocket on 127.0.0.1:8080
#
# Both are checked here. A watchdog still pointed at `gmw-backend` reports a
# unit that no longer exists as DOWN on every run and never looks at the one
# that does exist, which is how a total capture outage went unreported.
#
# WHAT THIS CATCHES (and why a plain `is-active` check does not):
#   1. either unit down / crash-looping
#   2. Discord gateway down, wedged, refused at login, or exited
#   3. backend HTTP not answering on :4001
#   4. the WebSocket server not answering on :8080
#   5. moderation queue not draining (rows piling up past their wait budget)
#
# ## The gateway report is authenticated, and that matters
#
# `/api/discord/status` answers in two shapes. Without `x-mutation-token` it
# returns a liveness-only view — `connected`, `everReady`, `state`, `uptimeMs` —
# because the path is reachable by anyone who can reach the dashboard and the
# full report names the monitored guilds and carries gateway error strings.
#
# The useful signals live in the authenticated view: `loginError`,
# `lastError`, `lastPacketAgoMs` (wedged socket) and `monitoredGuilds`.
# Reading the public view silently degrades every one of those checks to a
# no-op while still parsing cleanly, so this script sends the token and treats
# a report WITHOUT `monitoredGuilds` as "not the authenticated view" — i.e. as
# unobservable, not as healthy.
#
# The token is not a Discord credential. `bws-exec gmw …` exports the app's
# whole environment into this process (it strips only the `gmw_` prefix), so
# `MUTATION_TOKEN` is already here; no secret is fetched and no request leaves
# the host.
#
# ## Why there is no `GET /users/@me` token probe
#
# This script used to verify the Discord credential from the OUTSIDE: every five
# minutes it sent an authenticated REST call to discord.com with the account's
# user token, and treated anything but HTTP 200 as "token revoked".
#
# That was wrong twice over. First, it is the signature of a selfbot: a
# datacenter IP issuing a bare user-token REST call on a fixed timer, holding no
# gateway session, is exactly what Discord's anti-abuse heuristics look for — the
# watchdog risked getting banned the very account it was guarding. Second, it
# could not tell the two failures apart: HTTP 000 is a TRANSPORT failure, so it
# said nothing about the token, yet was reported as "Token revoked or invalid",
# sending an operator to rotate a good credential over a network blip.
#
# So the observation moved to where the credential lives. The process already
# holds an authenticated gateway connection and publishes what that connection
# is doing; this script reads it. No outbound request, no credential used, and a
# strictly better signal: a probe tested whether a token *would* authenticate,
# this reports whether the session *is* alive — including a socket that stays
# open while Discord has stopped talking to it.
#
# ## Reading a report is not the same as probing
#
# "I could not read the report" is UNKNOWN, not a fault. A refused connection, a
# timeout, a non-200, a body that is not JSON — all mean this script is blind,
# and a blind run claims nothing. Only a well-formed report describing a broken
# gateway produces a RED. The same rule applies to the Bitwarden fetch below.
#
# ONE BWS CALL. The webhook URL is the only secret bws-exec cannot export (it is
# not `gmw_`-prefixed), so it is the one value fetched here. Resolving each value
# with its own `bws secret list` (six per run) tripped Bitwarden's
# 500-requests/minute limiter, and the resulting 429 was swallowed by
# `2>/dev/null` — so a rate limit was reported to Discord as "the token could
# not be read from BWS", a false outage. A retry loop is deliberately absent:
# `bws` has no retry flag and a retry without a wait is pointless, so a transient
# 429 costs one 5-minute cycle.
#
# ## DEDUP keys on a stable code, not on the message text
#
# One alert per distinct failure, one all-clear on recovery. The identity of a
# failure is its CODE (`gateway:never-connected`), never the human sentence —
# the sentence carries numbers like "after 74 min up" that change on every run,
# so hashing it re-posted the same alert every five minutes for over an hour.
set -uo pipefail

STATE_DIR="${STATE_DIR:-/var/lib/gmw-watchdog}"
STATE="$STATE_DIR/state"
# Overridable so an operator can dry-run the script against a scratch log and
# state file without touching (or corrupting) the live alerting state.
LOG="${LOG:-/var/log/gmw-watchdog.log}"
UNIT="${UNIT:-gmw}"
REVERB_UNIT="${REVERB_UNIT:-gmw-reverb}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:4001/api/health}"
# The backend's own account of its Discord session. Loopback only, always 200.
STATUS_URL="${STATUS_URL:-http://127.0.0.1:4001/api/discord/status}"
# The WebSocket server. It answers 404 to a plain GET on `/`, which is a
# perfectly good answer: any HTTP response proves something is listening, and
# 000 proves nothing is.
REVERB_URL="${REVERB_URL:-http://127.0.0.1:8080/}"
BWS_PROJECT="${BWS_PROJECT:-27210268-6134-47b3-9a68-b4980079d1ec}"
BWS="${BWS:-/usr/local/bin/bws}"

# Rows that have been waiting longer than this are a stuck pipeline, not a quiet
# guild. A backlog is the honest liveness signal: a dead worker accumulates rows
# while staying `active` and answering HTTP 200, whereas journal volume is
# dominated by how chatty the Discord server happens to be.
BACKLOG_MINUTES=15

# A restart legitimately spends a minute migrating, binding HTTP and logging in,
# so "not connected yet" is not a fault until this window has passed.
GATEWAY_BOOT_GRACE_SEC="${GATEWAY_BOOT_GRACE_SEC:-180}"
# A reconnect is normal; a session that has been down this long is not.
GATEWAY_DOWN_SEC="${GATEWAY_DOWN_SEC:-300}"
# Discord heartbeats every ~41s and the library re-emits every frame, so a READY
# client that has heard nothing for this long is wedged, not merely quiet.
GATEWAY_SILENT_SEC="${GATEWAY_SILENT_SEC:-600}"
# The guild cache fills in after the READY payload. Only complain about a missing
# guild once the session has had time to settle.
GATEWAY_GUILD_SETTLE_SEC="${GATEWAY_GUILD_SETTLE_SEC:-120}"
# How often a fault that is STILL open may say so again. A failure posts once
# when it appears; this is the only repeat, and it is labelled a reminder. Six
# hours against a 5-minute timer means a day-long outage produces ~4 messages,
# not ~288. 0 disables the reminder entirely (post once, never again).
REMINDER_SEC="${REMINDER_SEC:-21600}"
# Deploy lock written by GMW's deploy-direct.sh while restarting units.
DEPLOY_LOCK="${DEPLOY_LOCK:-/run/gmw-deploy.lock}"
DEPLOY_LOCK_MAX_AGE_SEC="${DEPLOY_LOCK_MAX_AGE_SEC:-600}"
# Short re-check window for transient restart states (deactivating/activating/
# inactive/HTTP 000) so a 4-second deploy restart never triggers a false RED.
RESTART_GRACE_SEC="${RESTART_GRACE_SEC:-30}"
RESTART_POLL_SEC="${RESTART_POLL_SEC:-2}"

WEBHOOK_KEY=pr_agent_discord_webhook_url

log() { printf '%s %s\n' "$(date -Is)" "$*" >>"$LOG"; }

# Milliseconds since epoch, to compare against the report's epoch-ms stamps.
now_ms() { date +%s%3N; }

check_deploy_lock() {
  [[ -f "$DEPLOY_LOCK" ]] || return 0
  local mtime age
  mtime="$(stat -c %Y "$DEPLOY_LOCK" 2>/dev/null || true)"
  if [[ "$mtime" =~ ^[0-9]+$ ]]; then
    age=$(( $(date +%s) - mtime ))
    if (( age < DEPLOY_LOCK_MAX_AGE_SEC )); then
      log "SKIP: deploy in progress (${DEPLOY_LOCK}, ${age}s old) — claiming nothing"
      exit 0
    fi
    log "WARN: ignoring stale deploy lock (${DEPLOY_LOCK}, ${age}s old)"
  fi
}

check_deploy_lock

# --- secrets: ONE fetch, for the only value bws-exec cannot provide --------
export BWS_ACCESS_TOKEN="${BWS_ACCESS_TOKEN:-$(tr -d '\r\n' </etc/bws-token 2>/dev/null || true)}"

secrets_json=""
load_secrets() {
  [[ -n "$secrets_json" ]] && return 0
  secrets_json="$("$BWS" secret list "$BWS_PROJECT" --output=json 2>/dev/null || true)"
  [[ -n "$secrets_json" ]] || return 1
  printf '%s' "$secrets_json" | jq -e 'type == "array"' >/dev/null 2>&1
}

secret_value() { # secret_value <key>
  load_secrets || return 1
  printf '%s' "$secrets_json" | jq -r --arg k "$1" 'first(.[] | select(.key == $k) | .value) // ""'
}

resolve_webhook() {
  local hook
  hook="$(secret_value "$WEBHOOK_KEY")" || return 1
  [[ -n "$hook" ]] || return 1
  printf '%s' "$hook"
}

# The webhook is the one secret bws-exec cannot export (it is not gmw_-prefixed),
# so it is genuinely needed. Without it there is no way to report anything, and
# an unreportable run must stay silent rather than guess.
if ! HOOK="$(resolve_webhook)"; then
  log "SKIP: Bitwarden unreachable or ${WEBHOOK_KEY} missing — cannot alert, claiming nothing"
  exit 1
fi

# Human-readable duration: "42s", "4m 12s", "3h 07m", "2d 4h".
human_duration() {
  local s="${1:-0}"
  if [[ "$s" -lt 60 ]]; then printf '%ds' "$s"
  elif [[ "$s" -lt 3600 ]]; then printf '%dm %02ds' $((s / 60)) $((s % 60))
  elif [[ "$s" -lt 86400 ]]; then printf '%dh %02dm' $((s / 3600)) $((s % 3600 / 60))
  else printf '%dd %dh' $((s / 86400)) $((s % 86400 / 3600))
  fi
}

send_content() { # send_content <content> -> 0 only if Discord accepted it
  local payload code
  payload=$(jq -n --arg c "$1" '{content:$c, username:"GMW Watchdog"}')
  # `-w` so the status is read rather than inferred, and the exit code is
  # PROPAGATED: the caller must be able to tell a delivered alert from a lost
  # one. Discord answers 204 on success and 400 when content exceeds 2000
  # characters; a webhook that was deleted answers 404.
  code="$(curl -s -o /dev/null -m 20 -w '%{http_code}' \
    -H 'Content-Type: application/json' -d "$payload" "$HOOK" 2>/dev/null)" || {
    log "notify failed: transport error posting to the webhook"
    return 1
  }
  if [[ "$code" != "200" && "$code" != "204" ]]; then
    log "notify failed: webhook answered HTTP ${code:-000}"
    return 1
  fi
  return 0
}

# One readable message: a bold headline, a bulleted list, one footer.
#
# The previous version wrapped EVERY problem in its own triple-backtick block,
# which on a phone rendered as a column of grey slabs separated by blank lines —
# the operator had to reassemble the alert by eye. A bullet list reads as what it
# is: a short list of faults.
#
# Discord rejects content over 2000 characters with a 400 and the alert is simply
# lost, so the list is chunked on problem boundaries rather than truncated. An
# error message can be long; a silently dropped alert is worse than two messages.
notify() { # notify <emoji> <title> <problem...> -> 0 only if every chunk landed
  local emoji="$1" title="$2"
  shift 2
  local header="**${emoji} ${title}**"
  local footer
  footer="$(hostname) · $(date '+%Y-%m-%d %H:%M %Z')"
  local chunk="$header" line ok=0
  for line in "$@"; do
    # A problem is one line by contract; flatten anyway so a multi-line error
    # from Discord cannot break the bullet layout.
    line="${line//$'\n'/ }"
    if ((${#chunk} + ${#line} + 8 > 1800)); then
      send_content "$chunk" || ok=1
      chunk="$header (continued)"
    fi
    chunk="${chunk}"$'\n'"• ${line}"
  done
  send_content "${chunk}"$'\n\n'"${footer}" || ok=1
  return "$ok"
}

# Recovery is prose, not a list. A single bulleted sentence ("• Degraded for
# 4m 12s") reads like a fault that is still present; the all-clear should read
# as a sentence.
notify_plain() { # notify_plain <emoji> <title> <line...>
  local emoji="$1" title="$2"
  shift 2
  local body="**${emoji} ${title}**" line
  for line in "$@"; do body="${body}"$'\n'"${line}"; done
  send_content "${body}"$'\n\n'"$(hostname) · $(date '+%Y-%m-%d %H:%M %Z')"
}

# --- checks ---------------------------------------------------------------
# Two parallel arrays: the human text that gets posted, and a stable code that
# identifies the fault. Only the codes are hashed for dedup (see the header).
problems=()
codes=()
# Unit name -> last observed `is-active` value, filled by check_units and read by
# check_reverb so a run asks systemd about each unit exactly once.
declare -A UNIT_STATE=()
add_problem() { # add_problem <stable-code> <human text>
  codes+=("$1")
  problems+=("$2")
}

check_units() {
  local u active restarts boots
  for u in "$UNIT" "$REVERB_UNIT"; do
    active="$(systemctl is-active "$u" 2>/dev/null)"
    # Memoised for check_reverb, so each unit costs one `is-active` per run and
    # the two checks can never disagree about whether it is up.
    UNIT_STATE["$u"]="$active"
    if [[ "$active" != "active" ]]; then
      # A missing unit and a stopped unit are different facts, and both are
      # reported as themselves rather than folded into "down".
      add_problem "unit:${u}:${active:-unknown}" \
        "unit ${u} is '${active:-unknown}', expected 'active'"
      continue
    fi

    restarts="$(systemctl show "$u" -p NRestarts --value 2>/dev/null || echo 0)"
    # systemd's own "Started" line is the boot marker. The old check also matched
    # "GMW ready", a log line the Node backend used to print; the Rust binary
    # prints "Server running at …" instead, so that alternative was dead.
    boots="$(journalctl -u "$u" --since '-10 min' --no-pager 2>/dev/null |
      grep -c 'Started' || true)"
    # A healthy long-lived service restarts rarely; more than 3 in 10 minutes is
    # a crash loop rather than a deploy.
    if [[ "${restarts:-0}" -gt 3 && "${boots:-0}" -gt 3 ]]; then
      add_problem "crashloop:${u}" \
        "crash loop: ${u} NRestarts=${restarts} with ${boots} boots in the last 10 min"
    fi
  done
}

check_http() {
  local code
  # When the main unit is down/restarting, check_units already reports it;
  # probing :4001 only adds duplicate noise for the same cause.
  [[ "${UNIT_STATE[$UNIT]-}" == "active" ]] || return 0
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$HEALTH_URL" 2>/dev/null)"
  [[ "$code" == "200" ]] ||
    add_problem "http:health" \
      "backend health ${HEALTH_URL} -> HTTP ${code:-000}, expected 200"
}

# The WebSocket server the dashboard subscribes to. Only probed while its unit
# is active: when the unit is down, check_units already says so, and two
# problems for one cause is the noise this script exists to remove.
check_reverb() {
  local code
  [[ "${UNIT_STATE[$REVERB_UNIT]-}" == "active" ]] || return 0
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$REVERB_URL" 2>/dev/null)"
  # Any HTTP status — 404 included — proves a listener answered. Only a
  # transport failure (000) means nothing is serving.
  [[ -n "$code" && "$code" != "000" ]] ||
    add_problem "reverb:unreachable" \
      "reverb (WebSocket server) is not answering on ${REVERB_URL} — live dashboard updates are stopped. Fix: systemctl restart ${REVERB_UNIT}"
}

# The gateway's own account of itself, read from loopback.
#
# Every branch below is a distinct, diagnosable fault with a distinct fix, which
# is the point of reading a structured report instead of a status code: a
# revoked token, a refused intent and a wedged socket all look like HTTP 200
# from outside, and an operator should not have to guess which one they have.
check_gateway() {
  local raw code body

  # No token means the endpoint answers with the liveness-only view, in which
  # every diagnostic field below is absent. Saying so beats parsing nulls and
  # concluding the gateway is fine.
  if [[ -z "${MUTATION_TOKEN:-}" ]]; then
    log "SKIP: MUTATION_TOKEN is not in this environment, so ${STATUS_URL} would return the liveness-only view; gateway unobservable, claiming nothing"
    return
  fi

  raw="$(curl -s -m 10 -H "x-mutation-token: ${MUTATION_TOKEN}" -w '\n%{http_code}' "$STATUS_URL" 2>/dev/null)"
  code="${raw##*$'\n'}"
  body="${raw%$'\n'*}"

  # Blind, not broken. See the header: an unreadable report is UNKNOWN.
  if [[ "$code" != "200" ]]; then
    log "SKIP: ${STATUS_URL} -> HTTP ${code:-000}; gateway unobservable, claiming nothing"
    return
  fi
  # `monitoredGuilds` is present only in the authenticated snapshot, so it is the
  # marker for "this is the full report". A liveness-only body has every other
  # field this function reads missing, and would otherwise parse as healthy.
  if ! printf '%s' "$body" | jq -e 'type == "object" and has("monitoredGuilds")' >/dev/null 2>&1; then
    log "SKIP: ${STATUS_URL} returned the liveness-only view (token rejected?); gateway unobservable, claiming nothing"
    return
  fi

  # One jq pass, ONE VALUE PER LINE.
  #
  # Not `IFS=$'\t' read`: a tab is IFS *whitespace*, so consecutive tabs collapse
  # and an empty field silently shifts every column after it. `loginError: ""`
  # and `lastDisconnect: null` are both normal and both empty, so that read
  # misparsed healthy reports — it reported `state=""` and the gateway check
  # bailed out as unobservable, which reads exactly like a working SKIP.
  #
  # `mapfile` keeps empty elements, and the free-text fields have their tabs and
  # newlines flattened first so one value can never span two lines.
  local -a f
  mapfile -t f < <(printf '%s' "$body" | jq -r '[
      (.connected // false),
      (.everReady // false),
      (.invalidated // false),
      ((.loginError // "") | tostring | gsub("[\\t\\n\\r]"; " ")),
      (.uptimeMs // 0),
      (.downSince // 0),
      (.lastPacketAgoMs // -1),
      (.readySince // 0),
      (.lastDisconnect.code // 0),
      ((.lastDisconnect.reason // "") | tostring | gsub("[\\t\\n\\r]"; " ")),
      (.state // "unknown"),
      ([.monitoredGuilds[]? | select(.present == false) | .id] | join(",")),
      ((.lastError // "") | tostring | gsub("[\\t\\n\\r]"; " "))
    ] | .[]' 2>/dev/null)

  if [[ "${#f[@]}" -lt 13 ]]; then
    log "SKIP: could not parse ${STATUS_URL}; gateway unobservable, claiming nothing"
    return
  fi

  local connected="${f[0]}" ever_ready="${f[1]}" invalidated="${f[2]}"
  local login_error="${f[3]}" uptime_ms="${f[4]}" down_since="${f[5]}"
  local packet_age_ms="${f[6]}" ready_since="${f[7]}" disconnect_code="${f[8]}"
  local disconnect_reason="${f[9]}" state="${f[10]}" missing_guilds="${f[11]}"
  local last_error="${f[12]}"

  # 1. The credential was rejected at startup. `loginError` is cleared on the
  #    first successful ready, so a non-empty value is conclusive: the process is
  #    up, the dashboard is up, and capture has never once started.
  if [[ -n "$login_error" ]]; then
    add_problem "gateway:login-failed" \
      "Discord login FAILED — the stored token was rejected at startup and the gateway never connected (${login_error}). Fix: bws secret edit gmw_discord_token, then systemctl restart ${UNIT}"
    return
  fi

  # 2. The library gave up re-identifying and destroyed its shards. Capture is
  #    dead and only a restart recovers it.
  if [[ "$invalidated" == "true" ]]; then
    add_problem "gateway:invalidated" \
      "Discord session INVALIDATED — the gateway could not re-identify and stopped, so nothing is captured. Fix: systemctl restart ${UNIT}"
    return
  fi

  # 3. The client task died. In the Rust build `client.start()` returns Err and
  #    the process stays up with HTTP serving, so this is the shape a refused
  #    intent takes: Discord closes the shard with 4014 "Disallowed intent(s)."
  #    and serenity surfaces it here, not as a disconnect code and not as a
  #    login error. `state` stays "unknown", which is why the generic branch
  #    below used to report "never connected, no login error recorded" for hours
  #    while the real reason sat unread in this field.
  #
  #    The field already reads "Discord client exited with error: …", so the
  #    sentence is built from the error alone rather than prefixing it again.
  if [[ -n "$last_error" ]]; then
    local detail="$last_error" hint=""
    detail="${detail#Discord client exited with error: }"
    case "${last_error,,}" in
      *intent*)
        hint=" Discord refused the requested gateway intents: enable the privileged intent (GUILD_MEMBERS) for this application in the Discord developer portal, or stop requesting it in src/discord/mod.rs."
        ;;
    esac
    add_problem "gateway:client-exited" \
      "Discord client EXITED — ${detail}.${hint} Fix: resolve the error, then systemctl restart ${UNIT}"
    return
  fi

  # 4. A close code that names the fault. 4004 is authentication failed; 4013 and
  #    4014 are Discord refusing this client outright. None of these is a network
  #    problem, and each is fatal to capture until something changes.
  case "$disconnect_code" in
    4004 | 4013 | 4014)
      add_problem "gateway:closed:${disconnect_code}" \
        "Discord closed the gateway with ${disconnect_code} (${disconnect_reason:-no reason given}) — the token is rejected or the account is restricted. Fix: bws secret edit gmw_discord_token, then systemctl restart ${UNIT}"
      return
      ;;
  esac

  if [[ "$connected" != "true" ]]; then
    if [[ "$ever_ready" != "true" ]]; then
      # Never connected. Booting is not a fault; booting forever is.
      if [[ "$uptime_ms" -lt $((GATEWAY_BOOT_GRACE_SEC * 1000)) ]]; then
        log "gateway still starting (up ${uptime_ms}ms, state=${state})"
      else
        add_problem "gateway:never-connected" \
          "Discord gateway NEVER connected — still '${state}' after $((uptime_ms / 60000)) min up, with no login error recorded. Check: journalctl -u ${UNIT} | grep -iE 'login|intent|gateway'"
      fi
    else
      # Was connected, is not now. A short reconnect is normal.
      local down_ms=0
      [[ "$down_since" -gt 0 ]] && down_ms=$(( $(now_ms) - down_since ))
      if [[ "$down_ms" -gt $((GATEWAY_DOWN_SEC * 1000)) ]]; then
        add_problem "gateway:down" \
          "Discord gateway disconnected for $((down_ms / 60000)) min (state='${state}') — capture is stopped. Check: journalctl -u ${UNIT} | grep -iE 'gateway|disconnect'"
      else
        log "gateway reconnecting (${down_ms}ms down, state=${state})"
      fi
    fi
    return
  fi

  # 5. READY but silent. The socket is open and the library says connected, yet
  #    Discord has sent nothing — not even the ~41s heartbeat — for ten minutes.
  #    This is a wedged connection, and it is invisible to every other check here.
  if [[ "$packet_age_ms" -ge 0 && "$packet_age_ms" -gt $((GATEWAY_SILENT_SEC * 1000)) ]]; then
    add_problem "gateway:wedged" \
      "Discord gateway is READY but has received nothing for $((packet_age_ms / 60000)) min — the socket is open and dead, so capture has stopped. Fix: systemctl restart ${UNIT}"
  fi

  # 6. Logged in, but not in the guild it is supposed to moderate. Everything
  #    looks healthy and nothing is captured. Only checked once the session has
  #    settled, because the guild cache fills in after READY.
  if [[ -n "$missing_guilds" && "$ready_since" -gt 0 ]]; then
    local settled_ms=$(( $(now_ms) - ready_since ))
    if [[ "$settled_ms" -gt $((GATEWAY_GUILD_SETTLE_SEC * 1000)) ]]; then
      add_problem "gateway:guild-missing:${missing_guilds}" \
        "account is not a member of monitored guild(s) ${missing_guilds} — nothing from them is captured"
    fi
  fi
}

# Queue depth, not journal volume. `message captured` lines only appear when the
# server is chatty, so a grep-based check fired on every genuinely quiet stretch
# and then "recovered" on its own the moment someone typed — six consecutive
# false REDs in one overnight window.
#
# The predicate mirrors `claim_messages()` EXACTLY, and that is the fix for the
# other false alarm this check produced. It was missing `deleted_at IS NULL`, so
# every message the account had deleted in Discord — which the worker correctly
# never claims, because `claim_messages` filters them out — stayed counted as
# backlog forever. Production sat at "33 message(s) queued for more than 15 min"
# for hours with ZERO claimable rows.
#
# `ready_for_work_at` is the second half of the same mistake: a row in backoff is
# legitimately not claimable yet, and counting it turns normal retry behaviour
# into an outage.
#
# The Rust worker still claims through the same SQL function, so this predicate
# is unchanged by the rewrite; re-read it from the database rather than from the
# migration file if it ever looks wrong:
#   psql "$DATABASE_URL" -tAc "select pg_get_functiondef('claim_messages(text,integer,integer,text[])'::regprocedure)"
check_backlog() {
  local age_ms backlog
  [[ -n "${DATABASE_URL:-}" ]] || return
  command -v psql >/dev/null 2>&1 || return
  age_ms=$((BACKLOG_MINUTES * 60 * 1000))
  backlog="$(psql "$DATABASE_URL" -tAc \
    "SELECT count(*) FROM messages
      WHERE ai_status IN ('pending','retry_wait')
        AND deleted_at IS NULL
        AND ready_for_work_at <= (extract(epoch FROM now()) * 1000)::bigint
        AND created_at < (extract(epoch FROM now()) * 1000 - ${age_ms})::bigint" 2>/dev/null)" || return
  [[ "$backlog" =~ ^[0-9]+$ ]] || return
  [[ "$backlog" -eq 0 ]] ||
    add_problem "queue:backlog" \
      "${backlog} message(s) queued for more than ${BACKLOG_MINUTES} min — moderation worker is not draining the queue"
}

run_checks() {
  check_units
  check_http
  check_reverb
  check_gateway
  check_backlog
}

has_transient_liveness_fault() {
  local c
  for c in "${codes[@]}"; do
    case "$c" in
      unit:*:activating | unit:*:deactivating | unit:*:reloading | unit:*:inactive | http:health | reverb:unreachable)
        return 0
        ;;
    esac
  done
  return 1
}

run_checks
if (( RESTART_GRACE_SEC > 0 )) && has_transient_liveness_fault; then
  log "transient liveness fault (${codes[*]}) — re-checking for up to ${RESTART_GRACE_SEC}s in case of restart"
  deadline=$(( $(date +%s) + RESTART_GRACE_SEC ))
  while (( $(date +%s) < deadline )); do
    sleep "$RESTART_POLL_SEC"
    check_deploy_lock
    problems=()
    codes=()
    UNIT_STATE=()
    run_checks
    if ! has_transient_liveness_fault; then
      break
    fi
  done
fi

# --- dedup + dispatch -----------------------------------------------------
# State is three lines:
#   1  fingerprint of the current failure set (a hash of the sorted fault CODES)
#   2  epoch second that set was FIRST seen
#   3  epoch second a reminder for that same set was last posted
#
# ## One alert per distinct failure — and nothing more while it persists
#
# The rule the operator asked for: a failure posts ONCE, and a still-broken
# service does not keep messaging the channel. That is the whole contract of
# line 1: a run whose fingerprint matches line 1 posts nothing at all.
#
# Hashing the CODES is what makes that possible. Hashing the sentences re-posted
# every run, because they carry "after 74 min up" — measured in production, 30
# posts for one fault in 74 minutes.
#
# ## A REMINDER, not a re-alert
#
# Silence forever is also wrong: a fault that has been open for two days and
# nobody noticed should not go unmentioned. So after REMINDER_SEC a persistent
# set gets ONE reminder (line 3), and then nothing again until the next window.
# A reminder is explicitly labelled as such, so it cannot be mistaken for a new
# incident, and it is throttled to one per window rather than one per run.
#
# ## State is written only after a successful post
#
# If the webhook is down, Discord 400s, or the transport fails, the alert was
# NOT delivered — and recording it as delivered would suppress every retry,
# turning a transient webhook outage into a permanently silent watchdog. So the
# write happens only when `notify` reports success; a failed post leaves the
# state untouched and the next run tries again.
#
# A single-line state file is a pre-upgrade leftover; it is read as a fingerprint
# with no known start time rather than discarded, so an alert that is currently
# open still closes properly instead of re-firing.
mkdir -p "$STATE_DIR" 2>/dev/null || true
fingerprint_input=""
if [[ "${#codes[@]}" -gt 0 ]]; then
  fingerprint_input="$(printf '%s\n' "${codes[@]}" | sort)"
fi
fingerprint="$(printf '%s' "$fingerprint_input" | sha256sum | cut -c1-16)"
previous="none"
previous_since=""
previous_reminded=""
if [[ -f "$STATE" ]]; then
  previous="$(sed -n 1p "$STATE" 2>/dev/null)"
  previous_since="$(sed -n 2p "$STATE" 2>/dev/null)"
  previous_reminded="$(sed -n 3p "$STATE" 2>/dev/null)"
  previous="${previous:-none}"
fi
now="$(date +%s)"

if [[ "${#problems[@]}" -gt 0 ]]; then
  log "ALERT(${problems[*]}): ${#problems[@]} problem(s)"

  if [[ "$fingerprint" != "$previous" ]]; then
    # A NEW failure set: this is the one post it gets.
    if notify "🔴" "GMW DEGRADED — ${#problems[@]} problem(s)" "${problems[@]}"; then
      printf '%s\n%s\n%s\n' "$fingerprint" "$now" "$now" >"$STATE"
    else
      # Deliberately no state write: an undelivered alert must be retried.
      log "alert NOT recorded — post failed, will retry next run"
    fi
  else
    # The SAME set is still open. Stay silent, except for one reminder per
    # REMINDER_SEC window so a long outage cannot go unmentioned entirely.
    local_since="${previous_since:-$now}"
    [[ "$local_since" =~ ^[0-9]+$ ]] || local_since="$now"
    local_reminded="${previous_reminded:-$local_since}"
    [[ "$local_reminded" =~ ^[0-9]+$ ]] || local_reminded="$local_since"
    if (( now - local_reminded >= REMINDER_SEC )); then
      if notify_plain "🔁" "GMW still degraded — reminder" \
        "The same ${#problems[@]} problem(s) have been open for **$(human_duration $(( now - local_since )))** (since $(date -d "@${local_since}" '+%H:%M %Z')). No new alert until this changes." \
        "${problems[@]}"; then
        printf '%s\n%s\n%s\n' "$fingerprint" "$local_since" "$now" >"$STATE"
      else
        log "reminder NOT recorded — post failed, will retry next run"
      fi
    else
      log "still degraded (same ${#problems[@]} problem(s), $(( now - local_since ))s open) — already alerted, not re-posting"
    fi
  fi
else
  if [[ "$previous" != "none" ]]; then
    # Say how long it was broken. The duration is measured from the first run
    # that saw this failure, so it is a lower bound, not an exact outage window —
    # the watchdog only observes once per timer tick.
    if [[ "$previous_since" =~ ^[0-9]+$ ]]; then
      notify_plain "🟢" "GMW recovered — all checks pass" \
        "Degraded for **$(human_duration $(( now - previous_since )))** (since $(date -d "@${previous_since}" '+%H:%M %Z'))." ||
        log "all-clear post failed"
    else
      notify_plain "🟢" "GMW recovered — all checks pass" || log "all-clear post failed"
    fi
    log "RECOVERED"
  fi
  printf 'none\n' >"$STATE"
  log "OK: all checks pass"
fi

unset HOOK secrets_json
