#!/usr/bin/env bash
# ==============================================================================
# OpenAether — the disaster-recovery chain, in order, with a check after each step and a timing report.
#
# docs/disaster-recovery.md section 3 is the reference; this script is that table as a command. It does NOT add a mechanism: every
# step calls something that exists (task restore-artifacts, task cluster-up, restic, kubectl, talosctl). What it adds is the order,
# a check after each step that stops the chain at the first failure, and the clock: the first time the chain is run, the numbers
# replace the proposed targets. What OpenTofu manages stays OpenTofu (task cluster-up); what runs in the cluster is restored in it.
#
#   scenario rebuild (default)  the cluster is gone: new cluster, then the data, one brick at a time
#   scenario etcd               the cluster is rebuilt in place from an etcd snapshot (talosctl bootstrap --recover-from)
#
# DRY-RUN IS THE DEFAULT: it prints every step with the exact commands for THIS cluster, the inputs each step needs and which of them
# are missing, runs nothing, changes nothing. Run it before the day you need it (--strict makes a missing input an error). --execute
# runs the chain and needs --confirm <cluster_name>: a command typed against the wrong environment refuses instead of restoring there.
#
# Usage:
#   dr-restore-plan.sh <provider> [--role management] [--from primary|replica] [--scenario rebuild|etcd]
#                      [--db-source pitr|dump] [--pitr-time 'YYYY-MM-DD HH:MM:SS+00']
#                      [--archive-generation N]  (default: one more than the highest CNPG archive generation the stores hold)
#                      [--source-generation N]   (the generation to recover from; asked for when the stores hold an earlier rebuild)
#                      [--control-plane-ip IP]  (etcd scenario: the NODE address when the talosconfig endpoints are tunnels)
#                      [--seal-key-file F] [--restic-password-file F] [--bao-token-file F] [--recovery-shares-dir D]
#                      [--out DIR] [--work DIR] [--report FILE] [--only a,b] [--from-step a] [--strict]
#                      [--execute --confirm <cluster_name>]
#
# Secrets are only ever read from files and passed on stdin or as file arguments, never in argv or in the output.
# Needs (execute): task, kubectl, restic, python3; talosctl for the etcd scenario; the passphrase and the surviving store's keys as for
# task restore-artifacts. Rung of the whole chain: offline tests with stubs; NOT run on a cluster (docs/disaster-recovery.md says what).
# ==============================================================================
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^# Secrets/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' | head -n -1; }
PROVIDER="${1:-}"
case "$PROVIDER" in "" | -h | --help) usage >&2; exit 2 ;; esac
shift
ROLE=management; FROM=primary; SCENARIO=rebuild; DBSRC=pitr; PITR=""
CPIP=""; GEN=""; SRCGEN=""; SEALKEY=""; RPW=""; BAOTOK=""; SHARES=""; OUT=""; WORK=""; REPORT=""; ONLY=""; FROMSTEP=""; STRICT=0; EXECUTE=0; CONFIRM=""
need_arg() { [ $# -ge 2 ] || { echo "✗ $1 needs a value" >&2; exit 2; }; }
while [ $# -gt 0 ]; do
  case "$1" in
    --role) need_arg "$@"; ROLE="$2"; shift 2 ;;
    --from) need_arg "$@"; FROM="$2"; shift 2 ;;
    --scenario) need_arg "$@"; SCENARIO="$2"; shift 2 ;;
    --db-source) need_arg "$@"; DBSRC="$2"; shift 2 ;;
    --pitr-time) need_arg "$@"; PITR="$2"; shift 2 ;;
    --archive-generation) need_arg "$@"; GEN="$2"; shift 2 ;;
    --source-generation) need_arg "$@"; SRCGEN="$2"; shift 2 ;;
    --control-plane-ip) need_arg "$@"; CPIP="$2"; shift 2 ;;
    --seal-key-file) need_arg "$@"; SEALKEY="$2"; shift 2 ;;
    --restic-password-file) need_arg "$@"; RPW="$2"; shift 2 ;;
    --bao-token-file) need_arg "$@"; BAOTOK="$2"; shift 2 ;;
    --recovery-shares-dir) need_arg "$@"; SHARES="$2"; shift 2 ;;
    --out) need_arg "$@"; OUT="$2"; shift 2 ;;
    --work) need_arg "$@"; WORK="$2"; shift 2 ;;
    --report) need_arg "$@"; REPORT="$2"; shift 2 ;;
    --only) need_arg "$@"; ONLY="$2"; shift 2 ;;
    --from-step) need_arg "$@"; FROMSTEP="$2"; shift 2 ;;
    --strict) STRICT=1; shift ;;
    --execute) EXECUTE=1; shift ;;
    --dry-run) EXECUTE=0; shift ;;
    --confirm) need_arg "$@"; CONFIRM="$2"; shift 2 ;;
    *) echo "✗ unknown flag: $1" >&2; usage >&2; exit 2 ;;
  esac
done
case "$FROM" in primary | replica) ;; *) echo "✗ --from must be primary or replica" >&2; exit 2 ;; esac
case "$SCENARIO" in rebuild | etcd) ;; *) echo "✗ --scenario must be rebuild or etcd" >&2; exit 2 ;; esac
case "$GEN" in "" | [1-9] | [1-9][0-9]) ;; *) echo "✗ --archive-generation must be a number from 1 to 99" >&2; exit 2 ;; esac
case "$SRCGEN" in "" | [1-9] | [1-9][0-9]) ;; *) echo "✗ --source-generation must be a number from 1 to 99" >&2; exit 2 ;; esac
[ -z "$GEN" ] || [ -z "$SRCGEN" ] || [ "$SRCGEN" -lt "$GEN" ] || { echo "✗ --source-generation $SRCGEN must be below --archive-generation $GEN: a cluster cannot recover from the path it archives to" >&2; exit 2; }
case "$DBSRC" in pitr | dump) ;; *) echo "✗ --db-source must be pitr or dump" >&2; exit 2 ;; esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "$ROOT/scripts/lib/common.sh"
CLUSTER_DIR="$ROOT/infrastructure/opentofu/cluster"
TFVARS="${OA_ENVS_DIR:-$CLUSTER_DIR/envs}/${ROLE}-${PROVIDER}.tfvars"   # OA_ENVS_DIR: a test sandbox
[ -f "$TFVARS" ] || { echo "✗ no $TFVARS — rebuild it from the .example with the cluster name, environment, bucket_suffix and replica endpoint first" >&2; exit 1; }
CN="$(tfv "$TFVARS" cluster_name)"; ENVN="$(tfv "$TFVARS" environment)"
[ -n "$CN" ] && [ -n "$ENVN" ] || { echo "✗ could not read cluster_name/environment from ${TFVARS##*/}" >&2; exit 1; }
PRIM_EP="$(tfv "$TFVARS" s3_primary_endpoint)"; PRIM_REGION="$(tfv "$TFVARS" s3_primary_region)"
REPL_EP="$(tfv "$TFVARS" s3_replica_endpoint)"; REPL_REGION="$(tfv "$TFVARS" s3_replica_region)"
DEPLOY_FLUX="$(tfv "$TFVARS" deploy_flux)"
CPS="$(tfv "$TFVARS" control_planes)"; WKS="$(tfv "$TFVARS" workers)"
NODES_EXPECTED=""; { [[ "$CPS" =~ ^[0-9]+$ ]] && [[ "$WKS" =~ ^[0-9]+$ ]]; } && NODES_EXPECTED=$((CPS + WKS))
# The restic prefix is CLUSTER_NAME of the cluster-identity ConfigMap, which OpenTofu sets to "<cluster_name>-<environment>-<provider>"
# (main.tf cluster_id), NOT the bare cluster_name of the tfvars (lab 20: the repositories were looked for under "openaether").
CID="${CN}-${ENVN}-${PROVIDER}"
PROJECT="$(oa_project "$CN" "$(tfv "$TFVARS" bucket_suffix)")"
BKT="$(oa_backup_bucket "$PROJECT" "$PROVIDER" "$ENVN")"          # restic (OpenBao, CNPG dumps, etcd) and Longhorn
BKT_P="$BKT"; BKT_R="${BKT}-backup"; EP_P="$PRIM_EP"; REGION_P="$PRIM_REGION"; EP_R="${REPL_EP:-$PRIM_EP}"; REGION_R="${REPL_REGION:-$PRIM_REGION}"
if [ "$FROM" = replica ]; then
  BKT="${BKT}-backup"; EP="${REPL_EP:-$PRIM_EP}"; REGION="${REPL_REGION:-$PRIM_REGION}"; KIND=backup; STORE=replica
else
  EP="$PRIM_EP"; REGION="$PRIM_REGION"; KIND=primary; STORE=primary
fi
TS="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="${OUT:-$CLUSTER_DIR/dr-$CN}"
WORK="${WORK:-$OUT/work}"
REPORT="${REPORT:-$OUT/dr-report-$TS.tsv}"
KCFG="$OUT/kubeconfig"; TCFG="$OUT/talosconfig"
TASK="${OA_DR_TASK:-task}"
K() { kubectl --kubeconfig "$KCFG" "$@"; }

# Targets, in minutes, from docs/disaster-recovery.md section 3 (proposed, not measured). Their sum is checked against RTO_MIN.
RTO_MIN=480
declare -A TARGET=([artifacts]=30 [cluster]=120 [seedkey]=15 [flux]=15 [hold]=5 [generation]=5 [openbao]=60 [shares]=15 [resume]=15 [dbs]=60 [identity]=30 [verify]=30
                   [etcd-fetch]=15 [etcd-recover]=30 [etcd-check]=15)
