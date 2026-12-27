#!/usr/bin/env bash
# Prints what a DEDICATED S3 key pair of this cluster needs, with the real bucket names and no identifier: the bucket policy of
# the pair's own bucket, the operator-only policy for every OTHER bucket of the project, and the rights the pair must hold.
# It creates nothing and calls no provider. The principal is yours to give (PAIR_PRINCIPAL, OPERATOR_PRINCIPAL), else a
# placeholder is printed. Infra #368: the replica pair had no recipe; docs/backup-policy.md, section 4, says how to use it.
#
#   scripts/ops/backup-key-recipe.sh <cluster.tfvars> <primary|replica|verify-primary|verify-replica|loki|audit-sink|audit-sink-secondary|audit-sink-watch|audit-sink-secondary-watch>
#
# primary  backup/s3-primary  -> s3-<project>-<provider>-backups-<env>            (restic, Barman, Longhorn)
# replica  backup/s3-replica  -> <that bucket>-backup, on the replica store       (restic, the CNPG archive copy, etcd, the verifier)
# verify-primary  backup/s3-verify-primary -> the primary's bucket, READ ONLY (the backup verifier, apps #148)
# verify-replica  backup/s3-verify-replica  -> the replica's bucket, READ ONLY. The verifier runs restic with --no-lock, so no write is
#                 needed; both pairs are optional (without them it keeps the write-capable ones and says so in its log).
# loki     observability/loki-s3 -> s3-<project>-<provider>-logs-<env>
# audit-sink            audit/sink           -> s3-<project>-<provider>-audit-<env> on the first audit sink's store (infra #318, docs/audit-sink.md)
# audit-sink-secondary  audit/sink-secondary -> the same name on the second sink's store (audit_sink_placement = both)
#                       The sink pair may delete only restic's own lock objects (<prefix>/*/locks/*): `restic backup` takes a lock
#                       even with --no-lock (lab S, F2); the bucket is object-locked and the watcher ignores only those markers.
# audit-sink-watch      (never in OpenBao)   -> the same bucket, READ ONLY, for the off-cluster watcher (docs/audit-sink.md 11.1); -secondary-watch: the
#                       second sink's. A bucket has ONE policy: the one printed holds both pairs, PAIR_PRINCIPAL (the shipper's) and
#                       WATCHER_PRINCIPAL. `audit-sink` prints the same one when WATCHER_PRINCIPAL is set, so a re-run does not drop the watcher.
# Policy shapes: Scaleway (bucket policy version 2023-04-17, principal {"SCW": "application_id:<id>"}) is the measured one;
# Outscale uses an AWS-style principal and is an expectation (the store refused dedicated keys in lab 15B, infra #377); OVH's
# S3 API has no bucket policy, so only the rights are printed and the user's policy goes through the OVH API (not verified).
# An OVH key pair reaches every bucket of its project (no bucket policy exists to narrow it, infra #393). The recipe cannot know
# whether the sink has a project of its own: it stops (exit 2) until the operator names it in OVH_SINK_PROJECT_ID, and prints the
# proof to run. That is an attestation, not a check; the one value it refuses is the project of an OVH cluster itself (OS_PROJECT_ID).
# Exit 0 printed; 2 usage.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/audit-sink.sh"
USAGE="usage: backup-key-recipe.sh <cluster.tfvars> <primary|replica|verify-primary|verify-replica|loki|audit-sink|audit-sink-secondary|audit-sink-watch|audit-sink-secondary-watch>"
TFVARS="${1:?$USAGE}"; KIND="${2:?$USAGE}"
[ -f "$TFVARS" ] || { echo "✗ tfvars not found: $TFVARS" >&2; exit 2; }
case "$KIND" in primary | replica | verify-primary | verify-replica | loki | audit-sink | audit-sink-secondary | audit-sink-watch | audit-sink-secondary-watch) ;; *) echo "✗ kind must be primary, replica, verify-primary, verify-replica, loki, audit-sink, audit-sink-secondary, audit-sink-watch or audit-sink-secondary-watch" >&2; exit 2 ;; esac
# A verify pair lives where its read-write twin does: same bucket, same other buckets to close.
RO=0; BASE_KIND="$KIND"
case "$KIND" in verify-primary) RO=1; BASE_KIND=primary ;; verify-replica) RO=1; BASE_KIND=replica ;; audit-sink-watch | audit-sink-secondary-watch) RO=1; BASE_KIND="${KIND%-watch}" ;; esac
command -v jq >/dev/null 2>&1 || { echo "✗ jq required" >&2; exit 2; }

