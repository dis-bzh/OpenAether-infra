#!/usr/bin/env bash
# OpenAether — ensure the backup object stores exist (idempotent).
#
# Creates the buckets a cluster needs, names derived from its tfvars (same
# convention as cluster/backup.tf): tfstate and artifacts, each with a -backup
# replica, plus Loki's own logs bucket (no replica; seed-openbao.sh points Loki at it).
#
# The application-backups pair (restic, Longhorn and the CNPG archive on the primary; its -backup twin is the second copy of
# the CNPG archive, which cnpg-store-replicate writes) is created in EVERY mode: without the twin that job fails with
# NoSuchBucket every 15 minutes (infra #391).
#
# backup_immutability (tfvars, default off = no versioning, no lock, nothing protected): versioned | governance | compliance
# turns on versioning, noncurrent-version expiry and, for governance/compliance, an object lock with a default retention on
# the buckets that hold copies and logs. Read back, never assumed.
# A refusal by the provider is a loud warning (exit 1 with OA_BUCKET_PROTECTION_STRICT=1).
#
# Only the STATE PRIMARY must exist before `tofu init` (the S3 backend does not
# create its own bucket) — that one is FATAL. The others are used later and
# may live on another provider, so they are best-effort and never block a deploy.
#
# --preflight (cluster-up only) also refuses a prod cluster with no state object
# yet whose replica shares the primary's cloud. One with a state object is only
# warned: a live cluster must stay plannable, upgradable and destroyable.
#
# Usage: ensure-buckets.sh <path/to/cluster.tfvars> [--preflight]
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/bucket-protection.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/audit-sink.sh"

TFVARS="${1:?usage: ensure-buckets.sh <cluster.tfvars> [--preflight]}"
case "${2:-}" in
  "" | --preflight) PREFLIGHT="${2:-}" ;;
  *) echo "✗ unknown argument: $2 (usage: ensure-buckets.sh <cluster.tfvars> [--preflight])"; exit 1 ;;
esac
[ -f "$TFVARS" ] || { echo "✗ tfvars not found: $TFVARS"; exit 1; }
command -v aws >/dev/null 2>&1 || { echo "✗ aws CLI required"; exit 1; }
oa_aws_compat

CLUSTER="$(tfv "$TFVARS" cluster_name)"
ROLE="$(tfv "$TFVARS" cluster_role)"
ENVN="$(tfv "$TFVARS" environment)"
PRIMARY_EP="$(tfv "$TFVARS" s3_primary_endpoint)"
PRIMARY_REGION="$(tfv "$TFVARS" s3_primary_region)"
REPLICA_EP="$(tfv "$TFVARS" s3_replica_endpoint)"
REPLICA_REGION="$(tfv "$TFVARS" s3_replica_region)"
PROVIDER="$(tfv_provider "$TFVARS")"
PU="$(provider_pu "$PROVIDER")" || { echo "✗ could not detect provider from node_distribution in $TFVARS"; exit 1; }

[ -n "$CLUSTER" ] && [ -n "$ROLE" ] && [ -n "$ENVN" ] || {
  echo "✗ could not read cluster_name/cluster_role/environment from $TFVARS"; exit 1; }
[ -n "$PRIMARY_EP" ] && [ -n "$REPLICA_EP" ] || {
  echo "✗ could not read s3_primary_endpoint/s3_replica_endpoint from $TFVARS"; exit 1; }

# The audit sink (infra #318, docs/audit-sink.md) is checked BEFORE anything is created or spent: a sink that is not where its
# tfvars say it is, or a COMPLIANCE lock nobody opted into, stops the run here.
oa_audit_sink_load "$TFVARS" || exit 1

