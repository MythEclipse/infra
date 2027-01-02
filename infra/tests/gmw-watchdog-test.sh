#!/usr/bin/env bash
# Offline regression tests for gmw-watchdog.sh.
#
# No network, no Bitwarden, no Discord, no real credentials: every external
# command is a stub, so this runs anywhere (including CI) and cannot touch
# production.
#
# The cases are grouped by the two false alarms this script has actually
# produced in production, because those are what it exists to prevent:
#
#   * A Bitwarden 429 reported as "the Discord token is dead".
#   * 34 soft-deleted messages reported as "the moderation worker is stuck",
#     every five minutes, for hours.
#
# plus the structural rule that replaced the token probe: an UNREADABLE gateway
# report is unknown, never a fault. A watchdog that cannot see must say nothing,
# or a backend restart becomes an outage alert.
#
#   bash infra/tests/gmw-watchdog-test.sh
#
# Exit 0 = all cases pass.
set -uo pipefail

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/gmw-watchdog.sh}"
[[ -f "$SCRIPT" ]] || { echo "cannot find gmw-watchdog.sh at $SCRIPT" >&2; exit 2; }

WORK="$(mktemp -d)"
SERVER_PID=""
cleanup() { [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/bin" "$WORK/state"
CAPTURE="$WORK/captured.ndjson"
: >"$CAPTURE"

# --- one local server: captures POSTs (alert sink), serves the two GETs -----
# A real class, not a lambda: BaseHTTPRequestHandler cannot be built from
# lambdas, and a server that silently fails to start makes every "expect no
# alert" case pass for the wrong reason. It prints its port on stdout.
#
# `/status` answers from files so each case can dictate exactly what the backend
# would have reported. Code and body are separate files on purpose: the watchdog
# must treat a non-200 and a garbage body identically (as UNKNOWN), and both
# need to be reproducible.
cat >"$WORK/server.py" <<'PY'
import http.server, sys
capture, status_path, code_path = sys.argv[1], sys.argv[2], sys.argv[3]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('Content-Length', 0))
        with open(capture, 'a') as f:
            f.write(self.rfile.read(n).decode('utf-8', 'replace') + "\n")
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        if self.path.startswith('/status'):
            try:
                body = open(status_path, 'rb').read()
            except FileNotFoundError:
                body = b''
            try:
                code = int(open(code_path).read().strip())
            except (FileNotFoundError, ValueError):
                code = 200
        elif self.path.startswith('/reverb'):
            # The real reverb server answers 404 to a plain GET on any path. A
            # 404 is still proof of a listener, which is all the check asks.
            body = b'not found'
            code = 404
        else:
            body = b'{"status":"healthy"}'
            code = 200
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass

srv = http.server.HTTPServer(('127.0.0.1', 0), Handler)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PY

: >"$CAPTURE"
printf '200' >"$WORK/status.code"
# The port travels over a FIFO so this blocks until the server is genuinely
# listening. A spin loop would race the interpreter's startup instead.
mkfifo "$WORK/port.fifo"
python3 "$WORK/server.py" "$CAPTURE" "$WORK/status.json" "$WORK/status.code" >"$WORK/port.fifo" &
SERVER_PID=$!
read -r PORT <"$WORK/port.fifo"
if [[ -z "${PORT:-}" ]]; then echo "test harness: local server failed to start" >&2; exit 2; fi
HEALTH_URL="http://127.0.0.1:$PORT/health"
STATUS_URL="http://127.0.0.1:$PORT/status"
# A URL that answers with an HTTP status proves a listener; port 1 is the
# "nothing is listening" case (connection refused -> curl reports 000).
REVERB_PROBE_URL="http://127.0.0.1:$PORT/reverb"
REVERB_DOWN_URL="http://127.0.0.1:1/reverb"
# A webhook on a port nothing listens on: every POST fails at the transport
# layer, which is the "the alert was NOT delivered" case.
DEAD_HOOK="http://127.0.0.1:1/hook"

# --- stub bws: synthetic secrets, optional 429 on chosen call numbers -------
cat >"$WORK/bin/bws" <<BSTUB
#!/usr/bin/env bash
n=\$(( \$(cat "$WORK/bws-calls" 2>/dev/null || echo 0) + 1 ))
echo "\$n" >"$WORK/bws-calls"
for f in \${BWS_STUB_FAIL_ON//,/ }; do
  [[ -n "\$f" && "\$f" == "\$n" ]] && { echo "[429 Too Many Requests]" >&2; exit 1; }
done
hook="\${BWS_STUB_HOOK:-http://127.0.0.1:$PORT/hook}"
printf '[{"key":"pr_agent_discord_webhook_url","value":"%s"}]\n' "\$hook"
BSTUB
chmod +x "$WORK/bin/bws"

# --- stub curl: loopback only; real Discord traffic is refused --------------
# The refusal is the point. The watchdog must make NO outbound request with the
# account's credential, so any attempt to reach discord.com is a test failure,
# not a tolerated side effect.
#
# The argument vector of every call is recorded so a case can assert the
# gateway report was fetched WITH `x-mutation-token` — without it the endpoint
# answers in the liveness-only shape and every diagnostic check silently no-ops.
cat >"$WORK/bin/curl" <<'CSTUB'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
[[ -n "${CURL_LOG:-}" ]] && printf '%s\n' "$*" >>"$CURL_LOG"
case "$url" in
  *discord.com*) echo "stub: BLOCKED outbound Discord request ($url)" >&2; exit 7 ;;
  http://127.0.0.1*|http://localhost*|"") ;;
  *) echo "stub: BLOCKED $url" >&2; exit 7 ;;