declare -A TITLE=(
  [artifacts]="Access to the old cluster's identity (talosconfig, kubeconfig) from the ${STORE} store"
  [cluster]="New cluster (task cluster-up), Flux held (deploy_flux = false)"
  [seedkey]="OpenBao seal key Secret from the escrow, BEFORE any OpenBao pod exists"
  [flux]="Flux on (deploy_flux = true, task cluster-up again), OpenBao deployed and initialised empty"
  [hold]="Hold every Kustomization outside OpenBao's own dependency closure, the parent openaether-platform first"
  [generation]="New CNPG archive generation: the rebuilt clusters must not archive into the dead clusters' WAL path (ConfigMap cnpg-archive-generation)"
  [openbao]="OpenBao raft snapshot: restic restore from the ${STORE} store, then bao operator raft snapshot restore"
  [shares]="The source cluster's recovery shares back"
  [resume]="Resume the held Kustomizations except identity*, observability (Grafana) and the parent openaether-platform; External Secrets rebuilds every Secret from the restored OpenBao"
  [dbs]="Databases: restore into the empty Clusters (${DBSRC}${PITR:+ to $PITR})"
  [identity]="Resume identity and observability (Grafana), then the parent openaether-platform, now that the databases are loaded; wait for the whole DAG and every ExternalSecret"
  [verify]="Verify: cluster-verify, a base backup of the new archive and its copy to the replica store, a restore test on the rebuilt cluster"
  [etcd-fetch]="etcd snapshot: restic restore of the newest one from the ${STORE} store"
  [etcd-recover]="talosctl bootstrap --recover-from on the control plane that lost its etcd"
  [etcd-check]="etcd members healthy, Kubernetes API up, Flux reconciles"
)
declare -A DESTRUCTIVE=([openbao]=1 [shares]=1 [dbs]=1 [etcd-recover]=1)
if [ "$SCENARIO" = rebuild ]; then STEPS=(artifacts cluster seedkey flux hold generation openbao shares resume dbs identity verify)
else STEPS=(artifacts etcd-fetch etcd-recover etcd-check); fi

# ── the clock and the report ──────────────────────────────────────────────────────────────────────────────────────────────
NOW_S() { date +%s; }
ROWS=()   # id <TAB> status <TAB> seconds <TAB> target seconds <TAB> note
STOPPED=""
say() { printf '%s\n' "$*"; }

# ── inputs each step needs; `needs_<id>` prints one missing input per line ──────────────────────────────────────────────────
missing_file() { # <flag> <path> <what>
  [ -n "$2" ] && [ -s "$2" ] || echo "$1 <file>: $3"
}
needs_artifacts() {
  [ -n "${TF_VAR_artifact_passphrase:-}${TF_VAR_encryption_passphrase:-}" ] || echo "TF_VAR_encryption_passphrase (or TF_VAR_artifact_passphrase): the key that decrypts the artifacts (K5)"
  s3_creds_missing
}
s3_creds_missing() {
  local ak sk
  ak="$(s3_cred "$PROVIDER" "$KIND" ak "$EP" 2>/dev/null || true)"; sk="$(s3_cred "$PROVIDER" "$KIND" sk "$EP" 2>/dev/null || true)"
  { [ -n "$ak" ] && [ -n "$sk" ]; } || echo "S3 keys of the ${STORE} store (${EP:-no endpoint in the tfvars}): the surviving store's, as for task restore-artifacts"
}
needs_cluster() {
  command -v "${TASK%% *}" >/dev/null 2>&1 || echo "task on PATH"
  [ "$DEPLOY_FLUX" = false ] || echo "deploy_flux = false in ${TFVARS##*/} (now '${DEPLOY_FLUX:-unset}'): Flux must not race the seal key Secret"
  # The chain runs `kubectl exec` while the CSR approver is not there yet (or held): without a serving certificate every exec fails.
  ! grep -qE '^[^#]*kubelet_server_tls[[:space:]]*=[[:space:]]*true' "$TFVARS" || echo "kubelet_server_tls = false in ${TFVARS##*/} until the rebuild is over: no kubelet has a serving certificate before the CSR approver runs, and the chain needs kubectl exec"
}
needs_seedkey() { missing_file --seal-key-file "$SEALKEY" "the escrowed OpenBao seal key, decrypted (gpg -d openbao-seal-key.gpg), outside any repository"; }
needs_flux() { :; }
needs_hold() { :; }
needs_generation() {
  [ -n "$GEN" ] && return 0
  command -v aws >/dev/null 2>&1 || echo "aws on PATH (to list the archive generations in the stores), or --archive-generation N"
  s3_creds_missing
}
needs_openbao() {
  missing_file --restic-password-file "$RPW" "the escrowed restic password"
  # The token belongs to the FRESH cluster, so it cannot exist before the recovery: only --execute needs it (lab S F4).
  [ "$EXECUTE" = 0 ] || missing_file --bao-token-file "$BAOTOK" "a break-glass root token of the FRESH cluster (a quorum of share holders)"
  command -v restic >/dev/null 2>&1 || echo "restic on PATH"
  s3_creds_missing
}
needs_shares() { [ -d "$SHARES" ] && ls "$SHARES"/openbao-share-*.b64 >/dev/null 2>&1 || echo "--recovery-shares-dir <dir> holding openbao-share-N.b64 (the SOURCE cluster's, saved at install)"; }
needs_resume() { :; }
needs_dbs() {
  if [ "$DBSRC" = dump ]; then
    missing_file --restic-password-file "$RPW" "the escrowed restic password"; command -v restic >/dev/null 2>&1 || echo "restic on PATH"; s3_creds_missing
  fi
}
needs_identity() { :; }
needs_verify() { :; }
needs_etcd-fetch() { missing_file --restic-password-file "$RPW" "the escrowed restic password"; command -v restic >/dev/null 2>&1 || echo "restic on PATH"; s3_creds_missing; }
needs_etcd-recover() { command -v talosctl >/dev/null 2>&1 || echo "talosctl on PATH"; [ -s "$TCFG" ] || [ "$EXECUTE" = 0 ] || echo "a talosconfig (step artifacts)"; }
needs_etcd-check() { :; }

# ── restic ─────────────────────────────────────────────────────────────────────────────────────────────────────────────
restic_env() { # runs "$@" with the surviving store's keys and the repository password; nothing in argv
  AWS_ACCESS_KEY_ID="$(s3_cred "$PROVIDER" "$KIND" ak "$EP")" AWS_SECRET_ACCESS_KEY="$(s3_cred "$PROVIDER" "$KIND" sk "$EP")" \
    AWS_DEFAULT_REGION="$REGION" RESTIC_PASSWORD_FILE="$RPW" "$@"
}
repo() { printf 's3:%s/%s/%s/%s' "$EP" "$BKT" "$CID" "$1"; }

