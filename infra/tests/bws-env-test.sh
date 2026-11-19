#!/usr/bin/env bash
# Offline regression tests for bws-env.
#
# No network, no Bitwarden, no credentials: `bws` and `timeout` are stubs on
# PATH, so this runs anywhere (including CI) and cannot touch production.
#
# The cases are the failures that actually happened or are one keystroke away:
#
#   1. The 2026-11-19 pr-agent-worker failure: every attempt lands in Fastly's
#      slow tail and the old 20s cap made a healthy Bitwarden look unreachable.
#      A slow-but-eventually-successful call must SUCCEED, not exhaust retries.
#   2. A revoked token must fail once, immediately, and name the cause — not
#      burn the whole retry budget and then blame the network.
#   3. A 429/5xx must be retried.
#   4. The total deadline must stop the loop even when each attempt is short.
#   5. stderr must reach the journal (the old code's `2>/dev/null` is why the
#      incident journal contained no cause at all).
#
#   bash infra/tests/bws-env-test.sh
#
# Exit 0 = all cases pass.
set -uo pipefail

SCRIPT="${SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/bws-env}"

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/bin"

FAILS=0
pass() { echo "  ok   $1"; }
fail() {
	echo "  FAIL $1"
	FAILS=$((FAILS + 1))
}

# --- stubs -----------------------------------------------------------------
# `bws` behaviour is dictated by $STUB_MODE, re-read on every invocation so a
# case can make attempt 1 fail and attempt 2 succeed.
cat >"$WORK/bin/bws" <<'STUB'
#!/usr/bin/env bash
n_file="$STUB_STATE/n"
n=$(( $(cat "$n_file" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$n_file"

mode="$(cat "$STUB_STATE/mode")"
# per-attempt mode list: "slow,ok" means attempt 1 slow, attempt 2 ok
want="$(echo "$mode" | cut -d, -f"$n")"
[[ -z "$want" ]] && want="$(echo "$mode" | cut -d, -f1)"

case "$want" in
ok)
	echo '[{"key":"pr_agent_app_id","value":"123"},{"key":"pr_agent_webhook_secret","value":"s3cr3t"},{"key":"other_thing","value":"nope"}]'
	exit 0
	;;
slow-ok)
	# Lands in the CDN stall, then answers. The real one is 9-37s.
	sleep "${STUB_SLOW:-1}"
	echo '[{"key":"pr_agent_app_id","value":"123"}]'
	exit 0
	;;
hang)
	# Never answers; only `timeout` can end this.
	sleep 300
	exit 0
	;;
badtoken)
	echo "Error: " >&2
	echo "   0: Doesn't contain a decryption key" >&2
	exit 1
	;;
notoken)
	echo "Error: " >&2
	echo "   0: Missing access token" >&2
	exit 1
	;;
notfound)
	echo 'Error: ' >&2
	echo '   0: Received error message from server: [404 Not Found] {"object":"error","message":"Resource not found."}' >&2
	exit 1
	;;
ratelimit)
	echo 'Error: ' >&2
	echo '   0: Received error message from server: [429 Too Many Requests]' >&2
	exit 1
	;;
servererr)
	echo 'Error: ' >&2
	echo '   0: Received error message from server: [503 Service Unavailable]' >&2
	exit 1
	;;
empty)
	exit 0
	;;
esac
STUB
chmod +x "$WORK/bin/bws"

# `timeout` stub: honour the requested seconds but cap it so a `hang` case does
# not really sleep. It must still exit 124 like the real one.
cat >"$WORK/bin/timeout" <<'STUB'
#!/usr/bin/env bash
secs="$1"
shift
# Keep the test fast: a hang ends after ~1s regardless of the requested budget.
exec_cap=1
if [[ "$secs" -lt "$exec_cap" ]]; then exec_cap="$secs"; fi
timeout_real="$(command -v timeout.real || echo /usr/bin/timeout)"
"$timeout_real" "$exec_cap" "$@"
rc=$?
[[ $rc -eq 124 ]] && exit 124
exit $rc
STUB
chmod +x "$WORK/bin/timeout"

export PATH="$WORK/bin:$PATH"
export STUB_STATE="$WORK"
export BWS_ACCESS_TOKEN="stub-token"