esac
exec /usr/bin/curl "$@"
CSTUB
chmod +x "$WORK/bin/curl"

# --- stub psql: reports the backlog the case asks for, and records the SQL ---
# The recorded text is asserted on: the false alarm was a PREDICATE bug, so the
# predicate itself has to be covered, not just its result.
printf '#!/usr/bin/env bash\nprintf "%%s" "$*" >"%s/psql-sql"\necho "${PSQL_BACKLOG:-0}"\n' \
  "$WORK" >"$WORK/bin/psql"
chmod +x "$WORK/bin/psql"

# --- stub systemctl: both units "active", and no crash loop ----------------
# `SYSTEMCTL_INACTIVE` names a unit that reports inactive, so a case can prove
# the per-unit loop reports the unit that is actually down rather than a fixed
# one. `SYSTEMCTL_SEEN` records every unit the script asked about, which is how
# the "it looks at gmw and gmw-reverb, not gmw-backend" case is asserted.
cat >"$WORK/bin/systemctl" <<SSTUB
#!/usr/bin/env bash
[[ -n "\${SYSTEMCTL_SEEN:-}" ]] && printf '%s\n' "\$*" >>"\$SYSTEMCTL_SEEN"
unit=""
for a in "\$@"; do case "\$a" in -p|--value|-q|--quiet|show|is-active) ;; *) unit="\$a" ;; esac; done
case "\$*" in
  *is-active*)
    if [[ -n "\${SYSTEMCTL_STATES_FILE:-}" && -f "\$SYSTEMCTL_STATES_FILE" ]]; then
      n_file="$WORK/systemctl-call-\$unit"
      n=\$(( \$(cat "\$n_file" 2>/dev/null || echo 0) + 1 ))
      echo "\$n" >"\$n_file"
      line="\$(grep -E "^\${unit}=" "\$SYSTEMCTL_STATES_FILE" | sed -n "\${n}p" || true)"
      [[ -z "\$line" ]] && line="\$(grep -E "^\${unit}=" "\$SYSTEMCTL_STATES_FILE" | tail -n 1 || true)"
      if [[ -n "\$line" ]]; then
        st="\${line#*=}"
        echo "\$st"
        [[ "\$st" == "active" ]] && exit 0 || exit 3
      fi
    fi
    for u in \${SYSTEMCTL_INACTIVE//,/ }; do
      [[ -n "\$u" && "\$u" == "\$unit" ]] && { echo inactive; exit 3; }
    done
    echo active
    ;;
  *NRestarts*) echo 0 ;;
esac
SSTUB
chmod +x "$WORK/bin/systemctl"

# --- stub journalctl: no boots, so the crash-loop check stays quiet ---------
printf '#!/usr/bin/env bash\necho 0\n' >"$WORK/bin/journalctl"
chmod +x "$WORK/bin/journalctl"

export PATH="$WORK/bin:$PATH"