PROJECT="$(oa_project "$CLUSTER" "$(tfv "$TFVARS" bucket_suffix)")"
PRIMARY_AK="$(s3_cred "$PROVIDER" primary ak)"
PRIMARY_SK="$(s3_cred "$PROVIDER" primary sk)"
# The endpoint decides whose keys these are: a bucket on another cloud needs
# that cloud's credentials, not this cluster's. See s3_cred.
BACKUP_AK="$(s3_cred "$PROVIDER" backup ak "$REPLICA_EP")"
BACKUP_SK="$(s3_cred "$PROVIDER" backup sk "$REPLICA_EP")"
BACKUP_SRC="$(s3_cred_source "$PROVIDER" backup ak "$REPLICA_EP")"
RPROV="$(provider_of_endpoint "$REPLICA_EP")"
RPU=""
if [ -n "$RPROV" ]; then RPU="$(provider_pu "$RPROV")"; fi
[ -n "$PRIMARY_AK" ] || {
  echo "✗ no S3 creds for '${PROVIDER}': export ${PU}_AWS_ACCESS_KEY_ID + ${PU}_AWS_SECRET_ACCESS_KEY"; exit 1; }

STATE_PRIMARY="$(oa_state_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
ARTIFACT_PRIMARY="$(oa_artifact_bucket "$PROJECT" "$PROVIDER" "$ROLE" "$ENVN")"

BACKUPS_PRIMARY="$(oa_backup_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
IMMUT="$(oa_immutability "$TFVARS")" || exit 1
RETENTION="$(oa_retention_days "$TFVARS")" || exit 1
LOCKING=no; case "$IMMUT" in governance | compliance) LOCKING=yes ;; esac

# shellcheck disable=SC2069  # the CLI's stderr is the point, its stdout is not
create_bucket() { # name  endpoint  region  access_key  secret_key  [lock] — prints the CLI's stderr
  # Object lock can only be switched on at creation on most S3 stores, hence a different call for the buckets that get it.
  if [ "${6:-}" = lock ] && [ "$LOCKING" = yes ]; then
    local extra=(); [ "$3" = us-east-1 ] || extra=(--create-bucket-configuration "LocationConstraint=$3")
    AWS_ACCESS_KEY_ID="$4" AWS_SECRET_ACCESS_KEY="$5" \
      aws s3api create-bucket --bucket "$1" --object-lock-enabled-for-bucket ${extra[@]+"${extra[@]}"} \
        --endpoint-url "$2" --region "$3" 2>&1 >/dev/null
  else
    AWS_ACCESS_KEY_ID="$4" AWS_SECRET_ACCESS_KEY="$5" \
      aws s3 mb "s3://$1" --endpoint-url "$2" --region "$3" 2>&1 >/dev/null
  fi
}

ensure_bucket() { # name  endpoint  region  access_key  secret_key  [lock]
  if AWS_ACCESS_KEY_ID="$4" AWS_SECRET_ACCESS_KEY="$5" \
       aws s3api head-bucket --bucket "$1" --endpoint-url "$2" --region "$3" >/dev/null 2>&1; then
    echo "  ✓ $1 (exists)"
  else
    local err
    if err="$(create_bucket "$@")"; then
      echo "  + $1 (created)"
    # The CLI retries a request whose answer was lost: the first attempt created the bucket, the retry is told it is ours.
    # Seen on Scaleway for a bucket that did not exist a second earlier; refusing the deploy for it helps nobody.
    elif grep -q 'BucketAlreadyOwnedByYou' <<<"$err"; then
      echo "  ✓ $1 (already ours: a request the CLI retried, or a bucket head-bucket could not see)"
    else
      echo "$err" >&2
      return 1
    fi
  fi
}

