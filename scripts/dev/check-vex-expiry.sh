#!/usr/bin/env bash
# Enforces the VEX rule of docs/supply-chain.md: every statement carries ONE `Expires: YYYY-MM-DD`
# in status_notes (or action_statement), at most 90 days after the statement's own timestamp, and
# not in the past. An expired exemption must be re-read or dropped, never left to hide a CVE.
#
# Date-driven, so it is in neither `task lint` nor `task test` (red with no commit): it runs daily in
# repo-settings.yml, and `task preflight` takes it with --warn. OA_VEX_TODAY=YYYY-MM-DD sets the clock.
# Exit 0 ok, 1 expired / over-long / missing date, 2 file unreadable.
# Usage: check-vex-expiry.sh [--warn] [--soon DAYS] [FILE]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WARN=0; SOON=14; FILE="$ROOT/.vex/openaether-infra.openvex.json"
while [ $# -gt 0 ]; do
  case "$1" in
    --warn) WARN=1; shift ;;
    --soon) SOON="${2:?--soon needs a number of days}"; shift 2 ;;
    -*)     echo "✗ unknown argument: $1 — usage: check-vex-expiry.sh [--warn] [--soon DAYS] [FILE]" >&2; exit 2 ;;
    *)      FILE="$1"; shift ;;
  esac
done

exec python3 - "$FILE" "$WARN" "$SOON" <<'PY'
import datetime as dt, json, os, re, sys

path, warn, soon = sys.argv[1], sys.argv[2] == "1", int(sys.argv[3])
try:
    doc = json.load(open(path))
    stmts = doc["statements"]
except (OSError, ValueError, KeyError) as e:
    print(f"✗ cannot read the statements of {path}: {e}", file=sys.stderr); sys.exit(2)

today = dt.date.fromisoformat(os.environ["OA_VEX_TODAY"]) if os.environ.get("OA_VEX_TODAY") else dt.date.today()
bad, near = [], []
for s in stmts:
    name = s.get("vulnerability", {}).get("name", "?")
    text = " ".join(str(s.get(k, "")) for k in ("status_notes", "action_statement"))
    dates = re.findall(r"Expires:\s*(\d{4}-\d{2}-\d{2})", text)
    if len(dates) != 1:
        bad.append(f"{name}: {len(dates)} `Expires:` dates, exactly one is required"); continue
    try:
        exp = dt.date.fromisoformat(dates[0])
        start = dt.date.fromisoformat(str(s.get("timestamp", ""))[:10])
    except ValueError:
        bad.append(f"{name}: unreadable Expires or timestamp"); continue
    if (exp - start).days > 90:
        bad.append(f"{name}: expires {exp}, {(exp - start).days} days after its timestamp {start} (limit 90)")
    if exp < today:
        bad.append(f"{name}: expired on {exp} — re-read it and renew, or drop the statement")
    elif (exp - today).days <= soon:
        near.append(f"{name}: expires {exp} ({(exp - today).days} days)")

for n in near: print(f"⚠ {n}")
for b in bad: print(f"✗ {b}", file=sys.stderr)
if bad:
    sys.exit(0 if warn else 1)
print(f"✓ {len(stmts)} VEX statement(s) of {os.path.basename(path)} current on {today}")
PY