# ── show_<id>: the commands, as the operator would type them ────────────────────────────────────────────────────────────────
show_artifacts() { say "  \$ $TASK restore-artifacts PROVIDER=$PROVIDER ROLE=$ROLE FROM=$FROM OUT=$OUT"; say "  check: kubeconfig and talosconfig exist in $OUT"; }
show_cluster() {
  say "  \$ $TASK cluster-up PROVIDER=$PROVIDER ROLE=$ROLE        # with deploy_flux = false in ${TFVARS##*/}"
  say "  check: the API answers and every node is Ready (${NODES_EXPECTED:-all})"
}
show_seedkey() {
  say "  \$ kubectl create namespace foundation-vault"
  say "  \$ kubectl -n foundation-vault create secret generic openbao-seal-key --from-file=key=<--seal-key-file>"
  say "  check: the Secret exists and is not empty; delete the decrypted file afterwards"
}
show_flux() {
  say "  \$ set deploy_flux = true in ${TFVARS##*/} (a .dr-bak copy is kept), then $TASK cluster-up PROVIDER=$PROVIDER ROLE=$ROLE"
  say "  check: the openbao-0 pod is Running and the Job openbao-init is Complete (empty, initialised OpenBao)"
}
show_hold() {
  say "  \$ kubectl -n flux-system patch kustomization <every one outside the dependency closure of foundation-vault, openaether-platform FIRST> --type merge -p '{\"spec\":{\"suspend\":true}}'"
  say "  check: the held list is written to $WORK/held.txt and every entry is read back as suspended (one that is not is suspended again, up to 3 times); UNPROVEN join: the held ones must be suspended before foundation-vault is Ready"
  say "  note: openaether-platform is the parent of every other Kustomization: its reconcile re-applies them and resets spec.suspend of each. It stays suspended until step identity, which resumes it LAST"
}
show_generation() {
  say "  \$ aws s3api list-objects-v2 --bucket <bucket> --prefix cnpg/<cluster>/ --delimiter /      # both stores, both clusters: the archive generations in use"
  say "  \$ kubectl -n flux-system apply -f -      # ConfigMap cnpg-archive-generation: CNPG_ARCHIVE_SUFFIX=-g<N+1>, CNPG_ARCHIVE_PREVIOUS_SUFFIX=<the last one>"
  say "  note: the rebuilt Clusters then archive under serverName <cluster>-g<N+1> (Flux substitutes it); the OLD path (cnpg/<cluster>/<cluster>[-g<N>]/)"
  say "        is untouched and stays the recovery source of this chain (step dbs) and of any point in time before the rebuild; a re-run keeps the value"
  say "  note: with an archive of an earlier rebuild in the stores the step stops until --source-generation names the one to recover (never a rebuild that was given up)"
  say "  check: the ConfigMap exists and names a suffix; the Clusters take it when cnpg is resumed (step dbs waits for it)"
}
show_openbao() {
  [ "$EXECUTE" = 1 ] || [ -s "$BAOTOK" ] || say "  ~ made during the recovery: --bao-token-file, a root token of the FRESH cluster minted from a quorum of share holders"
  say "  \$ restic -r $(repo openbao) restore latest --host openbao --target $WORK/openbao      # password from --restic-password-file"
  say "  \$ kubectl -n foundation-vault exec -i openbao-0 -- sh -c 'read token; … bao operator raft snapshot restore -force /tmp/dr.snap'   # token and snapshot on stdin"
  say "  check: bao status says initialised and unsealed; openbao-1 and openbao-2 are deleted once; then ${OA_DR_STABLE_ROUNDS:-5} surveys in a row (one per ${OA_DR_POLL:-10} s) must find all three pods unsealed and naming the active node (bao read sys/leader), the same one each time. A pod that stays sealed or without an active node is restarted once, one at a time and only while the two others are unsealed and one names the active node; a second time is a stop with the command"
}
show_shares() {
  say "  \$ kubectl -n foundation-vault delete secret openbao-recovery-shares ; kubectl -n foundation-vault create secret generic openbao-recovery-shares --from-file=share-N=<dir>/openbao-share-N.b64 …"
  say "  check: the Secret holds as many shares as the directory"
}
show_resume() {
  say "  \$ kubectl -n flux-system patch kustomization <the held ones except identity* and observability (Grafana), backup-databases and the parent openaether-platform> --type merge -p '{\"spec\":{\"suspend\":false}}'"
  say "  check: every ExternalSecret is Ready (the Secrets, the restic password and zitadel-masterkey included) within 15 minutes"
  say "  note: backup-databases stays held too: its nightly dump and its canary must not meet the empty databases"
  say "  note: identity* (Zitadel) and observability (Grafana) stay held until the databases are loaded: Grafana creates its schema in an empty database and pg_restore --clean then fails on it (lab 28B)."
  say "        The parent openaether-platform stays held with them: resumed here, its first reconcile resets spec.suspend of every child and releases the late group at once (a proof lab on Scaleway)"
}
show_dbs() {
  if [ "$DBSRC" = pitr ]; then
    say "  \$ for zitadel-db, grafana-db: apply a Cluster <name>-dr (1 instance) that recovers from the ObjectStore <name>-${STORE}${PITR:+ at $PITR}"
    say "  \$ kubectl exec <name>-dr-1 -- pg_dump -Fc | kubectl exec -i <name>-1 -- pg_restore --clean --if-exists --no-owner   # into the empty Cluster"
  else
    say "  \$ restic -r $(repo cnpg) restore latest --host cnpg --target $WORK/cnpg"
    say "  \$ kubectl exec -i <name>-1 -- pg_restore --clean --if-exists --no-owner < $WORK/cnpg/…/<name>.dump      # RPO 24 h, no archive needed"
  fi
  say "  check: the canary chain of each restored database is intact, its newest row is dated, and it holds other tables than the canary; the scratch Clusters are removed"
}
show_identity() {
  say "  \$ kubectl -n flux-system patch kustomization <identity*, observability, backup-databases, then LAST the parent openaether-platform> --type merge -p '{\"spec\":{\"suspend\":false}}'"
  say "  check: no Kustomization is NotReady and every ExternalSecret is Ready (those of observability exist only from here on) within 30 minutes; left out: ${OA_DR_ES_OPTIONAL-$ES_OPTIONAL_DEFAULT} (OA_DR_ES_OPTIONAL), whose OpenBao keys a default install does not have"
}
show_verify() {
  say "  \$ $TASK cluster-verify PROVIDER=$PROVIDER ROLE=$ROLE"
  say "  \$ kubectl -n foundation-databases create job --from=cronjob/cnpg-store-replicate dr-replicate ; the same for cnpg-recovery-restore-test (dr-check)"
  say "    each Job is patched to drop the CronJob's owner reference (its history limit would prune it), then waited for"
  say "  check: both pass (the rebuilt cluster restores its own backups); then log in to each UI by hand and re-seed what lives outside OpenBao"
}
show_etcd-fetch() { say "  \$ restic -r $(repo etcd) restore latest --host etcd --target $WORK/etcd"; say "  check: a file of the snapshot exists, a bolt database (size is a multiple of 4096, or 4096n + 32 with a sha256 trailer)"; }
show_etcd-recover() {
  say "  \$ talosctl --talosconfig $TCFG -n <control-plane IP, --control-plane-ip> -e <talosconfig endpoint> bootstrap --recover-from=<snapshot> [--recover-skip-hash-check]"
  say "  note: the node must have no etcd data (wiped or new); this REPLACES the etcd of the cluster and drops everything written since the snapshot"
}
show_etcd-check() {
  say "  \$ talosctl etcd members ; kubectl get nodes ; kubectl -n flux-system get kustomization"
  say "  \$ kubectl -n kube-system rollout restart ds/cilium deploy/cilium-operator ; rollout status ds/cilium --timeout=300s (an agent stuck Terminating is force-deleted once, then the wait is repeated once)"
  say "  check: 3 members (or the control plane count), nodes Ready, the Cilium agents rolled. NOT scripted (docs/disaster-recovery.md, the hand steps): a node whose pods stay unreachable, controllers that crash-loop"
}

# ── run_<id>: execute ──────────────────────────────────────────────────────────────────────────────────────────────────────
HELD="$WORK/held.txt"
run_artifacts() { mkdir -p "$OUT"; ( cd "$ROOT" && $TASK restore-artifacts PROVIDER="$PROVIDER" ROLE="$ROLE" FROM="$FROM" OUT="$OUT" FORCE=1 ); }
check_artifacts() { [ -s "$KCFG" ] && [ -s "$TCFG" ] || { echo "kubeconfig or talosconfig missing in $OUT"; return 1; }; }

# A cluster brought up AFTER its state was destroyed has a new PKI: the kubeconfig and talosconfig restored from the old cluster's artifacts
# (step artifacts) no longer open it (lab 20: "the API does not answer" on a healthy cluster). After each cluster-up the chain takes the
# identity OpenTofu has just written; the old files stay as *.old.
refresh_identity() {
  local f
  for f in kubeconfig talosconfig; do
    [ -s "$CLUSTER_DIR/$f" ] || continue
    cmp -s "$CLUSTER_DIR/$f" "$OUT/$f" 2>/dev/null && continue
    [ -s "$OUT/$f" ] && cp -p "$OUT/$f" "$OUT/$f.old"
    cp -p "$CLUSTER_DIR/$f" "$OUT/$f"; chmod 600 "$OUT/$f"
    say "  ($f of the new cluster taken from ${CLUSTER_DIR##*/infrastructure/}; the restored one is $f.old)"
  done
}
run_cluster() { ( cd "$ROOT" && $TASK cluster-up PROVIDER="$PROVIDER" ROLE="$ROLE" ) && refresh_identity; }
check_cluster() {
  K get --raw=/readyz >/dev/null 2>&1 || { echo "the API does not answer"; return 1; }
  local total notready
  total="$(K get nodes --no-headers 2>/dev/null | wc -l)"
  notready="$(K get nodes --no-headers 2>/dev/null | awk '$2 !~ /^Ready/' | wc -l)"
  [ "$total" -gt 0 ] && [ "$notready" -eq 0 ] || { echo "$notready of $total nodes are not Ready"; return 1; }
  [ -z "$NODES_EXPECTED" ] || [ "$total" -ge "$NODES_EXPECTED" ] || { echo "$total nodes, ${NODES_EXPECTED} expected"; return 1; }
}

run_seedkey() {
  K create namespace foundation-vault --dry-run=client -o yaml | K apply -f - >/dev/null
  K -n foundation-vault create secret generic openbao-seal-key --from-file=key="$SEALKEY"
}
check_seedkey() {
  local n
  n="$(K -n foundation-vault get secret openbao-seal-key -o jsonpath='{.data.key}' 2>/dev/null | base64 -d 2>/dev/null | wc -c)"
  [ "$n" -gt 0 ] || { echo "openbao-seal-key is missing or empty"; return 1; }
  say "  (the Secret holds $n bytes; delete $SEALKEY from this machine now)"
}

