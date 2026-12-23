#!/usr/bin/env bash
# scripts/ops/audit-sink-watch.sh (infra #318, docs/audit-sink.md 11.1) against a fake check and a fake curl: a green run pings the
# heartbeat and says nothing else; the first failure alerts, a repeat inside the window does not, one past it does; recovery is said
# once; an unrunnable check (exit 2) alerts too; a watcher with no alert channel refuses to run; a failing channel is reported, not hidden;
# the URLs never reach a command line; the systemd units are consistent. Offline, no store. Rung: mocked.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
command -v jq >/dev/null 2>&1 || { echo "↷ test-audit-sink-watch not run: jq is missing (a skip is not a pass)"; exit 0; }
PASS=0; FAIL=0
ok()  { printf '  ✓ %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  ✗ %s\n' "$*"; FAIL=$((FAIL + 1)); }
is()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — expected '$2', got '$3'"; }
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
: >"$SB/t.tfvars"; CALLS="$SB/curl.log"; ST="$SB/state"
unset OA_WATCH_ALERT_URL OA_WATCH_ALERT_CMD OA_WATCH_HEARTBEAT_URL OA_WATCH_REPEAT_SECONDS

cat >"$SB/check" <<'FAKE'
#!/usr/bin/env bash
echo "args: $*"; echo "  ✗ node cp-1 delivered nothing for 3000 s"
exit "${FAKE_RC:-1}"
FAKE
cat >"$SB/curl" <<'FAKE'
#!/usr/bin/env bash
# records: the argv, the -K config (a file or stdin) and the body on stdin
cfg=""; args="$*"
while [ $# -gt 0 ]; do case "$1" in -K) cfg="$2"; shift 2 ;; *) shift ;; esac; done
if [ "$cfg" = - ]; then conf="$(cat)"; body=""; else conf="$(cat "$cfg")"; body="$(cat)"; fi
{ echo "ARGV: $args"; echo "CONF: $(tr '\n' ' ' <<<"$conf")"; echo "BODY: $body"; } >>"$FAKE_CURL_LOG"
[ "${FAKE_CURL_FAIL:-0}" = 1 ] && exit 22
exit 0
FAKE
chmod +x "$SB/check" "$SB/curl"
FAKE_RUN() { # <epoch> [args]: one watcher run; env as set by the caller
  env -i HOME="$SB" PATH="$PATH" FAKE_CURL_LOG="$CALLS" FAKE_RC="${RC:-0}" FAKE_CURL_FAIL="${CURLFAIL:-0}" \
    OA_WATCH_CHECK="$SB/check" OA_WATCH_CURL="$SB/curl" OA_WATCH_STATE_DIR="$ST" OA_WATCH_NOW="$1" \
    OA_WATCH_ALERT_URL="${ALERT-https://alert.example/hook}" OA_WATCH_HEARTBEAT_URL="${HB-https://hb.example/ping}" OA_WATCH_ALERT_CMD="${CMD:-}" ${OA_WATCH_REPEAT_SECONDS:+OA_WATCH_REPEAT_SECONDS=$OA_WATCH_REPEAT_SECONDS} \
    ./scripts/ops/audit-sink-watch.sh "$SB/t.tfvars" "${@:2}" 2>&1
}
n() { grep -c "$1" "$CALLS" 2>/dev/null || true; }
reset() { rm -rf "$ST"; : >"$CALLS"; }

echo "--- green: the heartbeat, no alert ---"
reset; RC=0 FAKE_RUN 1000 >/dev/null; rc=$?
is "exit 0" 0 "$rc"
is "one heartbeat" 1 "$(n 'hb.example')"
is "no alert" 0 "$(n 'alert.example')"

echo "--- the first failure alerts; the repeat inside the window does not; one past it does ---"
reset; RC=1 FAKE_RUN 1000 >/dev/null; rc=$?
is "exit 1" 1 "$rc"
is "one alert" 1 "$(n 'alert.example')"
is "and no heartbeat (a dead-man service sees the pings stop)" 0 "$(n 'hb.example')"
grep -q 'BODY: {"text":"✗ audit sink check FAILED' "$CALLS" && grep -q 'delivered nothing for 3000 s' "$CALLS" && ok "the message names the failure and carries the check's last lines" || bad "$(cat "$CALLS")"
RC=1 FAKE_RUN 1600 >/dev/null
is "10 minutes later: no second alert" 1 "$(n 'alert.example')"
RC=1 FAKE_RUN 4700 >/dev/null
is "more than an hour later: it repeats" 2 "$(n 'alert.example')"
OA_WATCH_REPEAT_SECONDS=60 RC=1 FAKE_RUN 4800 >/dev/null
is "OA_WATCH_REPEAT_SECONDS=60 is read" 3 "$(n 'alert.example')"

echo "--- recovery is said once ---"
RC=0 FAKE_RUN 5000 >/dev/null
grep -q 'audit sink RECOVERED' "$CALLS" && ok "RECOVERED sent" || bad "no recovery message"
RC=0 FAKE_RUN 5600 >/dev/null
is "a second green run does not say it again" 1 "$(n 'RECOVERED')"

echo "--- exit 2 (the check could not run) alerts as well ---"
reset; RC=2 FAKE_RUN 1000 >/dev/null; rc=$?
is "exit 2" 2 "$rc"
grep -q 'COULD NOT RUN (exit 2)' "$CALLS" && ok "the alert says it could not run" || bad "$(cat "$CALLS")"

echo "--- the check gets --no-decrypt, the sink and the max age ---"
reset; out="$(RC=0 FAKE_RUN 1000 --sink secondary --max-age 900)"
grep -q 'args: .* --sink secondary --no-decrypt --max-age 900' <<<"$out" && ok "arguments passed" || bad "$out"

reset; out="$(RC=0 FAKE_RUN 1000)"
grep -q 'args: .* --max-age 600' <<<"$out" && ok "default age limit: 600 s, two shipping intervals" || bad "$out"

echo "--- no alert channel: refused, nothing run ---"
reset; ALERT= HB= RC=0 FAKE_RUN 1000 >"$SB/o" 2>&1; rc=$?
is "exit 2" 2 "$rc"
grep -q 'no alert channel' "$SB/o" && ok "and says why" || bad "$(cat "$SB/o")"

echo "--- a command channel, and a failing URL ---"
reset; ALERT= CMD="cat >$SB/mail.out" RC=1 FAKE_RUN 1000 >/dev/null
grep -q 'audit sink check FAILED' "$SB/mail.out" && ok "the command receives the message on stdin" || bad "no mail output"
reset; CURLFAIL=1 RC=1 FAKE_RUN 1000 >"$SB/o" 2>&1
grep -q 'NO alert channel accepted' "$SB/o" && ok "a refused alert is said, not swallowed" || bad "$(cat "$SB/o")"
RC=1 FAKE_RUN 1100 >/dev/null; CURLFAIL=0 RC=1 FAKE_RUN 1200 >/dev/null
is "…and retried at the next run (it did not count as sent)" 2 "$(n 'BODY: {"text":"✗')"

echo "--- no URL on any command line ---"
grep -E '^ARGV:' "$CALLS" | grep -qE 'example/(hook|ping)' && bad "a URL is on a command line" || ok "the URLs travel in the curl config, not in argv"

echo "--- the systemd units ---"
S=scripts/ops/systemd/audit-sink-watch.service; T=scripts/ops/systemd/audit-sink-watch.timer
grep -q 'ExecStart=.*scripts/ops/audit-sink-watch.sh' "$S" && ok "the service runs the watcher" || bad "ExecStart"
grep -q '^EnvironmentFile=' "$S" && ! grep -qiE 'AWS_|SECRET|ACCESS_KEY|https?://' "$S" && ok "keys and URLs come from the environment file, none is in the unit" || bad "a secret-looking value in the unit"
grep -q '^OnUnitActiveSec=5min' "$T" && grep -q '^Persistent=true' "$T" && ok "the timer is every 5 minutes and persistent" || bad "timer"
if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify --man=no "$S" "$T" >"$SB/sa" 2>&1; grep -iE 'error|invalid|unknown (key|section)' "$SB/sa" | grep -v 'audit-sink-watch.sh\|EnvironmentFile\|WorkingDirectory\|/opt/' | grep -q . && bad "systemd-analyze: $(cat "$SB/sa")" || ok "systemd-analyze reads both units"
fi

echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
