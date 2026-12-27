#!/usr/bin/env bash
# Unit tests for the assertions that decide an upgrade run is GREEN, against a
# stub kubectl — same shape as test-rolling-replace.sh, one rung below the cloud.
#
# cluster-upgrade.sh is what turns "the apply returned" into "the cluster
# works", and every conclusion it reaches comes out of a
# kubectl query. The class of defect that cost 25 to 90 minutes of paid cloud
# time each on 2026-08-15 was never the cloud: it was a query that FAILED and a
# counter that read the failure as zero. `grep -c` on empty input prints 0, and
# nothing downstream can tell that apart from "every node is on the target".
#
# So the input that matters here is a failing query, not a passing one. Each
# scenario overrides one line of an all-green plan and asks what the script
# concludes from it.
#
# A defect PROVEN in a script under test is reported as KNOWN DEFECT and does
# not redden the suite: this file owns the tests, not the scripts. The day one
# starts holding, `defect_gone` fails so the expectation is promoted to a hard
# assertion. STRICT_DEFECTS=1 makes them fatal now.
#
# Verdicts: ✓ pass, ✗ fail, ⏱ hang (the run never returned, so nothing was
# proven), — skip (the check never ran), ! known defect. Only ✓ is green.
#
# Usage: test-cluster-checks.sh          (STRICT_DEFECTS=1, STRICT_SKIPS=1, RUN_TIMEOUT=<s>)
set -uo pipefail
# Hermetic: the real talos-image.sh asks for ~12 GiB of free disk before a build (E5); this test is not about the disk of the machine it runs on.
export OA_IMAGE_MIN_FREE_GIB=0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

REAL_SLEEP="$(command -v sleep)"; export REAL_SLEEP
REAL_KUBECTL="$(command -v kubectl || true)"

PASS=0 FAIL=0 KNOWN=0 SKIPPED=0 HUNG=0
# A run killed by the timeout comes back rc 124, and EVERY negative below is
# `[ "$RUN_RC" -ne 0 ]` — so a script that deadlocks scores as one that correctly
# refused. A hang proves nothing in either direction: it is its own verdict, and
# no conclusion drawn from a run that never returned may count as pass or fail.
RUN_HUNG=0 RUN_CMD=
hung() { printf '  \033[35m⏱\033[0m HANG %s\n' "$*"; HUNG=$((HUNG + 1)); }
from_hang() { # true (and reports) when the verdict comes from a run that never returned
  [ "$RUN_HUNG" = 1 ] || return 1
  hung "$1 — verdict void: '${RUN_CMD}' never returned, killed after ${RUN_TIMEOUT}s"
}
ok()   { from_hang "$*" && return 0; printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad()  { from_hang "$*" && return 0; printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
# Counted, because "27 passed" reads identical whether 0 or 20 of them ran.
skip() { printf '  \033[34m—\033[0m SKIP %s\n' "$*"; SKIPPED=$((SKIPPED + 1)); }
defect() { # a defect proven in the script under test, not fixed here
  from_hang "$*" && return 0
  printf '  \033[33m!\033[0m KNOWN DEFECT %s\n' "$*"
  KNOWN=$((KNOWN + 1)); [ "${STRICT_DEFECTS:-0}" = 1 ] && FAIL=$((FAIL + 1)); return 0
}
defect_gone() {
  from_hang "$*" && return 0
  printf '  \033[35m^\033[0m FIXED: %s — promote this to a hard assertion\n' "$*"; FAIL=$((FAIL + 1))
}

# --- the stubs ----------------------------------------------------------------
# One stub serves kubectl, task and flux, keyed on "<name> <argv>", so a single
# plan file drives a whole run. STUB_PLAN is "match<TAB>rc<TAB>stdout" lines; the
# first line whose match is a substring of the argv wins, no match = rc 1 and
# silence. In stdout, %% is a newline and @@ a tab (the plan is tab-delimited,
# and two of these queries legitimately return a tab-separated list).
cat >"$STUB_DIR/kubectl" <<'STUB'
#!/usr/bin/env bash
argv="$(basename "$0") $*"
printf '%s\n' "$argv" >>"${STUB_LOG:-/dev/null}"
# The labels a call was made with (the pre-upgrade safeguards pass them through the environment, not the argv).
[ -z "${SNAPSHOT_LABEL:-}${STATE_LABEL:-}" ] || printf 'labels SNAPSHOT_LABEL=%s STATE_LABEL=%s (for %s)\n' "${SNAPSHOT_LABEL:-}" "${STATE_LABEL:-}" "$argv" >>"${STUB_LOG:-/dev/null}"
# STUB_IMAGE_BUILD: `task image-build` runs that real talos-image.sh the way the
# Taskfile does, with its tofu, aws and curl stubbed, so its pin handling is real.
if [ -n "${STUB_IMAGE_BUILD:-}" ] && [[ $argv == "task image-build "* ]]; then
  for a in "$@"; do
    case "$a" in PROVIDER=*) p="${a#*=}" ;; VERSION=*) v="${a#*=}" ;; ENSURE=?*) e=--ensure ;; esac
  done
  PATH="${0%/*}/image-bin:$PATH" SCW_AWS_ACCESS_KEY_ID=STUB-AK SCW_AWS_SECRET_ACCESS_KEY=STUB-SK \
    OVH_AWS_ACCESS_KEY_ID=STUB-AK OVH_AWS_SECRET_ACCESS_KEY=STUB-SK \
    exec "$STUB_IMAGE_BUILD" "${p:-}" "${v:-}" ${e:+"$e"}
fi
# A manifest piped to `apply -f -` is kept, so a scenario can read what was applied.
case "$argv" in *"apply -f -"*) cat >>"${STUB_LOG:-/dev/null}.stdin" ;; esac
# STUB_PROXY_FAIL_AFTER=<n>: the Service proxy of the upgrade probe answers its first n requests (the plan says how) and fails every later
# one, as a pod that stops serving mid-upgrade does. The counter is per run.
if [ -n "${STUB_PROXY_FAIL_AFTER:-}" ] && [[ $argv == *"services/http:upgrade-probe"* ]]; then
  n=$(( $(cat "${STUB_LOG}.proxy" 2>/dev/null || echo 0) + 1 )); echo "$n" >"${STUB_LOG}.proxy"
  if [ "$n" -gt "$STUB_PROXY_FAIL_AFTER" ]; then echo "error: no endpoints available" >&2; exit 1; fi
fi
# STUB_BLOCK: the matching call hangs, so a scenario can interrupt a run mid-step.
if [ -n "${STUB_BLOCK:-}" ] && [[ $argv == *"$STUB_BLOCK"* ]]; then
  : >"${STUB_LOG}.blocked"; exec "$REAL_SLEEP" 30
fi
[ -f "${STUB_PLAN:-}" ] || exit 1
while IFS=$'\t' read -r match rc out; do
  [ -n "$match" ] || continue
  case "$argv" in
    *"$match"*)
      out="${out//%%/$'\n'}"; out="${out//@@/$'\t'}"
      # Results on stdout, diagnostics on stderr, like the real thing: a script
      # that reads an error message as data is exactly what we are hunting.
      if [ "${rc:-0}" = 0 ]; then
        [ -n "$out" ] && printf '%b\n' "$out"
      else
        [ -n "$out" ] && printf '%b\n' "$out" >&2
      fi
      exit "${rc:-0}"
      ;;
  esac
done <"$STUB_PLAN"
exit 1
STUB
chmod +x "$STUB_DIR/kubectl"

# A stub talosctl serving one ExtensionStatus: the SCHEMATIC the fleet runs.
# STUB_SCHEMATIC unset = the node cannot be asked, which is its own case. Like
# the real one it needs a talosconfig, and only the fake cluster's reaches it.
cat >"$STUB_DIR/talosctl" <<'STUB'
#!/usr/bin/env bash
cfg="${TALOSCONFIG:-}" prev=
for a in "$@"; do
  [ "$prev" = --talosconfig ] && cfg="$a"
  case "$a" in --talosconfig=*) cfg="${a#*=}" ;; esac
  prev="$a"
done
case "$*" in
  *"get extensions"*)
    [ "$cfg" = "${STUB_TALOSCONFIG:-}" ] || { echo "error: no talosconfig for this cluster" >&2; exit 1; }
    [ -n "${STUB_SCHEMATIC:-}" ] &&
      printf '{"spec":{"metadata":{"name":"schematic","version":"%s"}}}\n' "$STUB_SCHEMATIC"
    ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/talosctl"
ln -s kubectl "$STUB_DIR/task"
ln -s kubectl "$STUB_DIR/flux"
mkdir "$STUB_DIR/image-bin"
for t in tofu aws curl; do ln -s ../kubectl "$STUB_DIR/image-bin/$t"; done

# Time is the one thing a wait loop must not really spend here. Log the request,
# then yield briefly — a pure no-op spins cluster-upgrade's background probe hot.
cat >"$STUB_DIR/sleep" <<'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$1" >>"${STUB_LOG:-/dev/null}"
exec "$REAL_SLEEP" 0.02
STUB
chmod +x "$STUB_DIR/sleep"
export PATH="$STUB_DIR:$PATH"

STUB_PLAN="$STUB_DIR/plan"; export STUB_PLAN
STUB_LOG="$STUB_DIR/calls";  export STUB_LOG

# --- a fake repository root ----------------------------------------------------
# Both scripts derive ROOT from their own path, so a symlinked copy of the layout
# hands them fixture tfvars without going anywhere near envs/ — and still runs
# the real file, never a copy that can drift out of date.
PROVIDER=stubcloud ROLE=staging
GIT_REF='refs/tags/9.9.9-stub'
FAKE="$STUB_DIR/root"
CLUSTER="$FAKE/infrastructure/opentofu/cluster"
TFVARS="$CLUSTER/envs/${ROLE}-${PROVIDER}.tfvars"
mkdir -p "$FAKE/scripts/dev" "$FAKE/scripts/lib" "$CLUSTER/envs"
STUB_TALOSCONFIG="$(cd "$CLUSTER" && pwd)/talosconfig"; export STUB_TALOSCONFIG
ln -s "$ROOT/scripts/dev/cluster-upgrade.sh" "$FAKE/scripts/dev/cluster-upgrade.sh"
# cluster-upgrade chains into infra-verify at the end, which has to be reachable
# from the fake root or the all-green control dies on rc 127 — which is how this
# harness caught the verifier change five minutes after it was written.
ln -s "$ROOT/scripts/dev/infra-verify.sh" "$FAKE/scripts/dev/infra-verify.sh"
# Sourced by infra-verify, converge-versions and talos-image.sh.
ln -s "$ROOT/scripts/lib/common.sh" "$FAKE/scripts/lib/common.sh"
# Read by converge-versions' pair guard, which refuses when it cannot (#278).
ln -s "$ROOT/infrastructure/opentofu/cluster/version-support.json" "$CLUSTER/version-support.json"
UPGRADE="$FAKE/scripts/dev/cluster-upgrade.sh"
KEYFILE="$STUB_DIR/ssh-key-fixture"; : >"$KEYFILE"

# The versions cluster-upgrade upgrades TOWARD. Fictional on purpose: nothing in
# a fixture should read like a pin someone could copy into a real environment.
cat >"$CLUSTER/variables.tf" <<'TF'
variable "talos_installer_schematic_id" {
  default = "1111111111111111111111111111111111111111111111111111111111111111"
}
variable "talos_version" {
  default = "v0.0.2"
}
variable "kubernetes_version" {
  default = "v0.0.2"
}
TF

tfvars() { # <talos> <k8s> — rewrite the fixture env file
  cat >"$TFVARS" <<EOF
talos_version      = "$1"
kubernetes_version = "$2"
git_ref            = "$GIT_REF"
EOF
}
tfvars v0.0.1 v0.0.1

# --- driving a run -------------------------------------------------------------
plan() { : >"$STUB_LOG"; printf '%b' "$*" >"$STUB_PLAN"; }
RUN_TIMEOUT="${RUN_TIMEOUT:-30}"
# `timeout 0` means NO timeout: the knob that exists to catch hangs would silently
# switch the catching off, and a hang would go back to being the CI job's own.
[ "$RUN_TIMEOUT" -gt 0 ] 2>/dev/null ||
  { echo "RUN_TIMEOUT must be a positive integer (0 disables the hang guard)" >&2; exit 2; }
run() { # <cmd...> — RUN_OUT gets stdout+stderr, RUN_RC the status
  : >"$STUB_LOG"; rm -f "$STUB_LOG.stdin" "$STUB_LOG.proxy"; RUN_HUNG=0; RUN_CMD="$*"
  # To a file, not a pipe: cluster-upgrade leaves a background probe holding the
  # inherited stdout, and a command substitution would wait on it forever.
  # 30s is ten times the slowest scenario. -k: a script that swallows TERM must
  # still die here rather than become the CI job's own timeout.
  timeout -k 5 "$RUN_TIMEOUT" "$@" >"$STUB_DIR/out" 2>&1 && RUN_RC=0 || RUN_RC=$?
  # 124 = timed out, 137 = still there 5s after TERM. Nothing under test exits
  # with either on purpose, so both mean "it never returned".
  case "$RUN_RC" in 124 | 137) RUN_HUNG=1 ;; esac
  RUN_OUT="$(cat "$STUB_DIR/out")"
}
# A real run rewrites the pins, so every scenario starts from a fresh env file a
# patch below the target — otherwise the second one aborts on "upgrades nothing"
# and each assertion after it silently measures the wrong run.
upgrade() { tfvars v0.0.1 v0.0.1; run "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"; }
said()    { case "$RUN_OUT" in *"$1"*) return 0 ;; esac; return 1; }
called()  { grep -qF -- "$1" "$STUB_LOG"; }
# awk, not `grep -c`: this file exists because of what `grep -c` returns on input
# that never arrived.
# Keyed on the DURATION: cluster-upgrade's background probe sleeps 1 the whole
# run, and counting those made "it kept waiting" true of a loop that never ran.
slept() { awk -v d="${1:-}" '/^sleep /{ if (d == "" || $2 == d) n++ } END{print n+0}' "$STUB_LOG"; }
# Call order. A call that never happened reads as "never" on the left and
# "first thing" on the right, so an order check over a missing call fails.
first_at() { awk -v pat="$1" 'index($0,pat){n=NR; exit} END{print (n ? n : 999999)}' "$STUB_LOG"; }
last_at()  { awk -v pat="$1" 'index($0,pat){n=NR} END{print n+0}' "$STUB_LOG"; }