TFBAK=""
run_flux() {
  TFBAK="${TFVARS}.dr-bak"; cp -p "$TFVARS" "$TFBAK"
  if grep -qE '^[[:space:]]*deploy_flux[[:space:]]*=' "$TFVARS"; then sed -i -E 's/^([[:space:]]*deploy_flux[[:space:]]*=[[:space:]]*)false/\1true/' "$TFVARS"
  else printf '\ndeploy_flux = true\n' >>"$TFVARS"; fi
  ( cd "$ROOT" && $TASK cluster-up PROVIDER="$PROVIDER" ROLE="$ROLE" ) || return 1
  refresh_identity
  # run_flux is the only step that edits the operator's file; the copy is the way back, kept next to it
  echo "  (${TFVARS##*/} now says deploy_flux = true; the previous file is ${TFBAK##*/})"
}
check_flux() {
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    [ "$(K -n foundation-vault get pod openbao-0 -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] \
      && [ "$(K -n foundation-vault get job openbao-init -o jsonpath='{.status.succeeded}' 2>/dev/null)" = 1 ] && return 0
    sleep "${OA_DR_POLL:-10}"
  done
  echo "openbao-0 is not Running or the openbao-init Job did not complete"; return 1
}

# Kustomizations outside the dependency closure of foundation-vault: the ones that would consume throw-away values.
# The PARENT, openaether-platform, is one of them and the one that matters: it applies every other Kustomization, whose manifests carry no
# spec.suspend, so each reconcile of the parent RESETS the suspend of its children. It is suspended FIRST and resumed LAST (step identity,
# after the late group). Resumed with the first group (step resume) it reconciled at once, and in a proof lab on Scaleway identity and
# observability ran when cnpg turned Ready: Zitadel and Grafana initialised against the databases step dbs was loading. Same ancestry rule as
# scripts/lib/roll-gates.sh (cnpg_flux_owners). The name is that of flux-bootstrap.yaml.tftpl; no Kustomization applies the parent.
PARENT_KS=openaether-platform
closure_json() { K -n flux-system get kustomization -o json; }
HOLD_PY='
import json, sys
parent = sys.argv[1]
d = json.load(sys.stdin)
deps = {k["metadata"]["name"]: [x["name"] for x in (k["spec"].get("dependsOn") or [])] for k in d["items"]}
keep, todo = set(), ["foundation-vault"]
while todo:
    n = todo.pop()
    if n not in keep:
        keep.add(n)
        todo += deps.get(n, [])
names = [n for n in sorted(deps) if n not in keep and n != "flux-system"]
names.sort(key=lambda n: n != parent)   # stable: the parent first, the others in alphabetical order
print("\n".join(names))'
# the held Kustomizations (names on stdin) that are not suspended now
LOOSE_PY='
import json, sys
held = set(sys.stdin.read().split())
d = json.load(open(sys.argv[1]))
print("\n".join(k["metadata"]["name"] for k in d["items"] if k["metadata"]["name"] in held and k["spec"].get("suspend") is not True))'
suspend_ks() { K -n flux-system patch kustomization "$1" --type merge -p '{"spec":{"suspend":true}}' >/dev/null; }
run_hold() {
  mkdir -p "$WORK"
  closure_json | python3 -c "$HOLD_PY" "$PARENT_KS" >"$WORK/hold.plan"
  : >"$HELD"
  local name
  while read -r name; do
    [ -n "$name" ] || continue
    suspend_ks "$name"
    echo "$name" >>"$HELD"
  done <"$WORK/hold.plan"
}
check_hold() {
  [ -s "$HELD" ] || { echo "no Kustomization was held: the list is empty"; return 1; }
  # A reconcile of the parent that was in flight when it was suspended can still re-apply a child after that child was patched: read every
  # held Kustomization back after a pause, suspend again the ones that are not, and require a clean read. LIMIT: one clean read does not
  # prove that such a reconcile has ended (the Reconciling condition of the parent is not read); the parent is suspended first and its
  # apply is short, so the window is small, not closed.
  local round loose n
  for round in 1 2 3; do
    sleep "${OA_DR_POLL:-10}"
    if ! closure_json >"$WORK/hold-readback.json" 2>/dev/null; then   # a transient API error is another round, not a traceback
      [ "$round" -lt 3 ] && { say "  (the read-back failed: read again)"; continue; }
      echo "the held Kustomizations could not be read back after 3 attempts (kubectl -n flux-system get kustomization): not known to be suspended, do not go on"; return 1
    fi
    loose="$(python3 -c "$LOOSE_PY" "$WORK/hold-readback.json" <"$HELD")"
    if [ -z "$loose" ]; then
      say "  ($(wc -l <"$HELD") Kustomizations held and read back as suspended, the parent ${PARENT_KS} included when it exists: $HELD; the parent is resumed LAST, by step identity)"
      return 0
    fi
    if [ "$round" -eq 3 ]; then
      echo "not suspended after 3 attempts: $(tr '\n' ' ' <<<"$loose")(read: kubectl -n flux-system get kustomization <name> -o jsonpath='{.spec.suspend}'); something resets spec.suspend, so the late group would run before the databases are loaded: do not go on"
      return 1
    fi
    say "  (suspended again, they were reset after the first patch: $(tr '\n' ' ' <<<"$loose"))"
    for n in $loose; do suspend_ks "$n"; done
  done
}

# ── the CNPG archive generation (apps #153) ────────────────────────────────────────────────────────────────────────────────────
# A rebuilt cluster that archives under the dead cluster's serverName meets a non-empty archive and barman refuses it ("Expected empty
# archive", ContinuousArchiving False, lab 20): no WAL, no base backup, a verifier that keeps reading the stale path. The new Clusters
# archive under <cluster>-g<N> instead; generation 1 is the bare cluster name (every install), so nothing moves until a rebuild. The
# value lives in the ConfigMap cnpg-archive-generation (flux-system), which Flux substitutes into the Cluster, the verifier and the jobs.
GENCM=cnpg-archive-generation
gen_suffix() { [ "$1" -le 1 ] && printf '' || printf -- '-g%s' "$1"; }
gen_of() { # <cluster> <server name> -> generation number, or nothing when the name is not one of ours
  if [ "$2" = "$1" ]; then echo 1; elif [[ "$2" =~ ^${1}-g([0-9]+)$ ]]; then echo "${BASH_REMATCH[1]}"; fi
}
list_servers() { # <primary|replica> <cluster> -> the serverName directories of the archive in that store
  local kind="$1" b ep rg
  if [ "$kind" = primary ]; then b="$BKT_P"; ep="$EP_P"; rg="$REGION_P"; else b="$BKT_R"; ep="$EP_R"; rg="$REGION_R"; fi
  local k=primary; [ "$kind" = replica ] && k=backup
  local raw
  raw="$(AWS_ACCESS_KEY_ID="$(s3_cred "$PROVIDER" "$k" ak "$ep")" AWS_SECRET_ACCESS_KEY="$(s3_cred "$PROVIDER" "$k" sk "$ep")" AWS_DEFAULT_REGION="$rg" \
    aws s3api list-objects-v2 --bucket "$b" --prefix "cnpg/$2/" --delimiter / --endpoint-url "$ep" --query 'CommonPrefixes[].Prefix' --output text)" || return 1
  printf '%s\n' "$raw" | tr '\t' '\n' | sed -e 's#/$##' -e 's#.*/##' | grep -vx 'None' || true
}
highest_generation() { # the highest generation in use in the stores; the surviving store must answer, the other is best effort
  local kind c n srv g max=0
  for kind in "$STORE" $([ "$STORE" = replica ] && echo primary || echo replica); do
    for c in zitadel-db grafana-db; do
      if ! n="$(list_servers "$kind" "$c" 2>/dev/null)"; then
        [ "$kind" = "$STORE" ] && { echo "the $kind store cannot be listed (keys, endpoint): pass --archive-generation N" >&2; return 1; }
        echo "  (the $kind store cannot be listed: its generations are not counted)" >&2; continue
      fi
      for srv in $n; do g="$(gen_of "$c" "$srv")"; [ -z "$g" ] || [ "$g" -le "$max" ] || max="$g"; done
    done
  done
  echo "$max"
}
gen_manifest() { # suffix previous-suffix generation
  python3 - "$GENCM" "$1" "$2" "$3" <<'PY'
import json, sys, datetime
name, suffix, prev, gen = sys.argv[1:5]
print(json.dumps({"apiVersion": "v1", "kind": "ConfigMap",
                  "metadata": {"name": name, "namespace": "flux-system",
                               "labels": {"openaether.io/managed-by": "dr-restore-plan"},
                               "annotations": {"openaether.io/archive-generation": gen,
                                               "openaether.io/recorded-at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}},
                  "data": {"CNPG_ARCHIVE_SUFFIX": suffix, "CNPG_ARCHIVE_PREVIOUS_SUFFIX": prev}}))
PY
}
gen_get() { K -n flux-system get configmap "$GENCM" -o "jsonpath={.data.$1}" 2>/dev/null; }
run_generation() {
  mkdir -p "$WORK"
  if [ -z "$GEN" ] && K -n flux-system get configmap "$GENCM" >/dev/null 2>&1; then
    [ -z "$SRCGEN" ] || { echo "the ConfigMap $GENCM already exists, so --source-generation $SRCGEN would be ignored: pass --archive-generation N with it to replace the recorded value"; return 1; }
    say "  (the ConfigMap $GENCM already exists, suffix '$(gen_get CNPG_ARCHIVE_SUFFIX)': kept, this is a re-run; --archive-generation N replaces it)"
    return 0
  fi
  local found new prev
  if [ -n "$GEN" ]; then new="$GEN"; found=$((GEN - 1)); say "  (generation $GEN from --archive-generation; the stores were not listed)"
  else
    found="$(highest_generation)" || return 1
    new=$((found + 1)); [ "$found" -ge 1 ] || new=1
    # A generation above 1 was written by a rebuild, and the stores do not say whether that rebuild ended. One given up before or during
    # step dbs left an archive that recovers an empty or half-loaded database (formal/DisasterRecovery.tla): the operator names the source.
    if [ "$found" -ge 2 ] && [ -z "$SRCGEN" ]; then
      echo "the stores hold the archive of an earlier rebuild (generation ${found}): name the generation to recover from with --source-generation N. N is the last rebuild whose report (dr-report-*.tsv) says verify ok, and 1 (the first cluster) if none does; a rebuild that was given up is NOT a source" >&2
      return 1
    fi
    [ -z "$SRCGEN" ] || [ "$SRCGEN" -le "$found" ] || { echo "--source-generation $SRCGEN: the stores hold no generation above $found" >&2; return 1; }
    say "  (highest generation found in the stores: ${found}; the rebuilt Clusters archive as generation ${new})"
  fi
  prev=""; [ "${SRCGEN:-$found}" -ge 1 ] && prev="$(gen_suffix "${SRCGEN:-$found}")"
  gen_manifest "$(gen_suffix "$new")" "$prev" "$new" | K apply -f - >/dev/null
  printf '%s\t%s\t%s\n' "$new" "$(gen_suffix "$new")" "$prev" >"$WORK/archive-generation.tsv"
}
check_generation() {
  local want have
  have="$(gen_get CNPG_ARCHIVE_SUFFIX)" || { echo "the ConfigMap $GENCM is not in flux-system"; return 1; }
  K -n flux-system get configmap "$GENCM" >/dev/null 2>&1 || { echo "the ConfigMap $GENCM is not in flux-system"; return 1; }
  if [ -n "$GEN" ]; then want="$(gen_suffix "$GEN")"; [ "$have" = "$want" ] || { echo "the ConfigMap holds suffix '$have', --archive-generation $GEN wants '$want'"; return 1; }; fi
  say "  (new archive: serverName <cluster>${have}; recovery source of this chain: <cluster>$(gen_get CNPG_ARCHIVE_PREVIOUS_SUFFIX), left untouched)"
}
# step dbs: Flux must have given the Clusters the new name BEFORE the data is loaded (the load is then archived from its first WAL).
archive_applied() { # cluster
  local want have
  want="$1$(gen_get CNPG_ARCHIVE_SUFFIX)"
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    have="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$1" -o 'jsonpath={.spec.plugins[?(@.isWALArchiver==true)].parameters.serverName}' 2>/dev/null || true)"
    [ "$have" = "$want" ] && return 0
    sleep "${OA_DR_POLL:-10}"
  done
  echo "$1 archives under '${have:-<cluster name>}', not '$want': Flux has not applied the new archive name (Kustomization cnpg resumed? ConfigMap read?)"; return 1
}

run_openbao() {
  mkdir -p "$WORK/openbao"
  restic_env restic -r "$(repo openbao)" restore latest --host openbao --target "$WORK/openbao"
  local snap
  snap="$(find "$WORK/openbao" -type f -name '*.snap' | head -n 1)"
  [ -n "$snap" ] || { echo "no raft snapshot in the restored repository"; return 1; }
  # token first line, snapshot after it: neither is in argv
  { printf '%s\n' "$(cat "$BAOTOK")"; cat "$snap"; } | K -n foundation-vault exec -i openbao-0 -- sh -c \
    'IFS= read -r BAO_TOKEN; export BAO_TOKEN; cat > /tmp/dr.snap && bao operator raft snapshot restore -force /tmp/dr.snap; rc=$?; rm -f /tmp/dr.snap; exit $rc'
}
# After a raft restore a pod can stay without an active node ("local node not active but active cluster node not found": logins answered 500
# for 25+ minutes) until its pod is restarted (apps #184). 0.4.1 asked each pod ONCE; a proof lab on Scaleway showed what that misses: the
# check passed 20 s after the restore while openbao-0 was still the active node, the active node moved to openbao-2 seconds later, and
# openbao-0 followed no one for 24 minutes until a person deleted the pod. So the step waits for a STABLE state. A survey asks each pod
# `bao status` and `bao read sys/leader` (no token needed); it is GOOD when every pod is unsealed and names an active node (a pod whose
# sys/leader cannot be read is a warning: 0.4.0 never read it). The step ends after OA_DR_STABLE_ROUNDS (5) GOOD surveys in a row,
# OA_DR_POLL (10 s) apart, with the same answers (a move starts the count again), or stops after OA_DR_STABLE_TRIES (60) surveys.
# A pod sealed, or without an active node, for OA_DR_STANDBY_TRIES (18) surveys in a row is restarted ONCE (its volume stays, it unseals
# itself from the seal key Secret), ONE pod per survey, and only while the two others are unsealed (they keep the raft quorum: nothing is
# restarted while a pod is down or sealed, the one just restarted included) and one of them names an active node (with none it is an
# election, and a restart would make it worse). A second need stops the chain with the exact `kubectl delete pod` and resumes at step
# shares: the snapshot IS restored, --from-step openbao would restore it again. UNVERIFIED on a cluster; the time added, at least
# (OA_DR_STABLE_ROUNDS - 1) x OA_DR_POLL, is the price of the guarantee, not measured.
OPENBAO_PODS=(openbao-0 openbao-1 openbao-2)
bao_leader() { # <pod>: the active node address the pod knows (nothing when it knows none); rc 1 when it gave no readable answer
  local j
  j="$(K -n foundation-vault exec "$1" -- bao read -format=json sys/leader 2>/dev/null)" || return 1
  grep -q '"ha_enabled"' <<<"$j" || return 1
  sed -nE '/"leader_address"/{s/.*"leader_address": *"([^"]*)".*/\1/p;q}' <<<"$j"
}
bao_state() { # <pod>: down | uninitialised | sealed | unreadable | noleader | leader=<address>
  local st a
  st="$(K -n foundation-vault exec "$1" -- bao status -format=json 2>/dev/null || true)"   # `bao status` exits 2 when sealed, JSON on stdout
  grep -q '"initialized"' <<<"$st" || { echo down; return 0; }
  grep -q '"initialized": *true' <<<"$st" || { echo uninitialised; return 0; }
  grep -q '"sealed": *false' <<<"$st" || { echo sealed; return 0; }
  a="$(bao_leader "$1")" || { echo unreadable; return 0; }
  if [ -n "$a" ]; then echo "leader=$a"; else echo noleader; fi
}
bao_up() { case "$1" in leader=* | noleader | unreadable) return 0 ;; *) return 1 ;; esac; }   # unsealed and answering: it counts for the quorum
openbao_stop() { # <headline> <pod>...: the headline, the exact commands for each pod, where to resume; rc 1
  local p
  echo "$1"
  for p in "${@:2}"; do
    echo "  look:    kubectl --kubeconfig $KCFG -n foundation-vault exec $p -- bao status      then      ... exec $p -- bao read sys/leader      (and: kubectl --kubeconfig $KCFG -n foundation-vault get pod $p)"
    echo "  restart: kubectl --kubeconfig $KCFG -n foundation-vault delete pod $p      (its volume stays; it unseals itself from the seal key Secret and rejoins; wait until sys/leader on it names the active node)"
  done
  [ "$#" -le 2 ] || echo "  (several pods: restart them ONE AT A TIME, each until it names the active node, so that two stay up)"
  echo "  then:    resume with --from-step shares. The snapshot IS restored: --from-step openbao would restore it again"
  echo shares >"$WORK/resume-from"
  return 1
}
openbao_settle() {
  local need="${OA_DR_STABLE_ROUNDS:-5}" grace="${OA_DR_STANDBY_TRIES:-18}" max="${OA_DR_STABLE_TRIES:-60}"
  local -A state=() bad=() again=()
  local good=0 sig prev="" r pod other safe what all lead addr why
  for r in $(seq 1 "$max"); do
    all=1; lead=0; sig=""
    for pod in "${OPENBAO_PODS[@]}"; do
      state[$pod]="$(bao_state "$pod")"; sig+="${state[$pod]} "
      case "${state[$pod]}" in
        leader=*) bad[$pod]=0; lead=$((lead + 1)) ;;
        unreadable) bad[$pod]=0 ;;
        sealed | noleader) bad[$pod]=$((${bad[$pod]:-0} + 1)); all=0 ;;
        *) bad[$pod]=0; all=0 ;;   # down, uninitialised: not there (yet); the StatefulSet's to bring back, not restarted from here
      esac
    done
    if [ "$all" = 1 ]; then
      if [ "$sig" = "$prev" ]; then good=$((good + 1)); else good=1; fi
      prev="$sig"
      if [ "$good" -ge "$need" ]; then
        addr="$(printf '%s\n' "${state[@]}" | sed -n 's/^leader=//p' | sort -u | head -n 1)"
        say "  (every OpenBao pod was unsealed in $need consecutive surveys, the active node: ${addr:-not readable})"
        for pod in "${OPENBAO_PODS[@]}"; do
          [ "${state[$pod]}" != unreadable ] || say "  (WARNING: $pod gave no readable answer from bao read sys/leader; not restarted: look at it)"
        done
        return 0
      fi
    else
      good=0; prev=""
      for pod in "${OPENBAO_PODS[@]}"; do
        [ "${bad[$pod]:-0}" -ge "$grace" ] || continue
        [ "${state[$pod]}" = sealed ] && what="sealed" || what="without an active node"
        [ -z "${again[$pod]:-}" ] || { openbao_stop "$pod is still $what after a restart" "$pod"; return 1; }
        safe=0; [ "$lead" -lt 1 ] || safe=1    # a leader to follow
        for other in "${OPENBAO_PODS[@]}"; do [ "$other" = "$pod" ] || bao_up "${state[$other]}" || safe=0; done   # the quorum to restart under
        [ "$safe" = 1 ] || continue
        say "  ($pod is $what: restarted once)"
        K -n foundation-vault delete pod "$pod" --ignore-not-found >/dev/null 2>&1 || true
        again[$pod]=1; bad[$pod]=0
        break   # one pod per survey: the states above are those from before this restart
      done
    fi
    sleep "${OA_DR_POLL:-10}"
  done
  local stuck=() summary=""
  for pod in "${OPENBAO_PODS[@]}"; do
    summary+="$pod=${state[$pod]%%=*} "
    case "${state[$pod]}" in leader=* | unreadable) ;; *) stuck+=("$pod") ;; esac
  done
  why="OpenBao did not settle in $max surveys: $summary"
  [ "$lead" -ge 1 ] || why+="(no pod names an active node: an election that does not end, or the quorum is lost; read bao operator raft list-peers and the logs, kubectl logs openbao-N -c openbao, BEFORE restarting a pod)"
  [ "${#stuck[@]}" -gt 0 ] || why+="(every pod is unsealed and names an active node, but it keeps changing: an election that does not end; read bao operator raft list-peers and the logs, kubectl logs openbao-N -c openbao)"
  openbao_stop "$why" ${stuck[@]+"${stuck[@]}"}
}
check_openbao() {
  local st
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    st="$(K -n foundation-vault exec openbao-0 -- bao status -format=json 2>/dev/null || true)"
    if grep -q '"initialized": *true' <<<"$st" && grep -q '"sealed": *false' <<<"$st"; then
      [ "${OA_DR_NO_STANDBY_FIX:-0}" = 1 ] && return 0
      # standbys that do not follow the restored leader: delete them once (the PVCs stay), as in labs 20, 27 and 28B ...
      K -n foundation-vault delete pod openbao-1 openbao-2 --ignore-not-found >/dev/null 2>&1 || true
      # ... then wait until the three pods have held a state, the pod where the restore ran included
      openbao_settle
      return
    fi
    sleep "${OA_DR_POLL:-10}"
  done
  openbao_stop "openbao-0 is not initialised and unsealed after the restore (bao status)" openbao-0
}