# A gateway report with every field at its healthy value. Each case overrides
# only what it is about, so a field added to the endpoint later defaults to
# "fine" here instead of silently failing twenty cases.
#
# `monitoredGuilds` and `lastError` are included because the watchdog uses the
# former to recognise the AUTHENTICATED snapshot and reads the latter for the
# client-exited case. Both are absent from the liveness-only view, which is what
# the "token rejected" case below exercises.
status_json() { # status_json [jq filter...]
  local expr='{"state":"ready","connected":true,"everReady":true,
    "readySince":null,"downSince":null,"lastPacketAt":null,
    "lastPacketAgoMs":1200,"uptimeMs":600000,"invalidated":false,
    "loginError":null,"lastDisconnect":null,"lastError":null,
    "guildsCached":3,"monitoredGuilds":[{"id":"111111111111111111","present":true}]}'
  local filter
  for filter in "$@"; do expr="$(printf '%s' "$expr" | jq -c "$filter")"; done
  printf '%s' "$expr"
}

invoke() { # invoke <fail_on> <status-json> [backlog] [status_url_override]
  if [[ -n "${2:-}" ]]; then printf '%s' "$2" >"$WORK/status.json"; else : >"$WORK/status.json"; fi
  BWS_STUB_FAIL_ON="${1:-}" \
    DATABASE_URL="postgres://stub/stub" PSQL_BACKLOG="${3:-0}" \
    STATE_DIR="$WORK/state" LOG="$WORK/log" BWS="$WORK/bin/bws" \
    HEALTH_URL="${HEALTH_URL_OVERRIDE:-$HEALTH_URL}" STATUS_URL="${4:-$STATUS_URL}" \
    REVERB_URL="${REVERB_URL:-$REVERB_PROBE_URL}" \
    DEPLOY_LOCK="${DEPLOY_LOCK:-$WORK/deploy.lock}" \
    RESTART_GRACE_SEC="${RESTART_GRACE_SEC:-0}" \
    RESTART_POLL_SEC="${RESTART_POLL_SEC:-0}" \
    MUTATION_TOKEN="${MUTATION_TOKEN-stub-token}" \
    CURL_LOG="$WORK/curl-args" SYSTEMCTL_SEEN="$WORK/systemctl-seen" \
    UNIT="gmw" REVERB_UNIT="gmw-reverb" \
    bash "$SCRIPT" >/dev/null 2>&1
}
fresh() {
  : >"$CAPTURE"; echo 0 >"$WORK/bws-calls"
  rm -f "$WORK/state/state" "$WORK/log" "$WORK/psql-sql" "$WORK/curl-args" "$WORK/systemctl-seen" "$WORK/deploy.lock" "$WORK/states.txt" "$WORK"/systemctl-call-*
  printf '200' >"$WORK/status.code"
}
reds() { grep -c '🔴' "$CAPTURE" 2>/dev/null || true; }
greens() { grep -c '🟢' "$CAPTURE" 2>/dev/null || true; }
calls() { cat "$WORK/bws-calls" 2>/dev/null || echo 0; }
# `grep -c` prints 0 AND exits 1 when nothing matches, so `grep -c ... || echo 0`
# emits "0\n0" — which made the "no code fences" assertion fail while printing a
# matching want=0. Count on one line, always.
count_in() { grep -c -- "$1" "$2" 2>/dev/null | head -1 || true; }
logcount() { count_in "$1" "$WORK/log"; }

PASS=0 FAIL=0
check() {
  if [[ "$2" == "$3" ]]; then printf '  ok    %-52s %s\n' "$1" "$3"; PASS=$((PASS + 1))
  else printf '  FAIL  %-52s want=%s got=%s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1)); fi
}

# Sanity: the sink must actually be reachable, or every "no alert" case below
# would pass for the wrong reason.
if ! curl -s -o /dev/null -m 2 -X POST "http://127.0.0.1:$PORT/sink-check"; then
  echo "test harness: alert sink unreachable" >&2; exit 2
fi
: >"$CAPTURE"

echo "gmw-watchdog offline tests"

echo "=== healthy system ==="
fresh; invoke "" "$(status_json)"
check "no alert" 0 "$(reds)"
check "Bitwarden called once per run" 1 "$(calls)"

