#!/usr/bin/env bash
# scripts/ops/dr-restore-plan.sh (task dr-restore-plan), offline: the recovery chain in order with a check after each step, against a
# stateful kubectl double (testdata/fake-kubectl-dr.py) and stub task/restic/talosctl. Dry-run runs nothing; --execute needs the cluster
# name; a failing check stops the chain; no secret reaches argv, the output or the double's call log; the timing report is written.
# What this cannot show: that the real kubectl, restic, talosctl and OpenBao do what the doubles do (docs/disaster-recovery.md says what
# is proven). SUT overrides the script (mutants).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUT="${SUT:-$ROOT/scripts/ops/dr-restore-plan.sh}"
TMP="$(mktemp -d)"; trap '[ -n "${KEEP:-}" ] || rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
chk() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
command -v python3 >/dev/null || { echo "python3 is required"; exit 2; }

# The script derives its root from its own path: a copy in a tree that has the real lib and an envs sandbox.
mkdir -p "$TMP/tree/scripts/ops" "$TMP/tree/scripts/lib" "$TMP/tree/infrastructure/opentofu/cluster/envs" "$TMP/bin"
cp "$SUT" "$TMP/tree/scripts/ops/dr-restore-plan.sh"; cp "$ROOT"/scripts/lib/*.sh "$TMP/tree/scripts/lib/"
DR="$TMP/tree/scripts/ops/dr-restore-plan.sh"
cat >"$TMP/tree/infrastructure/opentofu/cluster/envs/management-scaleway.tfvars" <<'TF'
cluster_name = "oa-test"
environment = "prod"
bucket_suffix = "zz"
deploy_flux = false
s3_primary_endpoint = "https://s3.fr-par.scw.cloud"
s3_primary_region = "fr-par"
s3_replica_endpoint = "https://s3.gra.io.cloud.ovh.net"
s3_replica_region = "gra"
node_distribution = {
  scaleway = {
    control_planes = 3
    workers        = 3
  }
}
TF
export OA_ENVS_DIR="$TMP/tree/infrastructure/opentofu/cluster/envs"
cp "$OA_ENVS_DIR/management-scaleway.tfvars" "$TMP/tfvars.orig"

# stubs
cp "$ROOT/scripts/dev/testdata/fake-kubectl-dr.py" "$TMP/bin/kubectl"; chmod +x "$TMP/bin/kubectl"
cat >"$TMP/bin/task" <<'STUB'
#!/usr/bin/env bash
echo "task $*" >>"$FAKE_DR/calls.log"
case "$1" in
  restore-artifacts)
    for a in "$@"; do case "$a" in OUT=*) o="${a#OUT=}"; mkdir -p "$o"; echo "apiVersion: v1" >"$o/kubeconfig"; echo "context: x" >"$o/talosconfig" ;; esac; done ;;
  cluster-up) [ -z "${FAKE_FAIL_CLUSTER:-}" ] || exit 7
    [ -z "${FAKE_NEW_IDENTITY:-}" ] || { echo "apiVersion: v1 # NEW-PKI" >infrastructure/opentofu/cluster/kubeconfig; echo "context: new # NEW-PKI" >infrastructure/opentofu/cluster/talosconfig; } ;;
esac
exit 0
STUB
cat >"$TMP/bin/restic" <<'STUB'
#!/usr/bin/env bash
# restic -r REPO restore latest --host H --target DIR ; the password is read from the file, the keys from the environment
echo "restic $* | passfile=${RESTIC_PASSWORD_FILE:+set} ak=${AWS_ACCESS_KEY_ID:+set} region=${AWS_DEFAULT_REGION:-}" >>"$FAKE_DR/calls.log"
repo="$2"; target=""; while [ $# -gt 0 ]; do [ "$1" = --target ] && target="$2"; shift; done
mkdir -p "$target/backup"
case "$repo" in
  */openbao) head -c 3000 /dev/zero | tr '\0' 's' >"$target/backup/openbao-raft.snap" ;;
  */cnpg) for d in zitadel-db grafana-db; do head -c 500 /dev/zero | tr '\0' 'd' >"$target/backup/$d.dump"; done ;;
  */etcd) head -c "${FAKE_ETCD_SIZE:-8224}" /dev/zero >"$target/backup/etcd.snap" ;;
esac
STUB
cat >"$TMP/bin/talosctl" <<'STUB'
#!/usr/bin/env bash
echo "talosctl $*" >>"$FAKE_DR/calls.log"
[ "$1 $2" = "--talosconfig x" ] && true
case "$*" in *"config info"*) echo "{\"endpoints\":[\"${FAKE_TALOS_ENDPOINT:-203.0.113.10}\"]}" ;; esac
exit 0
STUB
cat >"$TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
# aws s3api list-objects-v2 --bucket B --prefix P --delimiter / ... : the "directories" under FAKE_STORES/B/P (no network, no secret in the log)
b=""; p=""; ep=""; while [ $# -gt 0 ]; do case "$1" in --bucket) b="$2" ;; --prefix) p="$2" ;; --endpoint-url) ep="$2" ;; esac; shift; done
echo "aws s3api bucket=$b prefix=$p endpoint=$ep ak=${AWS_ACCESS_KEY_ID:+set}" >>"$FAKE_DR/calls.log"
case "$b" in *"${FAKE_AWS_FAIL:-@@none@@}") echo "An error occurred (AccessDenied)" >&2; exit 254 ;; esac
d="$FAKE_STORES/$b/$p"; [ -d "$d" ] || { echo None; exit 0; }
out=""; for x in "$d"*/; do [ -d "$x" ] && out="${out:+$out	}${p}$(basename "$x")/"; done
echo "${out:-None}"
STUB
chmod +x "$TMP/bin/task" "$TMP/bin/restic" "$TMP/bin/talosctl" "$TMP/bin/aws"
export PATH="$TMP/bin:$PATH" OA_DR_TASK=task OA_DR_POLL=0 OA_DR_WAIT_TRIES=3 OA_DR_STANDBY_TRIES=2 OA_DR_STABLE_ROUNDS=2 OA_DR_STABLE_TRIES=8
export SCW_AWS_ACCESS_KEY_ID=AKIAEXAMPLE SCW_AWS_SECRET_ACCESS_KEY=secretvalue OVH_AWS_ACCESS_KEY_ID=ovhak OVH_AWS_SECRET_ACCESS_KEY=ovhsk
export TF_VAR_encryption_passphrase="a-passphrase-long-enough-to-be-accepted-32+"
SEAL="$TMP/seal.key"; head -c 32 /dev/urandom | base64 >"$SEAL"
RPW="$TMP/restic.pw"; echo "RESTIC-PASSWORD-CANARY-9f3" >"$RPW"
TOK="$TMP/token"; echo "BAO-TOKEN-CANARY-77a" >"$TOK"
SH="$TMP/shares"; mkdir -p "$SH"; for i in 1 2 3; do echo "share-$i-CANARY" >"$SH/openbao-share-$i.b64"; done
ALL=(--seal-key-file "$SEAL" --restic-password-file "$RPW" --bao-token-file "$TOK" --recovery-shares-dir "$SH")