# Before the first bucket, and before cluster-up's image build can spend. A state
# object (same key as tf-backend.sh) means the cluster was applied at least once,
# even if since destroyed with its bucket kept: warn only.
WHY=""
if [ -n "$PREFLIGHT" ] && [ "$ENVN" = prod ]; then WHY="$(oa_replica_colocated "$PRIMARY_EP" "$REPLICA_EP")"; fi
if [ -n "$WHY" ]; then
  if AWS_ACCESS_KEY_ID="$PRIMARY_AK" AWS_SECRET_ACCESS_KEY="$PRIMARY_SK" \
       aws s3api head-object --bucket "$STATE_PRIMARY" --key "${CLUSTER}.tfstate" \
         --endpoint-url "$PRIMARY_EP" --region "$PRIMARY_REGION" >/dev/null 2>&1; then
    echo "  ⚠ environment = \"prod\", and ${WHY}."
    echo "    s3://${STATE_PRIMARY}/${CLUSTER}.tfstate exists: the cluster was applied"
    echo "    at least once, so this is not refused, and cluster-verify reports it red."
    echo "    If it was torn down, this is a rebuild: stop and fix s3_replica_endpoint"
    echo "    before the image build spends. If it is live, move s3_replica_endpoint to"
    echo "    another provider; do not switch it to \"dev\" (that renames its state bucket)."
  else
    echo "✗ environment = \"prod\", and ${WHY}." >&2
    echo "  A copy on the cloud that just failed is not a backup. No state was found at" >&2
    echo "    s3://${STATE_PRIMARY}/${CLUSTER}.tfstate" >&2
    echo "  so this is a new cluster, and it stops before anything is built. Point" >&2
    echo "  s3_replica_endpoint at another provider's S3 (that cloud's <PU>_AWS_* keys" >&2
    echo "  go in .env.sh), or use environment = \"dev\" to stay on one cloud." >&2
    exit 1
  fi
fi

echo "▶ Ensuring buckets for ${PROJECT} (${PU}/${ROLE}/${ENVN})"

# State PRIMARY — REQUIRED before `tofu init`. Fatal under set -e.
ensure_bucket "$STATE_PRIMARY" "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK"

ensure_bucket "$ARTIFACT_PRIMARY" "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" ||
  echo "  ⚠ ${ARTIFACT_PRIMARY} not ready (will retry at backup time)"

# Loki's own bucket (#302): seed-openbao.sh points Loki at it, and Loki does not create it. Best-effort, like the artifacts.
LOGS_BUCKET="$(oa_logs_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
ensure_bucket "$LOGS_BUCKET" "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" lock ||
  echo "  ⚠ ${LOGS_BUCKET} not ready: Loki stores nothing until it exists"

# --- The two shapes, and neither of them silent -------------------------------
#
# A backup store on the SAME provider as the primary survives a deleted bucket.
# It does not survive the provider, which is the only thing it was built for. So
# the configuration must say WHICH of the two shapes was chosen, out loud, before
# anything is created — and if the operator chose the second, it has to be true.
#
# It used to be best-effort with a ⚠ per bucket, in a wall of tofu output: you
# could believe you had a copy on another provider and have nothing at all.
CROSS=no
[ "$REPLICA_EP" != "$PRIMARY_EP" ] && CROSS=yes

REPL_OK=yes
ensure_bucket "${STATE_PRIMARY}-backup"    "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK" "$BACKUP_SK" lock || REPL_OK=no
ensure_bucket "${ARTIFACT_PRIMARY}-backup" "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK" "$BACKUP_SK" lock || REPL_OK=no

if [ "$CROSS" = no ]; then
  echo "  ~ backup store is the SAME endpoint as the primary (${PRIMARY_EP})"
  echo "    That survives a deleted bucket, not a lost provider. Deliberate for a"
  echo "    single-provider setup; point s3_replica_endpoint elsewhere to change it."
  [ "$REPL_OK" = yes ] || echo "  ⚠ the -backup buckets are not ready"
elif [ "$REPL_OK" = yes ]; then
  echo "  ✓ backup store is a DIFFERENT provider: ${REPLICA_EP}"
  if [ -n "$RPU" ]; then echo "    authenticated with the ${RPU}_* credentials"; fi
