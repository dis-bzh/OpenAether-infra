#!/usr/bin/env bash
# The TLA+ models of formal/, checked by TLC over every ordering they allow. Two kinds of rows:
#   holds     the shipped behaviour: no reachable state breaks the invariants;
#   breaks    a known defect or limit put back in: TLC MUST find it, or the model proves nothing.
# Then the anchors: a model is about the scripts as they were read. When a line it stands for is gone or moved, this goes red: read
# docs/formal-models.md, correct the model, then the anchor. What the models cannot say (durations first of all) is on that page.
# Needs java and, once, the network (tla2tools.jar, pinned by checksum). Without java: skipped on a workstation, an error in CI.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }

echo "=== the scripts still do what the models say ==="
R=scripts/ops/rolling-replace.sh; G=scripts/lib/roll-gates.sh; D=scripts/ops/dr-restore-plan.sh
# <file> <what the model relies on> <fixed strings, in this order in the file>...
anchor() {
  local f="$1" what="$2" last=0 n p; shift 2
  for p in "$@"; do
    n="$(awk -v l="$last" -v p="$p" 'NR > l && index($0, p) { print NR; exit }' "$ROOT/$f")"
    [ -n "$n" ] || { bad "$f: $what (missing, or out of order: $p)"; return; }
    last="$n"
  done
  ok "$f: $what"
}
# shellcheck disable=SC2016  # literal source text
{
anchor "$R" "one control plane: stop, evict, destroy and create, configure, etcd, apiserver" \
  'stop_cp_gracefully "$node_name"' 'etcd_remove_member "$node_name"' 'saved_plan_apply "${node_name}-instance" "$t" "$i" "${#infra_targets[@]}" \' \
  'tofu apply (config) failed' 'wait_etcd_healthy "${#CP_IPS[@]}"' 'wait_apiserver_ready "$node_name"'
anchor "$R" "the loop: followers first, every apiserver, leadership, then the replacement" \
  'for j in $(cp_roll_order)' 'wait_apiservers_all_ready "$api_want"' 'forfeit_leadership "$j"' 'replace_node cp "$j"'
anchor "$R" "the pre-flight refuses a roll without every etcd member" 'if [[ $DEAD -eq 0 ]]; then' 'refusing to start a rolling replace on an unhealthy cluster'
anchor "$R" "a stop after the destroy names the command that is accepted" 'cluster-replace-node PROVIDER=${PROVIDER}' '--even-if-running --ip=${node_ip}' '(maintenance mode). ${way_out}'
anchor "$G" "the graceful stop needs every etcd healthy" 'cp_graceful_stop_refusal()' 'if (( healthy < total )); then'
anchor "$G" "etcd whole = the expected rows and ONE healthy member" 'wait_etcd_healthy()' "grep -cE ':2380'"
anchor "$D" "the order of the chain" 'STEPS=(artifacts cluster seedkey flux hold generation openbao shares resume dbs identity verify)'
anchor "$D" "the source generation is asked for, not guessed" 'run_generation()' '[ "$found" -ge 2 ] && [ -z "$SRCGEN" ]'
anchor "$D" "a stop after the raft restore resumes at shares" 'openbao_stop()' 'echo shares >"$WORK/resume-from"'
anchor "$D" "applications and backups wait for the databases, the parent comes last" "LATE_RE='^(identity|observability\$|backup-databases\$)'" 'grep -x "$PARENT_KS" "$HELD"'
}

echo "=== TLC ==="
if ! command -v java >/dev/null 2>&1; then
  [ -z "${CI:-}" ] || { bad "java is required in CI"; exit 1; }
  echo "  ~ SKIPPED: no java on this machine, the models were not checked"; [ "$FAIL" = 0 ]; exit
fi
# No renovate anchor: a new version needs its checksum changed by hand here, together.
TLA_VERSION=1.7.4
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
JAR="${TLA_JAR:-${XDG_CACHE_HOME:-$HOME/.cache}/openaether/tla2tools-$TLA_VERSION.jar}"
if [ ! -s "$JAR" ]; then
  mkdir -p "$(dirname "$JAR")"
  curl --retry 3 -fsSL "https://github.com/tlaplus/tlaplus/releases/download/v$TLA_VERSION/tla2tools.jar" -o "$JAR.part" && mv "$JAR.part" "$JAR" \
    || { bad "tla2tools.jar could not be downloaded"; exit 1; }
fi
echo "$TLA_SHA256  $JAR" | sha256sum -c - >/dev/null 2>&1 || { bad "$JAR has the wrong checksum: delete it"; exit 1; }