# Every query the tail of a clean upgrade makes, all answered green. Scenarios
# prepend the one line they want to change, because the first match wins.
# `task ` is stubbed because cluster-upgrade chains into `task cluster-verify`
# rather than calling the verifier directly — see the comment where it does.
VERIFY_OK='get --raw=/readyz\t0\tok\n'
VERIFY_OK+='get namespace flux-system\t1\tError from server (NotFound): namespaces "flux-system" not found\n'
VERIFY_OK+='get nodes --no-headers\t0\tnode-a Ready control-plane 9m v0.0.1%%node-b Ready <none> 9m v0.0.1\n'
VERIFY_OK+='k8s-app=cilium\t0\tcilium-aaaaa 1/1 Running 0 9m%%cilium-bbbbb 1/1 Running 0 9m\n'
VERIFY_OK+='task \t0\t\n'
# The service probe (#41): two schedulable nodes, a workload that rolls out and
# answers. Here because every real run deploys it before the first step.
VERIFY_OK+='spec.taints\t0\tNoSchedule%%%%\n'
VERIFY_OK+='get crd ciliumnetworkpolicies.cilium.io\t0\t\n'
VERIFY_OK+='apply -f -\t0\t\n'
VERIFY_OK+='rollout status deployment/upgrade-probe\t0\t\n'
VERIFY_OK+='services/http:upgrade-probe\t0\tupgrade-probe-aaaaa\n'
VERIFY_OK+='delete namespace upgrade-probe\t0\t\n'

# Nodes and kubelets already on the target, for cluster-upgrade.
# The fleet BEFORE the upgrade. cluster-upgrade now decides what to run by asking
# the cluster rather than by reading the tfvars — the tfvars is rewritten before
# the apply lands, so an interrupted run leaves it claiming a version nobody has,
# and the next run would skip that step for ever. The survey uses custom-columns
# so it is a different question from the jsonpath counters below, which is what
# lets one stub plan answer "v0.0.1 today" and "v0.0.2 afterwards" in one run.
SURVEY_PRE='task etcd-snapshot\t0\t\ntask backup-state\t0\t\n'
SURVEY_PRE+='custom-columns=V:.status.nodeInfo.kubeletVersion\t0\tv0.0.1%%v0.0.1\n'
SURVEY_PRE+='custom-columns=V:.status.nodeInfo.osImage\t0\tTalos (v0.0.1)%%Talos (v0.0.1)\n'

UPGRADE_OK="$SURVEY_PRE"
UPGRADE_OK+='nodeInfo.kubeletVersion\t0\tv0.0.2%%v0.0.2\n'
UPGRADE_OK+='nodeInfo.osImage\t0\tTalos (v0.0.2)%%Talos (v0.0.2)\n'

echo "=== cluster-upgrade: resolving the target, without a cluster ==="

tfvars v0.0.1 v0.0.1
plan "$VERIFY_OK"
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -eq 0 ] && said '+talos_version      = "v0.0.2"' && said '+kubernetes_version = "v0.0.2"'; } \
  && ok "the target comes from cluster/variables.tf and both pins are rewritten" \
  || bad "the dry run did not rewrite both pins (rc=$RUN_RC)"
grep -q 'v0.0.1' "$TFVARS" && ok "…on a COPY: the env file itself is untouched" \
  || bad "DRY_RUN=1 rewrote the real tfvars"
grep -q '^task ' "$STUB_LOG" && bad "the dry run called a task, and a task needs credentials" \
  || ok "…and calls no task, so it needs no credentials"

tfvars v0.0.2 v0.0.2
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -ne 0 ] && said 'upgrade nothing'; } \
  && ok "a run that would upgrade nothing FAILS instead of quietly passing" \
  || bad "a no-op upgrade ended green — indistinguishable from one that worked"

# SAME VERSION, DIFFERENT SCHEMATIC. The schematic carries the system extensions,
# so this is a real reinstall — and until 2026-08-19 every gate compared the
# version tag alone and called the fleet done. A fleet then sat on the image that
# broke OVH while its own config named the fixed one, reachable by no command.
tfvars v0.0.2 v0.0.2
# export, not a VAR=x prefix: that prefix does not reach the child of a shell
# function, so the stub answered nothing and the case tested itself.
export STUB_SCHEMATIC=2222222222222222222222222222222222222222222222222222222222222222
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
said 'DIFFERENT schematic' \
  && ok "a schematic change is seen even though the versions match" \
  || bad "a schematic change is invisible — it can be rolled out by no path"
said 'upgrade nothing' \
  && bad "it still called the fleet done" \
  || ok "…and the run is not refused as a no-op"
# The cluster's talosconfig, as the probes use its kubeconfig: not whatever
# cluster the caller's shell happens to point at.
: >"$STUB_DIR/another-cluster.talosconfig"
run env DRY_RUN=1 TALOSCONFIG="$STUB_DIR/another-cluster.talosconfig" "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
said 'DIFFERENT schematic' \
  && ok "…read with this cluster's talosconfig, not the one the caller exported" \
  || bad "an exported TALOSCONFIG for another cluster hid the schematic change"

# THE SAME SCHEMATIC must stay a no-op: a guard written for the pathological case
# and never run against the normal one has turned red on the happy path three
# times in this repository.
export STUB_SCHEMATIC=1111111111111111111111111111111111111111111111111111111111111111
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -ne 0 ] && said 'upgrade nothing'; } \
  && ok "a matching schematic is still nothing to do" \
  || bad "the schematic check fires when the fleet already matches"

# AND IT MUST NOT GUESS. No tunnel, no answer — say so rather than assume either way.
unset STUB_SCHEMATIC
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
said 'could not be read' \
  && ok "a schematic it could not read is reported, not assumed" \
  || bad "it stayed silent about a comparison it never made"

# THE DISAGREEMENT. An interrupted run rewrites the tfvars BEFORE the apply lands,
# so the file can claim a version no node is running — and the next run used to
# read that file, conclude the step was done, and skip it for ever. Here the
# tfvars says v0.0.2 and the fleet says v0.0.1: the cluster is the one that
# counts, so the run must PROCEED.
#
# This is the only scenario in this file where the two sources differ, and
# therefore the only one that can tell the fix from the bug: reverting
# cluster-upgrade to read the tfvars turns this red and nothing else.
tfvars v0.0.2 v0.0.2
plan "$SURVEY_PRE"
run env DRY_RUN=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -eq 0 ] && ! said 'upgrade nothing' && said 'read from the cluster'; } \
  && ok "a tfvars that claims the target is overruled by a fleet that does not run it" \
  || bad "a stale tfvars made the run skip an upgrade the cluster still needs (rc=$RUN_RC)"
tfvars v0.0.1 v0.0.1

echo
echo "=== cluster-upgrade: the two version counters ==="

tfvars v0.0.1 v0.0.1
plan "${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -eq 0 ] && said 'every kubelet on v0.0.2' && said 'every node on Talos v0.0.2' \
  && said 'plan empty after the upgrade'; } \
  && ok "an upgrade whose nodes report the target passes end to end" \
  || bad "the all-green upgrade control does not pass (rc=$RUN_RC)"
# The checkout holds one kubeconfig and talosconfig, whichever cluster wrote them.
[ "$(first_at "task kubeconfig ROLE=${ROLE} PROVIDER=${PROVIDER}")" -lt "$(first_at 'custom-columns=V:')" ] \
  && ok "…having fetched this cluster's kubeconfig and talosconfig before reading the fleet" \
  || bad "the fleet was read through whatever kubeconfig the checkout held"
called 'task image-build PROVIDER=stubcloud VERSION=v0.0.2 ENSURE=1' \
  && ok "the Talos image is ensured for the TARGET version" \
  || bad "task image-build was not called with the target version"
{ [ "$(first_at 'task image-build')" -lt "$(last_at 'task infra-apply')" ]; } \
  && ok "…before the apply that needs the image data source to resolve" \
  || bad "the image was ensured after the apply, which is the plan failure it exists to avoid"
# APPROVE=auto now, not `-- --yes`: one spelling of "do not ask me" across the whole
# repository instead of three (--yes, TF_CLI_ARGS_apply, and a prompt).
{ called 'APPROVE=auto -- --cp-only --upgrade' && called 'APPROVE=auto -- --workers-only --upgrade'; } \
  && ok "the roll is driven non-interactively with APPROVE=auto, control planes first" \
  || bad "the roll was not called with APPROVE=auto (an unattended lane would hang on its prompt)"

# --- the way back is secured BEFORE anything moves (#270) -----------------------
called "task etcd-snapshot PROVIDER=${PROVIDER} ROLE=${ROLE} KEY=${KEYFILE}" \
  && ok "an encrypted etcd snapshot is taken for this provider, role and key" || bad "no task etcd-snapshot call: $(grep -c . "$STUB_LOG") calls"
called "task backup-state PROVIDER=${PROVIDER} ROLE=${ROLE}" \
  && ok "…and the state is copied" || bad "no task backup-state call"
called "labels SNAPSHOT_LABEL=pre-upgrade STATE_LABEL= (for task etcd-snapshot" \
  && called "labels SNAPSHOT_LABEL= STATE_LABEL=pre-upgrade (for task backup-state" \
  && ok "…both labelled pre-upgrade, so no retention removes them" || bad "the labels did not reach the tasks: $(grep '^labels' "$STUB_LOG")"
{ [ "$(last_at 'task etcd-snapshot')" -lt "$(first_at 'task image-build')" ] \
  && [ "$(last_at 'task backup-state')" -lt "$(first_at 'task image-build')" ] \
  && [ "$(last_at 'task backup-state')" -lt "$(first_at 'services/http:upgrade-probe')" ] \
  && [ "$(last_at 'task backup-state')" -lt "$(first_at 'task infra-apply')" ]; } \
  && ok "…both before the image, the service probe and the first apply" || bad "a snapshot was taken after something had moved"
said 'way back secured' && ok "and the run says where they are" || bad "no 'way back secured' line"

tfvars v0.0.1 v0.0.1
plan "task etcd-snapshot\t1\ttunnels closed\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && said 'pre-upgrade etcd snapshot could not be taken' && said 'UPGRADE_SKIP_SNAPSHOT=1'; } \
  && ok "a snapshot that cannot be taken stops the run, naming the way to start without" || bad "the run went on without a snapshot (rc=$RUN_RC)"
called 'task infra-apply' && bad "an apply ran although the snapshot failed" || ok "…before any apply"
tfvars v0.0.1 v0.0.1
plan "task backup-state\t1\tno replica\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && said 'copy of the state could not be written'; } \
  && ok "a state copy that cannot be written stops the run as well" || bad "the run went on without a state copy (rc=$RUN_RC)"
called 'task infra-apply' && bad "an apply ran although the state copy failed" || ok "…before any apply"
tfvars v0.0.1 v0.0.1
plan "${UPGRADE_OK}${VERIFY_OK}"
run env UPGRADE_SKIP_SNAPSHOT=1 "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -eq 0 ] && said 'UPGRADE_SKIP_SNAPSHOT=1' && said 'nothing brings it back'; } \
  && ok "UPGRADE_SKIP_SNAPSHOT=1 starts anyway and says what that costs" || bad "the skip is silent or refused (rc=$RUN_RC)"
called 'task etcd-snapshot' && bad "a snapshot was taken although it was skipped" || ok "…and takes none"
tfvars v0.0.1 v0.0.1
plan "${UPGRADE_OK}${VERIFY_OK}"
upgrade

# --- and what it verifies at the end ------------------------------------------
# One verifier, because the release ships one floor. This asserts the chain is
# still made at all: an upgrade that skipped its verify would look identical up
# to here, which is how a broken cluster once passed for a working one.
plan "${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ said 'infrastructure floor' && called 'cluster-verify'; } \
  && ok "the upgrade ends by verifying against the infrastructure floor" \
  || bad "the upgrade never chained into cluster-verify"

plan "nodeInfo.kubeletVersion\t0\tv0.0.2%%v0.0.1\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && said 'still not on v0.0.2'; } \
  && ok "ONE stale kubelet fails the run after the bounded wait" \
  || bad "a stale kubelet passed (rc=$RUN_RC)"
[ "$(slept 10)" -ge 25 ] && ok "…having actually retried, not judged on the first read" \
  || bad "the kubelet wait did not retry"

plan "nodeInfo.osImage\t0\tTalos (v0.0.2)%%Talos (v0.0.1)\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && said 'not running Talos v0.0.2'; } \
  && ok "ONE node left on the old Talos fails the run" \
  || bad "a node still on the old Talos passed (rc=$RUN_RC)"