# A development OpenBao keeps its single share in openbao-recovery-dev (labelled), a production one in openbao-recovery-shares: put the
# source's shares back where the FRESH cluster keeps its own (lab 20: the cluster was a development one and the chain wrote the other Secret).
shares_secret() { if K -n foundation-vault get secret openbao-recovery-dev >/dev/null 2>&1; then echo openbao-recovery-dev; else echo openbao-recovery-shares; fi; }
run_shares() {
  local sec; sec="$(shares_secret)"
  K -n foundation-vault delete secret "$sec" --ignore-not-found >/dev/null
  local args=() f n
  for f in "$SHARES"/openbao-share-*.b64; do n="${f##*openbao-share-}"; n="${n%.b64}"; args+=("--from-file=share-$n=$f"); done
  K -n foundation-vault create secret generic "$sec" "${args[@]}"
  if [ "$sec" = openbao-recovery-dev ]; then K -n foundation-vault label secret openbao-recovery-dev openaether.io/dev-bootstrap=true --overwrite >/dev/null; fi
}
check_shares() {
  local want have sec
  sec="$(shares_secret)"
  want="$(find "$SHARES" -maxdepth 1 -name 'openbao-share-*.b64' | wc -l)"
  have="$(K -n foundation-vault get secret "$sec" -o json 2>/dev/null | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("data", {})))' 2>/dev/null || echo 0)"
  [ "$want" -gt 0 ] && [ "$want" = "$have" ] || { echo "the Secret $sec holds $have shares, the directory $want"; return 1; }
}