else
  echo "✗ s3_replica_endpoint points at another provider (${REPLICA_EP}) and the" >&2
  echo "  -backup buckets could not be created there. Refusing to continue: a copy" >&2
  echo "  you asked for and did not get is worse than no copy at all." >&2
  if [ -z "$BACKUP_AK" ]; then
    echo "  No variable in this shell holds a credential for it." >&2
  else
    echo "  The key it tried came from \$${BACKUP_SRC}, and that endpoint rejected it." >&2
  fi
  echo "  That store needs the credentials of the cloud that HOLDS it. Export" >&2
  if [ -n "$RPU" ]; then
    echo "  either of these pairs — the first is the one you already have if you" >&2
    echo "  also run a ${RPROV} cluster:" >&2
    echo "    ${RPU}_AWS_ACCESS_KEY_ID + ${RPU}_AWS_SECRET_ACCESS_KEY" >&2
    echo "    ${RPU}_BACKUP_AWS_ACCESS_KEY_ID + ${RPU}_BACKUP_AWS_SECRET_ACCESS_KEY" >&2
  else
    echo "  them under this cluster's namespace — the endpoint is not one of the" >&2
    echo "  clouds this repo knows, so it cannot be named for you:" >&2
    echo "    ${PU}_BACKUP_AWS_ACCESS_KEY_ID + ${PU}_BACKUP_AWS_SECRET_ACCESS_KEY" >&2
  fi
  # Prod refuses a replica on the primary's cloud, so that cannot be the advice.
  if [ "$ENVN" = prod ]; then
    echo "  Or, for a NEW cluster that stays on one cloud: environment = \"dev\" with" >&2
    echo "  s3_replica_endpoint = ${PRIMARY_EP} (environment names the state bucket)." >&2
  else
    echo "  Or point s3_replica_endpoint back at ${PRIMARY_EP} to keep one cloud." >&2
  fi
  exit 1
fi

# --- Application backups (restic, Longhorn, CNPG) ------------------------------
#
# The seed and the apps need the pair, and it used to be created by hand, or only under backup_immutability: a default install
# then had no replica twin, and cnpg-store-replicate failed with NoSuchBucket every 15 minutes (infra #391, lab 28B). Created in
# every mode; "lock" asks for object lock only when backup_immutability is governance or compliance (LOCKING), so with off
# these are plain buckets, as the state and logs buckets are.
ensure_bucket "$BACKUPS_PRIMARY" "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" lock ||
  echo "  ⚠ ${BACKUPS_PRIMARY} not ready: restic, Longhorn and CNPG have no destination"
ensure_bucket "${BACKUPS_PRIMARY}-backup" "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK" "$BACKUP_SK" lock ||
  echo "  ⚠ ${BACKUPS_PRIMARY}-backup not ready: the second copy of the application backups has no destination (cluster-verify reports it)"

# --- Protection (backup_immutability) -----------------------------------------
#
# Opt-in. A versioned bucket turns a delete into a marker; an object lock keeps the version itself until the retention
# ends. Neither stops a key that is allowed DeleteObjectVersion from removing an UNLOCKED version: the in-cluster keys need
# a policy for that (docs/backup-policy.md, section 4), and s3-isolation-check.sh is what proves it.
PROT_FAIL=()
protect() { # name endpoint region ak sk lock|nolock
  oa_protect_bucket "$1" "$2" "$3" "$4" "$5" "$IMMUT" "$RETENTION" "$6" || PROT_FAIL+=("$1")
}
if [ "$IMMUT" != off ]; then
  echo "▶ Protecting the buckets that hold copies (backup_immutability = ${IMMUT}, ${RETENTION} days)"
  protect "$STATE_PRIMARY"             "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" nolock
  protect "$ARTIFACT_PRIMARY"          "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" nolock
  protect "$BACKUPS_PRIMARY"           "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" lock
  protect "$LOGS_BUCKET"               "$PRIMARY_EP" "$PRIMARY_REGION" "$PRIMARY_AK" "$PRIMARY_SK" lock
  protect "${STATE_PRIMARY}-backup"    "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK"  "$BACKUP_SK"  lock
  protect "${ARTIFACT_PRIMARY}-backup" "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK"  "$BACKUP_SK"  lock
  protect "${BACKUPS_PRIMARY}-backup"  "$REPLICA_EP" "$REPLICA_REGION" "$BACKUP_AK"  "$BACKUP_SK"  lock
  if [ "${#PROT_FAIL[@]}" -gt 0 ]; then
    echo "⚠ NOT protected as asked: ${PROT_FAIL[*]}"
    echo "  The provider refused or did not confirm (above). Nothing was deleted or loosened. Lower backup_immutability, or fix the"
    echo "  bucket, and run this again; OA_BUCKET_PROTECTION_STRICT=1 makes this a failure."
    [ "${OA_BUCKET_PROTECTION_STRICT:-0}" != 1 ] || exit 1
  fi