CLUSTER="$(tfv "$TFVARS" cluster_name)"; ROLE="$(tfv "$TFVARS" cluster_role)"; ENVN="$(tfv "$TFVARS" environment)"
PROVIDER="$(tfv_provider "$TFVARS")"
STORE_PROVIDER="$PROVIDER"   # who HOLDS the bucket: the replica pair lives on the replica store, which may be another cloud (lab 19: OVH)
if [ "$BASE_KIND" = replica ]; then rp="$(provider_of_endpoint "$(tfv "$TFVARS" s3_replica_endpoint)")"; [ -z "$rp" ] || STORE_PROVIDER="$rp"; fi
SINK_EP=""; SINK_PROJECT=""
case "$BASE_KIND" in audit-sink | audit-sink-secondary)
  oa_audit_sink_load "$TFVARS" || exit 2
  [ "$AS_PLACEMENT" != off ] || { echo "✗ audit_sink_placement is off in $TFVARS: there is no sink to make a key for" >&2; exit 2; }
  if [ "$BASE_KIND" = audit-sink ]; then SINK_EP="$AS_EP1"; else SINK_EP="$AS_EP2"; fi
  [ -n "$SINK_EP" ] || { echo "✗ $KIND: this tfvars has no such sink (audit_sink_placement = $AS_PLACEMENT)" >&2; exit 2; }
  STORE_PROVIDER="$(provider_of_endpoint "$SINK_EP")"; STORE_PROVIDER="${STORE_PROVIDER:-$PROVIDER}"
  if [ "$STORE_PROVIDER" = ovh ]; then
    [[ "${OVH_SINK_PROJECT_ID:-}" =~ ^[A-Za-z0-9_-]+$ ]] || {
      echo "✗ $KIND on OVH: the pair of an OVH S3 user reaches EVERY bucket of its project (OVH has no bucket policy), so it is not dedicated" >&2
      echo "  unless the sink has an OVH project of its own. Create that project and its S3 user, then name it: OVH_SINK_PROJECT_ID=<project id> (infra #393, docs/audit-sink.md, section 4)." >&2
      exit 2; }
    [ "$PROVIDER" != ovh ] || [ "${OS_PROJECT_ID:-}" != "$OVH_SINK_PROJECT_ID" ] || {
      echo "✗ $KIND on OVH: OVH_SINK_PROJECT_ID is OS_PROJECT_ID, the cluster's own project: the sink needs a project of its own (infra #393)." >&2; exit 2; }
    SINK_PROJECT=" project ${OVH_SINK_PROJECT_ID}"
  fi ;; esac
PROJECT="$(oa_project "$CLUSTER" "$(tfv "$TFVARS" bucket_suffix)")"
STATE="$(oa_state_bucket "$PROJECT" "$PROVIDER" "$ENVN")"; ARTIFACT="$(oa_artifact_bucket "$PROJECT" "$PROVIDER" "$ROLE" "$ENVN")"
BACKUPS="$(oa_backup_bucket "$PROJECT" "$PROVIDER" "$ENVN")"; LOGS="$(oa_logs_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
AUDIT="$(oa_audit_bucket "$PROJECT" "$PROVIDER" "$ENVN")"
case "$BASE_KIND" in primary) OWN="$BACKUPS"; OTHERS=("$STATE" "$ARTIFACT" "$LOGS") ;;
                replica) OWN="$BACKUPS-backup"; OTHERS=("$STATE-backup" "$ARTIFACT-backup") ;;
                loki)    OWN="$LOGS"; OTHERS=("$STATE" "$ARTIFACT" "$BACKUPS") ;;
                # The sink's own bucket, and the buckets of this cluster that sit on the SAME store (an account's other buckets are open
                # to a key pair without a policy on Scaleway): the primary ones when the sink is the cluster's provider, the -backup
                # ones when the replica store is the sink's provider.
                audit-sink*) OWN="$AUDIT"; OTHERS=()
                  [ "$STORE_PROVIDER" != "$PROVIDER" ] || OTHERS+=("$STATE" "$ARTIFACT" "$BACKUPS" "$LOGS")
                  [ "$(provider_of_endpoint "$(tfv "$TFVARS" s3_replica_endpoint)")" != "$STORE_PROVIDER" ] || OTHERS+=("$STATE-backup" "$ARTIFACT-backup" "$BACKUPS-backup") ;; esac
PAIR="${PAIR_PRINCIPAL:-<principal of the pair>}"; OPER="${OPERATOR_PRINCIPAL:-<principal of the operator>}"
case "$STORE_PROVIDER" in
  scaleway) principal() { jq -cn --arg p "$1" '{SCW: ("application_id:" + $p)}'; }; opprincipal() { jq -cn --arg p "$1" '{SCW: ("user_id:" + $p)}'; } ;;
  *)        principal() { jq -cn --arg p "$1" '{AWS: $p}'; }; opprincipal() { principal "$1"; } ;;