# The case both counters are built out of. kubectl fails, the pipeline yields no
# lines, `grep -cv … || true` prints 0, and 0 stale nodes reads as "all of them
# are on the target" — from a query that returned nothing at all.
plan "nodeInfo.kubeletVersion\t1\terror: unable to parse requirement\nnodeInfo.osImage\t1\terror: unable to parse requirement\n${VERIFY_OK}"
upgrade
# Promoted from KNOWN DEFECT on 2026-08-17. `grep -cvx <target>` over the output
# of a kubectl that answered nothing prints 0, and 0 stale nodes read as "every
# one of them is on the target" — so a dead apiserver certified both upgrades.
# Both counters now also count the nodes they SAW, and zero seen is fatal.
said 'every kubelet on v0.0.2' \
  && bad "'every kubelet on v0.0.2' announced after a FAILED node query — the counter concluded from nothing" \
  || ok "a failed node query does not announce 'every kubelet on the target'"
said 'every node on Talos v0.0.2' \
  && bad "'every node on Talos v0.0.2' announced after a FAILED node query — same counter, same nothing" \
  || ok "a failed node query does not announce 'every node on the target Talos'"
[ "$RUN_RC" -ne 0 ] \
  && ok "an upgrade that could not read a single node FAILS" \
  || bad "the upgrade ended green (rc=0) without one node version ever having been read"

echo
echo "=== cluster-upgrade: the service probe (#41) ==="

svc_line() { sed -nE 's/.*service probe: ([0-9]+) FAIL, ([0-9]+) BLIND in ([0-9]+) samples, longest outage ([0-9]+)s.*/\1 \2 \3 \4/p' <<<"$RUN_OUT" | tail -1; }
svc_cleaned() { # the namespace went, and the probe loop is no longer polling
  local a
  called 'delete namespace upgrade-probe' || return 1
  # Not "no request after the delete": one already in flight when the loop is
  # killed may still land, harmlessly. A loop still alive keeps adding lines.
  "$REAL_SLEEP" 0.2; a="$(grep -c 'services/http:upgrade-probe' "$STUB_LOG")"
  "$REAL_SLEEP" 0.3; [ "$(grep -c 'services/http:upgrade-probe' "$STUB_LOG")" = "$a" ]
}

plan "${UPGRADE_OK}${VERIFY_OK}"
upgrade
read -r s_fail s_blind s_total s_long <<<"$(svc_line)"
{ [ "$RUN_RC" -eq 0 ] && [ "${s_total:-0}" -gt 0 ] && [ "$s_fail" = 0 ] && [ "$s_long" = 0 ]; } \
  && ok "a green run reports the service probe: ${s_total} samples, 0 FAIL, longest outage 0s" \
  || bad "the service probe reported nothing usable on a green run (rc=$RUN_RC): '$(svc_line)'"
{ [ "$(first_at 'services/http:upgrade-probe')" -lt "$(first_at 'task infra-apply')" ] \
  && grep -q 'replicas: 2' "$STUB_LOG.stdin" && grep -q 'kind: PodDisruptionBudget' "$STUB_LOG.stdin"; } \
  && ok "…2 replicas and a PDB, polled before the first apply" \
  || bad "the probe workload was not deployed and polled before the upgrade started"
svc_cleaned && ok "…and deleted after the probe stopped" || bad "the probe workload was left behind on a green run"
# Infra #403: the platform denies all ingress, so the apiserver proxy needs a policy to reach the pod. Applied after the workload and before
# the first request (the entities Cilium gives the proxy's source are not established: all three are allowed, on the pod's port only).
{ grep -q 'kind: CiliumNetworkPolicy' "$STUB_LOG.stdin" && grep -q 'name: upgrade-probe-from-apiserver' "$STUB_LOG.stdin" \
  && grep -q 'namespace: upgrade-probe' "$STUB_LOG.stdin" && grep -q 'fromEntities: \[host, remote-node, kube-apiserver\]' "$STUB_LOG.stdin" \
  && grep -q 'port: "8080"' "$STUB_LOG.stdin" && [ "$(grep -c 'apply -f -' "$STUB_LOG")" = 2 ] \
  && [ "$(last_at 'apply -f -')" -lt "$(first_at 'services/http:upgrade-probe')" ]; } \
  && ok "…with a CiliumNetworkPolicy for its namespace that lets the control plane reach port 8080, applied before the first request" \
  || bad "the probe namespace got no ingress policy for the apiserver proxy: $(grep -c 'apply -f -' "$STUB_LOG") applies"
! said 'NOT MEASURING' && ok "…and a green run does not say it is not measuring" || bad "a green run claimed it was not measuring"

# A red final verify (a shared failure domain, #38) fails the run but loses no
# measurement: the apiserver probe reported after each step, the service probe on exit.
plan 'task cluster-verify\t1\t\n'"${UPGRADE_OK}${VERIFY_OK}"
upgrade
read -r s_fail s_blind s_total s_long <<<"$(svc_line)"
{ [ "$RUN_RC" -ne 0 ] && said '  probe: 0 FAIL in' && [ "${s_total:-0}" -gt 0 ] && ! said 'in place'; } \
  && ok "a red final verify fails the run after the apiserver and service probes reported" \
  || bad "a red final verify hid the outage measurement (rc=$RUN_RC): '$(svc_line)'"

# The Service stops answering while the apiserver does: reported, not gated. It answered once before the upgrade began (the check that
# the probe can measure at all), then never again.
export STUB_PROXY_FAIL_AFTER=1
plan "${UPGRADE_OK}${VERIFY_OK}"
upgrade
unset STUB_PROXY_FAIL_AFTER
read -r s_fail s_blind s_total s_long <<<"$(svc_line)"
{ [ "$RUN_RC" -eq 0 ] && [ "${s_fail:-0}" -gt 0 ] && [ "$s_fail" = "$s_total" ] && [ "$s_long" = "$s_fail" ] && ! said 'NOT MEASURING'; } \
  && ok "a Service that stops answering during the upgrade is counted: ${s_fail} FAIL, longest outage ${s_long}s — reported, not gated" \
  || bad "a dead Service was not counted as down (rc=$RUN_RC): '$(svc_line)'"

# Infra #403 (lab 25): the proxy never reaches the pod from the start, while the apiserver itself answers (a default-deny ingress). Before,
# that read "394 FAIL, 2 BLIND in 396 samples" for a Service that was never measured.
plan "services/http:upgrade-probe\t1\terror: no endpoints available\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -eq 0 ] && said 'NOT MEASURING' && [ -z "$(svc_line)" ] && called 'task infra-apply' && ! said 'service probe: 0 FAIL'; } \
  && ok "a pod the proxy cannot reach is reported as NOT MEASURING, with no FAIL count, and the upgrade goes on (reported, not gated)" \
  || bad "an unreachable probe pod was not named as not measuring (rc=$RUN_RC): '$(svc_line)' $(grep -i 'service probe' <<<"$RUN_OUT" | head -3)"
said 'default-deny' && said 'CiliumNetworkPolicy' \
  && ok "…and names the likely cause and the policy that fixes it" || bad "no cause named: $(grep -i 'service probe' <<<"$RUN_OUT" | head -3)"
[ "$(grep -c 'services/http:upgrade-probe' "$STUB_LOG")" = 15 ] && svc_cleaned \
  && ok "…it asks 15 times before the upgrade (the pre-check), never starts its polling loop, and the workload is still deleted" \
  || bad "the pre-check did not stop ($(grep -c 'services/http:upgrade-probe' "$STUB_LOG") requests) or left the workload behind"

# No Cilium (no CRD): no policy is applied, and nothing else changes.
plan "get crd ciliumnetworkpolicies.cilium.io\t1\terror: the server doesn't have a resource type\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
read -r s_fail s_blind s_total s_long <<<"$(svc_line)"
{ [ "$RUN_RC" -eq 0 ] && ! grep -q 'CiliumNetworkPolicy' "$STUB_LOG.stdin" && [ "$(grep -c 'apply -f -' "$STUB_LOG")" = 1 ] && [ "${s_total:-0}" -gt 0 ] && [ "$s_fail" = 0 ]; } \
  && ok "without the Cilium CRD no policy is applied (a CRD that is not there would fail the whole apply) and the probe measures as before" \
  || bad "no-Cilium cluster (rc=$RUN_RC): $(grep -c 'apply -f -' "$STUB_LOG") applies, '$(svc_line)'"

# Failure: a stale kubelet fails the run; the numbers and the cleanup must survive it.
plan "nodeInfo.kubeletVersion\t0\tv0.0.2%%v0.0.1\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && [ -n "$(svc_line)" ] && svc_cleaned; } \
  && ok "a failed run still reports the service probe and deletes its workload" \
  || bad "a failed run lost the service numbers or left the workload behind (rc=$RUN_RC)"

# The workload never comes up: nothing is measured, so nothing is upgraded.
plan "rollout status deployment/upgrade-probe\t1\terror: timed out\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && said 'never became ready' && ! called 'task infra-apply' \
  && called 'delete namespace upgrade-probe'; } \
  && ok "a probe workload that never becomes ready stops the run before any apply, and is deleted" \
  || bad "an unready probe workload did not stop the run cleanly (rc=$RUN_RC)"

# One schedulable node: a PDB there would hold the only worker's drain to its timeout.
plan "spec.taints\t0\tNoSchedule%%\n${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -eq 0 ] && said 'no PDB' && [ -s "$STUB_LOG.stdin" ] && ! grep -q PodDisruptionBudget "$STUB_LOG.stdin"; } \
  && ok "a single schedulable node gets no PDB, and the run says so" \
  || bad "a PDB was applied on a single schedulable node (rc=$RUN_RC)"

# Interrupt mid-step: TERM to the whole group, as Ctrl+C would send it.
plan "${UPGRADE_OK}${VERIFY_OK}"
tfvars v0.0.1 v0.0.1; rm -f "$STUB_LOG.blocked"; RUN_HUNG=0
STUB_BLOCK='task infra-apply' setsid "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE" >"$STUB_DIR/out" 2>&1 &
int_pid=$!
for _ in $(seq 1 200); do [ -f "$STUB_LOG.blocked" ] && break; "$REAL_SLEEP" 0.05; done
if [ ! -f "$STUB_LOG.blocked" ]; then
  kill -KILL -- "-$int_pid" 2>/dev/null; bad "the run never reached the blocked apply — the interrupt case tested nothing"
else
  kill -TERM -- "-$int_pid"; wait "$int_pid"; int_rc=$?
  { [ "$int_rc" -ne 0 ] && called 'delete namespace upgrade-probe'; } \
    && ok "an interrupted run (rc=$int_rc) still deletes the probe workload" \
    || bad "an interrupted run left the probe workload in the cluster (rc=$int_rc)"
fi
rm -f "$STUB_LOG.blocked"

echo
echo "=== cluster-upgrade: the Talos step through the REAL image lane ==="

# Above, `task image-build` always says yes, so what the upgrade hands the lane was invisible.
# Here it is the real talos-image.sh. It needs a provider it knows; the fixtures stay in the
# fake root, which has no schematic.yaml, so the Factory is never asked.
mkdir -p "$FAKE/scripts/bootstrap" "$FAKE/scripts/internal" "$FAKE/infrastructure/opentofu/talos-image"
for f in bootstrap/talos-image.sh internal/talos-version.sh; do
  ln -s "$ROOT/scripts/$f" "$FAKE/scripts/$f"
done
export STUB_IMAGE_BUILD="$FAKE/scripts/bootstrap/talos-image.sh"
PROVIDER=scaleway TFVARS="$CLUSTER/envs/${ROLE}-scaleway.tfvars"
IMAGE_OK='tofu \t0\t\naws \t0\t\n'

plan "${IMAGE_OK}${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -eq 0 ] && called 'tofu plan' && said 'every node on Talos v0.0.2'; } \
  && ok "the real lane builds the upgrade's own target" \
  || bad "the image lane refused the upgrade's own target (rc=$RUN_RC): $(grep -m1 'build targets' <<<"$RUN_OUT")"
called 'key=talos-image-scaleway-v0.0.2.tfstate' \
  && ok "…in that version's own state" || bad "the build did not use the target's own state key: $(grep -m1 '^tofu init' "$STUB_LOG")"

# Another cluster on this provider still pins the old version. One image per provider used to make
# that a refusal; each version has its own state now, so the old image is not in the build's way.
printf 'talos_version = "v0.0.1"\n' >"$CLUSTER/envs/other-scaleway.tfvars"
plan "${IMAGE_OK}${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -eq 0 ] && called 'tofu plan' && called 'cluster-roll' && ! said 'pins talos_version'; } \
  && ok "another cluster's pin on the old version no longer blocks the upgrade" \
  || bad "the upgrade was refused over another cluster's pin (rc=$RUN_RC): $(grep -m1 'pins' <<<"$RUN_OUT")"
grep -qE '^talos_version *= *"v0.0.1"' "$CLUSTER/envs/other-scaleway.tfvars" \
  && ok "…and that cluster's pin was not touched" || bad "the upgrade rewrote another cluster's tfvars"
rm -f "$CLUSTER/envs/"*-scaleway.tfvars

# A build that fails BEFORE its apply has published no image: a pin left on it would stop every plan of the
# cluster, so the script moves it back to the version whose image is untouched, and says so.
plan "tofu plan\t1\t\n${IMAGE_OK}${UPGRADE_OK}${VERIFY_OK}"
upgrade
{ [ "$RUN_RC" -ne 0 ] && ! called 'tofu apply' && said 'talos_version is back at "v0.0.1" in' && said "${ROLE}-scaleway.tfvars" \
  && grep -qE '^talos_version *= *"v0.0.1"' "$TFVARS"; } \
  && ok "a build that failed before its apply puts the pin back to the version it was, and says so" \
  || bad "a build that failed before its apply left the pin on an image that does not exist (rc=$RUN_RC): $(grep -m1 'image build failed' <<<"$RUN_OUT")"
rm -f "$CLUSTER/envs/"*-scaleway.tfvars