# What stays held until the databases are loaded (step dbs): identity* (Zitadel needs its database and masterkey) and observability, which
# carries Grafana. Grafana creates its schema in an empty grafana-db; pg_restore --clean then meets objects that exist and ends rc 1 (lab 28B,
# infra #426), so the load goes into a pristine database. The sub-Kustomizations observability-* depend on observability and wait for it.
# backup-databases too: its nightly cnpg-dump writes to the repository `--db-source dump` reads, and its canary starts a chain in whatever
# database it finds. Run before the load, they make "latest" an empty database that passes the canary check (formal/DisasterRecovery.tla).
LATE_RE='^(identity|observability$|backup-databases$)'
# The parent is resumed after them, and only then (see the comment at PARENT_KS).
resume_list() { # held names; $1 = except (the first group: neither the late group nor the parent) | only (the late group, then the parent LAST)
  [ -s "$HELD" ] || { echo "no held list at $HELD (step hold did not run in this work directory)" >&2; return 1; }
  if [ "$1" = except ]; then grep -Ev "${LATE_RE}|^${PARENT_KS}\$" "$HELD" || true
  else { grep -E "$LATE_RE" "$HELD" || true; grep -x "$PARENT_KS" "$HELD" || true; }; fi
}
unsuspend() { local n; while read -r n; do [ -z "$n" ] || K -n flux-system patch kustomization "$n" --type merge -p '{"spec":{"suspend":false}}' >/dev/null; done; }
run_resume() { resume_list except | unsuspend; }
# ExternalSecrets that cannot be Ready on a default rebuild are left out of the count, and named when they are. There are TWO.
# foundation-databases/backup-verify-env reads the verifier's read-only pairs, which seed-openbao.sh writes only when OA_BACKUP_VERIFY_* is
# set (apps/base/backup/README.md: optional); without them it cost the 0.6.1 lab the 30 minutes of the identity step.
# services-observability/grafana-oidc (apps externalsecret-grafana-oidc.yaml) reads grafana/oidc, the credentials of Grafana's OIDC client,
# which an operator creates in Zitadel's console and puts into OpenBao by hand; nothing seeds it and Grafana starts without it (its variables
# are optional). It was SecretSyncedError from the first minute of an install in a proof lab on Scaleway, so a check that counted it could not
# pass on a default platform (the identity step waited its 30 minutes). Every other ExternalSecret has a key that the bootstrap or
# seed-openbao.sh puts in OpenBao (forgejo/oidc a public placeholder): 18 of those 19 were Ready there, and they stay counted, Loki's S3
# keys and Alertmanager's URLs included. Step resume (every ExternalSecret that existed, in 0.4.0) uses the same rule. A left-out one that is
# Ready is counted like any other. OA_DR_ES_OPTIONAL (namespace/name, comma or space separated) replaces the list; empty counts all.
ES_OPTIONAL_DEFAULT="services-observability/grafana-oidc foundation-databases/backup-verify-env"
es_state() { # "<ExternalSecrets not Ready> <ExternalSecrets counted> <the ones left out because NotReady and optional, comma separated, or ->"
  K get externalsecret -A --no-headers 2>/dev/null | awk -v opt="${OA_DR_ES_OPTIONAL-$ES_OPTIONAL_DEFAULT}" '
    BEGIN { gsub(/,/, " ", opt); m = split(opt, o, " "); for (i = 1; i <= m; i++) skip[o[i]] = 1 }
    { id = $1 "/" $2 }
    $0 !~ /True/ && (id in skip) { left = left (left == "" ? "" : ",") id; next }
    { n++ }
    $0 !~ /True/ { b++ }
    END { print b + 0, n + 0, (left == "" ? "-" : left) }'
}
es_left_out() { # <comma list or ->: one line when an optional ExternalSecret was not Ready
  [ "$1" = - ] || say "  (not counted, not Ready: ${1//,/, }. Its OpenBao key is optional and not seeded by default (grafana/oidc: by hand, after Grafana's OIDC client is created in Zitadel, apps externalsecret-grafana-oidc.yaml; backup/s3-verify-*: seed-openbao.sh with OA_BACKUP_VERIFY_*); the platform runs without it. Every other ExternalSecret is Ready)"
}
check_resume() {
  local bad all left
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    read -r bad all left <<<"$(es_state)"
    [ "$bad" -eq 0 ] && [ "$all" -gt 0 ] && { es_left_out "$left"; return 0; }
    sleep "${OA_DR_POLL:-10}"
  done
  echo "$bad ExternalSecrets are not Ready"; return 1
}

# the canary chain of a restored database, evaluated on the operator machine from the rows the database prints
CANARY_PY='
import hashlib, sys
rows = [l.rstrip("\n").split("\t") for l in sys.stdin if l.strip()]
if not rows: print("no canary row"); sys.exit(1)
bad = [rows[i][0] for i in range(1, len(rows)) if int(rows[i][0]) != int(rows[i-1][0]) + 1 or rows[i][2] != hashlib.sha256(f"{rows[i-1][2]}|{rows[i][0]}|{rows[i][1]}".encode()).hexdigest()]
if bad: print("canary chain broken at " + ",".join(bad[:3])); sys.exit(1)
print(f"canary chain intact, newest row {rows[-1][1]}")'
CANARY_SQL="SELECT counter, to_char(written_at AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS.US'), sha FROM public.oa_canary ORDER BY counter"
# Tables besides the canary: an empty database carries an intact chain of its own once the canary CronJob has met it.
TABLES_SQL="SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r','p') AND n.nspname NOT IN ('pg_catalog','information_schema') AND c.relname <> 'oa_canary'"
DBS=("zitadel-db:zitadel" "grafana-db:grafana")
db_healthy() { # cluster
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    [ "$(K -n foundation-databases get clusters.postgresql.cnpg.io "$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Cluster in healthy state" ] && return 0
    sleep "${OA_DR_POLL:-10}"
  done
  return 1
}
dr_manifest() { # cluster image size: the scratch Cluster that recovers the PREVIOUS archive generation (the dead cluster's); it never archives
  python3 - "$1" "$2" "$3" "$STORE" "$PITR" "$(gen_get CNPG_ARCHIVE_PREVIOUS_SUFFIX || true)" <<'PY'
import json, sys
c, img, size, store, pitr, prev = sys.argv[1:7]
rec = {"source": "origin"}
if pitr:
    rec["recoveryTarget"] = {"targetTime": pitr}
print(json.dumps({"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
                  "metadata": {"name": c + "-dr", "namespace": "foundation-databases", "labels": {"openaether.io/dr-restore": "true"}},
                  "spec": {"instances": 1, "imageName": img, "storage": {"size": size, "storageClass": "local-path"},
                           "bootstrap": {"recovery": rec},
                           "externalClusters": [{"name": "origin", "plugin": {"name": "barman-cloud.cloudnative-pg.io",
                                                 "parameters": {"barmanObjectName": f"{c}-{store}", "serverName": c + prev}}}]}}))
PY
}
# pg_restore --clean on Zitadel's partitioned cache tables cannot drop the partitions' inherited constraints and exits 1 although the
# data is loaded (lab 20: 6 such errors, then the canary chain intact). That one error is harmless; any other is a failure.
load_dump() { # live-pod database; the dump (custom format) on stdin
  local err="$WORK/pg_restore-$2.err" rc=0 own
  # The objects must belong to the role that owns the database (the application's), not to postgres that runs pg_restore: with plain
  # --no-owner every table was postgres's and Zitadel logged "permission denied for schema queue" on the rebuilt cluster (lab 20).
  own="$(K -n foundation-databases exec "$1" -c postgres -- psql -U postgres -d postgres -X -At -c "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$2'" | head -n 1)"
  [ -n "$own" ] || { echo "cannot read the owner of the database $2"; return 1; }
  K -n foundation-databases exec -i "$1" -c postgres -- pg_restore -U postgres -d "$2" --clean --if-exists --no-owner --role="$own" 2>"$err" || rc=$?
  cat "$err" >&2
  [ "$rc" -eq 0 ] && return 0
  if grep -q '^pg_restore: error:' "$err" && ! grep '^pg_restore: error:' "$err" | grep -vq 'cannot drop inherited constraint'; then
    say "  (pg_restore exited $rc on $(grep -c '^pg_restore: error:' "$err") inherited-constraint error(s) of --clean on partitioned tables: tolerated, the data is checked below)"
    return 0
  fi
  return "$rc"
}
run_dbs() {
  mkdir -p "$WORK"
  local pair c db live img size
  if [ "$DBSRC" = dump ]; then
    mkdir -p "$WORK/cnpg"; restic_env restic -r "$(repo cnpg)" restore latest --host cnpg --target "$WORK/cnpg"
  fi
  for pair in "${DBS[@]}"; do
    c="${pair%%:*}"; db="${pair##*:}"
    db_healthy "$c" || { echo "$c is not healthy (the live Cluster must exist and be empty before the load)"; return 1; }
    archive_applied "$c" || return 1
    live="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$c" -o jsonpath='{.status.currentPrimary}')"
    if [ "$DBSRC" = pitr ]; then
      img="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$c" -o jsonpath='{.spec.imageName}')"
      size="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$c" -o jsonpath='{.spec.storage.size}')"
      dr_manifest "$c" "$img" "$size" | K apply -f - >/dev/null
      db_healthy "$c-dr" || { echo "$c-dr (recovery from ${STORE}) did not become healthy"; return 1; }
      K -n foundation-databases exec "$c-dr-1" -c postgres -- pg_dump -U postgres -Fc "$db" \
        | load_dump "$live" "$db"
    else
      local f
      f="$(find "$WORK/cnpg" -type f -name "$c.dump" | head -n 1)"
      [ -n "$f" ] || { echo "$c.dump is not in the restored snapshot"; return 1; }
      load_dump "$live" "$db" <"$f"
    fi
  done
}
check_dbs() {
  local pair c db live out tables rc=0
  for pair in "${DBS[@]}"; do
    c="${pair%%:*}"; db="${pair##*:}"
    live="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$c" -o jsonpath='{.status.currentPrimary}')"
    if out="$(K -n foundation-databases exec "$live" -c postgres -- psql -U postgres -d "$db" -X -At -F "$(printf '\t')" -c "$CANARY_SQL" | python3 -c "$CANARY_PY" 2>&1)"; then
      tables="$(K -n foundation-databases exec "$live" -c postgres -- psql -U postgres -d "$db" -X -At -c "$TABLES_SQL" || true)"
      if [[ "$tables" =~ ^[1-9][0-9]*$ ]]; then say "  ✓ $c: $out, $tables tables"
      else echo "$c: the canary chain is intact but the database holds ${tables:-an unreadable number of} other tables: the source was an empty database (a rebuild given up?). See --source-generation, or another snapshot of the dumps"; rc=1; fi
    else
      echo "$c: $out"; rc=1
    fi
    K -n foundation-databases delete clusters.postgresql.cnpg.io "$c-dr" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  return "$rc"
}