echo "=== the two Rust units, not the retired gmw-backend ==="
# The Node layout's units are gone; `deploy-direct.sh` retires gmw-backend,
# gmw-frontend and gmw-proxy on every deploy. A watchdog still asking about them
# reports a non-existent unit as down and never looks at the real ones.
# `is-active` is asserted rather than a raw call count, because the script asks
# about each unit more than once by design (liveness, then NRestarts).
fresh; invoke "" "$(status_json)"
check "probes gmw liveness" 1 "$(count_in 'is-active gmw$' "$WORK/systemctl-seen")"
check "probes gmw-reverb liveness" 1 "$(count_in 'is-active gmw-reverb$' "$WORK/systemctl-seen")"
check "never probes gmw-backend" 0 "$(count_in 'gmw-backend' "$WORK/systemctl-seen")"

echo "=== reverb (WebSocket) unit down ==="
fresh; SYSTEMCTL_INACTIVE="gmw-reverb" invoke "" "$(status_json)"
SYSTEMCTL_INACTIVE=""
check "one RED" 1 "$(reds)"
check "names gmw-reverb" 1 "$(count_in 'gmw-reverb' "$CAPTURE")"
check "does not blame gmw" 0 "$(count_in "unit gmw is" "$CAPTURE")"

echo "=== reverb unit active but nothing listening ==="
fresh; REVERB_URL="$REVERB_DOWN_URL" invoke "" "$(status_json)"
REVERB_URL=""
check "one RED" 1 "$(reds)"
check "names the WebSocket server" 1 "$(logcount 'not answering')"

echo "=== reverb answers 404: a listener, not a fault ==="
fresh; invoke "" "$(status_json)"
check "NO alert" 0 "$(reds)"

echo "=== gateway report fetched with the operator token ==="
# Without x-mutation-token the endpoint returns the liveness-only view, in which
# every diagnostic field is absent and every check below silently no-ops.
fresh; invoke "" "$(status_json)"
check "sent x-mutation-token" 1 "$(count_in 'x-mutation-token' "$WORK/curl-args")"

echo "=== token rejected: the endpoint answers with the liveness-only view ==="
# `/discord/status` serves liveness only to an unauthenticated caller. If the
# token is wrong the report still parses, so the watchdog must recognise the
# shape and claim nothing rather than reading absent fields as healthy.
fresh; invoke "" "$(status_json 'del(.monitoredGuilds) | del(.loginError) | del(.lastError) | del(.lastPacketAgoMs)')"
check "NO alert" 0 "$(reds)"
check "logged SKIP, claimed nothing" 1 "$(logcount 'liveness-only')"

echo "=== Discord client exited: refused intents (4014) ==="
# The Rust build keeps the process and HTTP up when `client.start()` fails, so
# the only place this appears is `lastError`. This is the shape production was
# in: state stayed "unknown" and the old script reported "never connected, no
# login error recorded" every five minutes.
fresh; invoke "" "$(status_json '.connected=false | .everReady=false
  | .state="unknown" | .uptimeMs=9000000
  | .lastError="Discord client exited with error: Disallowed gateway intents were provided"')"
check "one RED" 1 "$(reds)"
check "names the client exit" 1 "$(logcount 'client EXITED')"
check "names the intent fix" 1 "$(logcount 'GUILD_MEMBERS')"
check "does not repeat the field's own prefix" 0 "$(logcount 'EXITED — Discord client exited')"
check "not misreported as never-connected" 0 "$(logcount 'NEVER connected')"

echo "=== a recurring fault does not re-post as its numbers change ==="
# The fingerprint used to hash the problem TEXT, which carries "after N min up".
# A single open fault therefore re-posted every five minutes for over an hour.
fresh
for up in 900000 1200000 1500000 1800000; do
  invoke "" "$(status_json ".connected=false | .everReady=false | .state=\"unknown\" | .uptimeMs=$up")"
done
check "four degraded runs post ONE alert" 1 "$(reds)"

echo "=== no outbound Discord request, ever (the anti-selfbot rule) ==="
# If this fires, the watchdog has gone back to probing Discord with the
# account's credential from a datacenter IP.
fresh; invoke "" "$(status_json)"
check "no request to discord.com" 0 "$(logcount 'BLOCKED')"

echo "=== Bitwarden rate-limits the run (a reported spam trigger) ==="
fresh; invoke "1,2,3,4,5,6" "$(status_json)"
check "NO false alert" 0 "$(reds)"
check "logged SKIP and claimed nothing" 1 "$(logcount 'SKIP')"