PB=s3-oa-zz-scaleway-backups-prod; RB="$PB-backup"     # the primary and the replica bucket of the test tfvars
store() { mkdir -p "$FAKE_STORES/$1/cnpg/$2/$3"; }       # <bucket> <cluster> <serverName>: an archive generation in a store
NEWN=0
new() { # fresh double state and work dir; sets FAKE_DR, OUTD; the stores hold the dead cluster's archive (generation 1) on both sides
  # one number per call, never a random one: a name met twice would keep the calls.log, jobs.json or patches.log of an earlier scenario
  NEWN=$((NEWN + 1))
  FAKE_DR="$TMP/dr.$NEWN"; mkdir -p "$FAKE_DR"; export FAKE_DR; OUTD="$TMP/out.$NEWN"
  FAKE_STORES="$TMP/stores.$NEWN"; export FAKE_STORES
  for b in "$PB" "$RB"; do for c in zitadel-db grafana-db; do store "$b" "$c" "$c"; done; done
  cp "$TMP/tfvars.orig" "$OA_ENVS_DIR/management-scaleway.tfvars"; rm -f "$OA_ENVS_DIR"/*.dr-bak
}
run() { bash "$DR" scaleway --out "$OUTD" "$@" >"$TMP/stdout" 2>"$TMP/stderr"; RC=$?; }
calls() { cat "$FAKE_DR/calls.log" 2>/dev/null; }
order() { # every pattern appears in calls.log, in this order
  local last=0 n p
  for p in "$@"; do n="$(calls | awk -v l="$last" -v p="$p" 'NR > l && $0 ~ p { print NR; exit }')"; [ -n "$n" ] || { echo "out of order or missing: $p" >&2; return 1; }; last="$n"; done
}

echo "=== arguments ==="
new; bash "$DR" >/dev/null 2>&1; chk "no provider: usage, exit 2" "[ $? = 2 ]"
run --bogus; chk "an unknown flag is refused (exit 2)" "[ $RC = 2 ]"
run --scenario sideways; chk "an unknown scenario is refused" "[ $RC = 2 ]"
run --only nonsense; chk "an unknown step is refused" "[ $RC = 2 ] && grep -q 'not a step' '$TMP/stderr'"
OA_ENVS_DIR="$TMP/none" bash "$DR" scaleway >/dev/null 2>"$TMP/stderr"; chk "no tfvars: refused with the way out" "[ $? = 1 ] && grep -q 'no .*tfvars' '$TMP/stderr'"

echo "=== dry-run (the default) ==="
new; run "${ALL[@]}"
chk "exit 0 and every step of the chain is printed" "[ $RC = 0 ] && for s in artifacts cluster seedkey flux hold generation openbao shares resume dbs identity verify; do grep -q \"── step \$s:\" '$TMP/stdout' || exit 1; done"
chk "the commands name THIS cluster's store and repositories" "grep -q 's3:https://s3.fr-par.scw.cloud/s3-oa-zz-scaleway-backups-prod/oa-test-prod-scaleway/openbao' '$TMP/stdout' && grep -q 'FROM=primary' '$TMP/stdout'"
chk "it says it is a dry-run and that nothing ran" "grep -q 'MODE: DRY-RUN' '$TMP/stdout'"
chk "nothing was run: no stub was called, no directory created" "[ ! -s '$FAKE_DR/calls.log' ] && [ ! -e '$OUTD' ]"
chk "the targets and the RTO are stated, with the RPO of each data set" "grep -q '480 min RTO' '$TMP/stdout' && grep -q 'RPO' '$TMP/stdout'"
chk "the report table has every step as dry-run" "[ \"\$(grep -c ' dry-run ' '$TMP/stdout')\" = 12 ]"
chk "the dry-run says Grafana (observability) waits for the databases like identity does, and that its ExternalSecrets are read in the identity step (infra #426)" "grep -q 'except identity\* and observability' '$TMP/stdout' && grep -q 'every ExternalSecret is Ready (those of observability exist only from here on)' '$TMP/stdout'"
chk "...and that the parent Kustomization openaether-platform is held first and resumed last, because its reconcile resets the suspend of its children (a proof lab)" "grep -q 'openaether-platform' '$TMP/stdout' && grep -q 'resets spec.suspend' '$TMP/stdout'"
run "${ALL[@]}" --from replica
chk "--from replica reads the -backup bucket on the replica endpoint with the replica store's keys" "grep -q 's3:https://s3.gra.io.cloud.ovh.net/s3-oa-zz-scaleway-backups-prod-backup/oa-test-prod-scaleway/openbao' '$TMP/stdout'"

echo "=== missing inputs ==="
new; run; chk "without inputs: exit 0 (a plan to read), the missing ones listed" "[ $RC = 0 ] && grep -q 'needs: --seal-key-file' '$TMP/stdout' && grep -q 'needs: --recovery-shares-dir' '$TMP/stdout'"
chk "…but the FRESH cluster's token, which cannot exist yet, is named as made during the recovery, not missing (lab S F4)" "grep -q 'made during the recovery: --bao-token-file' '$TMP/stdout' && ! grep -q 'needs: --bao-token-file' '$TMP/stdout'"
run --strict; chk "--strict turns them into an error" "[ $RC = 1 ]"
run --seal-key-file "$SEAL" --restic-password-file "$RPW" --recovery-shares-dir "$SH" --strict; chk "--strict passes before the recovery without the token" "[ $RC = 0 ]"
run "${ALL[@]}" --strict; chk "--strict passes when everything is in place" "[ $RC = 0 ]"
sed -i 's/^deploy_flux = false/deploy_flux = true/' "$OA_ENVS_DIR/management-scaleway.tfvars"
run "${ALL[@]}" --strict; chk "deploy_flux = true is a missing input of the cluster step (Flux would race the seal key)" "[ $RC = 1 ] && grep -q 'deploy_flux = false' '$TMP/stdout'"
new; printf 'node_baseline = {\n  # kubelet_server_tls = true\n}\n' >>"$OA_ENVS_DIR/management-scaleway.tfvars"
run "${ALL[@]}" --strict; chk "kubelet_server_tls in a comment is not a switch" "[ $RC = 0 ]"
printf 'node_baseline = { kubelet_server_tls = true }\n' >>"$OA_ENVS_DIR/management-scaleway.tfvars"
run "${ALL[@]}" --strict; chk "kubelet_server_tls = true is refused: kubectl exec would fail before the CSR approver runs (apps #93)" "[ $RC = 1 ] && grep -q 'kubelet_server_tls = false' '$TMP/stdout'"
new; run "${ALL[@]}" --only etcd-fetch --scenario etcd --restic-password-file /nonexistent --strict
chk "a restic password file that is not there is a missing input" "[ $RC = 1 ] && grep -q 'restic-password-file' '$TMP/stdout'"

echo "=== --execute is guarded ==="
new; run "${ALL[@]}" --execute; chk "no --confirm: refused, nothing run" "[ $RC = 2 ] && [ ! -s '$FAKE_DR/calls.log' ]"
run "${ALL[@]}" --execute --confirm other-cluster; chk "the wrong cluster name: refused, nothing run" "[ $RC = 2 ] && [ ! -s '$FAKE_DR/calls.log' ] && grep -q 'oa-test' '$TMP/stderr'"

echo "=== the whole chain, in order ==="
new; run "${ALL[@]}" --execute --confirm oa-test
chk "exit 0 and the chain says complete" "[ $RC = 0 ] && grep -q 'chain complete' '$TMP/stdout'"
chk "the steps ran in the documented order" "order 'task restore-artifacts' 'task cluster-up' 'create secret generic openbao-seal-key' 'task cluster-up' 'patch kustomization' 'aws s3api' 'restic -r s3:.*/openbao' 'exec -i openbao-0' 'create secret generic openbao-recovery-shares' 'get externalsecret' 'isWALArchiver' 'pg_dump' 'pg_restore' 'task cluster-verify' 'pg_switch_wal' 'create job --from=cronjob/cnpg-store-replicate' 'create job --from=cronjob/cnpg-recovery-restore-test'"
chk "the seal key Secret is created before Flux is switched on (the second cluster-up)" "[ \"\$(calls | grep -n 'create secret generic openbao-seal-key' | cut -d: -f1)\" -lt \"\$(calls | grep -n 'task cluster-up' | tail -1 | cut -d: -f1)\" ]"
chk "deploy_flux is true afterwards, and the previous file is kept next to it" "grep -q '^deploy_flux = true' '$OA_ENVS_DIR/management-scaleway.tfvars' && grep -q '^deploy_flux = false' '$OA_ENVS_DIR/management-scaleway.tfvars.dr-bak'"
chk "the held list excludes foundation-vault and what it needs, and includes identity" "! grep -qE '^(foundation-vault|namespaces|platform)\$' '$OUTD/work/held.txt' && grep -q '^identity\$' '$OUTD/work/held.txt' && grep -q '^cnpg\$' '$OUTD/work/held.txt'"
chk "the parent Kustomization openaether-platform is held too (it is outside OpenBao's closure, as in the lab) and is the FIRST one suspended, so it cannot re-apply a child between two patches" "[ \"\$(head -n 1 '$OUTD/work/held.txt')\" = openaether-platform ] && [ \"\$(head -n 1 '$FAKE_DR/state/patches.log')\" = 'openaether-platform suspend' ]"
chk "everything held is suspended first; the late group (backup-databases, identity, observability) is resumed after the databases, and the parent LAST: its first reconcile resets the suspend of every child, so a parent resumed with the first group released Grafana and Zitadel when the load had just begun (a proof lab, infra #426 again)" "[ \"\$(head -n \$(wc -l <'$OUTD/work/held.txt') '$FAKE_DR/state/patches.log' | grep -c ' suspend\$')\" = \$(wc -l <'$OUTD/work/held.txt') ] && [ \"\$(tail -n 5 '$FAKE_DR/state/patches.log' | tr '\n' ',')\" = 'backup-databases resume,identity resume,identity-gateway resume,observability resume,openaether-platform resume,' ] && ! head -n -5 '$FAKE_DR/state/patches.log' | grep -q 'openaether-platform resume'"
chk "Grafana (observability) is not resumed before the last pg_restore: the load goes into a pristine grafana-db (infra #426)" "calls | awk '/pg_restore/ { exit } /patch kustomization observability .*false/ { bad = 1 } END { exit bad }'"
chk "...nor is backup-databases: its nightly dump would make 'latest' an empty database, with a canary chain of its own (formal/DisasterRecovery.tla)" "calls | awk '/pg_restore/ { exit } /patch kustomization backup-databases .*false/ { bad = 1 } END { exit bad }' && order 'pg_restore' 'patch kustomization backup-databases .*false'"
chk "...nor is the parent: it is resumed after the load, after the late group, and before the verify" "calls | awk '/pg_restore/ { exit } /patch kustomization openaether-platform .*false/ { bad = 1 } END { exit bad }' && order 'pg_restore' 'patch kustomization observability .*false' 'patch kustomization openaether-platform .*false' 'task cluster-verify'"
chk "...and Grafana never met a pg_restore error: it was still held when grafana-db was loaded" "[ \$RC = 0 ] && ! grep -q 'short_url' '$TMP/stderr' '$TMP/stdout'"
chk "the OpenBao restore received a token and the snapshot on stdin (3000 bytes)" "grep -q 'snapshot_bytes=3000' '$FAKE_DR/state/restore.log' && grep -q 'token_bytes=2[0-9]' '$FAKE_DR/state/restore.log'"
chk "the source's three shares are back" "grep -c 'share-' '$FAKE_DR/state/shares.json' | grep -q 1 && python3 -c \"import json; assert len(json.load(open('$FAKE_DR/state/shares.json')))==3\""
chk "both databases are recovered into a scratch Cluster from the ${STORE:-primary} ObjectStore, which never archives" "python3 - '$FAKE_DR/state/applied.jsonl' <<'PY'
import json, sys
c = [json.loads(l) for l in open(sys.argv[1])]
assert [x['metadata']['name'] for x in c] == ['zitadel-db-dr', 'grafana-db-dr'], c
for x in c:
    assert 'plugins' not in x['spec'] and x['spec']['instances'] == 1
    assert x['spec']['externalClusters'][0]['plugin']['parameters']['barmanObjectName'].endswith('-primary')
PY"
chk "the dump of each scratch Cluster was loaded into the live primary" "[ \"\$(grep -c 'bytes=1005' '$FAKE_DR/state/pg_restore.log')\" = 2 ] && grep -q '^zitadel-db-1 ' '$FAKE_DR/state/pg_restore.log'"
chk "the scratch Clusters are deleted" "calls | grep -q 'delete clusters.postgresql.cnpg.io zitadel-db-dr' && calls | grep -q 'delete clusters.postgresql.cnpg.io grafana-db-dr'"
chk "the report is written with every step ok and a target" "[ \"\$(grep -c -P '\tok\t' '$OUTD/dr-report-'*.tsv)\" = 12 ] && head -1 '$OUTD/dr-report-'*.tsv | grep -q target_seconds"
chk "the report states the wall clock against the RTO" "grep -qE 'chain: [0-9]+s wall clock.*RTO target 28800s — within' '$TMP/stdout'"

echo "=== secrets stay out of argv and output ==="
chk "no secret value in the double's call log (argv)" "! calls | grep -qE 'RESTIC-PASSWORD-CANARY|BAO-TOKEN-CANARY|share-[0-9]-CANARY|secretvalue|ovhsk|$(head -c 20 "$SEAL" | sed 's/[^A-Za-z0-9]//g')'"
chk "no secret value in the output" "! cat '$TMP/stdout' '$TMP/stderr' | grep -qE 'RESTIC-PASSWORD-CANARY|BAO-TOKEN-CANARY|share-[0-9]-CANARY|secretvalue|ovhsk'"
chk "restic got its password as a file and its keys from the environment" "calls | grep -q 'passfile=set ak=set region=fr-par'"

echo "=== the CNPG archive generation (apps #153) ==="
cmget() { python3 -c "import json,sys; d=json.load(open('$FAKE_DR/state/cm-generation.json')); print(d['data'].get(sys.argv[1], d['metadata']['annotations'].get(sys.argv[1], 'MISSING')))" "$1"; }
new; run "${ALL[@]}" --execute --confirm oa-test
chk "the dead cluster's archive is generation 1: the rebuilt Clusters get the suffix -g2, the previous one is the bare name" "[ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g2 ] && [ -z \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" ] && [ \"\$(cmget openaether.io/archive-generation)\" = 2 ]"
chk "both stores and both clusters were listed (the surviving store is not the only witness)" "[ \"\$(calls | grep -c '^aws s3api ')\" = 4 ] && calls | grep -q 'aws s3api bucket=$PB prefix=cnpg/zitadel-db/ ' && calls | grep -q 'aws s3api bucket=$RB prefix=cnpg/grafana-db/ '"
chk "the stores were only read, with the keys in the environment and not in argv" "calls | grep '^aws s3api ' | grep -q 'ak=set' && ! calls | grep -qE 'aws .*(secretvalue|ovhsk|AKIAEXAMPLE)'"
chk "the scratch recovery Clusters read the OLD path (the bare cluster name), never the new one" "python3 - '$FAKE_DR/state/applied.jsonl' <<'PY'
import json, sys
for l in open(sys.argv[1]):
    x = json.loads(l)
    assert x['spec']['externalClusters'][0]['plugin']['parameters']['serverName'] == x['metadata']['name'][:-3], x
PY"
chk "the load is archived: Flux gave the Clusters the new name before the data was loaded (step dbs asks)" "order 'task cluster-up' 'aws s3api' 'get externalsecret' 'isWALArchiver' 'pg_restore'"
chk "the new archive gets a base backup of each cluster, a segment switch, and a copy to the replica store before the restore test" "[ \"\$(wc -l <'$FAKE_DR/state/backups.jsonl')\" = 2 ] && grep -q '\"pluginConfiguration\"' '$FAKE_DR/state/backups.jsonl' && order 'pg_switch_wal' 'cnpg-store-replicate' 'cnpg-recovery-restore-test'"
new; store "$PB" zitadel-db zitadel-db-g2; store "$RB" zitadel-db zitadel-db-g2; store "$RB" grafana-db grafana-db-g2; store "$PB" grafana-db grafana-db-g2
run "${ALL[@]}" --execute --confirm oa-test --from replica
chk "a second rebuild finds generation 2 and does not guess that it is a source (it may have been given up, and hold an empty database): the step stops before the OpenBao restore and asks for --source-generation" "[ $RC = 1 ] && grep -q '✗ generation FAILED' '$TMP/stdout' && cat '$TMP/stdout' '$TMP/stderr' | grep -q -- '--source-generation N' && ! calls | grep -q 'restic -r' && [ ! -e '$FAKE_DR/state/cm-generation.json' ]"
run "${ALL[@]}" --execute --confirm oa-test --only generation --source-generation 1
chk "the earlier rebuild was given up: --source-generation 1 recovers from the bare name and still archives as -g3" "[ $RC = 0 ] && [ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g3 ] && [ -z \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" ]"
run "${ALL[@]}" --execute --confirm oa-test --only generation --source-generation 2
chk "with a recorded value the flag alone is refused, not ignored" "[ $RC = 1 ] && grep -q 'would be ignored' '$TMP/stdout' '$TMP/stderr' && [ -z \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" ]"
run "${ALL[@]}" --execute --confirm oa-test --only generation --archive-generation 3 --source-generation 2
chk "...and replaces it together with --archive-generation" "[ $RC = 0 ] && [ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g3 ] && [ \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" = -g2 ]"
run "${ALL[@]}" --archive-generation 3 --source-generation 3; chk "a source that is the path archived to is refused" "[ $RC = 2 ]"
new; run "${ALL[@]}" --execute --confirm oa-test --only generation --source-generation 4
chk "a source the stores do not hold is refused" "[ $RC = 1 ] && [ ! -e '$FAKE_DR/state/cm-generation.json' ]"
new; store "$PB" zitadel-db zitadel-db-g2; store "$RB" zitadel-db zitadel-db-g2; store "$RB" grafana-db grafana-db-g2; store "$PB" grafana-db grafana-db-g2
run "${ALL[@]}" --execute --confirm oa-test --from replica --source-generation 2
chk "a second rebuild told that generation 2 is good archives as generation 3; the recovery reads -g2" "[ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g3 ] && [ \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" = -g2 ] && python3 - '$FAKE_DR/state/applied.jsonl' <<'PY'
import json, sys
for l in open(sys.argv[1]):
    x = json.loads(l)
    assert x['spec']['externalClusters'][0]['plugin']['parameters']['serverName'] == x['metadata']['name'][:-3] + '-g2', x