run_identity() { resume_list only | unsuspend; }
check_identity() {
  local bad esbad esall left
  # Twice the usual wait (30 min, the step's target): observability, held until the databases were loaded, converges in this step (#426).
  # Its Kustomization has wait: false, so Ready says nothing about its ExternalSecrets (Grafana's, Loki's, Alertmanager's), which did not exist
  # when step resume checked them: they are checked here, with every other ExternalSecret.
  for _ in $(seq 1 $((${OA_DR_WAIT_TRIES:-90} * 2))); do
    bad="$(K -n flux-system get kustomization --no-headers 2>/dev/null | awk '$0 !~ /True/' | wc -l)"
    read -r esbad esall left <<<"$(es_state)"
    [ "$bad" -eq 0 ] && [ "$esbad" -eq 0 ] && [ "$esall" -gt 0 ] && { es_left_out "$left"; return 0; }
    sleep "${OA_DR_POLL:-10}"
  done
  echo "$bad Kustomizations are not Ready; $esbad of $esall ExternalSecrets are not Ready (kubectl get externalsecret -A)$([ "${left:--}" = - ] || echo "; left out as optional: $left")"; return 1
}

# The new archive generation starts empty: give it a base backup, force the segment that holds it into the archive (an idle database
# does not switch, lab 20), prove ContinuousArchiving, then copy to the replica store so the restore test can read BOTH stores.
wait_for() { # <tries> <command...>
  local n="$1"; shift
  for _ in $(seq 1 "$n"); do "$@" && return 0; sleep "${OA_DR_POLL:-10}"; done
  return 1
}
backup_done() { [ "$(K -n foundation-databases get backups.postgresql.cnpg.io "dr-base-$1" -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
archiving_true() { [ "$(K -n foundation-databases get clusters.postgresql.cnpg.io "$1" -o 'jsonpath={.status.conditions[?(@.type=="ContinuousArchiving")].status}' 2>/dev/null)" = True ]; }
# A Job made with `kubectl create job --from=cronjob/...` is owned by the CronJob, and the CronJob deletes the finished Jobs beyond its history
# limit (successfulJobsHistoryLimit 1): the next scheduled run removed dr-replicate while the step still waited for it, 900 s of "NotFound"
# (lab 28B, infra #427). The chain's own Jobs belong to nobody; the null removes the field whether it is there or not.
job_from_cronjob() { # <cronjob> <job>; callers add `|| return 1` where errexit is off (prove_new_archive is called that way)
  K -n foundation-databases create job --from="cronjob/$1" "$2" >/dev/null || { echo "could not create the Job $2 from cronjob/$1 (kubectl said no)"; return 1; }
  K -n foundation-databases patch job "$2" --type merge -p '{"metadata":{"ownerReferences":null}}' >/dev/null \
    || echo "  (warning: could not remove the owner reference of the Job $2: the CronJob may prune it)" >&2
}
job_succeeded() { # <job>: 0 Complete, 3 NotFound (gone), 1 anything else (running, failed, the API did not answer)
  local o err="$WORK/job-get.err"
  # stderr goes to a file of its own: on a good answer a client warning must not become part of the value, and on a failure it is what says NotFound
  if o="$(K -n foundation-databases get job "$1" -o jsonpath='{.status.succeeded}' 2>"$err")"; then [ "$o" = 1 ]; return; fi
  grep -q NotFound "$err" && return 3
  return 1
}
wait_job() { # <job>: 0 Complete, 3 gone (read once, not waited on), 1 not Complete within the bound
  local r
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    job_succeeded "$1" && r=0 || r=$?
    [ "$r" -eq 1 ] || return "$r"
    sleep "${OA_DR_POLL:-10}"
  done
  return 1
}
backup_manifest() {
  python3 - "$1" <<'PY'
import json, sys
c = sys.argv[1]
print(json.dumps({"apiVersion": "postgresql.cnpg.io/v1", "kind": "Backup", "metadata": {"name": "dr-base-" + c, "namespace": "foundation-databases"},
                  "spec": {"cluster": {"name": c}, "method": "plugin", "pluginConfiguration": {"name": "barman-cloud.cloudnative-pg.io"}}}))
PY
}
prove_new_archive() {
  local pair c live
  for pair in "${DBS[@]}"; do
    c="${pair%%:*}"
    K -n foundation-databases delete backups.postgresql.cnpg.io "dr-base-$c" --ignore-not-found >/dev/null
    backup_manifest "$c" | K apply -f - >/dev/null
  done
  for pair in "${DBS[@]}"; do
    c="${pair%%:*}"
    wait_for "${OA_DR_WAIT_TRIES:-90}" backup_done "$c" || { echo "$c: the base backup of the new archive did not complete (ContinuousArchiving? barman 'Expected empty archive'?)"; return 1; }
    live="$(K -n foundation-databases get clusters.postgresql.cnpg.io "$c" -o jsonpath='{.status.currentPrimary}')"
    K -n foundation-databases exec "$live" -c postgres -- psql -U postgres -X -At -c 'SELECT pg_switch_wal()' >/dev/null
    wait_for "${OA_DR_WAIT_TRIES:-90}" archiving_true "$c" || { echo "$c: ContinuousArchiving is not True"; return 1; }
  done
  K -n foundation-databases delete job dr-replicate --ignore-not-found >/dev/null
  job_from_cronjob cnpg-store-replicate dr-replicate || return 1
  local r; wait_job dr-replicate && r=0 || r=$?
  [ "$r" -ne 3 ] || { echo "the Job dr-replicate is gone (NotFound) before it was seen Complete: something deleted it, so the copy of the new archive to the replica store is unproven (list the replica store, or run --only verify again)"; return 1; }
  [ "$r" -eq 0 ] || { echo "the copy of the new archive to the replica store (job dr-replicate) did not complete"; return 1; }
}
run_verify() {
  ( cd "$ROOT" && $TASK cluster-verify PROVIDER="$PROVIDER" ROLE="$ROLE" )
  prove_new_archive || return 1
  K -n foundation-databases delete job dr-check --ignore-not-found >/dev/null
  job_from_cronjob cnpg-recovery-restore-test dr-check
}
check_verify() {
  local r
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    job_succeeded dr-check && r=0 || r=$?
    [ "$r" -ne 3 ] || { echo "the Job dr-check is gone (NotFound) before it was seen Complete: something deleted it, run --only verify again"; return 1; }
    if [ "$r" -eq 0 ]; then
      # A Job that skipped every combination also "succeeds" (lab 20: the application role could not read the canary, four SKIPs, exit 0).
      local out; out="$(K -n foundation-databases logs job/dr-check --all-containers 2>/dev/null || true)"
      grep -q '^PASS ' <<<"$out" && ! grep -q '^SKIP ' <<<"$out" && return 0
      echo "the restore test of the rebuilt cluster succeeded without proving anything (SKIP or no PASS line): $(grep -E '^(SKIP|FAIL)' <<<"$out" | head -n 2 | tr '\n' ' ')"; return 1
    fi
    [ "$(K -n foundation-databases get job dr-check -o jsonpath='{.status.failed}' 2>/dev/null)" = 1 ] && { echo "the restore test of the rebuilt cluster failed (job dr-check)"; return 1; }
    sleep "${OA_DR_POLL:-10}"
  done
  echo "the restore test of the rebuilt cluster did not finish (job dr-check)"; return 1
}

run_etcd-fetch() { mkdir -p "$WORK/etcd"; restic_env restic -r "$(repo etcd)" restore latest --host etcd --target "$WORK/etcd"; }
etcd_file() { find "$WORK/etcd" -type f | head -n 1; }
check_etcd-fetch() {
  local f sz
  f="$(etcd_file)"; [ -n "$f" ] || { echo "no file in the restored etcd snapshot"; return 1; }
  sz="$(stat -c %s "$f")"
  [ $((sz % 4096)) -eq 0 ] || [ $((sz % 4096)) -eq 32 ] || { echo "the snapshot size ($sz) is neither a bolt database nor one with a sha256 trailer"; return 1; }
  say "  ($f, $sz bytes$([ $((sz % 4096)) -eq 32 ] && echo ', with sha256 trailer' || echo ', no trailer: --recover-skip-hash-check is needed'))"
}
run_etcd-recover() {
  local f sz skip="" ep node
  f="$(etcd_file)"; sz="$(stat -c %s "$f")"
  [ $((sz % 4096)) -eq 32 ] || skip="--recover-skip-hash-check"
  ep="$(TALOSCONFIG="$TCFG" talosctl config info -o json 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin).get("endpoints") or [""])[0])' 2>/dev/null || true)"
  [ -n "$ep" ] || { echo "no control-plane endpoint in $TCFG"; return 1; }
  # The ENDPOINT is where talosctl connects (a tunnel such as 127.0.0.1:52000 on a cluster behind a bastion); the NODE is the machine
  # that receives the command and must be its own address (lab 20: "invalid target 127.0.0.1:52000" when the endpoint was used for both).
  node="${CPIP:-$(TALOSCONFIG="$TCFG" talosctl config info -o json 2>/dev/null | python3 -c 'import json,sys; print((json.load(sys.stdin).get("nodes") or [""])[0])' 2>/dev/null || true)}"
  [ -n "$node" ] || node="$ep"
  case "$node" in 127.* | localhost*) echo "the node is the tunnel $node: pass --control-plane-ip <the control plane's own address>"; return 1 ;; esac
  # shellcheck disable=SC2086
  talosctl --talosconfig "$TCFG" -n "$node" -e "$ep" bootstrap --recover-from="$f" $skip
}
check_etcd-recover() { :; }
run_etcd-check() { :; }
# Restart the Cilium agents and the operator and wait for the agents. In lab 28B the rollout waited its whole 300 s on ONE agent stuck
# Terminating (a worker), and a person force-deleted the pod (infra #428). After the first bound the agent pods that are Terminating are
# force-deleted ONCE and the wait is repeated ONCE; nothing else is touched (a slow rollout with no Terminating pod fails as before). The
# node whose datapath stays dead after that (its pods unreachable from the others) is a reboot, by hand: docs/disaster-recovery.md.
cilium_restart() {
  local stuck p
  K -n kube-system rollout restart ds/cilium deploy/cilium-operator >/dev/null || return 1
  K -n kube-system rollout status ds/cilium --timeout=300s >/dev/null 2>&1 && return 0
  stuck="$(K -n kube-system get pods -l k8s-app=cilium --no-headers 2>/dev/null | awk '$3 == "Terminating" { print $1 }')"
  [ -n "$stuck" ] || return 1
  for p in $stuck; do
    say "  (the Cilium agent $p is stuck Terminating after 300 s: force-deleted once)"
    K -n kube-system delete pod "$p" --grace-period=0 --force >/dev/null 2>&1 || true
  done
  K -n kube-system rollout status ds/cilium --timeout=300s >/dev/null 2>&1
}
check_etcd-check() {
  for _ in $(seq 1 "${OA_DR_WAIT_TRIES:-90}"); do
    if K get --raw=/readyz >/dev/null 2>&1 && [ "$(K get nodes --no-headers 2>/dev/null | awk '$2 !~ /^Ready/' | wc -l)" -eq 0 ]; then
      # After an etcd restore the older revision makes every informer stale: in lab 20 the Cilium agents kept no backend for the API Service
      # and about twenty controllers (Flux, CNPG, cert-manager) crash-looped until the agents were restarted.
      if K -n kube-system get ds cilium >/dev/null 2>&1; then
        say "  (restarting the Cilium agents and operator: their watches predate the restored revision)"
        cilium_restart || { echo "the Cilium agents did not come back (docs/disaster-recovery.md, \"In-place etcd restore: the hand steps\")"; return 1; }
      fi
      return 0
    fi
    sleep "${OA_DR_POLL:-10}"
  done
  echo "the API or the nodes did not come back"; return 1
}

# ── the runner ───────────────────────────────────────────────────────────────────────────────────────────────────────────────
in_scope() { # id
  local id="$1" x
  if [ -n "$ONLY" ]; then for x in ${ONLY//,/ }; do [ "$x" = "$id" ] && return 0; done; return 1; fi
  if [ -n "$FROMSTEP" ]; then
    [ "$STARTED" = 1 ] && return 0
    [ "$id" = "$FROMSTEP" ] && { STARTED=1; return 0; }
    return 1
  fi
  return 0
}
STARTED=0
known() { local s; for s in "${STEPS[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }
for x in ${ONLY//,/ } $FROMSTEP; do known "$x" || { echo "✗ '$x' is not a step of the $SCENARIO scenario: ${STEPS[*]}" >&2; exit 2; }; done

total_target=0
for s in "${STEPS[@]}"; do total_target=$((total_target + TARGET[$s])); done

say "OpenAether disaster recovery — scenario $SCENARIO — cluster $CN ($ENVN) on $PROVIDER — store $STORE ($EP)"
say "$([ "$EXECUTE" = 1 ] && echo 'MODE: EXECUTE' || echo 'MODE: DRY-RUN (nothing is run or changed; --execute --confirm <cluster_name> runs the chain)')"
say "Sum of the step targets: ${total_target} min of a ${RTO_MIN} min RTO. RPO: OpenBao and the dumps 24 h, CNPG (PITR) the age of the replica copy (up to 15 min + copy) or the primary's WAL; nothing else is restored. The rebuilt clusters archive under a NEW serverName (<cluster>-g<N>): a point in time before the rebuild is recovered from the OLD path, one after it from the new."
if [ "$EXECUTE" = 1 ]; then
  [ "$CONFIRM" = "$CN" ] || { echo "✗ --execute needs --confirm $CN (the cluster_name of ${TFVARS##*/}); got '${CONFIRM:-nothing}'" >&2; exit 2; }
  mkdir -p "$OUT" "$WORK"
fi

MISSING_ANY=0
T_ALL0="$(NOW_S)"
for id in "${STEPS[@]}"; do
  in_scope "$id" || continue
  say ""
  say "── step $id: ${TITLE[$id]}  [target ${TARGET[$id]} min$([ -n "${DESTRUCTIVE[$id]:-}" ] && echo ', DESTRUCTIVE')]"
  "show_$id"
  miss="$("needs_$id" 2>/dev/null || true)"
  if [ -n "$miss" ]; then
    MISSING_ANY=1
    while IFS= read -r m; do say "  ✗ needs: $m"; done <<<"$miss"
  else
    say "  ✓ inputs present"
  fi
  if [ "$EXECUTE" = 0 ]; then ROWS+=("$id	dry-run	0	$((TARGET[$id] * 60))	${miss:+inputs missing}"); continue; fi
  if [ -n "$STOPPED" ]; then ROWS+=("$id	skipped	0	$((TARGET[$id] * 60))	chain stopped at $STOPPED"); continue; fi
  if [ -n "$miss" ]; then
    echo "✗ step $id cannot run: $(head -n 1 <<<"$miss")" >&2
    ROWS+=("$id	failed	0	$((TARGET[$id] * 60))	missing input"); STOPPED="$id"; continue
  fi
  t0="$(NOW_S)"
  rm -f "$WORK/resume-from"
  # errexit is ignored inside a function called from an `if`/`&&`: each part runs in a subshell of its own, as a plain statement
  set +e
  ( set -e; "run_$id" ); rrc=$?
  out=""; crc=1
  if [ "$rrc" -eq 0 ]; then out="$( set -e; "check_$id" 2>&1 )"; crc=$?; fi
  set -e
  if [ "$rrc" -eq 0 ] && [ "$crc" -eq 0 ]; then
    [ -z "$out" ] || say "$out"
    d=$(($(NOW_S) - t0)); ROWS+=("$id	ok	$d	$((TARGET[$id] * 60))	"); say "  ✓ $id done in ${d}s"
  else
    d=$(($(NOW_S) - t0))
    say "  ✗ $id FAILED after ${d}s${out:+: $out}"
    ROWS+=("$id	failed	$d	$((TARGET[$id] * 60))	$(head -n 1 <<<"${out:-run failed}")"); STOPPED="$id"
    # a check can say where the chain resumes: its step did its work and only the state it left is wrong (step openbao: do not restore twice)
    RESUME_AT="$STOPPED"; [ ! -s "$WORK/resume-from" ] || RESUME_AT="$(head -n 1 "$WORK/resume-from")"
  fi
done

# ── the report ─────────────────────────────────────────────────────────────────────────────────────────────────────────────
say ""
say "── report"
printf '%-14s %-9s %9s %9s  %s\n' step status seconds target note
sum=0
for r in "${ROWS[@]}"; do
  IFS=$'\t' read -r a b c d e <<<"$r"
  printf '%-14s %-9s %9s %9s  %s\n' "$a" "$b" "$c" "$d" "$e"
  sum=$((sum + c))
done
if [ "$EXECUTE" = 1 ]; then
  wall=$(($(NOW_S) - T_ALL0))
  say "chain: ${wall}s wall clock, ${sum}s in steps, RTO target $((RTO_MIN * 60))s — $([ "$wall" -le $((RTO_MIN * 60)) ] && echo 'within' || echo 'OVER') the target; shape and incident are for the person who runs it to write down (cluster shape, nominal or with incident)"
  { printf 'step\tstatus\tseconds\ttarget_seconds\tnote\n'; printf '%s\n' "${ROWS[@]}"; } >"$REPORT"
  say "report: $REPORT"
  if [ -n "$STOPPED" ]; then
    echo "✗ the chain stopped at '$STOPPED'; fix it and resume with --from-step ${RESUME_AT:-$STOPPED}" >&2
    # the parent Kustomization and the late group are suspended from step hold to step identity: a chain given up in between must not leave them so
    case "$STOPPED" in hold | generation | openbao | shares | resume | dbs)
      if [ -s "$HELD" ] && grep -qx "$PARENT_KS" "$HELD"; then
        echo "  note: the Kustomization $PARENT_KS (the parent of the others) and identity*/observability/backup-databases are still suspended by this chain until step identity; if you give the chain up, resume them: kubectl -n flux-system patch kustomization <name> --type merge -p '{\"spec\":{\"suspend\":false}}' (the names are in $HELD)" >&2
      fi ;;
    esac
    exit 1
  fi
  say "✓ chain complete. Record the row in docs/disaster-recovery.md section 5."
else
  if [ "$MISSING_ANY" = 1 ] && [ "$STRICT" = 1 ]; then echo "✗ --strict: inputs are missing (listed above)" >&2; exit 1; fi
  [ "$MISSING_ANY" = 0 ] || say "(inputs are missing: this is the list to complete BEFORE the day it is needed; --strict makes it an error)"
fi