run_case() {
	local name="$1" mode="$2" expect_rc="$3"
	shift 3
	local expect_re=""
	if [[ $# -gt 0 ]]; then
		expect_re="$1"
		shift
	fi
	echo "$mode" >"$STUB_STATE/mode"
	rm -f "$STUB_STATE/n"
	out="$(env "$@" bash "$SCRIPT" pr-agent 2>&1)"
	rc=$?
	if [[ "$rc" -ne "$expect_rc" ]]; then
		fail "$name (exit $rc, expected $expect_rc)"
		echo "$out" | sed 's/^/       | /'
		return
	fi
	if [[ -n "$expect_re" ]] && ! grep -qE "$expect_re" <<<"$out"; then
		fail "$name (output did not match /$expect_re/)"
		echo "$out" | sed 's/^/       | /'
		return
	fi
	pass "$name"
}

echo "bws-env offline tests"

# 1. Healthy path: one call, keys mapped and prefix-stripped. The `pr_agent_`
# prefix is stripped and the rest upper-cased; an unrelated prefix is ignored.
run_case "happy path maps keys and strips the app prefix" "ok" 0 'APP_ID=123'

# 2. The incident: attempt 1 stalls, attempt 2 answers. Must SUCCEED.
run_case "a slow attempt that then answers succeeds" "hang,ok" 0 '' BWS_TIMEOUT=1 BWS_BACKOFF=0

# 3. Every attempt stalls -> retries exhausted, and the message NAMES the timeout.
#    `timeout` writes nothing to stderr, so without an explicit branch the cause
#    would be blank — the same blank journal that made the incident unreadable.
run_case "all attempts stall -> exhausted, timeout named" "hang" 1 'tidak menjawab' BWS_RETRIES=2 BWS_TIMEOUT=1 BWS_BACKOFF=0

# 4. A revoked token is permanent: exactly ONE call, immediate, named.
echo "badtoken" >"$STUB_STATE/mode"
rm -f "$STUB_STATE/n"
out="$(env BWS_RETRIES=5 BWS_BACKOFF=0 bash "$SCRIPT" pr-agent 2>&1)"
rc=$?
calls="$(cat "$STUB_STATE/n" 2>/dev/null || echo 0)"
if [[ "$rc" -eq 1 ]] && [[ "$calls" -eq 1 ]] && grep -q "decryption key" <<<"$out"; then
	pass "revoked token fails once and names the cause"
else
	fail "revoked token fails once and names the cause (rc=$rc calls=$calls)"
	echo "$out" | sed 's/^/       | /'
fi

# 5. Missing token in stderr is also permanent.
echo "notoken" >"$STUB_STATE/mode"
rm -f "$STUB_STATE/n"
out="$(env BWS_RETRIES=5 BWS_BACKOFF=0 bash "$SCRIPT" pr-agent 2>&1)"
calls="$(cat "$STUB_STATE/n" 2>/dev/null || echo 0)"
if [[ "$calls" -eq 1 ]] && grep -q "Missing access token" <<<"$out"; then
	pass "missing token fails once and names the cause"
else
	fail "missing token fails once and names the cause (calls=$calls)"
	echo "$out" | sed 's/^/       | /'
fi

# 6. A wrong project id (404) is permanent too — retrying cannot fix it.
echo "notfound" >"$STUB_STATE/mode"
rm -f "$STUB_STATE/n"
out="$(env BWS_RETRIES=5 BWS_BACKOFF=0 bash "$SCRIPT" pr-agent 2>&1)"
calls="$(cat "$STUB_STATE/n" 2>/dev/null || echo 0)"
if [[ "$calls" -eq 1 ]] && grep -q "404" <<<"$out"; then
	pass "404 project id fails once and names the cause"
else
	fail "404 project id fails once and names the cause (calls=$calls)"
	echo "$out" | sed 's/^/       | /'
fi

# 7. 429 and 5xx ARE retried: they are the transient 4xx/5xx.
run_case "429 is retried then succeeds" "ratelimit,ok" 0 '' BWS_BACKOFF=0
run_case "503 is retried then succeeds" "servererr,ok" 0 '' BWS_BACKOFF=0

# 8. Empty output with rc=0 is a failure, not an empty env file.
run_case "empty output is a failure" "empty" 1 'rc=0' BWS_RETRIES=2 BWS_BACKOFF=0

# 9. The total deadline stops the loop even when each attempt is fast.
echo "ratelimit" >"$STUB_STATE/mode"
rm -f "$STUB_STATE/n"
start=$(date +%s)
out="$(env BWS_RETRIES=99 BWS_TIMEOUT=1 BWS_DEADLINE=3 BWS_BACKOFF=1 bash "$SCRIPT" pr-agent 2>&1)"
elapsed=$(( $(date +%s) - start ))
calls="$(cat "$STUB_STATE/n" 2>/dev/null || echo 0)"
if [[ "$elapsed" -le 8 ]] && [[ "$calls" -lt 99 ]] && grep -qE "budget|gagal setelah" <<<"$out"; then
	pass "total deadline bounds the loop (${calls} calls, ${elapsed}s)"
else
	fail "total deadline bounds the loop (${calls} calls, ${elapsed}s)"
	echo "$out" | sed 's/^/       | /'
fi

# 10. --out writes a 600 file, and stdout stays clean.
echo "ok" >"$STUB_STATE/mode"
rm -f "$STUB_STATE/n"
outfile="$WORK/env.out"
out="$(bash "$SCRIPT" pr-agent --out "$outfile" 2>/dev/null)"
if [[ -s "$outfile" ]] && [[ "$(stat -c %a "$outfile")" == "600" ]] && [[ -z "$out" ]]; then
	pass "--out writes mode-600 file, nothing on stdout"
else
	fail "--out writes mode-600 file, nothing on stdout"
fi

# 11. No secrets for the app prefix is an error, not an empty file.
echo '[{"key":"someoneelse_thing","value":"x"}]' >"$WORK/other.json"
cat >"$WORK/bin/bws" <<'STUB'
#!/usr/bin/env bash
echo '[{"key":"someoneelse_thing","value":"x"}]'
STUB
chmod +x "$WORK/bin/bws"
out="$(bash "$SCRIPT" pr-agent 2>&1)"
rc=$?
if [[ "$rc" -eq 1 ]] && grep -q "Tidak ada secret ber-prefix" <<<"$out"; then
	pass "no matching prefix is an error"
else
	fail "no matching prefix is an error (rc=$rc)"
	echo "$out" | sed 's/^/       | /'
fi

echo
if [[ "$FAILS" -eq 0 ]]; then
	echo "all bws-env tests passed"
	exit 0
fi
echo "$FAILS bws-env test(s) FAILED"
exit 1