PY"
new; store "$PB" zitadel-db zitadel-db-g4
run "${ALL[@]}" --execute --confirm oa-test --from replica --source-generation 4
chk "a newer generation only in the PRIMARY store (the replica is behind) still counts: the new one is -g5, never an existing path" "[ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g5 ] && [ \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" = -g4 ]"
new; FAKE_AWS_FAIL=backup run "${ALL[@]}" --execute --confirm oa-test --from replica
chk "the surviving store cannot be listed: the generation step fails, nothing after it ran (no OpenBao restore)" "[ $RC = 1 ] && grep -q '✗ generation FAILED' '$TMP/stdout' && cat '$TMP/stdout' '$TMP/stderr' | grep -q 'archive-generation N' && ! calls | grep -q 'restic -r' && [ ! -e '$FAKE_DR/state/cm-generation.json' ]"
new; FAKE_AWS_FAIL=prod run "${ALL[@]}" --execute --confirm oa-test --only generation --from replica
chk "the other store being unreadable (the dead provider) is only a note: the replica's listing decides" "[ $RC = 0 ] && cat '$TMP/stdout' '$TMP/stderr' | grep -q 'cannot be listed: its generations are not counted' && [ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g2 ]"
new; run "${ALL[@]}" --execute --confirm oa-test --only generation --archive-generation 7
chk "--archive-generation N sets it without listing the stores (no aws call), the previous one is N-1" "[ $RC = 0 ] && [ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g7 ] && [ \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" = -g6 ] && ! calls | grep -q '^aws s3api '"
run "${ALL[@]}" --execute --confirm oa-test --only generation
chk "a re-run of the step keeps the recorded value (the new cluster may already have written its own path)" "[ $RC = 0 ] && grep -q 'kept, this is a re-run' '$TMP/stdout' && [ \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" = -g7 ]"
run "${ALL[@]}" --archive-generation 120; chk "a generation outside 1..99 is refused" "[ $RC = 2 ]"
new; rm -rf "$FAKE_STORES"; mkdir -p "$FAKE_STORES"; run "${ALL[@]}" --execute --confirm oa-test --only generation
chk "stores that hold no archive at all: generation 1, the empty suffix (the historical name), nothing moves" "[ $RC = 0 ] && [ -z \"\$(cmget CNPG_ARCHIVE_SUFFIX)\" ] && [ -z \"\$(cmget CNPG_ARCHIVE_PREVIOUS_SUFFIX)\" ]"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\n' >"$OUTD/work/held.txt"; FAKE_APPLY_STALE=1 run "${ALL[@]}" --execute --confirm oa-test --from-step generation
chk "if Flux does not give the Clusters the new name, the load is NOT done into the old path (step dbs fails first)" "[ $RC = 1 ] && grep -q '✗ dbs FAILED' '$TMP/stdout' && grep -q 'not .zitadel-db-g2.' '$TMP/stdout' && ! cat '$FAKE_DR/state/pg_restore.log' 2>/dev/null | grep -q ."
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\n' >"$OUTD/work/held.txt"; FAKE_BACKUP_FAIL=1 run "${ALL[@]}" --execute --confirm oa-test --from-step generation
chk "a base backup of the new archive that does not complete fails the verify step" "[ $RC = 1 ] && grep -q '✗ verify FAILED' '$TMP/stdout' && grep -q 'base backup of the new archive did not complete' '$TMP/stdout'"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\n' >"$OUTD/work/held.txt"; FAKE_NO_ARCHIVING=1 run "${ALL[@]}" --execute --confirm oa-test --from-step generation
chk "ContinuousArchiving not True on the rebuilt cluster fails the verify step (the lab 20 symptom is no longer silent)" "[ $RC = 1 ] && grep -q 'ContinuousArchiving is not True' '$TMP/stdout'"
new; run "${ALL[@]}"
chk "the dry-run explains the generation and where the old path stays" "grep -q 'step generation' '$TMP/stdout' && grep -q 'OLD path' '$TMP/stdout' && grep -q 'NEW serverName' '$TMP/stdout' && [ ! -s '$FAKE_DR/calls.log' ]"
mv "$TMP/bin/aws" "$TMP/bin/aws.off"; new; PATH="$TMP/bin:/usr/bin:/bin" run "${ALL[@]}" --only generation --strict
chk "without aws and without --archive-generation the step lists a missing input" "[ $RC = 1 ] && grep -q 'aws on PATH' '$TMP/stdout'"
PATH="$TMP/bin:/usr/bin:/bin" run "${ALL[@]}" --only generation --strict --archive-generation 2
chk "--archive-generation 2 needs no aws" "[ $RC = 0 ]"
mv "$TMP/bin/aws.off" "$TMP/bin/aws"