# A build that fails AFTER its apply: on OVH the stale image_id guard runs last. The pin moves back too, so
# that it agrees with the image_id still written beside it; the re-run finds the published image (ENSURE=1).
PROVIDER=ovh TFVARS="$CLUSTER/envs/${ROLE}-ovh.tfvars"
plan "tofu plan\t2\t\ntofu output -raw image_id\t0\timg-new\n${IMAGE_OK}${UPGRADE_OK}${VERIFY_OK}"
tfvars v0.0.1 v0.0.1; printf 'image_id = "img-old"\n' >>"$TFVARS"
run "$UPGRADE" "$PROVIDER" "$ROLE" "$KEYFILE"
{ [ "$RUN_RC" -ne 0 ] && called 'tofu apply' && said 'pins image_id = img-old' && said 'talos_version is back at "v0.0.1" in' \
  && grep -qE '^talos_version *= *"v0.0.1"' "$TFVARS"; } \
  && ok "a build that failed after its apply puts the pin back beside the image_id it still names" \
  || bad "a build that failed after its apply left talos_version and image_id on two versions (rc=$RUN_RC)"
rm -f "$CLUSTER/envs/"*-ovh.tfvars
unset STUB_IMAGE_BUILD
PROVIDER=stubcloud TFVARS="$CLUSTER/envs/${ROLE}-${PROVIDER}.tfvars"

echo
echo "=== cluster-upgrade: report_probe, the interruption budget ==="

RUN_HUNG=0  # nothing below concludes from a run(), so a prior hang must not void it
# Extracted rather than run: how many samples a background probe gets in a stub
# run is a timing accident, and the interesting input is a log that stayed empty.
eval "$(awk '/^report_probe\(\) \{/,/^\}/' "$ROOT/scripts/dev/cluster-upgrade.sh")"
# `fail` must ABORT, as it does in the script. Returning 1 instead lets the rest
# of the function run and the LAST test decide — which quietly reported a probe
# gate as broken while a fixed one was under test.
fail() { echo "✗ $*"; exit 1; }
probe_ok() { ( report_probe ) >/dev/null; }
# shellcheck disable=SC2034  # both are read by the extracted function
PROBE_LOG="$STUB_DIR/probe"; MAX_PROBE_FAILS=15

# The awk range above is a text match on the script's FORMATTING. When it misses
# — `report_probe () {`, a reindented brace — eval defines nothing, report_probe
# is "command not found", and `probe_ok && bad … || ok …` takes the GREEN branch
# on rc 127. So the extraction is asserted before anything is concluded from it.
if ! declare -F report_probe >/dev/null; then
  bad "report_probe could NOT be extracted from cluster-upgrade.sh — the checks below would have scored a pass from rc 127"
else
  # PROBE_STARTED is what lets report_probe tell a quick step from a dead probe.
  # Unset here would leave `elapsed` at the test shell's own uptime, so every
  # case below sets it deliberately — the sample floor is exercised, not dodged.
  PROBE_STARTED=$SECONDS   # elapsed 0: the floor is inert, as on a fast step
  printf 'ok\nok\nFAIL\nok\n' >"$PROBE_LOG"
  probe_ok && ok "3 samples, 1 FAIL, budget 15 → passes" || bad "a healthy probe failed"

  printf 'FAIL\n%.0s' {1..20} >"$PROBE_LOG"
  probe_ok && bad "20 FAIL against a budget of 15 passed" || ok "20 FAIL over a budget of 15 → fails"

  # The case that used to be a KNOWN DEFECT: an empty log gives longest=0, and
  # `[ 0 -le 15 ]` passes — a probe that never ran reported the API stayed up.
  : >"$PROBE_LOG"
  PROBE_STARTED=$(( SECONDS - 600 ))
  probe_ok && bad "an empty probe log passed after 600s — a probe that never ran proves nothing" \
    || ok "empty log over 600s → refuses to conclude"

  # …and the mirror: the floor must NOT punish a step that was simply quick.
  PROBE_STARTED=$SECONDS
  : >"$PROBE_LOG"
  probe_ok && ok "empty log over 0s → inert, a fast step is not a dead probe" \
    || bad "the sample floor fired on a step that had no time to sample — the guard turned on the happy path"

  # A live probe that is merely behind must still pass: 400 samples in 600s is
  # well above a quarter, and this is what a real run looks like.
  PROBE_STARTED=$(( SECONDS - 600 ))
  printf 'ok\n%.0s' {1..400} >"$PROBE_LOG"
  probe_ok && ok "400 samples over 600s → a healthy real-length run passes" \
    || bad "a healthy 600s run was rejected by the sample floor"
  unset PROBE_STARTED
fi

# BLIND = the apiserver was down too, so the Service could not be observed. It
# must count neither as downtime nor as recovery.
eval "$(awk '/^report_svc_probe\(\) \{/,/^\}/' "$ROOT/scripts/dev/cluster-upgrade.sh")"
if ! declare -F report_svc_probe >/dev/null; then
  bad "report_svc_probe could NOT be extracted from cluster-upgrade.sh"
else
  SVC_LOG="$STUB_DIR/svc-probe"
  printf '%s\n' '10:00:00 ok pod-a' '10:00:01 FAIL' '10:00:02 FAIL' '10:00:03 BLIND' \
    '10:00:04 FAIL' '10:00:05 ok pod-b' '10:00:06 FAIL' >"$SVC_LOG"
  got="$( (ROOT="$FAKE" SVC_STARTED=$SECONDS report_svc_probe) 2>&1)"
  case "$got" in
    *"4 FAIL, 1 BLIND in 7 samples, longest outage 3s, total downtime ~4s"*)
      ok "BLIND neither ends an outage nor counts as one: 4 FAIL, 1 BLIND, longest 3s" ;;
    *) bad "the service probe summary is wrong: $got" ;;
  esac
  : >"$SVC_LOG"
  ( ROOT="$FAKE" SVC_STARTED=$(( SECONDS - 600 )) report_svc_probe ) >/dev/null 2>&1 \
    && bad "an empty service log after 600s passed — a dead probe proves nothing" \
    || ok "an empty service log over 600s → refuses to conclude"
  got="$( (ROOT="$FAKE" SVC_MEASURING=0 SVC_STARTED=$(( SECONDS - 600 )) report_svc_probe) 2>&1)"; rc=$?
  { [ "$rc" = 0 ] && [[ "$got" == *"NOT MEASURING"* ]] && [[ "$got" != *"FAIL"* ]]; } \
    && ok "a probe that never started measuring says NOT MEASURING and makes no claim, instead of failing on its empty log" \
    || bad "the not-measuring report is wrong (rc=$rc): $got"
  unset SVC_LOG
fi
unset -f fail probe_ok; unset -f report_probe report_svc_probe 2>/dev/null || true

echo
echo "=== the jsonpath templates parse (real kubectl, no cluster) ==="

RUN_HUNG=0  # kubectl is driven directly here, not through run()
# The stub answers whatever the plan says, so it can never tell us the QUERY is
# wrong — and one of the 2026-08-15 defects was a filter kubectl cannot parse,
# which fails every time and returns nothing, which reads as "nothing wrong".
# `patch --local` runs the template through the same parser, offline.
if [ -z "$REAL_KUBECTL" ]; then
  skip "kubectl is not installed — the jsonpath templates went unchecked"
else
  cat >"$STUB_DIR/obj.yaml" <<'YAML'
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: fixture, namespace: flux-system}
spec: {suspend: true, ref: {name: refs/tags/9.9.9-stub}}
status:
  conditions: [{type: Ready, status: "True"}]
  nodeInfo: {kubeletVersion: v0.0.2, osImage: "Talos (v0.0.2)"}
YAML
  parses() { # <template> — true unless kubectl's jsonpath parser rejects it
    # Through a file, not a pipe: under pipefail the pipeline would report
    # kubectl's rc, not grep's, and every template would look accepted.
    "$REAL_KUBECTL" patch --local --type merge -f "$STUB_DIR/obj.yaml" -p '{}' \
      -o "jsonpath=$1" >/dev/null 2>"$STUB_DIR/jsonpath.err"
    ! grep -q 'error parsing jsonpath' "$STUB_DIR/jsonpath.err"
  }
  parses '{range .items[?(@.spec.suspend==true]}{end}' \
    && bad "an unterminated filter was accepted — this check cannot fail" \
    || ok "control: a malformed template IS rejected"
  templates() { # <file...> — every jsonpath template, whichever way it is quoted
    # Four shapes in the wild: single or double quotes, opening either before
    # the word jsonpath or after its `=`. An extractor that knows one of them is
    # blind to the rest and reports that blindness as "every template parses" —
    # the defect class this block exists for. What it cannot see, it cannot
    # check. (No literal template in this comment: check-jsonpath.sh reads it.)
    grep -ohE -e "jsonpath='[^']*'" -e "'jsonpath=[^']*'" "$@" |
      sed -E "s/^'?jsonpath='?//; s/'\$//"
    # A double-quoted shell string owns the backslash before " $ ` \ — strip
    # exactly those, so the template is what kubectl would receive. {"\n"} stays.
    grep -ohE -e 'jsonpath="(\\.|[^"\\])*"' -e '"jsonpath=(\\.|[^"\\])*"' "$@" |
      sed -E 's/^"?jsonpath="?//; s/"$//; s/\\(["$`\\])/\1/g'
  }
  # Read out of the scripts, so a template added tomorrow is covered too — and
  # from BOTH, cluster-idempotency.sh included.
  TPL_FILES=("$ROOT/scripts/dev/cluster-upgrade.sh"
    "$ROOT/scripts/dev/cluster-idempotency.sh")
  n_tpl=0
  while read -r tpl; do
    [ -n "$tpl" ] || continue
    n_tpl=$((n_tpl + 1))
    # A `$VAR` survives extraction as literal text, and kubectl ACCEPTS literal
    # text — so parsing it would mint a green tick for a template never read.
    if [[ $tpl =~ \$[A-Za-z_{] ]]; then
      skip "built from a shell variable, so it was never parsed: $tpl"; continue
    fi
    # `{range}` with no `{end}` PARSES and then prints nothing — the same "the
    # query came back empty, so nothing is wrong" class. It is also what a
    # template split over a line continuation looks like to the extractor.
    case "$tpl" in
      *'{range'*'{end}'*) ;;
      *'{range'*) bad "unterminated {range}: parses, selects nothing, reads as clean: $tpl"; continue ;;
    esac
    parses "$tpl" && ok "parses: ${tpl:0:56}…" || bad "kubectl cannot parse: $tpl"
  done < <(templates "${TPL_FILES[@]}" | sort -u)
  # A COVERAGE floor, not a zero floor: "> 0" still reads green when the extractor
  # sees five uses out of six. Count what the files ASK for and demand as many
  # back, so a quoting style nobody anticipated fails loudly instead of unchecked.
  n_used="$(grep -vhE '^[[:space:]]*#' "${TPL_FILES[@]}" | grep -ohE 'jsonpath[a-z-]*=' | grep -c . || true)"
  n_raw="$(templates "${TPL_FILES[@]}" | grep -c . || true)"
  { [ "$n_raw" -ge "$n_used" ] && [ "$n_tpl" -gt 0 ]; } \
    && ok "the extractor saw all ${n_used} jsonpath use(s): ${n_tpl} distinct template(s)" \
    || bad "the jsonpath extractor saw ${n_raw} of ${n_used} jsonpath use(s) — what it cannot see, it cannot check"
  # The filter itself, against data: parsing it is not selecting with it.
  got="$("$REAL_KUBECTL" patch --local --type merge -f "$STUB_DIR/obj.yaml" -p '{}' \
    -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  [ "$got" = True ] && ok "the Ready-condition filter selects the condition, not the first one" \
    || bad "the Ready-condition filter selected '$got'"
fi


# =============================================================================
# infra-verify: the fleet runs the versions the tfvars pin
#
# `cluster-up` writes the pinned installer image into the machine config and asks
# no node to upgrade, so a bumped pin leaves the fleet behind with an empty plan
# behind it — and the schematic check cannot see it, because a version bump does
# not change the schematic. Until this section existed, infra-verify.sh was
# symlinked into the fake root and never once executed: the only assertion about
# the verifier was that cluster-upgrade CALLED it.
#
# PROVIDER=local on purpose: that path skips every `tofu output` and `aws s3`, so
# the whole script is drivable by the stub kubectl alone.
# =============================================================================
echo
echo "=== infra-verify: the fleet runs the versions the config pins ==="

VERIFY_SH="$FAKE/scripts/dev/infra-verify.sh"
LOCAL_DIR="$FAKE/infrastructure/opentofu-local"
mkdir -p "$LOCAL_DIR"
: >"$LOCAL_DIR/kubeconfig"; : >"$LOCAL_DIR/talosconfig"
cat >"$LOCAL_DIR/variables.tf" <<'TFV'
variable "talos_version" {
  type    = string
  default = "v0.0.2"
}

variable "kubernetes_version" {
  type    = string
  default = "v0.0.2"
}
TFV

# Everything section 1 asks, answered green, so the run reaches the version
# section instead of timing out in the bounded waits above it.
BASE='get --raw=/readyz\t0\tok\n'
BASE+='get nodes -l node-role.kubernetes.io/control-plane\t0\tcp-a Ready control-plane 9m\n'
BASE+='k8s-app=cilium\t0\tcilium-a 1/1 Running%%cilium-b 1/1 Running\n'
BASE+='readyReplicas\t0\t1\n'
BASE+='get namespace flux-system\t1\tNotFound\n'
BASE+='get nodes --no-headers\t0\tnode-a Ready control-plane 9m%%node-b Ready <none> 9m\n'

verify_local() { run "$VERIFY_SH" local; }

