#!/usr/bin/env bash
# Unit tests for check-vex-expiry.sh: throwaway VEX files, clock injected. The real file is asserted to
# PARSE only (rc != 2): whether it is expired today is for the daily workflow, not for this harness.
set -uo pipefail
unset OA_VEX_TODAY
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GATE="$ROOT/scripts/dev/check-vex-expiry.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
[ -x "$GATE" ] || { echo "✗ $GATE is missing or not executable — this harness would grade nothing" >&2; exit 1; }

vex() { # <timestamp> <notes>
  python3 -c 'import json,sys; json.dump({"statements":[{"vulnerability":{"name":"CVE-X"},"timestamp":sys.argv[1],"status_notes":sys.argv[2]}]}, open(sys.argv[3],"w"))' "$1" "$2" "$TMP/v.json"
}
run() { # <today> [args]: rc of the gate
  local d="$1"; shift
  OA_VEX_TODAY="$d" "$GATE" "$@" "$TMP/v.json" >"$TMP/out" 2>&1; echo $?
}
expect() { # <label> <want rc> <got rc>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want rc $2, got $3: $(tr '\n' ' ' <"$TMP/out"))"; fi
}

vex 2026-11-15T00:00:00Z "Expires: 2027-01-09. note";                expect "current statement passes" 0 "$(run 2026-12-04)"
vex 2026-11-15T00:00:00Z "Expires: 2027-01-09. note";                expect "expiry day itself passes" 0 "$(run 2027-01-09)"
vex 2026-11-15T00:00:00Z "Expires: 2027-01-09. note";                expect "day after expiry fails" 1 "$(run 2027-01-10)"
vex 2026-11-15T00:00:00Z "Expires: 2027-01-09. note";                expect "--warn turns expiry into rc 0" 0 "$(run 2027-01-10 --warn)"
vex 2026-11-15T00:00:00Z "Expires: 2027-01-09. note"; run 2027-01-01 >/dev/null
grep -q "⚠" "$TMP/out" && ok "a statement near its date warns" || bad "no warning within 14 days"
vex 2026-11-15T00:00:00Z "Expires: 2027-03-01. note";                expect "more than 90 days after timestamp fails" 1 "$(run 2026-12-04)"
vex 2026-11-15T00:00:00Z "no date here";                             expect "missing date fails" 1 "$(run 2026-12-04)"
vex 2026-11-15T00:00:00Z "Expires: 2027-01-01. Expires: 2027-01-02"; expect "two dates fail" 1 "$(run 2026-12-04)"
echo "{" >"$TMP/v.json";                                             expect "broken JSON is rc 2" 2 "$(run 2026-12-04)"
rc=$(OA_VEX_TODAY=2026-12-04 "$GATE" >/dev/null 2>&1; echo $?); [ "$rc" != 2 ] && ok "the real file parses" || bad "the real VEX file does not parse"

echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