esac

WATCHER="${WATCHER_PRINCIPAL:-}"; case "$KIND" in *-watch) WATCHER="${WATCHER:-<principal of the watcher>}" ;; esac
# What audit-sink-check.sh --no-decrypt calls: list, list versions, read the versioning and the lock. No object is read.
WATCH_BACT='["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketVersions", "s3:GetBucketVersioning", "s3:GetBucketObjectLockConfiguration"]'

OBJ_ACTIONS='["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]'
echo "# ${KIND} pair for ${STORE_PROVIDER}${SINK_PROJECT} (bucket ${OWN})"
echo
echo "## Rights the pair must hold on ${OWN} (nothing else; apps/base/backup/README.md, 'S3 rights of a dedicated key pair')"
case "$KIND" in *-watch) echo "  bucket:  $(jq -r 'join(", ")' <<<"$WATCH_BACT")" ;; *)
echo "  bucket:  s3:ListBucket (it is also HeadBucket), s3:GetBucketLocation$([ "$RO" = 1 ] || echo ", s3:ListBucketMultipartUploads")" ;; esac
case "$KIND" in
  verify-*)
    OBJ_ACTIONS='["s3:GetObject"]'
    echo "  objects: s3:GetObject only   (the verifier runs restic with --no-lock and the Barman stage only reads, apps #148)"
    echo "  withheld: s3:PutObject, s3:DeleteObject, s3:DeleteObjectVersion, multipart, versioning, lifecycle, object-lock and retention changes, bucket deletion, every other bucket" ;;
  *-watch)
    OBJ_ACTIONS='["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]'   # the shipper's, in the shared policy
    echo "  objects: none (the watcher decrypts nothing: it lists the objects and versions, and reads the lock)"
    echo "  withheld: every read, write and delete of an object, versioning, lifecycle, object-lock and retention changes, bucket deletion, every other bucket" ;;
  audit-sink*)
    OBJ_ACTIONS='["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]'
    echo "  objects: s3:GetObject, s3:PutObject, s3:AbortMultipartUpload, s3:ListMultipartUploadParts; s3:DeleteObject ONLY on ${AS_PREFIX}/*/locks/*"
    echo "           (restic backup takes and removes its own lock even with --no-lock; the bucket is object-locked: docs/audit-sink.md, section 4)"
    echo "  withheld: s3:DeleteObject outside the locks, s3:DeleteObjectVersion, versioning, lifecycle, object-lock and retention changes, bucket deletion, every other bucket" ;;
  *)
    echo "  objects: s3:GetObject, s3:PutObject (with the AES256 server-side-encryption request), s3:DeleteObject,"
    echo "           s3:AbortMultipartUpload, s3:ListMultipartUploadParts"
    echo "  withheld: s3:DeleteObjectVersion, versioning, lifecycle, object-lock and retention changes, bucket deletion, every other bucket" ;;
esac
if [ "$STORE_PROVIDER" = scaleway ]; then
  case "$KIND" in *-watch) echo "  Scaleway IAM (project-wide sets): ObjectStorageBucketsRead + ObjectStorageObjectsRead on the application; the bucket policies isolate" ;;
    *) echo "  Scaleway IAM (project-wide sets): ObjectStorageBucketsRead + ObjectStorageObjectsRead/Write/Delete on the application; the bucket policies isolate" ;; esac
fi
[ "$STORE_PROVIDER" != ovh ] || echo "  OVH: no bucket policy through the S3 API; give the S3 user the same rights through the OVH API (not verified)"
case "$KIND" in audit-sink*) [ "$STORE_PROVIDER" != ovh ] || {
  echo "  OVH: the key pair of an OVH S3 user CANNOT be isolated per bucket (no bucket policies): it reaches every bucket of that OVH project."
  echo "       You named the sink's own project (${OVH_SINK_PROJECT_ID}): the pair is dedicated only if it reaches this one bucket. Prove it, with the pair's keys:"
  echo "         aws s3api list-buckets --endpoint-url ${SINK_EP}   # must list ${OWN} and nothing else" ; } ;; esac