echo "=== a failing check stops the chain ==="
new; FAKE_BROKEN_CHAIN=1 run "${ALL[@]}" --execute --confirm oa-test
chk "a broken canary chain after the database load: exit 1, dbs failed" "[ $RC = 1 ] && grep -q '✗ dbs FAILED' '$TMP/stdout' && grep -q 'canary chain broken' '$TMP/stdout'"
chk "identity is NOT resumed and the later steps are skipped" "! grep -q '^identity resume' '$FAKE_DR/state/patches.log' && grep -q ' skipped ' '$TMP/stdout' && ! calls | grep -q 'task cluster-verify'"
chk "it says where to resume" "grep -q 'from-step dbs' '$TMP/stderr'"
chk "...and that the parent Kustomization and the late group are still suspended, with the command to resume them if the chain is abandoned" "grep -q 'openaether-platform' '$TMP/stderr' && grep -q 'still suspended' '$TMP/stderr'"
chk "the report still lists every step" "[ \"\$(grep -c -P '\t(ok|failed|skipped)\t' '$OUTD/dr-report-'*.tsv)\" = 12 ]"
new; FAKE_EMPTY_DB=1 run "${ALL[@]}" --execute --confirm oa-test
chk "an intact canary chain in a database with no other table is not a restore: dbs fails, says why, and nothing is resumed on it" "[ $RC = 1 ] && grep -q '✗ dbs FAILED' '$TMP/stdout' && grep -q 'holds 0 other tables' '$TMP/stdout' && ! grep -q '^identity resume' '$FAKE_DR/state/patches.log'"
new; FAKE_FAIL_SECRET=1 run "${ALL[@]}" --execute --confirm oa-test
chk "a command that fails inside a step fails the step (errexit in the step's own shell): seedkey failed, nothing after it ran" "[ $RC = 1 ] && grep -q '✗ seedkey FAILED' '$TMP/stdout' && ! calls | grep -q 'restic -r'"
new; FAKE_FAIL_CLUSTER=1 run "${ALL[@]}" --execute --confirm oa-test
chk "a failing cluster-up stops before the seal key" "[ $RC = 1 ] && ! calls | grep -q 'openbao-seal-key'"
new; FAKE_NEW_IDENTITY=1 run "${ALL[@]}" --execute --confirm oa-test --only artifacts,cluster
chk "a new cluster's kubeconfig and talosconfig replace the restored ones (the PKI is new), the old ones stay as .old" "grep -q NEW-PKI '$OUTD/kubeconfig' && grep -q NEW-PKI '$OUTD/talosconfig' && [ -s '$OUTD/kubeconfig.old' ] && ! grep -q NEW-PKI '$OUTD/kubeconfig.old'"
new; FAKE_PG_RESTORE=inherited run "${ALL[@]}" --execute --confirm oa-test --only dbs
chk "pg_restore exiting 1 on the inherited-constraint errors of --clean alone (partitioned tables) does not fail the step" "[ $RC = 0 ] && grep -q 'tolerated' '$TMP/stdout'"
new; FAKE_PG_RESTORE=real run "${ALL[@]}" --execute --confirm oa-test --only dbs
chk "any other pg_restore error fails the step even next to the tolerated one" "[ $RC = 1 ]"
new; FAKE_NODES=2 run "${ALL[@]}" --execute --confirm oa-test --only cluster
chk "fewer nodes than the tfvars ask for fail the cluster check" "[ $RC = 1 ] && grep -q '2 nodes, 6 expected' '$TMP/stdout'"
new; FAKE_VERIFY_SKIP=1 run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a restore test that only skipped does not pass the verify step" "[ $RC = 1 ] && grep -q 'without proving anything' '$TMP/stderr' '$TMP/stdout'"
new; FAKE_VERIFY_FAIL=1 run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a failing restore test on the rebuilt cluster fails the last step" "[ $RC = 1 ] && grep -q 'restore test of the rebuilt cluster failed' '$TMP/stdout'"
new; FAKE_CRON_PRUNE=1 run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "the chain's own Jobs lose the CronJob's owner reference, so its history limit cannot prune them (lab 28B, infra #427)" "[ $RC = 0 ] && calls | grep -q 'patch job dr-replicate .*ownerReferences' && calls | grep -q 'patch job dr-check .*ownerReferences'"
new; FAKE_JOB_GONE=dr-replicate run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a copy Job that is gone fails the step at once and says so (NotFound is read once, not waited on for 900 s)" "[ $RC = 1 ] && grep -q 'dr-replicate is gone (NotFound)' '$TMP/stdout' && [ \"\$(calls | grep -c 'get job dr-replicate')\" = 1 ]"
new; FAKE_JOB_GONE=dr-check run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "...and so does a restore-test Job that is gone" "[ $RC = 1 ] && grep -q 'dr-check is gone (NotFound)' '$TMP/stdout' && [ \"\$(calls | grep -c 'get job dr-check .*succeeded')\" = 1 ]"
new; FAKE_JOB_PATCH_FAIL=1 run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a refused patch is a warning, not a stop: the Job may still be pruned, which the NotFound read above then names" "[ $RC = 0 ] && grep -q 'could not remove the owner reference of the Job dr-replicate' '$TMP/stderr'"
new; FAKE_KUBECTL_WARN=1 run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a warning that kubectl prints on stderr next to a good answer does not hide the Job's success" "[ $RC = 0 ] && grep -q '✓ verify done' '$TMP/stdout'"
new; FAKE_JOB_CREATE_FAIL=dr-replicate run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "a Job that cannot be created fails the step at once with that cause (errexit is off inside prove_new_archive), and nothing is waited for" "[ $RC = 1 ] && grep -q 'could not create the Job dr-replicate' '$TMP/stdout' '$TMP/stderr' && ! calls | grep -q 'get job dr-replicate' && ! calls | grep -q 'dr-check'"
new; FAKE_JOB_CREATE_FAIL=dr-check run "${ALL[@]}" --execute --confirm oa-test --only verify
chk "...the restore-test Job too (the last command of the step, which relies on errexit): the step fails with that cause and the Job is not waited for" "[ $RC = 1 ] && grep -q 'could not create the Job dr-check' '$TMP/stdout' '$TMP/stderr' && ! calls | grep -q 'get job dr-check .*succeeded'"

new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; FAKE_KS_SLOW=4 run "${ALL[@]}" --execute --confirm oa-test --only identity
chk "the identity step waits for the DAG twice as long as the other waits (30 min of the 15): observability converges in it since #426" "[ $RC = 0 ]"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; FAKE_KS_SLOW=99 run "${ALL[@]}" --execute --confirm oa-test --only identity
chk "...and still not for ever: a Kustomization that never gets Ready fails the step" "[ $RC = 1 ] && grep -q 'Kustomizations are not Ready' '$TMP/stdout'"

new; FAKE_ES_LATE=bad run "${ALL[@]}" --execute --confirm oa-test
chk "an ExternalSecret of observability that never syncs (Loki's keys) is not seen by resume (it does not exist yet) but stops the identity step, and verify does not run (the coverage #426 moved)" "[ $RC = 1 ] && grep -q '✓ resume done' '$TMP/stdout' && grep -q '✗ identity FAILED' '$TMP/stdout' && grep -q '1 of 7 ExternalSecrets are not Ready' '$TMP/stdout' && ! calls | grep -q 'task cluster-verify'"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; FAKE_ES_LATE=slow:4 run "${ALL[@]}" --execute --confirm oa-test --only identity
chk "...but ExternalSecrets that are only slow to sync (NotReady for the first polls) are waited for" "[ $RC = 0 ]"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; FAKE_ES_LATE=none run "${ALL[@]}" --execute --confirm oa-test --only identity
chk "...and an ExternalSecret list that comes back empty is not a pass (no ExternalSecret is not 'none is NotReady')" "[ $RC = 1 ] && grep -q '0 of 0 ExternalSecrets are not Ready' '$TMP/stdout'"

echo "=== ExternalSecrets that cannot be Ready on a default rebuild (a proof lab, F3) ==="
idn() { mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; run "${ALL[@]}" --execute --confirm oa-test --only identity; }
new; FAKE_ES_LATE=unseeded idn
chk "grafana-oidc reads grafana/oidc, which only a console step puts into OpenBao: NotReady on every default rebuild, it must not stop the chain (a proof lab on Scaleway, 3 CP + 6 W: the identity step waited out its 30 minutes on it)" "[ $RC = 0 ] && grep -q '✓ identity done' '$TMP/stdout' && grep -q 'chain complete' '$TMP/stdout'"
chk "...and the output says which ExternalSecret was left out and why (named, not silently skipped), with the way to seed it" "grep -q 'services-observability/grafana-oidc' '$TMP/stdout' && grep -q 'not counted' '$TMP/stdout' && grep -q 'grafana/oidc' '$TMP/stdout'"
new; FAKE_ES_LATE=unseeded,verify-unseeded idn
chk "backup-verify-env reads the verifier's optional read-only pairs: unseeded, it does not stop the chain either, and it is named (lab 0.6.1: 30 minutes, then a failure)" "[ $RC = 0 ] && grep -q '✓ identity done' '$TMP/stdout' && grep -q 'not counted.*foundation-databases/backup-verify-env' '$TMP/stdout'"
new; FAKE_ES_LATE=unseeded,bad FAKE_KS_SLOW=0 idn
chk "the guard is kept for every other ExternalSecret: with grafana-oidc unseeded AND Loki's keys never syncing the step still stops, counting only the other six" "[ $RC = 1 ] && grep -q '1 of 6 ExternalSecrets are not Ready' '$TMP/stdout'"
new; FAKE_ES_LATE=unseeded,oidc-elsewhere idn
chk "the optional ExternalSecret is a namespace and a name: a grafana-oidc that is NotReady in another namespace is counted and stops the step" "[ $RC = 1 ] && grep -q '1 of 7 ExternalSecrets are not Ready' '$TMP/stdout'"
new; FAKE_ES_LATE=bad idn
chk "...and the exclusion does not widen with the namespace: Loki's ExternalSecret, NotReady in the same namespace as grafana-oidc, still stops the step" "[ $RC = 1 ] && grep -q '1 of 7 ExternalSecrets are not Ready' '$TMP/stdout'"
new; OA_DR_ES_OPTIONAL='' FAKE_ES_LATE=unseeded idn
chk "OA_DR_ES_OPTIONAL= (empty) counts every ExternalSecret again: the strict reading of 0.4.1 stays one variable away" "[ $RC = 1 ] && grep -q '1 of 7 ExternalSecrets are not Ready' '$TMP/stdout'"
new; OA_DR_ES_OPTIONAL="services-observability/grafana-oidc,services-observability/loki-s3-credentials" FAKE_ES_LATE=unseeded,bad idn
chk "OA_DR_ES_OPTIONAL extends the list (comma or space separated), and each one left out is named" "[ $RC = 0 ] && grep -q 'services-observability/loki-s3-credentials' '$TMP/stdout' && grep -q 'services-observability/grafana-oidc' '$TMP/stdout'"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\nobservability\n' >"$OUTD/work/held.txt"; FAKE_ES_EARLY_BAD=1 run "${ALL[@]}" --execute --confirm oa-test --only resume
chk "step resume keeps its whole coverage (0.4.0): an ExternalSecret that exists and never syncs still stops it" "[ $RC = 1 ] && grep -q '1 ExternalSecrets are not Ready' '$TMP/stdout'"

echo "=== the late group stays held until the databases are loaded (a proof lab, F4, infra #426) ==="
new; run "${ALL[@]}" --execute --confirm oa-test --only hold
chk "the hold suspends the parent first and reads every held Kustomization back as suspended" "[ $RC = 0 ] && [ \"\$(head -n 1 '$FAKE_DR/state/patches.log')\" = 'openaether-platform suspend' ] && grep -q 'read back' '$TMP/stdout'"
new; run "${ALL[@]}" --execute --confirm oa-test --only hold; run "${ALL[@]}" --execute --confirm oa-test --only resume
chk "after step resume the parent and the late group are STILL suspended (the lab: the parent, resumed with the first group, re-applied identity and observability with no spec.suspend within seconds)" "[ $RC = 0 ] && ! grep -qE '^(openaether-platform|identity|identity-gateway|observability) resume' '$FAKE_DR/state/patches.log' && grep -q '^cnpg resume' '$FAKE_DR/state/patches.log'"
new; FAKE_HOLD_RESET=observability run "${ALL[@]}" --execute --confirm oa-test --only hold
chk "a Kustomization found not suspended at the read-back (a reconcile of the parent was in flight) is suspended again and the step passes, saying so" "[ $RC = 0 ] && [ \"\$(grep -c '^observability suspend' '$FAKE_DR/state/patches.log')\" = 2 ] && grep -q 'observability' '$TMP/stdout' && grep -q 'suspended again' '$TMP/stdout'"
new; FAKE_HOLD_RESET=observability FAKE_HOLD_RESET_ALWAYS=1 run "${ALL[@]}" --execute --confirm oa-test --only hold
chk "...but one that is reset every time stops the chain, naming it and the command to read it" "[ $RC = 1 ] && grep -q '✗ hold FAILED' '$TMP/stdout' && grep -q 'observability' '$TMP/stdout' && grep -q 'spec.suspend' '$TMP/stdout'"

new; FAKE_HOLD_READ_FAIL=1 run "${ALL[@]}" --execute --confirm oa-test --only hold
chk "a read-back that fails once (a transient API error) is read again: the step passes, no traceback" "[ $RC = 0 ] && grep -q 'the read-back failed: read again' '$TMP/stdout' && ! cat '$TMP/stdout' '$TMP/stderr' | grep -q Traceback"

echo "=== OpenBao standbys after the raft restore (apps #184) ==="
dels() { sort "$FAKE_DR/state/pods-deleted.log" 2>/dev/null | tr '\n' ' '; }
new; run --seal-key-file "$SEAL" --restic-password-file "$RPW" --recovery-shares-dir "$SH" --execute --confirm oa-test --only openbao
chk "--execute still refuses the openbao step without the fresh cluster's token" "[ $RC != 0 ] && grep -q 'bao-token-file' '$TMP/stderr' '$TMP/stdout'"
new; run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "every pod is asked which node is active; openbao-1 and openbao-2 are still deleted once and the pod that follows is left alone" "[ $RC = 0 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && [ \"\$(calls | grep -o 'exec openbao-[0-2] -- bao read -format=json sys/leader' | sort -u | wc -l)\" = 3 ]"
new; FAKE_BAO_NOLEADER=openbao-0 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "openbao-0, the pod where the restore ran, stays a standby with no active node: it is restarted once and the step passes (lab 28B)" "[ $RC = 0 ] && [ \"\$(dels)\" = 'openbao-0 openbao-1 openbao-2 ' ] && grep -q 'openbao-0 is without an active node: restarted once' '$TMP/stdout'"
new; FAKE_BAO_NOLEADER=openbao-2 FAKE_BAO_STUCK=1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "a standby that still knows no active node after its one restart stops the chain, naming the pod and the way on" "[ $RC = 1 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 openbao-2 ' ] && grep -q 'openbao-2 is still without an active node after a restart' '$TMP/stdout' && grep -q -- '--from-step shares' '$TMP/stdout'"
new; FAKE_BAO_NOANSWER=openbao-1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "a pod that gives no readable answer is a warning, not a stop and not a second restart (the unreadable form must not stop a chain that worked in 0.4.0)" "[ $RC = 0 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && grep -q 'openbao-1 gave no readable answer' '$TMP/stdout'"
new; OA_DR_NO_STANDBY_FIX=1 FAKE_BAO_NOLEADER=openbao-0 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "OA_DR_NO_STANDBY_FIX=1 still switches the whole standby handling off: no pod deleted, no pod asked" "[ $RC = 0 ] && [ -z \"\$(dels)\" ] && ! calls | grep -q 'sys/leader'"

new; FAKE_BAO_MOVE=3 run "${ALL[@]}" --execute --confirm oa-test --only openbao
leaders() { local p n=0; for p in openbao-0 openbao-1 openbao-2; do kubectl -n foundation-vault exec "$p" -- bao read -format=json sys/leader 2>/dev/null | grep -q '"leader_address": "https' && n=$((n + 1)); done; echo "$n"; }
chk "the active node moves right after the first look (a proof lab: 5 s after the check passed) and openbao-0 follows no one: one look is not enough, the step sees the change in the next survey, restarts openbao-0 once and ends with all three pods naming the active node" "[ $RC = 0 ] && [ \"\$(dels)\" = 'openbao-0 openbao-1 openbao-2 ' ] && grep -q 'openbao-0 is without an active node: restarted once' '$TMP/stdout' && [ \"\$(FAKE_BAO_MOVE=3 leaders)\" = 3 ]"
chk "...and says how long the state held" "grep -q 'consecutive surveys' '$TMP/stdout'"
new; FAKE_BAO_MOVE=3 FAKE_BAO_STUCK=1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "a pod that still has no active node after its one restart stops the chain with the exact command to restart it, and the step to resume from: NOT the openbao step, which would restore the snapshot again" "[ $RC = 1 ] && [ \"\$(dels)\" = 'openbao-0 openbao-1 openbao-2 ' ] && grep -q 'openbao-0 is still without an active node after a restart' '$TMP/stdout' && grep -q 'kubectl --kubeconfig .*-n foundation-vault delete pod openbao-0' '$TMP/stdout' && grep -q 'resume with --from-step shares' '$TMP/stderr' && ! grep -q 'resume with --from-step openbao' '$TMP/stderr'"
new; FAKE_BAO_FLAP=1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "an active node that changes at every survey never gives N identical ones: bounded, the chain stops (it restarts nobody: no pod lacks an address) and says what to read" "[ $RC = 1 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && grep -q 'did not settle' '$TMP/stdout' && grep -q 'bao operator raft list-peers' '$TMP/stdout' && grep -q 'resume with --from-step shares' '$TMP/stderr'"
new; OA_DR_WAIT_TRIES=6 FAKE_BAO_SEALED=openbao-0 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "openbao-0 still sealed after the whole wait stops the chain with the commands and the step to resume from; the script restarts nothing (the cause of a sealed pod after a second restore is not established)" "[ \$RC = 1 ] && [ -z \"\$(dels)\" ] && grep -q 'openbao-0 is not initialised and unsealed' '$TMP/stdout' && grep -q 'delete pod openbao-0' '$TMP/stdout' && grep -q 'resume with --from-step shares' '$TMP/stderr'"
new; FAKE_BAO_SEALED=openbao-2 FAKE_BAO_STUCK=1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "a standby that stays sealed is restarted once and then stops the chain, like one without an active node" "[ $RC = 1 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 openbao-2 ' ] && grep -q 'openbao-2 is still sealed after a restart' '$TMP/stdout'"
new; FAKE_BAO_DOWN=openbao-1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "a pod that does not answer at all for the whole bound stops the chain, is not restarted by the script (the StatefulSet owns a missing pod) and the output tells how to look at it" "[ $RC = 1 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && grep -q 'openbao-1' '$TMP/stdout' && grep -q 'get pod openbao-1' '$TMP/stdout'"

new; OA_DR_STABLE_TRIES=20 FAKE_BAO_DOWNTIME=3 FAKE_BAO_NOLEADER=openbao-0,openbao-1 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "two pods past their grace at the same survey: ONE is restarted, the other waits until the first answers again, then it is restarted too; the step passes" "[ \$RC = 0 ] && [ \"\$(cat '$FAKE_DR/state/pods-restarted.log' | tr '\\n' ' ')\" = 'openbao-0 openbao-1 ' ]"
chk "...and a pod is never restarted while another is down: two would be left, no raft quorum, in the step that restores OpenBao" "[ ! -s '$FAKE_DR/state/quorum-lost.log' ]"
new; FAKE_BAO_NOLEADER=openbao-0,openbao-1,openbao-2 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "no pod names an active node (an election): nobody is restarted, the chain stops and says to read before restarting" "[ \$RC = 1 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && grep -q 'no pod names an active node' '$TMP/stdout' && grep -q 'resume with --from-step shares' '$TMP/stderr'"
new; FAKE_BAO_NOANSWER=openbao-0,openbao-1,openbao-2 run "${ALL[@]}" --execute --confirm oa-test --only openbao
chk "sys/leader unreadable on all three pods (unsealed, as in 0.4.0, which never read it): a warning each, nothing restarted, the step passes" "[ \$RC = 0 ] && [ \"\$(dels)\" = 'openbao-1 openbao-2 ' ] && [ \"\$(grep -c 'gave no readable answer' '$TMP/stdout')\" = 3 ]"

echo "=== subsets and the other sources ==="
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\n' >"$OUTD/work/held.txt"
run "${ALL[@]}" --execute --confirm oa-test --from-step resume
chk "--from-step resume runs resume and everything after it, nothing before" "[ $RC = 0 ] && ! calls | grep -q 'task restore-artifacts' && calls | grep -q 'task cluster-verify' && grep -q '^cnpg resume' '$FAKE_DR/state/patches.log'"
new; mkdir -p "$OUTD/work"; printf 'cnpg\nidentity\n' >"$OUTD/work/held.txt"
run "${ALL[@]}" --execute --confirm oa-test --only dbs --db-source dump --from replica
chk "--db-source dump restores the cnpg dumps from the replica repository and loads them (no scratch Cluster)" "[ $RC = 0 ] && calls | grep -q 'restic -r s3:https://s3.gra.io.cloud.ovh.net/.*-backup/oa-test-prod-scaleway/cnpg' && [ ! -e '$FAKE_DR/state/applied.jsonl' ] && [ \"\$(grep -c 'bytes=500' '$FAKE_DR/state/pg_restore.log')\" = 2 ]"
new; run "${ALL[@]}" --execute --confirm oa-test --only dbs --from replica --pitr-time '2026-10-20 09:00:00+00'
chk "--pitr-time is the recovery target of the scratch Cluster, from the replica ObjectStore" "python3 - '$FAKE_DR/state/applied.jsonl' <<'PY'
import json, sys
for l in open(sys.argv[1]):
    x = json.loads(l)
    assert x['spec']['bootstrap']['recovery']['recoveryTarget']['targetTime'] == '2026-10-20 09:00:00+00'
    assert x['spec']['externalClusters'][0]['plugin']['parameters']['barmanObjectName'].endswith('-replica')
PY"

echo "=== scenario etcd ==="
new; run "${ALL[@]}" --scenario etcd
chk "dry-run shows the four steps and the recovery command" "[ $RC = 0 ] && grep -q 'bootstrap --recover-from' '$TMP/stdout' && grep -q '── step etcd-recover' '$TMP/stdout' && ! grep -q '── step openbao' '$TMP/stdout'"
new; FAKE_ETCD_SIZE=8192 run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a snapshot of 4096n bytes (no trailer) is recovered with --recover-skip-hash-check" "[ $RC = 0 ] && calls | grep -q 'bootstrap --recover-from=.*--recover-skip-hash-check'"
new; FAKE_ETCD_SIZE=8224 run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a snapshot of 4096n + 32 bytes (sha256 trailer) is recovered WITHOUT skipping the hash check" "[ $RC = 0 ] && calls | grep -q 'bootstrap --recover-from=' && ! calls | grep -q 'skip-hash-check'"
new; FAKE_ETCD_SIZE=8224 FAKE_TALOS_ENDPOINT=127.0.0.1:52000 run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a tunnel endpoint is refused as the node: the address of the control plane is asked for" "[ $RC = 1 ] && ! calls | grep -q 'talosctl.*bootstrap' && grep -q -- '--control-plane-ip' '$TMP/stdout' '$TMP/stderr'"
new; FAKE_ETCD_SIZE=8224 FAKE_TALOS_ENDPOINT=127.0.0.1:52000 run "${ALL[@]}" --scenario etcd --execute --confirm oa-test --control-plane-ip 172.16.0.3
chk "behind a tunnel the node is the given address and the endpoint stays the tunnel" "[ $RC = 0 ] && calls | grep -q 'talosctl.* -n 172.16.0.3 -e 127.0.0.1:52000 bootstrap --recover-from='"
chk "after the etcd restore the Cilium agents and operator are restarted (their watches predate the restored revision)" "calls | grep -q 'rollout restart ds/cilium deploy/cilium-operator'"
chk "...and when the rollout finishes nothing is force-deleted" "[ \"\$(calls | grep -c 'rollout status ds/cilium --timeout=300s')\" = 1 ] && ! calls | grep -q 'delete pod cilium'"
new; FAKE_ETCD_SIZE=8224 FAKE_CILIUM=stuck run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a Cilium agent stuck Terminating (lab 28B) is force-deleted once after the first 300 s, the wait is repeated once, and the step passes (infra #428)" "[ $RC = 0 ] && [ \"\$(calls | grep -c 'delete pod cilium-bbbbb --grace-period=0 --force')\" = 1 ] && [ \"\$(calls | grep -c 'rollout status ds/cilium --timeout=300s')\" = 2 ] && grep -q 'cilium-bbbbb is stuck Terminating' '$TMP/stdout'"
new; FAKE_ETCD_SIZE=8224 FAKE_CILIUM=stuck-forever run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "...but only once, though the pod is still listed Terminating after the force-delete: one delete, two waits, then the chain stops naming the recipe" "[ $RC = 1 ] && [ \"\$(calls | grep -c 'delete pod cilium')\" = 1 ] && [ \"\$(calls | grep -c 'rollout status ds/cilium --timeout=300s')\" = 2 ] && grep -q 'did not come back' '$TMP/stdout' && grep -q 'disaster-recovery.md' '$TMP/stdout'"
new; FAKE_ETCD_SIZE=8224 FAKE_CILIUM=slow run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a rollout that is merely slow (no pod Terminating) fails after the bound and deletes nothing" "[ $RC = 1 ] && ! calls | grep -q 'delete pod' && grep -q 'did not come back' '$TMP/stdout'"
new; FAKE_ETCD_SIZE=1000 run "${ALL[@]}" --scenario etcd --execute --confirm oa-test
chk "a file that is not a bolt database stops the chain before talosctl is called" "[ $RC = 1 ] && ! calls | grep -q 'talosctl.*bootstrap'"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