elif [ "$ENVN" = prod ]; then
  echo "  ~ backup_immutability = off: nothing here stops a stolen S3 key from deleting the copies (docs/backup-policy.md, section 3)"
fi

# --- Audit sink (audit_sink_placement) ------------------------------------------------------------------------------------
#
# Class A, zero loss: unlike every bucket above, a sink bucket that cannot be created WITH its object lock, or whose lock mode and
# retention cannot be read back as asked, is a FAILURE, not a warning. A log copy that is not locked is a copy the attacker
# it is meant for can delete. The keys that open it are those of the cloud that HOLDS it (as for the replica store).
if [ "$AS_PLACEMENT" != off ]; then
  AUDIT_BUCKET="$(oa_audit_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
  AS_FAIL=()
  echo "▶ Audit sink (${AS_PLACEMENT}, object lock ${AS_MODE} ${AS_DAYS} days)"
  for n in 1 2; do
    v="AS_EP$n"; as_ep="${!v}"; v="AS_RG$n"; as_rg="${!v}"; v="AS_KIND$n"; as_kind="${!v}"
    [ -n "$as_ep" ] || continue
    as_ak="$(oa_audit_sink_operator_cred "$PROVIDER" "$as_ep" ak)"; as_sk="$(oa_audit_sink_operator_cred "$PROVIDER" "$as_ep" sk)"
    # An OVH sink of an OVH cluster lives in its OWN OVH project (infra #393): the cluster's operator keys would create the bucket in
    # the CLUSTER's project (and OVH bucket names are unique platform-wide, so a bucket pre-created in the sink's project would make
    # the create fail). The sink's own pair (OA_AUDIT_SINK_S3_* / OA_AUDIT_SINK_SECONDARY_S3_*, the one seed-openbao.sh stores) creates
    # it there. OVH offers no bucket policy (infra #379), so that pair can hold the right; no other cloud's sink pair does.
    if [ "$PROVIDER" = ovh ] && [ "$(provider_of_endpoint "$as_ep")" = ovh ]; then
      if [ "$n" = 1 ]; then v=OA_AUDIT_SINK_S3; else v=OA_AUDIT_SINK_SECONDARY_S3; fi
      d_ak="${v}_ACCESS_KEY_ID"; d_sk="${v}_SECRET_ACCESS_KEY"
      if [ -n "${!d_ak:-}" ] && [ -n "${!d_sk:-}" ]; then
        as_ak="${!d_ak}"; as_sk="${!d_sk}"; echo "    the sink's own pair (${v}_*) creates it: its own OVH project"
      fi
    fi
    if [ -z "$as_ak" ] || [ -z "$as_sk" ]; then
      echo "✗ no S3 credentials in scope for the audit sink ${as_ep} (the keys of the cloud that HOLDS it: see docs/audit-sink.md)" >&2
      AS_FAIL+=("${AUDIT_BUCKET}@${as_ep}"); continue
    fi
    LOCKING=yes   # create_bucket reads it: a sink bucket is ALWAYS created with object lock, whatever backup_immutability says
    if ! ensure_bucket "$AUDIT_BUCKET" "$as_ep" "$as_rg" "$as_ak" "$as_sk" lock; then AS_FAIL+=("${AUDIT_BUCKET}@${as_ep}"); continue; fi
    oa_protect_bucket "$AUDIT_BUCKET" "$as_ep" "$as_rg" "$as_ak" "$as_sk" "$(tr '[:upper:]' '[:lower:]' <<<"$AS_MODE")" "$AS_DAYS" lock ||
      AS_FAIL+=("${AUDIT_BUCKET}@${as_ep}")
    echo "    ${as_kind}: ${as_ep} (${as_rg})"
  done
  if [ "${#AS_FAIL[@]}" -gt 0 ]; then
    echo "✗ audit sink NOT ready: ${AS_FAIL[*]}. Class A means no sink is better than a sink that is not locked: nothing was loosened;" >&2
    echo "  fix the cause above (the provider refused, or the keys do not open that store) and run this again." >&2
    exit 1
  fi
fi

echo "✓ buckets ready"