echo "=== token rejected at startup ==="
fresh; invoke "" "$(status_json '.connected=false | .everReady=false
  | .state="idle" | .uptimeMs=600000
  | .loginError="An invalid token was provided"')"
check "exactly one RED" 1 "$(reds)"
check "names the login failure" 1 "$(logcount 'login FAILED')"

echo "=== session invalidated (cannot re-identify) ==="
fresh; invoke "" "$(status_json '.connected=false | .invalidated=true | .state="disconnected"')"
check "one RED" 1 "$(reds)"
check "blames the invalidated session" 1 "$(logcount 'INVALIDATED')"

echo "=== gateway closed with 4004 (auth failed) ==="
fresh; invoke "" "$(status_json '.connected=false | .state="disconnected"
  | .lastDisconnect={"code":4004,"reason":"Authentication failed.","at":0}')"
check "one RED" 1 "$(reds)"
check "names the close code" 1 "$(logcount 'closed the gateway with 4004')"

echo "=== still booting: not yet connected, inside the grace window ==="
fresh; invoke "" "$(status_json '.connected=false | .everReady=false | .state="connecting" | .uptimeMs=30000')"
check "NO alert" 0 "$(reds)"

echo "=== never connected, past the grace window ==="
fresh; invoke "" "$(status_json '.connected=false | .everReady=false | .state="identifying" | .uptimeMs=900000')"
check "one RED" 1 "$(reds)"
check "says it never connected" 1 "$(logcount 'NEVER connected')"

echo "=== brief reconnect: normal, not an outage ==="
fresh; invoke "" "$(status_json ".connected=false | .state=\"reconnecting\" | .downSince=$(( $(date +%s%3N) - 20000 ))")"
check "NO alert" 0 "$(reds)"

echo "=== down for 25 minutes: a real outage ==="
# 25m30s, deliberately NOT a whole-minute multiple: the message floors to whole
# minutes, and a fixture sitting exactly on a boundary flips between "25" and
# "24" whenever the wall clock jitters by a few hundred ms between the harness
# stamping `downSince` and the script reading the time.
fresh; invoke "" "$(status_json ".connected=false | .state=\"reconnecting\" | .downSince=$(( $(date +%s%3N) - 1530000 ))")"
check "one RED" 1 "$(reds)"
check "reports the down duration" 1 "$(logcount 'disconnected for 25 min')"

echo "=== READY but silent: the wedged socket ==="
fresh; invoke "" "$(status_json '.lastPacketAgoMs=900000')"
check "one RED" 1 "$(reds)"
check "names the silent socket" 1 "$(logcount 'received nothing')"

echo "=== READY and chatty: no false silent-socket alert ==="
fresh; invoke "" "$(status_json '.lastPacketAgoMs=40000')"
check "NO alert" 0 "$(reds)"

