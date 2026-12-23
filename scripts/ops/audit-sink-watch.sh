#!/usr/bin/env bash
# The off-cluster audit-sink WATCHER (docs/audit-sink.md 11.1, infra #318): one run of `audit-sink-check.sh --no-decrypt`, then the
# notification. It runs on the operator or bastion host from the systemd timer in scripts/ops/systemd/, never in the cluster whose
# admin the sink exists to catch. Silence must not look like health, so three things reach the operator:
#   - a failed check (exit 1) or an unrunnable one (exit 2: keys, tfvars, tool missing) -> ALERT, at the first failure and again every
#     OA_WATCH_REPEAT_SECONDS (default 3600) while it lasts, then a RECOVERED line once;
#   - a green run -> a HEARTBEAT ping. The heartbeat target must be an external dead-man service that alerts when pings STOP, so a
#     dead host, timer or network is noticed too (this script cannot report its own death).
# Notification, all optional but at least one of the first two is required (else exit 2: a watcher that cannot speak is not running):
#   OA_WATCH_ALERT_URL      HTTPS endpoint; gets a POST with the JSON {"text": "..."} (Slack/Mattermost style webhook, ntfy with JSON)
#   OA_WATCH_ALERT_CMD      a command that reads the message on stdin (e.g. `mail -s audit-sink ops@...`)
#   OA_WATCH_HEARTBEAT_URL  GET on every green run
# The URLs go to curl on its stdin (`-K -`), never on a command line another user of the host could read. The message holds the check's
# own output (bucket, node and counts, no key). Keys: as audit-sink-check.sh, the WATCHER pair OA_AUDIT_SINK_S3_* (list and read only).
#
# Usage: audit-sink-watch.sh <cluster.tfvars> [--sink primary|secondary] [--max-age SECONDS]   (default 600)
# State (last verdict, last alert time): $OA_WATCH_STATE_DIR (default ${XDG_STATE_HOME:-$HOME/.local/state}/openaether-audit-watch).
# Exit: 0 green, 1 the check failed (alerted), 2 configuration (also alerted when a channel works).
# Test knobs: OA_WATCH_CHECK (the check script to run), OA_WATCH_NOW (epoch seconds), OA_WATCH_CURL (the curl to use).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="${OA_WATCH_CHECK:-$ROOT/scripts/ops/audit-sink-check.sh}"
CURL="${OA_WATCH_CURL:-curl}"
USAGE="usage: audit-sink-watch.sh <cluster.tfvars> [--sink primary|secondary] [--max-age SECONDS]"
TFVARS="${1:-}"; [ -n "$TFVARS" ] && [ -f "$TFVARS" ] || { echo "✗ $USAGE" >&2; exit 2; }; shift
SINK=primary; MAXAGE=600   # two shipping intervals (300 s); with a run every 5 minutes a cut is raised in 5 to about 15 minutes (computed)
while [ $# -gt 0 ]; do
  case "$1" in
    --sink) SINK="${2:-}"; shift 2 ;;
    --max-age) MAXAGE="${2:-}"; shift 2 ;;
    *) echo "✗ $USAGE" >&2; exit 2 ;;
  esac
done
REPEAT="${OA_WATCH_REPEAT_SECONDS:-3600}"
[[ "$REPEAT" =~ ^[0-9]+$ ]] || { echo "✗ OA_WATCH_REPEAT_SECONDS must be a number of seconds" >&2; exit 2; }
NOW="${OA_WATCH_NOW:-$(date +%s)}"
STATE_DIR="${OA_WATCH_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/openaether-audit-watch}"
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || { echo "✗ cannot use the state directory $STATE_DIR" >&2; exit 2; }
HOST="$(hostname 2>/dev/null || echo host)"

say() { # <message>: through every alert channel; returns 0 when at least one accepted it
  local msg="$1" sent=1
  if [ -n "${OA_WATCH_ALERT_URL:-}" ]; then
    # the URL is in a config file read from a pipe, the JSON body on stdin: neither is on a command line
    if jq -nc --arg t "$msg" '{text: $t}' |
       "$CURL" -K <(printf 'url = "%s"\nrequest = "POST"\nheader = "Content-Type: application/json"\nfail\nsilent\nmax-time = 20\ndata = @-\n' "$OA_WATCH_ALERT_URL") >/dev/null 2>&1; then sent=0
    else echo "  ⚠ the alert URL did not accept the message" >&2; fi
  fi
  if [ -n "${OA_WATCH_ALERT_CMD:-}" ]; then
    if printf '%s\n' "$msg" | bash -c "$OA_WATCH_ALERT_CMD" >/dev/null 2>&1; then sent=0; else echo "  ⚠ the alert command failed" >&2; fi
  fi
  return "$sent"
}
[ -n "${OA_WATCH_ALERT_URL:-}" ] || [ -n "${OA_WATCH_ALERT_CMD:-}" ] || {
  echo "✗ no alert channel: set OA_WATCH_ALERT_URL or OA_WATCH_ALERT_CMD (a watcher that cannot speak is not running)" >&2; exit 2; }

LOG="$(mktemp)"; trap 'rm -f "$LOG"' EXIT
"$CHECK" "$TFVARS" --sink "$SINK" --no-decrypt --max-age "$MAXAGE" >"$LOG" 2>&1; RC=$?
LAST="$(cat "$STATE_DIR/verdict" 2>/dev/null || echo ok)"; LAST_AT="$(cat "$STATE_DIR/alerted-at" 2>/dev/null || echo 0)"

if [ "$RC" -eq 0 ]; then
  if [ "$LAST" != ok ]; then say "✓ audit sink RECOVERED on $HOST (sink $SINK): the check is green again." || true; fi
  echo ok >"$STATE_DIR/verdict"; rm -f "$STATE_DIR/alerted-at"
  if [ -n "${OA_WATCH_HEARTBEAT_URL:-}" ]; then
    printf 'url = "%s"\nfail\nsilent\nmax-time = 20\n' "$OA_WATCH_HEARTBEAT_URL" | "$CURL" -K - >/dev/null 2>&1 ||
      echo "  ⚠ the heartbeat URL did not answer (the dead-man service will notice if this lasts)" >&2
  fi
  cat "$LOG"; exit 0
fi

KIND="FAILED"; [ "$RC" -eq 1 ] || KIND="COULD NOT RUN (exit $RC)"
echo "$KIND" >"$STATE_DIR/verdict"
cat "$LOG"
if [ "$LAST" = ok ] || [ ! -s "$STATE_DIR/alerted-at" ] || [ $((NOW - LAST_AT)) -ge "$REPEAT" ]; then   # no alerted-at: the last attempt never got through
  if say "✗ audit sink check $KIND on $HOST (sink $SINK, max age ${MAXAGE}s). Open the sink as the operator: scripts/ops/audit-sink-check.sh. Last lines:
$(tail -n 12 "$LOG" | cut -c1-300)"; then echo "$NOW" >"$STATE_DIR/alerted-at"
  else echo "✗ NO alert channel accepted the message" >&2; fi
fi
[ "$RC" -eq 1 ] && exit 1 || exit 2