if [ "$STORE_PROVIDER" != ovh ]; then
  echo
  echo "## Bucket policy of ${OWN} (apply with the operator's keys: aws s3api put-bucket-policy --bucket ${OWN} --policy file://policy.json)"
  echo "## put-bucket-policy REPLACES the bucket's whole policy: read the current one first (get-bucket-policy) and keep the statements of its other pairs"
  BACT='["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]'
  case "$KIND" in verify-*) BACT='["s3:ListBucket", "s3:GetBucketLocation"]' ;; esac
  LOCKS=""; case "$KIND" in audit-sink*) LOCKS="$AS_PREFIX" ;; esac   # the sink pair also removes restic's own locks, nothing else
  jq -n --arg b "$OWN" --argjson bact "$BACT" --argjson objact "$OBJ_ACTIONS" --argjson pp "$(principal "$PAIR")" --argjson op "$(opprincipal "$OPER")" --arg locks "$LOCKS" \
    --argjson wp "$(principal "$WATCHER")" --arg w "$WATCHER" --argjson wact "$WATCH_BACT" '{
    Version: "2023-04-17", Id: ("oa-" + $b),
    Statement: ([
      {Sid: "operator", Effect: "Allow", Principal: $op, Action: "s3:*", Resource: [$b, ($b + "/*")]},
      {Sid: "pair-bucket", Effect: "Allow", Principal: $pp, Action: $bact, Resource: $b},
      {Sid: "pair-objects", Effect: "Allow", Principal: $pp,
       Action: $objact, Resource: ($b + "/*")}]
      + (if $locks == "" then [] else [{Sid: "pair-restic-locks", Effect: "Allow", Principal: $pp,
       Action: ["s3:DeleteObject"], Resource: ($b + "/" + $locks + "/*/locks/*")}] end)
      + (if $locks == "" or $w == "" then [] else [{Sid: "watcher-bucket", Effect: "Allow", Principal: $wp, Action: $wact, Resource: $b}] end))}'
  for b in "${OTHERS[@]}"; do
    echo
    echo "## Operator-only policy of ${b} (the pair must not open it; a bucket WITHOUT a policy is open to the pair on Scaleway)"
    jq -n --arg b "$b" --argjson op "$(opprincipal "$OPER")" '{
      Version: "2023-04-17", Id: ("oa-" + $b),
      Statement: [{Sid: "operator-only", Effect: "Allow", Principal: $op, Action: "s3:*", Resource: [$b, ($b + "/*")]}]}'
  done
fi
echo
echo "## Then prove it, before and after seeding"
[ "$RO" = 1 ] || echo "  S3_ENDPOINT=<endpoint> S3_BUCKET=${OWN} AWS_ACCESS_KEY_ID=<ak> AWS_SECRET_ACCESS_KEY=<sk> OpenAether-apps/scripts/ops/check-backup-key-rights.sh"
case "$KIND" in
  verify-*)
    VP=OA_BACKUP_VERIFY_; [ "$KIND" = verify-primary ] || VP=OA_BACKUP_VERIFY_REPLICA_
    echo "  (check-backup-key-rights.sh needs write rights: do NOT run it with this pair. The isolation check asserts the read-only shape instead.)"
    echo "  ${VP}S3_ACCESS_KEY_ID=<ak> ${VP}S3_SECRET_ACCESS_KEY=<sk> scripts/ops/s3-isolation-check.sh ${TFVARS}   (list own bucket allowed, put and delete refused, every other bucket refused)"
    echo "  then seed it: the same variables with scripts/ops/seed-openbao.sh (writes secret/backup/s3-verify-$([ "$KIND" = verify-primary ] && echo primary || echo replica))" ;;
  *-watch)
    SV=OA_AUDIT_SINK_S3; WS=primary; [ "$KIND" = audit-sink-watch ] || { SV=OA_AUDIT_SINK_SECONDARY_S3; WS=secondary; }
    echo "  ${SV}_ACCESS_KEY_ID=<ak> ${SV}_SECRET_ACCESS_KEY=<sk> scripts/ops/audit-sink-check.sh ${TFVARS} --sink ${WS} --no-decrypt   (must be green)"
    echo "  and a put, a delete and a put-object-lock-configuration made with the pair must be refused (on OVH they are not: infra #379)"
    echo "  then the watcher's environment file (scripts/ops/systemd/audit-sink-watch.service). Never seed it in OpenBao." ;;
  audit-sink*)
    SEEDVAR=OA_AUDIT_SINK_S3; [ "$KIND" = audit-sink ] || SEEDVAR=OA_AUDIT_SINK_SECONDARY_S3
    echo "  ${SEEDVAR}_ACCESS_KEY_ID=<ak> ${SEEDVAR}_SECRET_ACCESS_KEY=<sk> scripts/ops/seed-openbao.sh ...   (the seed writes secret/audit/sink)"
    echo "  then the delivery and integrity proof: scripts/ops/audit-sink-check.sh ${TFVARS}" ;;
  *)
echo "  OA_BACKUP_$([ "$KIND" = replica ] && echo REPLICA_)S3_ACCESS_KEY_ID=<ak> OA_BACKUP_$([ "$KIND" = replica ] && echo REPLICA_)S3_SECRET_ACCESS_KEY=<sk> OA_ISOLATION_REAL_VERSION=1 scripts/ops/s3-isolation-check.sh ${TFVARS}" ;;
esac