# The COUNT, not the message. Turning `unk` into `ok` leaves the sentence
# identical — an assertion on the words alone survives that mutation, and did.
unk_count() { sed -E 's/\x1b\[[0-9;]*m//g' <<<"$RUN_OUT" |
                sed -nE 's/.*, ([0-9]+) could not be checked.*/\1/p' | tail -1; }

# --- both pins matched --------------------------------------------------------
plan 'osImage\t0\tTalos (v0.0.2)\n''kubeletVersion\t0\tv0.0.2\n'"$BASE"
verify_local
{ said 'every node runs the pinned Talos (v0.0.2)' && said 'every node runs the pinned Kubernetes (v0.0.2)'; } \
  && ok "a fleet on the pinned versions passes" \
  || bad "a fleet that matches its pins was not recognised as matching"

# --- the case this section exists for -----------------------------------------
# One patch behind, which is what a bumped tfvars and an un-rolled fleet look
# like. The schematic is untouched by a version bump, so nothing else sees it.
plan 'osImage\t0\tTalos (v0.0.1)\n''kubeletVersion\t0\tv0.0.2\n'"$BASE"
verify_local
{ said 'the fleet runs Talos v0.0.1, the config pins v0.0.2' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "a fleet a version behind its pin FAILS the run" \
  || bad "a version behind the pin passed — the drift cluster-up leaves is invisible"

# --- a roll that stopped half way ---------------------------------------------
# Neither "matches" nor "drifted": saying "drifted" here would send the operator
# to re-run an upgrade when the truth is that one is already half done.
plan 'osImage\t0\tTalos (v0.0.1)%%Talos (v0.0.2)\n''kubeletVersion\t0\tv0.0.2\n'"$BASE"
verify_local
{ said 'the fleet is MIXED on Talos' && said 'v0.0.1,v0.0.2'; } \
  && ok "a mixed fleet is named as mixed, not as drifted" \
  || bad "a half-finished roll reads as a plain version drift"

# --- the question could not be asked ------------------------------------------
# `unk`, never `ok`: a node query that FAILED once read as "everything is on the
# target" in this repository, which is the defect this whole file exists for.
plan 'osImage\t1\tError from server: connection refused\n''kubeletVersion\t0\tv0.0.2\n'"$BASE"
verify_local
{ said 'could not read the running Talos' && [ "$(unk_count)" -ge 1 ] \
  && ! said 'every node runs the pinned Talos'; } \
  && ok "an unanswered version query is UNCHECKED ($(unk_count) unknown), not a pass" \
  || bad "a failed node query read as a fleet on the target, or was not counted as unknown"

# --- Flux and the application load balancer follow what the config asks for ---
# Lab 11: a deploy_flux = true cluster, seeded, never got a green verify ("flux-system exists", "an application load balancer
# exists"), and the message called the red "expected until the Day-1 seeding". Asked for -> must be there; not asked -> must be absent.
OKPLAN='osImage\t0\tTalos (v0.0.2)\n''kubeletVersion\t0\tv0.0.2\n'
FLUX_UP='get ns flux-system\t0\tflux-system Active\n''wait --for=condition=Available\t0\tdeployment condition met\n'
plan "$FLUX_UP""$OKPLAN""$BASE"
run env TF_VAR_deploy_flux=true "$VERIFY_SH" local
{ said 'deploy_flux = true: flux-system exists and every Flux controller is Available' && ! said 'not a pure-infra cluster' && ! said 'was not installed'; } \
  && ok "deploy_flux = true and Flux up: the floor check passes" \
  || bad "a seeded deploy_flux = true cluster is not recognised: $RUN_OUT"
plan "$OKPLAN""$BASE"
run env TF_VAR_deploy_flux=true "$VERIFY_SH" local
{ said 'deploy_flux = true but there is no flux-system namespace' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "deploy_flux = true and no Flux FAILS (the install did not land)" \
  || bad "deploy_flux = true with no Flux passed: rc=$RUN_RC"
plan 'get ns flux-system\t0\tflux-system Active\n''wait --for=condition=Available\t1\ttimed out\n'"$OKPLAN""$BASE"
run env TF_VAR_deploy_flux=true "$VERIFY_SH" local
{ said 'a Flux controller is not Available' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "deploy_flux = true with a controller that is not Available FAILS" \
  || bad "a Flux install with a dead controller passed: rc=$RUN_RC"
plan "$FLUX_UP""$OKPLAN""$BASE"
run "$VERIFY_SH" local
{ said 'not a pure-infra cluster' && said 'deploy_flux is not true' && ! said 'until the Day-1 seeding' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "Flux present although deploy_flux is not true still FAILS, and the message no longer says it is expected" \
  || bad "an unrequested Flux passed, or the old 'expected until seeding' wording is back: $RUN_OUT"
plan "$OKPLAN""$BASE"
run "$VERIFY_SH" local
said 'no flux-system namespace — Talos and Cilium, as scoped' && ok "no Flux and none asked for: the infra-only floor passes" || bad "the default infra-only floor changed: $RUN_OUT"

# =============================================================================
# infra-verify: control planes across failure domains (#38)
#
# Three control planes in ONE zone passed as "HA": the verifier counted nodes and
# never asked where they sit. It now reads control_plane_zones from the state.
# Every section above runs PROVIDER=local, which skips each `tofu output`, so
# this is the first to run the topology branch: a stub `tofu` answers it.
#
# Asserted on the failure COUNT against a spread run, not on the exit code: the
# backup section has no fixture here and always adds one unknown.
# =============================================================================
echo
echo "=== infra-verify: control planes across failure domains ==="

TOFU_BIN="$STUB_DIR/tofu-bin"; mkdir "$TOFU_BIN"; ln -s ../kubectl "$TOFU_BIN/tofu"
tfvars v0.0.1 v0.0.1

# The verifier's tally line, by position: 1 passed, 2 failed, 3 could not be checked.
tally() { sed -E 's/\x1b\[[0-9;]*m//g' <<<"$RUN_OUT" |
            sed -nE 's/^([0-9]+) passed, ([0-9]+) failed, ([0-9]+) could not be checked.*/\'"$1"'/p' | tail -1; }

# <zones as the state holds them, "-" = the output does not exist> — the state and
# the cluster agree on the number of control planes, so only the zones differ.
zones_verify() {
  local zones="$1" n cps ips i
  if [ "$zones" = - ]; then n=3; else n="$(jq 'if type == "array" then length else 3 end' <<<"$zones")"; fi
  [ -n "${2:-}" ] && n="$2"
  cps="cp-1 Ready control-plane 9m"; ips='"ip1"'
  for ((i = 2; i <= n; i++)); do cps+="%%cp-$i Ready control-plane 9m"; ips+=",\"ip$i\""; done
  local zone_line='tofu output -json control_plane_zones\t0\t'"$zones"'\n'
  [ "$zones" = - ] && zone_line='tofu output -json control_plane_zones\t1\tError: Output not found\n'
  plan "$zone_line"'tofu output -json control_plane_private_ips\t0\t['"$ips"']\n'\
'tofu output -raw app_lb_ip\t0\tN/A\n''osImage\t0\tTalos (v0.0.1)\n''kubeletVersion\t0\tv0.0.1\n'\
'get nodes -l node-role.kubernetes.io/control-plane\t0\t'"$cps"'\n'"$BASE"
  run env PATH="$TOFU_BIN:$PATH" "$VERIFY_SH" "$PROVIDER" "$ROLE"
}

zones_verify '["z1","z2","z3"]'
BASE_PASS="$(tally 1)" BASE_FAIL="$(tally 2)" BASE_UNK="$(tally 3)"
{ said 'across 3 failure domains' && ! said 'share one failure domain'; } \
  && ok "three control planes in three zones are HA (baseline: ${BASE_FAIL} failed, ${BASE_UNK} unknown)" \
  || bad "a spread cluster was not reported as spread: $RUN_OUT"

zones_verify '["z1","z1","z1"]'
{ said '3 of 3 control planes share one failure domain' && ! said 'across' && [ "$(tally 2)" -eq $((BASE_FAIL + 1)) ]; } \
  && ok "three control planes in ONE zone FAIL the run" \
  || bad "an HA cluster in a single zone passed (failed=$(tally 2), spread run had ${BASE_FAIL})"

# Two zones clear the check, but a 2+1 split still loses etcd with its pair: a
# warning that names it, not a failure (the Scaleway run 0.1.0 rests on is 2+1).
zones_verify '["z1","z1","z2"]'
{ said '2 of 3 control planes sit in one of 2 failure domains' && ! said 'share one failure domain' \
    && [ "$(tally 1)" -eq "$BASE_PASS" ] && [ "$(tally 2)" -eq "$BASE_FAIL" ] && [ "$(tally 3)" -eq "$BASE_UNK" ]; } \
  && ok "a 2+1 split across two zones warns, and scores what the spread run scored" \
  || bad "a 2+1 split failed the run or said nothing (failed=$(tally 2), spread run had ${BASE_FAIL}): $RUN_OUT"

# The red line says what clears it, per provider.
for c in 'scaleway|node_distribution.scaleway.zones' 'ovh|node_distribution.ovh.availability_zones' \
         'proxmox|node_distribution.proxmox.node_names' 'outscale|2+ subregions in availability_zones'; do
  PROVIDER="${c%%|*}" zones_verify '["z1","z1","z1"]'
  grep 'share one failure domain' <<<"$RUN_OUT" | grep -qF "${c#*|}" \
    && ok "a shared failure domain on ${c%%|*} names what clears it" \
    || bad "the red line for ${c%%|*} does not name '${c#*|}': $RUN_OUT"
done

# Five nodes: quorum is 3, so 2+2+1 survives any one zone and 3+1+1 does not.
zones_verify '["z1","z1","z2","z2","z3"]'
{ said 'across 3 failure domains' && [ "$(tally 2)" -eq "$BASE_FAIL" ]; } \
  && ok "five control planes as 2+2+1 survive the loss of any zone" \
  || bad "a 2+2+1 split of five was refused (failed=$(tally 2), spread run had ${BASE_FAIL})"
zones_verify '["z1","z1","z1","z2","z3"]'
{ said '3 of 5 control planes sit in one of 3 failure domains' && ! said 'across' \
    && [ "$(tally 1)" -eq "$BASE_PASS" ] && [ "$(tally 2)" -eq "$BASE_FAIL" ]; } \
  && ok "five control planes as 3+1+1 are not called HA: three of five is a quorum" \
  || bad "a 3+1+1 split of five was called HA or failed (failed=$(tally 2))"

# One control plane is not HA at all, which is a warning of its own: it must not
# also be called a zone failure, and must not change the count.
zones_verify '["z1"]'
{ said 'NOT HA' && ! said 'failure domain' && [ "$(tally 2)" -eq "$BASE_FAIL" ]; } \
  && ok "one control plane is NOT HA, and is not also flagged for its zone" \
  || bad "a single control plane was judged on its zone (failed=$(tally 2), spread run had ${BASE_FAIL})"

# A list that cannot be trusted is UNCHECKED, never a pass: an older state has no
# such output, and a provider that reads nothing back yields empty or null names.
# Only the missing output is cured by an apply, so only it names one — and the
# command must be one the Taskfile accepts (a bare `infra-apply` refuses).
for c in '-|the output missing' '["z1","z2"]|a list shorter than the control planes' \
         '["z1","","z3"]|an empty zone name' '[null,"z1","z2"]|a null zone name' \
         'null|a null output'; do
  zones_verify "${c%%|*}" 3
  hint=false; said "task infra-apply PROVIDER=${PROVIDER} ROLE=${ROLE} PLAN=tfplan" && hint=true
  want=false; [ "${c%%|*}" = - ] && want=true
  { said 'control_plane_zones' && ! said 'across' && [ "$(tally 3)" -eq $((BASE_UNK + 1)) ] \
    && [ "$(tally 2)" -eq "$BASE_FAIL" ] && [ "$hint" = "$want" ]; } \
    && ok "${c#*|} is UNCHECKED ($(tally 3) unknown), not a pass" \
    || bad "${c#*|} was read as a placement, or named the wrong cure (failed=$(tally 2), unknown=$(tally 3), apply hint=$hint): $RUN_OUT"
done

# --- the application load balancer follows deploy_app_lb ---
applb_verify() { # <app_lb_ip answer> [env assignment…] — APPLIED=<json> adds the answer of `tofu output -json applied_switches`
  local ip="$1" sw=''; shift
  [ -n "${APPLIED:-}" ] && sw='tofu output -json applied_switches\t0\t'"$APPLIED"'\n'
  plan "$sw"'tofu output -raw app_lb_ip\t0\t'"$ip"'\n''tofu output -json control_plane_zones\t0\t["z1","z2","z3"]\n''tofu output -json control_plane_private_ips\t0\t["ip1","ip2","ip3"]\n'\
'osImage\t0\tTalos (v0.0.1)\n''kubeletVersion\t0\tv0.0.1\n''get nodes -l node-role.kubernetes.io/control-plane\t0\tcp-1 Ready control-plane 9m%%cp-2 Ready control-plane 9m%%cp-3 Ready control-plane 9m\n'"$BASE"
  run env PATH="$TOFU_BIN:$PATH" "$@" "$VERIFY_SH" "$PROVIDER" "$ROLE"
}
applb_verify 203.0.113.10 TF_VAR_deploy_app_lb=true
{ said 'deploy_app_lb = true: an application load balancer exists' && ! said 'exists and is billed'; } \
  && ok "deploy_app_lb = true and a load balancer in the state: passes" || bad "a wanted application load balancer is still a red: $RUN_OUT"
applb_verify 203.0.113.10 TF_VAR_deploy_app_lb=true TF_VAR_deploy_flux=false
said 'without deploy_flux' && ok "a wanted load balancer without Flux is a warning (nothing serves its NodePorts)" || bad "no warning for an app LB without Flux"
applb_verify N/A TF_VAR_deploy_app_lb=true
{ said 'deploy_app_lb = true but the state holds no application load balancer' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "deploy_app_lb = true and none in the state FAILS" || bad "a missing wanted load balancer passed"
applb_verify 203.0.113.10
{ said 'exists and is billed' && said 'deploy_app_lb is not true' && [ "$RUN_RC" -ne 0 ]; } \
  && ok "a load balancer nobody asked for still FAILS (a cluster that should be infra-only)" || bad "an unrequested application load balancer passed"
applb_verify N/A
said 'no application load balancer (deploy_app_lb is not true)' && ok "no load balancer and none asked for: passes" || bad "the default app-LB floor changed: $RUN_OUT"

# --- Flux and the application load balancer are judged on what was APPLIED (infra #354) ---
# The env file on disk may not be the one applied (a lab tfvars with another name, a file edited since): `tofu output applied_switches`
# is read FIRST. Without it the run is UNCHECKED, never a pass. The tally is read apart from the words: turning `unk` into `ok` leaves the
# sentence as it is.
APPLIED='{"deploy_flux":false,"deploy_app_lb":false}' applb_verify N/A
{ said 'match the config' && ! said 'differs'; } && U0="$(tally 3)" && F0="$(tally 2)" \
  && ok "(control) the applied switches and the config agree: said so (baseline: ${F0} failed, ${U0} unknown)" \
  || { U0=0 F0=0; bad "the applied switches were not read, or a match was reported as a difference: $RUN_OUT"; }
APPLIED='{"deploy_flux":false,"deploy_app_lb":true}' applb_verify 203.0.113.10
{ said 'deploy_app_lb = true: an application load balancer exists' && ! said 'exists and is billed' && said 'deploy_app_lb is true in the state'; } \
  && ok "an application load balancer the state says was asked for passes although the file is silent, and the difference is shown" \
  || bad "the applied deploy_app_lb did not win over the file: $RUN_OUT"
APPLIED='{"deploy_flux":true,"deploy_app_lb":false}' applb_verify N/A TF_VAR_deploy_flux=false
{ said 'deploy_flux = true but there is no flux-system namespace' && said 'deploy_flux was applied as true' && said 'deploy_flux is true in the state' && [ "$RUN_RC" -ne 0 ] && [ "$(tally 2)" -eq $((F0 + 1)) ]; } \
  && ok "applied deploy_flux = true and no Flux FAILS although the file says false: the file does not hide a missing install" \
  || bad "an applied Flux that is not there passed, or the file won: failed=$(tally 2), baseline ${F0}: $RUN_OUT"
APPLIED='{"deploy_flux":false,"deploy_app_lb":false}' applb_verify N/A TF_VAR_deploy_flux=true
{ said 'no flux-system namespace — Talos and Cilium, as scoped' && said 'deploy_flux is false in the state' && [ "$(tally 2)" -eq "$F0" ]; } \
  && ok "applied false, file true, no Flux: not a false red, and the file's claim is shown as a difference" \
  || bad "a file that is not the one applied still failed the run: failed=$(tally 2), baseline ${F0}: $RUN_OUT"
for c in '-|the output absent (a state written before it existed, or a backend that is not initialised)' \
         '{}|an empty object' 'null|a null output' '{"deploy_flux":"true","deploy_app_lb":false}|a string where a boolean belongs'; do
  if [ "${c%%|*}" = - ]; then APPLIED='' applb_verify N/A; else APPLIED="${c%%|*}" applb_verify N/A; fi
  { said 'could not read the applied deploy_flux and deploy_app_lb' && [ "$(tally 3)" -eq $((U0 + 1)) ] && [ "$(tally 2)" -eq "$F0" ] \
      && [ "$RUN_RC" -ne 0 ] && ! said 'match the config'; } \
    && ok "${c#*|} is UNCHECKED ($(tally 3) unknown), not a pass" \
    || bad "${c#*|} was read as an answer (failed=$(tally 2), unknown=$(tally 3), baseline ${F0}/${U0}): $RUN_OUT"
done
# The stub tofu above only returns what the case feeds it: it cannot tell that the real output maps each name to its own variable. A swapped
# mapping (deploy_flux = var.deploy_app_lb) would pass every case above and make cluster-verify judge Flux on the load balancer switch.
SWB="$(awk '/^output "applied_switches"/ { w = 1 } w { print } w && /^}/ { exit }' "$ROOT/infrastructure/opentofu/cluster/outputs.tf")"
{ grep -Eq '^[[:space:]]*deploy_flux[[:space:]]*=[[:space:]]*var\.deploy_flux[[:space:]]*$' <<<"$SWB" \
    && grep -Eq '^[[:space:]]*deploy_app_lb[[:space:]]*=[[:space:]]*var\.deploy_app_lb[[:space:]]*$' <<<"$SWB" && [ "$(grep -c 'var\.' <<<"$SWB")" = 2 ]; } \
  && ok "outputs.tf: applied_switches maps deploy_flux to var.deploy_flux and deploy_app_lb to var.deploy_app_lb (read as text; tofu was not run)" \
  || bad "outputs.tf: the applied_switches output does not map each switch to its own variable: $SWB"

# =============================================================================
# cluster-upgrade: the path across minors
#
# Kubernetes forbids skipping a minor on the way up, and Talos supports a WINDOW
# of Kubernetes minors — so a valid start and a valid end can be joined by a step
# that is neither. (1.12, 1.30) → (1.13, 1.36) taken Talos-first lands on
# (1.13, 1.30), below 1.13's floor of 1.31, and is refused at apply time — after
# the step before it has already landed on a paying cluster.
#
# The functions are sourced rather than driven through the script: the harness
# fixture pins v0.0.1/v0.0.2, which carries no minor semantics at all.
# =============================================================================
echo
echo "=== cluster-upgrade: the path across minors ==="

PATH_FNS="$STUB_DIR/pathfns.sh"
_a=$(grep -n '^SUPPORT_JSON=' "$ROOT/scripts/dev/cluster-upgrade.sh" | cut -d: -f1)
_b=$(awk -v a="$_a" 'NR>a && /^}$/ {n=NR} NR>a && /^TALOS_TO=/ {print n; exit}' "$ROOT/scripts/dev/cluster-upgrade.sh")
{ printf 'ROOT=%q\n' "$ROOT"; sed -n "${_a},${_b}p" "$ROOT/scripts/dev/cluster-upgrade.sh"; } > "$PATH_FNS"
# rc 127 from a failed extraction would make every negative below score a pass.
# shellcheck source=/dev/null
if source "$PATH_FNS" 2>/dev/null && declare -f version_path >/dev/null; then
  ok "the path functions were extracted and are callable"
else
  bad "could not extract version_path — every assertion below would be vacuous"
fi

CLIMB="$(version_path v1.12.7 v1.30.0 v1.13.9 v1.36.3 2>/dev/null)"
[ "$(printf '%s' "$CLIMB" | grep -c .)" = 7 ] \
  && ok "(1.12.7, 1.30.0) → (1.13.9, 1.36.3) is a 7-step climb" \
  || bad "expected 7 steps, got $(printf '%s' "$CLIMB" | grep -c .)"

# EVERY pair on the way, not just the ends. This is the whole point.
_bad=0
while read -r tv kv; do
  [ -n "$tv" ] || continue
  pair_ok "$tv" "$kv" || { _bad=$((_bad + 1)); }
done <<<"$CLIMB"
[ "$_bad" = 0 ] \
  && ok "…and every pair along it is inside the supported window" \
  || bad "${_bad} step(s) of the climb are pairs the guard would refuse"

# The first draft passed through v1.12.0 while the cluster ran v1.12.7 — a patch
# DOWNGRADE, commanded by a function whose job is to go up.
[ "$(printf '%s' "$CLIMB" | head -1 | awk '{print $1}')" = v1.12.7 ] \
  && ok "the minor it is already on keeps its patch — no downgrade on the way through" \
  || bad "step 1 moves Talos to $(printf '%s' "$CLIMB" | head -1 | awk '{print $1}'), off the running v1.12.7"

[ "$(version_path v1.13.8 v1.36.3 v1.13.9 v1.36.3 2>/dev/null)" = "v1.13.9 v1.36.3" ] \
  && ok "a patch bump is one step, not an empty list" \
  || bad "a patch-only move produced $(version_path v1.13.8 v1.36.3 v1.13.9 v1.36.3 2>/dev/null | tr '\n' '/')"

# Kubernetes alone, Talos held still — a real thing to want, and the ONLY route
# that consults a Talos minor's CEILING. Every climb that also moves Talos takes
# it first, so 1.12's k8s_max is never read on those: narrowing it to 31 changed
# nothing and looked like a weak test until this case existed.
_k8sonly="$(version_path v1.12.7 v1.30.0 v1.12.9 v1.35.0 2>/dev/null)"
{ [ "$(printf '%s' "$_k8sonly" | grep -c .)" = 5 ] \
  && [ "$(printf '%s' "$_k8sonly" | tail -1)" = "v1.12.9 v1.35.0" ]; } \
  && ok "Kubernetes 1.30 → 1.35 on a held Talos is five steps, up to the ceiling" \
  || bad "a Kubernetes-only climb to 1.12's ceiling produced $(printf '%s' "$_k8sonly" | tr '\n' '/')"

# On the MESSAGE, not just the verdict: without the guard the loop refuses a
# downgrade anyway, having tried and failed to climb — same exit code, and an
# operator told "no supported step out of 1.13" when they asked to go DOWN reads
# it as a broken map. The guard's whole value is the sentence.
_dn="$(version_path v1.13.9 v1.36.3 v1.12.7 v1.30.0 2>&1)"; _dnrc=$?
{ [ "$_dnrc" -ne 0 ] && grep -q 'goes DOWN' <<<"$_dn"; } \
  && ok "a downgrade is refused AS a downgrade, not as a dead end" \
  || bad "downgrade refused without saying so (rc=$_dnrc): ${_dn%%$'\n'*}"

# Refused BEFORE printing: a caller shown steps and then a refusal has been told
# to start something that cannot finish.
# Also on the message. The loop would refuse this on its own after climbing and
# failing, so the verdict alone does not distinguish "your target is not in the
# matrix" from "I got stuck somewhere on the way" — and only the first is true.
_out="$(version_path v1.12.7 v1.30.0 v1.99.0 v1.36.3 2>/dev/null)"; _rc=$?
_err="$(version_path v1.12.7 v1.30.0 v1.99.0 v1.36.3 2>&1 >/dev/null)"
{ [ "$_rc" -ne 0 ] && [ -z "$_out" ] && grep -q 'the TARGET' <<<"$_err"; } \
  && ok "an unreachable TARGET is named as such, with no steps printed" \
  || bad "refused without naming the target (rc=$_rc, steps=${_out:+yes}): ${_err%%$'\n'*}"

# And the control: the guard must refuse something, or it guards nothing.
pair_ok v1.13.9 v1.30.0 \
  && bad "1.13 + Kubernetes 1.30 accepted — below the floor of 1.31" \
  || ok "1.13 + Kubernetes 1.30 refused — the window is actually consulted"

# The dispatch across a real seven-step path. The harness fixture pins v0.0.1 on
# purpose — fictional, so nobody copies it into an environment — which means it
# carries no minor semantics and exercises exactly one step. walk_path is a
# function so this can feed it a path directly, with the two operations stubbed.
_wa=$(grep -n '^walk_path() {' "$ROOT/scripts/dev/cluster-upgrade.sh" | cut -d: -f1)
_wb=$(awk -v a="$_wa" 'NR>=a && /^}$/ {print NR; exit}' "$ROOT/scripts/dev/cluster-upgrade.sh")
eval "$(sed -n "${_wa},${_wb}p" "$ROOT/scripts/dev/cluster-upgrade.sh")"
declare -f walk_path >/dev/null \
  && ok "walk_path was extracted and is callable" \
  || bad "could not extract walk_path — the assertions below would be vacuous"
# walk_path reads and writes the pins through tfvar_get/tfvar_set, so they must exist before
# its first call. They used to be defined further down: every call above that point printed
# "command not found" (42 lines a run) and the pin writes it makes were silently skipped.
PINS="$STUB_DIR/pins"
tfvar_get() {
  local v; v="$(sed -nE "s/^$1=//p" "$PINS" 2>/dev/null)"
  if [ -n "$v" ]; then echo "$v"; elif [ "$1" = kubernetes_version ]; then echo v1.37.1; else echo v1.14.2; fi
}
tfvar_set() { { grep -v "^$1=" "$PINS" 2>/dev/null; echo "$1=$2"; } >"$PINS.n"; mv "$PINS.n" "$PINS"; }

CLIMB7="$(version_path v1.12.7 v1.30.0 v1.13.9 v1.36.3 2>/dev/null)"
upgrade_k8s_to()   { echo "k8s $1"; }
upgrade_talos_to() { echo "talos $1"; }
_seq="$(walk_path v1.12.7 v1.30.0 7 <<<"$CLIMB7" | grep -E '^(k8s|talos) ' | tr '\n' '|')"
_want='k8s v1.31.0|talos v1.13.9|k8s v1.32.0|k8s v1.33.0|k8s v1.34.0|k8s v1.35.0|k8s v1.36.3|'
[ "$_seq" = "$_want" ] \
  && ok "seven steps dispatch as one Kubernetes hop, then Talos, then five more" \
  || bad "dispatch order wrong: $_seq"

# An axis that does not move must not be touched. Talos appears once in that
# sequence, not seven times — re-applying an unchanged version would re-roll six
# nodes for nothing, six times over.
[ "$(grep -c '^talos ' <<<"$(walk_path v1.12.7 v1.30.0 7 <<<"$CLIMB7")")" = 1 ] \
  && ok "…and Talos is rolled once, not once per step" \
  || bad "Talos was dispatched $(grep -c '^talos ' <<<"$(walk_path v1.12.7 v1.30.0 7 <<<"$CLIMB7")") times"

# The within-step order is DEFENSIVE: version_path never emits a step that moves
# both axes, so nothing in a real climb observes it, and swapping the two lines
# changed no assertion. Feed it the step the builder cannot produce, and the
# choice becomes checkable — Kubernetes first, because it reboots nothing and so
# keeps the control-plane roll separate from the node roll.
upgrade_k8s_to()   { echo "k8s $1"; }
upgrade_talos_to() { echo "talos $1"; }
_both="$(walk_path v1.12.7 v1.30.0 1 <<<"v1.13.9 v1.31.0" | grep -E '^(k8s|talos) ' | tr '\n' '|')"
[ "$_both" = 'k8s v1.31.0|talos v1.13.9|' ] \
  && ok "a step moving both axes does Kubernetes first — the reboot-free one" \
  || bad "both-axis step dispatched as: $_both"

# The one that matters most. `printf … | walk_path` put the loop in a subshell,
# where a failing step exits the subshell and the run carries on to the next —
# measured, the harness went 35/8. A step that fails must stop the climb.
upgrade_k8s_to() { echo "k8s $1"; [ "$1" = v1.32.0 ] && { echo "BOOM" >&2; exit 1; }; return 0; }
_out="$( walk_path v1.12.7 v1.30.0 7 <<<"$CLIMB7" 2>/dev/null )" || true
{ grep -q 'k8s v1.32.0' <<<"$_out" && ! grep -q 'k8s v1.33.0' <<<"$_out"; } \
  && ok "a step that fails stops the climb instead of walking past it" \
  || bad "the climb continued after a failed step: $(tr '\n' '|' <<<"$_out")"
# The defect a real cluster found, and every stub above hid. Inside the loop
# `task cluster-roll` reaches ssh and talosctl, and BOTH READ STDIN — the same
# stdin the here-string feeds the loop. Measured on Scaleway 2026-08-21: the
# Talos roll of step 2 swallowed steps 3-7, the climb exited 0 announcing
# v1.36.3, and the cluster sat on v1.31.0 with every check green. A stub that
# drains stdin, as ssh does, reproduces it without a cloud.
upgrade_k8s_to()   { echo "k8s $1"; }
upgrade_talos_to() { echo "talos $1"; cat >/dev/null; }
_eat="$(walk_path v1.12.7 v1.30.0 7 <<<"$CLIMB7" | grep -cE '^(k8s|talos) ' || true)"
[ "$_eat" = 7 ] \
  && ok "a step that reads stdin cannot swallow the rest of the climb" \
  || bad "a stdin-reading step truncated the climb to ${_eat}/7 dispatches"

# An axis that does not move is pinned where it runs (#279). The stubs read the pin AT CALL TIME: an unset
# pin is the shipped default (Kubernetes v1.37.1), which Talos 1.13.9 refuses.
upgrade_k8s_to()   { echo "k8s $1 talos-pin=$(tfvar_get talos_version)"; }
upgrade_talos_to() { echo "talos $1 k8s-pin=$(tfvar_get kubernetes_version)"; }
: >"$PINS"
_pin="$(walk_path v1.13.9 v1.36.3 2 <<<$'v1.14.2 v1.36.3\nv1.14.2 v1.37.1' | grep -E '^(k8s|talos) ' | tr '\n' '|')"
[ "$_pin" = 'talos v1.14.2 k8s-pin=v1.36.3|k8s v1.37.1 talos-pin=v1.14.2|' ] \
  && ok "an unpinned Kubernetes is pinned to what runs while Talos moves, and Talos stays put while Kubernetes moves" \
  || bad "the non-moving axis was left at the default: $_pin"
printf 'kubernetes_version=v1.36.3\n' >"$PINS"
walk_path v1.13.9 v1.36.3 1 <<<'v1.14.2 v1.36.3' >/dev/null
[ "$(grep -c '^kubernetes_version=' "$PINS")" = 1 ] && [ "$(tfvar_get kubernetes_version)" = v1.36.3 ] \
  && ok "a pin that already says what runs is left alone" \
  || bad "an existing pin was rewritten or duplicated"

unset -f upgrade_k8s_to upgrade_talos_to walk_path tfvar_get tfvar_set
echo "=== converge-versions: the half of cluster-up that OpenTofu cannot do ==="

# Its own stub, because both reads ask the SAME question — `custom-columns` on the
# same field — so the shared plan cannot tell "before the roll" from "after" it.
# This one keys on whether a roll has happened, which is exactly the distinction
# the post-roll re-read exists to make.
mkdir -p "$FAKE/scripts/internal" "$STUB_DIR/conv"
ln -s "$ROOT/scripts/internal/converge-versions.sh" "$FAKE/scripts/internal/converge-versions.sh"
CONVERGE="$FAKE/scripts/internal/converge-versions.sh"
cat >"$STUB_DIR/conv/kubectl" <<'STUB'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >>"${STUB_LOG:-/dev/null}"
# Talos moves after a `cluster-roll`, Kubernetes moves after an `infra-apply` —
# they are two different commands now, so each field flips on its own trigger.
if grep -q 'cluster-roll' "${STUB_LOG:-/dev/null}" 2>/dev/null
  then t="${CONV_T_AFTER:-}"; else t="${CONV_T_BEFORE:-}"; fi
if grep -q 'infra-apply' "${STUB_LOG:-/dev/null}" 2>/dev/null
  then k="${CONV_K_AFTER:-}"; else k="${CONV_K_BEFORE:-}"; fi
case "$*" in
  *osImage*)        [ -n "$t" ] || exit 0; printf 'Talos (%s)\nTalos (%s)\n' "$t" "$t" ;;
  *kubeletVersion*) [ -n "$k" ] || exit 0; printf '%s\n%s\n' "$k" "$k" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$STUB_DIR/conv/kubectl"
cat >"$STUB_DIR/conv/task" <<'STUB'
#!/usr/bin/env bash
printf 'task %s\n' "$*" >>"${STUB_LOG:-/dev/null}"
STUB
chmod +x "$STUB_DIR/conv/task"

conv() { # <t-before> <k-before> <t-after> <k-after> [--check]
  : >"$STUB_LOG"
  CONV_OUT="$(PATH="$STUB_DIR/conv:$PATH" \
    CONV_T_BEFORE="$1" CONV_K_BEFORE="$2" CONV_T_AFTER="${3:-$1}" CONV_K_AFTER="${4:-$2}" \
    "$CONVERGE" "$PROVIDER" "$ROLE" "$KEYFILE" ${5:+--check} 2>&1)"; CONV_RC=$?
}
rolled() { grep -q "cluster-roll.*$1" "$STUB_LOG" 2>/dev/null; }

tfvars v0.0.2 v0.0.2

# The NORMAL case first. cluster-up leaves the fleet matching its pin, so this
# runs on every ordinary bring-up: if it rolled here it would re-roll every node
# of every healthy cluster, for ever.
conv v0.0.2 v0.0.2
{ [ "$CONV_RC" -eq 0 ] && ! rolled . ; } \
  && ok "a fleet already on the pin is not rolled" \
  || bad "an up-to-date fleet was rolled anyway (rc=$CONV_RC): $CONV_OUT"

conv v0.0.1 v0.0.1 v0.0.2 v0.0.2
{ [ "$CONV_RC" -eq 0 ] && rolled cp-only && rolled workers-only; } \
  && ok "a drifted fleet is rolled, control planes before workers" \
  || bad "the drift was not converged (rc=$CONV_RC): $CONV_OUT"

# The defect stage 3 found, one level up: the roll reporting success is the
# CLIENT talking. Ask the fleet again, and refuse to claim what it does not say.
conv v0.0.1 v0.0.1 v0.0.1 v0.0.1
{ [ "$CONV_RC" -ne 0 ] && grep -q 'after the roll' <<<"$CONV_OUT"; } \
  && ok "a roll that did not move the fleet fails instead of announcing success" \
  || bad "a roll that changed nothing was reported as converged (rc=$CONV_RC)"

# One axis at a time. The scenario above lags on BOTH, so the Talos check alone
# catches it and the Kubernetes one can be deleted with every assertion still
# green — measured, it survived the mutation. These two isolate each branch.
conv v0.0.1 v0.0.1 v0.0.2 v0.0.1
{ [ "$CONV_RC" -ne 0 ] && grep -q 'Kubernetes v0.0.1' <<<"$CONV_OUT"; } \
  && ok "…and a Kubernetes-only lag is caught on its own" \
  || bad "a Kubernetes-only lag survived the post-roll re-read (rc=$CONV_RC): $CONV_OUT"

conv v0.0.1 v0.0.1 v0.0.1 v0.0.2
{ [ "$CONV_RC" -ne 0 ] && grep -q 'Talos v0.0.1' <<<"$CONV_OUT"; } \
  && ok "…and a Talos-only lag is caught on its own" \
  || bad "a Talos-only lag survived the post-roll re-read (rc=$CONV_RC): $CONV_OUT"

conv v0.0.1 v0.0.1 v0.0.2 v0.0.2 --check
{ [ "$CONV_RC" -eq 0 ] && ! rolled . && grep -q 'does not match' <<<"$CONV_OUT"; } \
  && ok "--check reports the drift before the approval and rolls nothing" \
  || bad "--check rolled something or said nothing (rc=$CONV_RC): $CONV_OUT"

# The defect found on 2026-08-24: a Kubernetes-only lag used to call
# `cluster-roll --upgrade` unconditionally, which only ever runs `talosctl
# upgrade` — the wrong mechanism for a version that moves through the machine
# config alone. Assert on the MECHANISM, not on rolling-replace.sh's own
# happen-to-be-harmless no-op: the Talos roll must not be invoked at all when
# only Kubernetes lags, and the reverse.
applied() { grep -q 'infra-apply' "$STUB_LOG" 2>/dev/null; }

# Talos ALREADY on the pin, only Kubernetes lags — the case that used to call
# cluster-roll unconditionally for a version that never moves through a roll.
conv v0.0.2 v0.0.1 v0.0.2 v0.0.2
{ [ "$CONV_RC" -eq 0 ] && applied && ! rolled cp-only && ! rolled workers-only; } \
  && ok "a Kubernetes-only lag applies the config and never calls the Talos roll" \
  || bad "a Kubernetes-only lag touched the roll (rc=$CONV_RC): $CONV_OUT"

# Kubernetes ALREADY on the pin, only Talos lags.
conv v0.0.1 v0.0.2 v0.0.2 v0.0.2
{ [ "$CONV_RC" -eq 0 ] && rolled cp-only && rolled workers-only && ! applied; } \
  && ok "a Talos-only lag rolls and never calls infra-apply on its own" \
  || bad "a Talos-only lag skipped the roll or applied redundantly (rc=$CONV_RC): $CONV_OUT"


# A fleet nobody could read is not a converged fleet. Before the apply that is
# normal and silent; after it, claiming anything would be the original defect.
conv "" ""
{ [ "$CONV_RC" -ne 0 ] && grep -q 'UNKNOWN' <<<"$CONV_OUT"; } \
  && ok "an unreadable fleet is refused, not called converged" \
  || bad "an unreadable fleet did not stop the run (rc=$CONV_RC): $CONV_OUT"

conv "" "" "" "" --check
[ "$CONV_RC" -eq 0 ] \
  && ok "…but before the apply, no cluster to read is not an error" \
  || bad "--check failed with no cluster yet (rc=$CONV_RC): $CONV_OUT"

echo
printf '%s passed, %s failed, %s hung, %s skipped, %s known defect(s) in the scripts under test\n' \
  "$PASS" "$FAIL" "$HUNG" "$SKIPPED" "$KNOWN"
{ [ "$KNOWN" -eq 0 ] || [ "${STRICT_DEFECTS:-0}" = 1 ]; } ||
  printf 'known defects are reported, not fixed: this file owns the tests. STRICT_DEFECTS=1 makes them fatal.\n'
RC=0
echo "=== no script pipes aws into grep -q: under pipefail the SIGPIPE reads as 'not found' ==="
# infra-verify did, against a replica holding several objects, and failed 2 runs in 6 with the replica present.
PIPED="$(grep -rnE '^[^#]*aws[^|#]*\|[[:space:]]*grep[[:space:]]+-q' "$ROOT/scripts" --include='*.sh' | grep -v '/dev/test-' || true)"
[ -z "$PIPED" ] && ok "no aws call is piped into grep -q" || bad "aws piped into grep -q (capture the output first): ${PIPED:0:240}"
# The same race inside the harnesses: `printf "$out" | grep -q` loses when grep exits on the first chunk and printf takes the
# SIGPIPE, which pipefail reads as "not found" — one test-clea assertion failed that way with the needle on its first line.
PIPED2="$(grep -nE '(printf|echo)[^|#]*\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*q' "$ROOT"/scripts/dev/test-*.sh "$ROOT"/scripts/clea/*.sh | grep -v 'test-cluster-checks.sh' || true)"
[ -z "$PIPED2" ] && ok "no harness pipes a captured output into grep -q (a here-string has no pipe to break)" || bad "captured output piped into grep -q: ${PIPED2:0:240}"

echo "=== Scaleway: a network built before the subnet pin keeps its subnet (the pin must not replace it) ==="
# Planning the pin over a 0.1.0 network replaced it and every node's private NIC; a mocked plan cannot show it (an
# override cannot set the block field), so the two lines that prevent it are pinned here, and a real climb shows the rest.
SCWNET="$(awk '/resource "scaleway_vpc_private_network" "this"/,/^}/' "$ROOT/infrastructure/opentofu/modules/providers/scw/network.tf")"
grep -qE 'ignore_changes[[:space:]]*=[[:space:]]*\[ipv4_subnet\]' <<<"$SCWNET" \
  && ok "the private network ignores changes to ipv4_subnet" || bad "the Scaleway private network no longer ignores ipv4_subnet: an existing cluster's network would be replaced"
grep -q 'from = local.scw_subnet_in_use' "$ROOT/infrastructure/opentofu/modules/providers/scw/security.tf" \
  && ! grep -q 'local.scw_cluster_subnet' "$ROOT/infrastructure/opentofu/modules/providers/scw/security.tf" \
  && ok "the node security rules follow the subnet in use, not the pinned constant" || bad "a Scaleway security rule uses the pinned constant: an adopted network's mesh would be cut"

echo "=== the bastion cloud-init renders, with SSH-CA off, the bytes 0.1.0 shipped ==="
# user_data forces replacement on OVH and Outscale: a comment edit replaced the bastion mid-apply of an upgrade,
# killed the Talos tunnels with it and failed phase 2 (measured on OVH, 2026-10-06). The hash is 0.1.0's render.
if command -v tofu >/dev/null 2>&1; then
  BASTION_TPL="$ROOT/infrastructure/opentofu/modules/providers/_shared/bastion-cloud-init.yaml.tftpl"
  # No stdin and a timeout: CI's tofu is wrapped, and `tofu console` waited on a stdin the wrapper never closes (15 min).
  mkdir -p "$STUB_DIR/bastion-render"
  cat >"$STUB_DIR/bastion-render/main.tf" <<TF
output "sha" { value = sha256(templatefile("$BASTION_TPL", {ssh_keys = ["k"], bastion_user = "bastion", private_cidr = "10.0.0.0/24", extra_packages = [], extra_write_files = [], extra_runcmd = [], ssh_ca_public_key = "", ssh_ca_principals = "", baseline = {enabled = false, audit_logging = true, restrict_ssh_source = false, time_servers = [], revoked_keys = []}, admin_ip = [], admins = {}, egress = {mode = "legacy", dns_servers = [], ntp_servers = []}})) }
TF
  BASTION_SHA="$(cd "$STUB_DIR/bastion-render" && timeout 120 tofu apply -auto-approve -input=false -no-color </dev/null >/dev/null 2>&1 && tofu output -raw sha </dev/null 2>/dev/null)"
  [ "$BASTION_SHA" = 1f09a8566681c3e4f3e6c5dde34060a3c1509aa6e0b4db0ad7dc295479637c47 ] \
    && ok "the default render is 0.1.0's, byte for byte" \
    || bad "the default bastion render changed (${BASTION_SHA:-no answer}): every OVH/Outscale bastion is replaced on upgrade — keep the default bytes, or update this hash AND the CHANGELOG upgrade notes"
else
  skip "tofu not installed: the bastion render was not compared"
fi

echo "=== bastion_baseline reaches the cloud-init of all four providers ==="
# A root-level tofu test cannot read a child module's user_data, so the wiring is pinned here: the root passes the variable
# to each module, each module declares it with the same keys, and each templatefile call hands the template what it reads.
for prov in scw:scaleway ovh:ovh outscale:outscale proxmox:proxmox; do
  m="${prov%%:*}"; r="${prov##*:}"
  MODDIR="$ROOT/infrastructure/opentofu/modules/providers/$m"
  grep -qE '^[[:space:]]*baseline[[:space:]]*=[[:space:]]*var\.bastion_baseline$' "$MODDIR/bastion.tf" \
    && grep -qE '^[[:space:]]*admin_ip[[:space:]]*=[[:space:]]*var\.admin_ip$' "$MODDIR/bastion.tf" \
    && ok "$m: the template call passes baseline and admin_ip" || bad "$m: bastion.tf does not hand baseline/admin_ip to the template"
  grep -q 'restrict_ssh_source' "$MODDIR/variables.tf" && grep -q 'revoked_keys' "$MODDIR/variables.tf" \
    && ok "$m: declares bastion_baseline with its keys" || bad "$m: variables.tf lacks bastion_baseline"
  awk -v want="\"$r\"" '/^module "/ {inmod = 0} $0 ~ "bastion_ssh_keys = lookup\\(var.bastion_ssh_keys, " want {found = 1; getline; if ($0 ~ /bastion_baseline = var.bastion_baseline/) ok = 1} END {exit !(found && ok)}' "$ROOT/infrastructure/opentofu/cluster/main.tf" \
    && ok "$m: cluster/main.tf passes bastion_baseline" || bad "$m: cluster/main.tf does not pass bastion_baseline"
done

echo "=== bastion_admins and bastion_internet_egress reach the cloud-init of all four providers ==="
# Same wiring pin as bastion_baseline above: the template needs both variables, and a call that forgets one fails a real deploy.
for prov in scw:scaleway ovh:ovh outscale:outscale proxmox:proxmox; do
  m="${prov%%:*}"
  MODDIR="$ROOT/infrastructure/opentofu/modules/providers/$m"
  grep -qE '^[[:space:]]*admins[[:space:]]*=[[:space:]]*var\.bastion_admins$' "$MODDIR/bastion.tf" \
    && grep -qE '^[[:space:]]*egress[[:space:]]*=[[:space:]]*var\.bastion_internet_egress$' "$MODDIR/bastion.tf" \
    && ok "$m: the template call passes admins and egress" || bad "$m: bastion.tf does not hand admins/egress to the template"
  grep -q 'variable "bastion_admins"' "$MODDIR/variables.tf" && grep -q 'variable "bastion_internet_egress"' "$MODDIR/variables.tf" \
    && ok "$m: declares bastion_admins and bastion_internet_egress" || bad "$m: variables.tf lacks bastion_admins/bastion_internet_egress"
  awk -v want="$m" '/^module "/ { gsub(/"/, "", $2); cur = $2 } cur == want && /bastion_admins[[:space:]]*= var.bastion_admins/ { a = 1 } cur == want && /bastion_internet_egress[[:space:]]*= var.bastion_internet_egress/ { e = 1 } cur == want && /bastion_ssh_ca_public_key[[:space:]]*= var.bastion_ssh_ca_public_key/ { c = 1 } cur == want && /bastion_ssh_ca_principals[[:space:]]*= var.bastion_ssh_ca_principals/ { p = 1 } END { exit !(a && e && c && p) }' "$ROOT/infrastructure/opentofu/cluster/main.tf" \
    && ok "$m: cluster/main.tf passes admins, egress and the SSH CA" || bad "$m: cluster/main.tf does not pass bastion_admins/bastion_internet_egress/bastion_ssh_ca_*"
done
grep -q 'admins' "$ROOT/infrastructure/opentofu-feint/main.tf" && grep -q 'egress' "$ROOT/infrastructure/opentofu-feint/main.tf" \
  && ok "the Feint lane renders the same template with both variables" || bad "opentofu-feint/main.tf does not pass admins/egress"

echo "=== what the new variables render ==="
if command -v tofu >/dev/null 2>&1; then
  render_bastion() { # <extra template vars as HCL> — the rendered cloud-config on stdout
    cat >"$STUB_DIR/bastion-render/main.tf" <<TF
output "r" { value = templatefile("$BASTION_TPL", merge({ssh_keys = ["k"], bastion_user = "bastion", private_cidr = "10.0.0.0/24", extra_packages = [], extra_write_files = [], extra_runcmd = [], ssh_ca_public_key = "", ssh_ca_principals = "", baseline = {enabled = false, audit_logging = true, restrict_ssh_source = false, time_servers = [], revoked_keys = []}, admin_ip = [], admins = {}, egress = {mode = "legacy", dns_servers = [], ntp_servers = []}}, { $1 })) }
TF
    (cd "$STUB_DIR/bastion-render" && timeout 120 tofu apply -auto-approve -input=false -no-color </dev/null >/dev/null 2>&1 && tofu output -raw r </dev/null 2>/dev/null)
  }
  R_DEF="$(render_bastion '')"
  R_ADM="$(render_bastion 'admins = { alice = { ssh_keys = ["ssh-ed25519 AAAAa alice"] } }, ssh_ca_public_key = "ssh-ed25519 AAAACA ca"')"
  R_CLO="$(render_bastion 'egress = {mode = "closed", dns_servers = ["192.0.2.53"], ntp_servers = ["192.0.2.123"]}')"
  grep -q 'PermitOpen \*:6443 \*:50000 \*:8200' <<<"$R_DEF" && grep -q 'tcp dport { 80, 443 } accept' <<<"$R_DEF" && ! grep -q '^  - name: alice' <<<"$R_DEF" && ! grep -q 'auth_principals/alice' <<<"$R_DEF" \
    && ok "default: 8200 and 80/443 stay, no operator account (and the hash above pins every other byte)" || bad "the default render changed"
  grep -q '^  - name: alice' <<<"$R_ADM" && grep -q 'path: /etc/ssh/authorized_keys.d/alice' <<<"$R_ADM" && grep -q 'path: /etc/ssh/auth_principals/alice' <<<"$R_ADM" \
    && ok "an operator gets an account, an authorized_keys file and (with a CA) a principals file" || bad "bastion_admins did not render an account"
  ! grep -q 'tcp dport { 80, 443 }' <<<"$R_CLO" && ! grep -q '8200' <<<"$R_CLO" && grep -q 'ip daddr 10.0.0.0/24 tcp dport { 6443, 50000 } accept' <<<"$R_CLO" \
    && grep -q 'ip daddr { 192.0.2.53 } udp dport 53 accept' <<<"$R_CLO" && grep -q 'ip daddr { 192.0.2.123 } udp dport 123 accept' <<<"$R_CLO" && ! grep -qE '^[[:space:]]*udp dport 53 accept' <<<"$R_CLO" \
    && ok "closed: no 80/443, no 8200, the cluster ports on the subnet, DNS and NTP pinned" || bad "the closed render is not the reviewed one"
  grep -qE 'dpkg --purge --force-depends .*\bwget\b' <<<"$R_CLO" && ! grep -qE 'apt-get purge|dpkg --purge' <<<"$R_DEF" && ! grep -qE 'apt-get purge' <<<"$R_CLO" \
    && ok "closed: the offline purge list holds wget (the image ships it); the default render purges nothing" || bad "closed does not purge wget, or the default render purges"
  ! grep -q 'unattended-upgrades' <<<"$(awk '/^packages:/,/^write_files:/' <<<"$R_CLO")" && grep -q 'apt-daily-upgrade.timer' <<<"$R_CLO" && ! grep -q 'enable --now unattended-upgrades' <<<"$R_CLO" \
    && ok "closed: no update tooling is installed or enabled (patching is replacing the bastion)" || bad "closed still installs or enables unattended-upgrades"
  # Closed egress forces audit_logging off (variables.tf), and the journal needs no package: lab 11 found bastion-logs-pull.sh
  # unable to read it because the drop-in and the groups were inside the audit conditional. cloud-init 22.2+ also calls
  # `sudo: false` deprecated ("degraded"); the baseline render says `null`, the default render keeps the released bytes.
  R_NOAUD="$(render_bastion 'baseline = {enabled = true, audit_logging = false, restrict_ssh_source = false, time_servers = [], revoked_keys = []}, admins = { alice = { ssh_keys = ["ssh-ed25519 AAAAa alice"] } }, egress = {mode = "closed", dns_servers = ["192.0.2.53"], ntp_servers = ["192.0.2.123"]}')"
  grep -q 'path: /etc/systemd/journald.conf.d/50-bastion.conf' <<<"$R_NOAUD" && grep -q 'Storage=persistent' <<<"$R_NOAUD" \
    && grep -q 'usermod -aG adm,systemd-journal bastion' <<<"$R_NOAUD" && grep -q 'mkdir -p /var/log/journal' <<<"$R_NOAUD" \
    && ! grep -q '^  - auditd' <<<"$R_NOAUD" && ! grep -q 'enable --now auditd' <<<"$R_NOAUD" && ! grep -q '/etc/audit/rules.d' <<<"$R_NOAUD" \
    && ok "baseline without audit_logging: persistent journal and journal groups are there, auditd is not" \
    || bad "baseline with audit_logging=false lost the persistent journal or the journal groups (or kept auditd): bastion-logs-pull.sh cannot read it"
  [ "$(grep -c '^    sudo: null' <<<"$R_NOAUD")" = 2 ] && ! grep -q 'sudo: false' <<<"$R_NOAUD" && grep -q '^    sudo: false' <<<"$R_DEF" \
    && ok "sudo: null for the baseline accounts (cloud-init 22.2+), sudo: false kept in the default render" \
    || bad "the sudo key is wrong: baseline accounts need null (deprecated false makes cloud-init degraded), the default must keep false"
else
  skip "tofu not installed: the new bastion variables were not rendered"
fi

[ "$FAIL" -eq 0 ] || RC=1
  # Zero failures is also what a harness that never asserted reports.
  [ "$PASS" -gt 0 ] || { printf 'NOT green: no assertion ran at all.\n'; RC=1; }
# A hang is red on its own: it means an assertion never got an answer to judge.
[ "$HUNG" -eq 0 ] || { printf 'NOT green: %s verdict(s) came from a run that never returned.\n' "$HUNG"; RC=1; }
# An assertion that did not run has proven nothing, so a run with skips is not
# "all passed" however many passed. Soft by default (kubectl may be absent).
[ "$SKIPPED" -eq 0 ] || {
  printf 'NOT fully green: %s check(s) were SKIPPED and proved nothing. STRICT_SKIPS=1 makes them fatal.\n' "$SKIPPED"
  [ "${STRICT_SKIPS:-0}" = 1 ] && RC=1
}
exit "$RC"