N=0
tlc() { # <holds|breaks> <what> <spec> "<invariants>" <constant=value>...
  local want="$1" what="$2" spec="$3" invs="$4" d x; shift 4
  N=$((N + 1)); d="$TMP/$(printf '%02d' "$N")"; mkdir "$d"; cp "$ROOT/formal/$spec.tla" "$d/"
  { echo "SPECIFICATION Spec"; echo "CHECK_DEADLOCK FALSE"; for x in $invs; do echo "INVARIANT $x"; done
    echo CONSTANTS; for x in "$@"; do echo "  ${x/=/ = }"; done; } >"$d/$spec.cfg"
  printf '%s\n%s\n%s\n' "$want" "$what" "$invs" >"$d/want"
  # its own java.io.tmpdir: TLC unpacks its standard modules there, and two runs would overwrite each other's
  while [ "$(jobs -rp | wc -l)" -ge "$(nproc)" ]; do wait -n; done
  ( cd "$d" && java -Djava.io.tmpdir="$d" -XX:+UseSerialGC -cp "$JAR" tlc2.TLC -nowarning -workers 1 -metadir "$d/states" -config "$spec.cfg" "$spec.tla" >out 2>&1 ) &
}
# The two shipped configurations; a row overrides what it changes (TLC refuses a constant given twice, so `with` replaces it).
with() { # <array name of the base> <override>...: prints the constants, one per line
  local -n base="$1"; local x o; shift
  for x in "${base[@]}"; do for o in "$@"; do [ "${o%%=*}" != "${x%%=*}" ] || x="$o"; done; printf '%s\n' "$x"; done
}
# shellcheck disable=SC2034  # read through the nameref
ROLL=('CP={c1, c2, c3}' MaxFaults=0 CreateMayFail=FALSE ApiGate=TRUE LeaderLast=TRUE LbCatchesUp=TRUE)
# shellcheck disable=SC2034
DR=(MaxRebuilds=3 'DbSource="pitr"' NewGeneration=TRUE ParentLast=TRUE HoldBackups=TRUE ExplicitSource=TRUE ResumeAtShares=TRUE ExecMayLie=FALSE)
row() { # <holds|breaks> <what> <base> "<invariants>" [override]...
  local want="$1" what="$2" base="$3" invs="$4" spec=ControlPlaneRoll c; shift 4
  [ "$base" = ROLL ] || spec=DisasterRecovery
  mapfile -t c < <(with "$base" "$@")
  tlc "$want" "$what" "$spec" "$invs" "${c[@]}"
}

ROLL_ALL="QuorumHolds ApiReachable NoForcedElection OneOutAtATime NoRestoreNeeded"
DR_ALL="CompleteMeansData SourceUntouched ArchiveStarts LoadIntoPristine LatestDumpIsUsable OneRaftRestore"
row holds  "roll, no fault: quorum, API, leadership, one node out at a time" ROLL "$ROLL_ALL"
row holds  "roll, no fault: the FIRST replacement leaves a serving backend in rotation, however late the balancer is" ROLL FirstReplacementReachable LbCatchesUp=FALSE
row holds  "roll, two faults and a refused machine: never two nodes out by the script, never a snapshot restore needed" ROLL "OneOutAtATime NoRestoreNeeded" MaxFaults=2 CreateMayFail=TRUE LbCatchesUp=FALSE
row holds  "roll with 5 control planes: quorum survives one fault" ROLL "QuorumHolds" 'CP={c1, c2, c3, c4, c5}' MaxFaults=1
row breaks "infra #42: without the apiserver gate a second node goes while the first is still an etcd learner" ROLL QuorumHolds ApiGate=FALSE
row breaks "infra #42: in index order the etcd leader is taken down" ROLL NoForcedElection LeaderLast=FALSE
row breaks "limit: with 3 control planes one more fault during a replacement stops the API" ROLL QuorumHolds MaxFaults=1
row breaks "limit: a balancer that has not re-added two rebuilt nodes has no serving backend at the third" ROLL ApiReachable LbCatchesUp=FALSE
row breaks "a roll that stopped after the destroy cannot be resumed by the same command" ROLL HintIsAccepted CreateMayFail=TRUE
for s in pitr dump; do
  row holds  "restore from $s, three rebuilds, abandoned at any step" DR "$DR_ALL" "DbSource=\"$s\""
done
row breaks "the highest generation taken as the source: an abandoned rebuild is restored and called complete" DR CompleteMeansData ExplicitSource=FALSE
row breaks "backup-databases released before the load: the newest dump is an empty database, restored and called complete" DR CompleteMeansData HoldBackups=FALSE 'DbSource="dump"' MaxRebuilds=1
row breaks "apps #153: archiving under the dead cluster's name" DR ArchiveStarts NewGeneration=FALSE MaxRebuilds=1
row breaks "infra #426: the parent Kustomization resumed before the load" DR LoadIntoPristine ParentLast=FALSE MaxRebuilds=1
row breaks "infra #436: a stop that resumes at openbao restores the snapshot twice" DR OneRaftRestore ResumeAtShares=FALSE MaxRebuilds=1
row breaks "limit, infra #436: kubectl exec fails after the restore took effect, and the chain restores again" DR OneRaftRestore ExecMayLie=TRUE MaxRebuilds=1
wait

for d in "$TMP"/[0-9]*; do
  { read -r want; read -r what; read -r invs; } <"$d/want"
  n="$(sed -nE 's/.* ([0-9]+) distinct states found.*/\1/p' "$d/out" | tail -n 1)"
  if [ "$want" = holds ]; then
    if grep -q 'No error has been found' "$d/out"; then ok "holds  ($n states) $what"; else bad "$what"; grep -vE '^$|^Picked' "$d/out" | tail -n 60; fi
  elif grep -qE "Invariant (${invs// /|}) is violated" "$d/out"; then
    ok "breaks ($(grep -c '^State [0-9]*:' "$d/out") steps) $what"
    [ -z "${TRACE:-}" ] || sed -n '/^State 1:/,$p' "$d/out"
  else bad "TLC no longer finds: $what"; tail -n 15 "$d/out"; fi
done
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