echo "=== logged in but not in the monitored guild (settled) ==="
fresh; invoke "" "$(status_json ".readySince=$(( $(date +%s%3N) - 600000 ))
  | .monitoredGuilds=[{\"id\":\"111111111111111111\",\"present\":false}]")"
check "one RED" 1 "$(reds)"
check "names the missing guild" 1 "$(logcount 'not a member of monitored guild')"

echo "=== guild list still filling in: not yet an alert ==="
fresh; invoke "" "$(status_json ".readySince=$(( $(date +%s%3N) - 5000 ))
  | .monitoredGuilds=[{\"id\":\"111111111111111111\",\"present\":false}]")"
check "NO alert" 0 "$(reds)"

echo "=== gateway report unreadable (backend down / restarting) ==="
# THE rule this rewrite is built around: blind is not broken. The backend being
# unreachable is already covered by check_http, which reports the real fault;
# guessing at the gateway on top of that is how one restart became two alerts.
fresh; invoke "" "$(status_json)" 0 "http://127.0.0.1:1/status"
check "NO alert" 0 "$(reds)"
check "logged SKIP, claimed nothing" 1 "$(logcount 'gateway unobservable')"

echo "=== gateway report returns non-200 ==="
fresh; printf '500' >"$WORK/status.code"; invoke "" "$(status_json)"
check "NO alert" 0 "$(reds)"

echo "=== gateway report is not JSON ==="
fresh; invoke "" 'this is not json'
check "NO alert" 0 "$(reds)"

echo "=== worker stuck: queue backlog ==="
fresh; invoke "" "$(status_json)" 5
check "one RED" 1 "$(reds)"
check "blames the queue, not journal volume" 1 "$(logcount 'not draining the queue')"

echo "=== backlog predicate mirrors claim_messages() ==="
# The 33-message false alarm was a PREDICATE bug: soft-deleted rows are never
# claimable, so counting them reports a stuck worker that does not exist.
fresh; invoke "" "$(status_json)" 0
check "excludes soft-deleted rows" 1 "$(count_in 'deleted_at IS NULL' "$WORK/psql-sql")"
check "excludes rows still in backoff" 1 "$(count_in 'ready_for_work_at' "$WORK/psql-sql")"

echo "=== quiet guild, empty queue (the old overnight false RED) ==="
fresh; invoke "" "$(status_json)" 0
check "NO alert" 0 "$(reds)"

echo "=== dedup + recovery ==="
fresh
for _ in 1 2 3; do
  invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
done
check "three degraded runs post ONE alert" 1 "$(reds)"
invoke "" "$(status_json)"
check "recovery posts one GREEN" 1 "$(greens)"
check "recovery says how long it was down" 1 "$(count_in 'Degraded for' "$CAPTURE")"

echo "=== a persistent fault stays silent (the operator's rule) ==="
# One post when the fault appears, then NOTHING while it persists — no per-run
# message, no per-run reminder. REMINDER_SEC is raised out of reach here so the
# reminder path cannot mask a re-post.
fresh
for _ in 1 2 3 4 5; do
  REMINDER_SEC=999999999 invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
done
check "five runs, ONE post" 1 "$(reds)"
check "the rest logged as suppressed" 4 "$(logcount 'already alerted, not re-posting')"

echo "=== a persistent fault gets ONE reminder per window, not one per run ==="
# REMINDER_SEC=0 makes every suppressed run eligible, which is the sharpest test
# that the reminder is throttled by state and not by the run count. Then a
# non-zero window must post exactly once across many runs.
fresh
REMINDER_SEC=0 invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
REMINDER_SEC=0 invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
check "window open: the alert posts once" 1 "$(reds)"
check "window open: the reminder posts once" 1 "$(count_in '🔁' "$CAPTURE")"
check "reminder says how long it has been open" 1 "$(count_in 'have been open for' "$CAPTURE")"

fresh
for _ in 1 2 3 4; do
  REMINDER_SEC=999999999 invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
done
check "window closed: reminder suppressed" 0 "$(count_in 'still degraded' "$CAPTURE")"

echo "=== a FAILED post is not recorded, so it retries ==="
# If the webhook is down and the alert is still marked delivered, a transient
# outage turns into a permanently silent watchdog. The state write must depend
# on the post succeeding.
fresh
BWS_STUB_HOOK="$DEAD_HOOK" invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
check "no message reached the sink" 0 "$(reds)"
check "logged the post failure" 1 "$(logcount 'notify failed')"
check "logged that it was NOT recorded" 1 "$(logcount 'NOT recorded')"
check "state left unwritten" 0 "$( [[ -f "$WORK/state/state" ]] && echo 1 || echo 0 )"
# The very next run, with a working webhook, must deliver the alert it owes.
invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
check "the retry delivers it" 1 "$(reds)"
check "state now written" 1 "$( [[ -f "$WORK/state/state" ]] && echo 1 || echo 0 )"
if [[ "${SHOW_MESSAGES:-0}" == "1" ]]; then
  echo
  echo "--- RECOVERY, as posted ---"
  jq -r '.content' "$CAPTURE"
  echo "--- end ---"
fi

echo "=== message renders as a bullet list, not a wall of code fences ==="
# The old format wrapped each problem in its own triple-backtick block, which on
# a phone was a column of grey slabs. Assert the shape, not just the text.
fresh; invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000
  | .state="idle"')" 7
check "bullets, one per problem" 2 "$(grep -o '• ' "$CAPTURE" | wc -l | tr -d ' ')"
check "no code fences" 0 "$(count_in '```' "$CAPTURE")"
check "headline is bold" 1 "$(count_in '**🔴 GMW DEGRADED' "$CAPTURE")"
# SHOW_MESSAGES=1 dumps the exact posted payloads, so the rendered Discord
# message can be eyeballed without sending anything to a real webhook.
if [[ "${SHOW_MESSAGES:-0}" == "1" ]]; then
  echo
  echo "--- DEGRADED alert, as posted ---"
  jq -r '.content' "$CAPTURE"
  echo "--- end ---"
fi

echo "=== a long error message is chunked, not dropped ==="
# Discord rejects >2000 chars with a 400 and the alert vanishes. Two messages
# beat a silently lost one.
fresh; invoke "" "$(status_json ".connected=false | .everReady=false | .uptimeMs=900000
  | .loginError=\"$(printf 'x%.0s' $(seq 1 2500))\"")"
check "split into multiple messages" 1 "$(count_in 'continued' "$CAPTURE")"

echo "=== state file survives a pre-upgrade single-line format ==="
# An open alert written by the old version must still close, not re-fire.
fresh; invoke "" "$(status_json '.connected=false | .everReady=false | .uptimeMs=900000 | .state="idle"')"
printf '%s' "$(head -1 "$WORK/state/state")" >"$WORK/state/state"
: >"$CAPTURE"
invoke "" "$(status_json)"
check "old-format state still recovers" 1 "$(greens)"
check "no duplicate RED" 0 "$(reds)"

# SHOW_MESSAGES=1 prints the exact payloads that were posted, so the rendered
# Discord message can be eyeballed without sending anything to a real webhook.
if [[ "${SHOW_MESSAGES:-0}" == "1" ]]; then
  echo
  echo "=== a DEGRADED alert, as posted ==="
  grep '🔴' "$CAPTURE" | tail -1
  echo
  echo "=== the RECOVERY message, as posted ==="
  grep '🟢' "$CAPTURE" | tail -1
fi

echo "=== deploy lock skips run without calling Bitwarden ==="
fresh
touch "$WORK/deploy.lock"
SYSTEMCTL_INACTIVE="gmw,gmw-reverb" invoke "" "$(status_json)"
SYSTEMCTL_INACTIVE=""
check "fresh deploy lock produces no RED" 0 "$(reds)"
check "fresh deploy lock skips Bitwarden" 0 "$(calls)"
check "fresh deploy lock logged SKIP" 1 "$(logcount 'deploy in progress')"
check "fresh deploy lock leaves state untouched" 0 "$( [[ -f "$WORK/state/state" ]] && echo 1 || echo 0 )"

echo "=== stale deploy lock is ignored ==="
fresh
touch -d '20 minutes ago' "$WORK/deploy.lock"
SYSTEMCTL_INACTIVE="gmw" invoke "" "$(status_json)"
SYSTEMCTL_INACTIVE=""
check "stale deploy lock still alerts" 1 "$(reds)"

echo "=== restart grace suppresses brief deactivating/inactive window ==="
fresh
cat >"$WORK/states.txt" <<'ST'
gmw=deactivating
gmw-reverb=inactive
gmw=active
gmw-reverb=active
ST
SYSTEMCTL_STATES_FILE="$WORK/states.txt" RESTART_GRACE_SEC=5 RESTART_POLL_SEC=0 invoke "" "$(status_json)"
check "brief restart produces no RED" 0 "$(reds)"
check "logged transient re-check" 1 "$(logcount 'transient liveness fault')"

echo "=== stuck deactivating past grace alerts without duplicate health noise ==="
fresh
cat >"$WORK/states.txt" <<'ST'
gmw=deactivating
gmw-reverb=active
ST
SYSTEMCTL_STATES_FILE="$WORK/states.txt" RESTART_GRACE_SEC=1 RESTART_POLL_SEC=0 invoke "" "$(status_json)"
check "stuck deactivating produces one RED" 1 "$(reds)"
check "names deactivating unit" 1 "$(count_in "unit gmw is 'deactivating'" "$CAPTURE")"
check "does not duplicate backend health" 0 "$(count_in 'backend health' "$CAPTURE")"

echo "=== active unit with unreachable health still alerts ==="
fresh
HEALTH_URL_OVERRIDE="http://127.0.0.1:1/health" invoke "" "$(status_json)"
check "unreachable health produces one RED" 1 "$(reds)"
check "names backend health" 1 "$(count_in 'backend health' "$CAPTURE")"

echo
printf 'PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
