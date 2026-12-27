#!/usr/bin/env bash
# ==============================================================================
# infra-verify.sh (infra #408): "Cilium and Flux run the pinned version" and "the apps ref Flux follows is git_ref"; the
# platform CNPG Clusters (0.4.0); the WAL archiving of the database-profile Clusters (infra #430); the cluster-identity
# ConfigMap against the rendered map (infra #409).
#
# The real infra-verify.sh runs in a throwaway layout with a stub kubectl whose answers come from fixture files, against the REAL
# committed artifacts. Every other section of the verifier is answered green or left unanswered (it counts as UNCHECKED, which
# does not matter here: only the lines of the two new sections are judged, and the exit code is judged against BAD lines).
# Mutations: the check must FAIL when the cluster is behind, when it is ahead, when the live ref or the tfvars differ, and say
# UNKNOWN (not pass) when it cannot read. Offline, no cluster.
# ==============================================================================
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1

PASS=0; FAIL=0
ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL + 1)); }
command -v jq >/dev/null || { echo "✗ jq is required" >&2; exit 1; }
BASH_BIN="$(command -v bash)"
# shellcheck source=../lib/common.sh
source scripts/lib/common.sh; source scripts/lib/pins.sh
REAL_M=infrastructure/opentofu/cluster/bootstrap-manifests

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
C="$W/infrastructure/opentofu/cluster"; FX="$W/fx"; M="$C/bootstrap-manifests"
mkdir -p "$C/envs" "$M" "$W/scripts/dev" "$W/scripts/lib" "$W/scripts/internal" "$W/bin" "$FX"
cp scripts/dev/infra-verify.sh "$W/scripts/dev/"; cp scripts/lib/common.sh scripts/lib/pins.sh "$W/scripts/lib/"
cp "$REAL_M"/{cilium.yaml,cilium-hubble-drops.yaml,flux-install.yaml} "$M/"
# The declared CoreDNS image falls back to the module's Renovate-tracked default (infra #392): the real file.
mkdir -p "$W/infrastructure/opentofu/modules/talos"; cp infrastructure/opentofu/modules/talos/variables.tf "$W/infrastructure/opentofu/modules/talos/"
DNSIMG="$(oa_declared_coredns_image "$PWD" /dev/null)"; [ -n "$DNSIMG" ] || { echo "✗ no coredns_image_tag default in modules/talos/variables.tf" >&2; exit 1; }
printf 'variable "git_ref" {\n  default = "refs/tags/0.0.1"\n}\nvariable "talos_version" {\n  default = "v1.14.4"\n}\nvariable "kubernetes_version" {\n  default = "v1.37.1"\n}\n' >"$C/variables.tf"
TFV="$C/envs/management-stub.tfvars"
oa_artifact_pins flux "$M/flux-install.yaml" >"$W/flux.target"
oa_artifact_pins cilium "$M/cilium.yaml" >"$W/cilium.target"
awk '/^kind: / { w = ($2 == "CustomResourceDefinition"); n = 0; next } w && !n && /^  name: / { print $2; n = 1 }' "$M/flux-install.yaml" >"$W/flux.crds"
[ "$(wc -l <"$W/flux.crds")" = 15 ] || { echo "✗ the committed artifact does not give 15 Flux CRDs" >&2; exit 1; }
# Derived from the committed pin, not written out: Flux 2.10 moved it to 1.10 and a hard-coded v1.9.6 / v1.9.9 made "ahead" mean "behind".
KPIN="$(awk '$2 == "kustomize-controller" { print $3 }' "$W/flux.target")"; SPIN="$(awk '$2 == "source-controller" { print $3 }' "$W/flux.target")"
SAHEAD="${SPIN%.*}.$(( ${SPIN##*.} + 3 ))"
KBEHIND="$(IFS=. read -r ma mi _ <<<"${KPIN#v}"; echo "v${ma}.$((mi - 1)).5")"  # exactly one minor behind the pin, whatever the pin
case "$KPIN$SAHEAD$KBEHIND" in *[!0-9v.]*|"") echo "✗ cannot derive the fixture versions from the pin" >&2; exit 1 ;; esac

cat >"$W/stub" <<STUB
#!/usr/bin/env bash
n="\$(basename "\$0")"
[ "\$n" = sleep ] && exit 0
# tofu answers one question: the rendered cluster-identity map (infra #409); every other tofu call fails, as with no state.
if [ "\$n" = tofu ]; then
  [ "\$*" = "output -json cluster_identity" ] && [ ! -f "$FX/identity.unreadable" ] && [ -f "$FX/identity.want" ] && { cat "$FX/identity.want"; exit 0; }
  exit 1
fi
# aws answers like a CLI with no credentials: the verifier's backup checks read UNCHECKED, as in CI, instead of starting the real CLI
# (about 1 s each, twice per run: most of the cost of this file).
if [ "\$n" = aws ]; then echo "Unable to locate credentials" >&2; exit 255; fi
[ "\$n" = kubectl ] || exit 1
# A kubectl that answers rc 0 but writes a warning on stderr (a deprecation notice, discovery noise): the answer on stdout is still the JSON.
[ -f "$FX/warn.stderr" ] && echo "Warning: policy/v1beta1 PodSecurityPolicy is deprecated in v1.21+, unavailable in v1.25+" >&2
render() {
  while read -r _ n t; do
    case "\$2" in
      deploy) rr=1; grep -qx "\$n" "$FX/flux.notready" 2>/dev/null && rr=0
              jq -nc --arg n "\$n" --arg i "ghcr.io/fluxcd/\$n:\$t" --argjson rr "\$rr" '{metadata:{name:\$n,generation:1},spec:{replicas:1,template:{spec:{containers:[{image:\$i}]}}},status:{observedGeneration:1,readyReplicas:\$rr}}' ;;
      ds) jq -nc --arg n "\$n" --arg i "quay.io/cilium/\$n:\$t@sha256:abc" '{metadata:{name:\$n},spec:{template:{spec:{containers:[{image:\$i}]}}}}' ;;
    esac
  done <"\$1" | jq -s '{items: .}'
}
case "\$*" in
  *"get --raw"*) echo ok ;;
  *"get crd -l app.kubernetes.io/part-of=flux -o json") # the Flux CRDs, all Established (infra #448)
    [ -f "$FX/flux.crd.unreadable" ] && exit 1
    while read -r c; do grep -qx "\$c" "$FX/flux.crd.missing" 2>/dev/null && continue
      jq -nc --arg n "\$c" '{metadata:{name:\$n},status:{conditions:[{type:"Established",status:"True"}]}}'
    done <"$W/flux.crds" | jq -s '{items: .}' ;;
  *"custom-columns=V:.status.nodeInfo.osImage"*) echo "Talos (v1.14.4)" ;;
  *"custom-columns=V:.status.nodeInfo.kubeletVersion"*) echo "v1.37.1" ;;
  *"get nodes"*"--no-headers"*) printf 'a Ready cp 1d\nb Ready w 1d\nc Ready w 1d\n' ;;
  *"k8s-app=cilium"*) printf 'c1 1/1 Running\nc2 1/1 Running\nc3 1/1 Running\n' ;;
  *"deploy coredns -o json") [ -f "$FX/coredns.unreadable" ] && exit 1; cat "$FX/coredns.json" ;;
  *"deploy coredns"*) echo 2 ;;
  *"deploy cilium-operator -o json") [ -f "$FX/operator.unreadable" ] && exit 1; cat "$FX/operator.json" ;;
  *"get ns "*|*"get namespace "*) [ -f "$FX/no-flux-ns" ] && exit 1; echo Active ;;
  *"wait --for=condition=Available"*) echo ok ;;
  "-n flux-system get deployments -o json") [ -f "$FX/flux.unreadable" ] && exit 1; render "$FX/flux.live" deploy ;;
  "-n kube-system get daemonsets,deployments -o json") [ -f "$FX/cilium.unreadable" ] && exit 1; render "$FX/cilium.live" ds ;;
  *"gitrepositories.source.toolkit.fluxcd.io openaether -o json") [ -f "$FX/gr.unreadable" ] && exit 1; cat "$FX/gr.json" ;;
  *"kustomizations.kustomize.toolkit.fluxcd.io openaether-platform -o json") cat "$FX/ks.json" ;;
  *"get clusters.postgresql.cnpg.io -A -l openaether.io/db-profile -o json")
    [ -f "$FX/cnpg.nocrd" ] && { echo "error: the server doesn't have a resource type \"clusters\"" >&2; exit 1; }
    [ -f "$FX/cnpgp.unreadable" ] && { echo "Unable to connect to the server" >&2; exit 1; }
    cat "$FX/cnpgp.json" ;;
  *"get helmreleases.helm.toolkit.fluxcd.io -A -o json")
    [ -f "$FX/hr.unreadable" ] && { echo "Unable to connect to the server" >&2; exit 1; }
    cat "$FX/hr.json" ;;
  *"get configmap cluster-identity -o json")
    [ -f "$FX/cm.missing" ] && { echo 'Error from server (NotFound): configmaps "cluster-identity" not found' >&2; exit 1; }
    [ -f "$FX/cm.unreadable" ] && { echo "Unable to connect to the server" >&2; exit 1; }
    cat "$FX/cm.json" ;;
  *"get clusters.postgresql.cnpg.io -l openaether.io/managed=true -o json")
    [ -f "$FX/cnpg.nocrd" ] && { echo "error: the server doesn't have a resource type \"clusters\"" >&2; exit 1; }
    [ -f "$FX/cnpg.unreadable" ] && { echo "Unable to connect to the server" >&2; exit 1; }
    cat "$FX/cnpg.json" ;;
  *"exec "*"-c postgres -- psql -U postgres -Atc "*)
    [ -f "$FX/exec.unreadable" ] && exit 1
    sql=""; for a; do sql="\$a"; done
    case "\$sql" in
      "show synchronous_standby_names") cat "$FX/names.txt" ;;
      "select application_name, sync_state from pg_stat_replication") cat "$FX/repl.txt" ;;
      *) exit 1 ;;
    esac ;;
  *"get failoverquorums.postgresql.cnpg.io "*)
    [ -f "$FX/fq.missing" ] && { echo 'Error from server (NotFound): failoverquorums "x" not found' >&2; exit 1; }
    [ -f "$FX/fq.unreadable" ] && { echo "Unable to connect to the server" >&2; exit 1; }
    echo "failoverquorum.postgresql.cnpg.io/x" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$W/stub"; for t in kubectl sleep tofu aws; do ln -s "$W/stub" "$W/bin/$t"; done

mkdns() { # <replicas> <hard hostname spread: true|false> [image] — the Deployment kube-system/coredns as the apiserver returns it
  jq -nc --argjson r "$1" --argjson h "$2" --arg i "${3:-$DNSIMG}" '{spec:{replicas:$r,template:{spec:({containers:[{name:"coredns",image:$i}]} + (if $h then {topologySpreadConstraints:[{topologyKey:"kubernetes.io/hostname",whenUnsatisfiable:"DoNotSchedule",maxSkew:1}]} else {} end))}}}' >"$FX/coredns.json"; }
mkop() { jq -nc --argjson r "$1" '{spec:{replicas:$r}}' >"$FX/operator.json"; }
mkgr() { jq -nc --arg r "$1" '{spec:{ref:{name:$r}}}' >"$FX/gr.json"; }
mkks() { jq -nc --arg r "$1" '{spec:{postBuild:{substitute:{GIT_REF:$r}}}}' >"$FX/ks.json"; }
IDMAP='{"CLUSTER_NAME":"c-dev-stub","BACKUP_S3_BUCKET":"bkt-marker-7f3a","BACKUP_S3_ENDPOINT":"https://s3.example.invalid"}'
mkid() { jq -nc --argjson d "$1" '{metadata:{name:"cluster-identity",namespace:"flux-system"},data:$d}' >"$FX/cm.json"; }   # <live data json>
reset() {
  rm -rf "$FX"; mkdir -p "$FX"; cp "$W/flux.target" "$FX/flux.live"; cp "$W/cilium.target" "$FX/cilium.live"
  mkgr refs/tags/0.4.0; mkks refs/tags/0.4.0; mkdns 3 true; mkop 2
  echo '{"items":[]}' >"$FX/cnpg.json"; echo '{"items":[]}' >"$FX/cnpgp.json"; echo '{"items":[]}' >"$FX/hr.json"
  printf '%s' "$IDMAP" >"$FX/identity.want"; mkid "$IDMAP"
  printf 'git_ref = "refs/tags/0.4.0"\ndeploy_flux = true\ncluster_name = "c"\nenvironment = "dev"\n' >"$TFV"
  cp "$REAL_M"/{cilium.yaml,cilium-hubble-drops.yaml,flux-install.yaml} "$M/"; rm -f "$C"/.flux-apply-unfinished-*
}
setlive() { awk -v n="$2" -v t="$3" '$2 == n { $3 = t } { print }' "$FX/$1" >"$FX/x" && mv "$FX/x" "$FX/$1"; }
run() { ( env -i PATH="$W/bin:$PATH" HOME="$W" API_TIMEOUT=2 NODES_TIMEOUT=2 DNS_TIMEOUT=2 ${EXTRA:-} "$BASH_BIN" "$W/scripts/dev/infra-verify.sh" "${1:-stub}" management ) </dev/null >"$W/raw" 2>&1; rc=$?
  sed 's/\x1b\[[0-9;]*m//g' "$W/raw" >"$W/out"; }
line() { grep -F -- "$1" "$W/out" | grep -F -- "$2" | head -1; }   # <section hint> <text>
has() { grep -qF -- "$1" "$W/out"; }
badline() { grep -E '^  ✗' "$W/out" | grep -F -- "$1" | head -1; }
unkline() { grep -E '^  \?' "$W/out" | grep -F -- "$1" | head -1; }

echo "--- Cilium and Flux at the pin ---"
reset; run
has "✓ Cilium run the pinned version (v1.20.6)" && has "✓ Flux controllers run the pinned version" && ok "both pass at the pin" || bad "$(grep -n 'Cilium\|Flux' "$W/out")"
has "the GitRepository and GIT_REF both follow the declared git_ref (refs/tags/0.4.0)" && ok "the apps ref passes when the three agree" || bad "no apps ref pass"

echo "--- mutation: Cilium behind / ahead / missing / unreadable ---"
reset; setlive cilium.live cilium v1.19.5; run
{ [ -n "$(badline 'Cilium: cilium pinned v1.20.6 running v1.19.5')" ] && has "BEHIND" && has "rebuild aside" && [ "$rc" -ne 0 ]; } && ok "Cilium behind: BAD with the rebuild-aside pointer, run fails" || bad "$(grep Cilium "$W/out")"
reset; setlive cilium.live cilium-operator v1.21.0; run
{ [ -n "$(badline 'Cilium: cilium-operator pinned v1.20.6 running v1.21.0')" ] && has "AHEAD of the pin" && [ "$rc" -ne 0 ]; } && ok "Cilium ahead: BAD (both directions), run fails" || bad "$(grep Cilium "$W/out")"
reset; grep -v ' cilium-operator ' "$FX/cilium.live" >"$FX/x"; mv "$FX/x" "$FX/cilium.live"; run
[ -n "$(badline 'cilium-operator pinned v1.20.6 not running')" ] && ok "a pinned workload that is not running is BAD" || bad "$(grep Cilium "$W/out")"
reset; : >"$FX/cilium.unreadable"; run
[ -n "$(unkline 'Cilium: could not read the running workloads')" ] && ! has "✓ Cilium run the pinned" && [ "$rc" -ne 0 ] && ok "unreadable: UNKNOWN, not a pass" || bad "$(grep Cilium "$W/out")"
reset; printf 'cilium_hubble_drop_log = true\n' >>"$TFV"; run
has "✓ Cilium run the pinned version" && ok "cilium_hubble_drop_log reads the hubble-drops artifact (same version, passes)" || bad "$(grep Cilium "$W/out")"
reset; printf 'cilium_manifest = <<EOT\nx\nEOT\n' >>"$TFV"; run
[ -n "$(unkline 'cilium_manifest or flux_manifest is overridden')" ] && ok "an overridden manifest is UNCHECKED" || bad "no override line"

echo "--- mutation: Flux behind / ahead / extra / unreadable ---"
reset; setlive flux.live kustomize-controller "$KBEHIND"; run
{ [ -n "$(badline "Flux controllers: kustomize-controller pinned ${KPIN} running ${KBEHIND}")" ] && has "task cluster-bootstrap-sync PROVIDER=stub ROLE=management APPLY=1" && has "BEHIND"; } && ok "Flux behind: BAD with the command to run" || bad "$(grep Flux "$W/out")"
reset; setlive flux.live source-controller "$SAHEAD"; run
{ [ -n "$(badline "source-controller pinned ${SPIN} running ${SAHEAD}")" ] && has "AHEAD of the pin" && [ "$rc" -ne 0 ]; } && ok "Flux ahead: BAD" || bad "$(grep Flux "$W/out")"
reset; echo "flux old-controller v0.1.0" >>"$FX/flux.live"; run
[ -n "$(badline 'old-controller running v0.1.0 not pinned')" ] && ok "a controller running that the pin does not have is BAD" || bad "$(grep Flux "$W/out")"
reset; : >"$FX/flux.unreadable"; run
[ -n "$(unkline 'Flux controllers: could not read the running workloads')" ] && ok "unreadable: UNKNOWN" || bad "$(grep Flux "$W/out")"
reset; printf 'git_ref = "refs/tags/0.4.0"\n' >"$TFV"; run
! has "Flux controllers" && ! has "apps ref Flux follows" && ok "deploy_flux not true: neither Flux check runs" || bad "Flux checks ran without deploy_flux"

echo "--- infra #448: the Flux tags are at the pin but the install is not finished (a refused or interrupted apply) ---"
reset; run
! has "install is not finished" && has "✓ Flux controllers run the pinned version" && ok "(control) a finished install at the pin raises nothing" || bad "$(grep Flux "$W/out")"
reset; echo kustomize-controller >"$FX/flux.notready"; run
{ [ -n "$(badline 'Flux controllers: at the pinned tags, but the install is not finished: deployment/kustomize-controller: 0 of 1 replicas ready')" ] && has "✓ Flux controllers run the pinned version" \
    && has "task cluster-bootstrap-sync PROVIDER=stub ROLE=management APPLY=1" && [ "$rc" -ne 0 ]; } \
  && ok "a Deployment at the pinned tag with no ready replica: BAD, run fails, with the command that finishes it" || bad "$(grep Flux "$W/out")"
reset; sed -n 5p "$W/flux.crds" >"$FX/flux.crd.missing"; run
{ [ -n "$(badline "customresourcedefinition/$(cat "$FX/flux.crd.missing"): not found")" ] && [ "$rc" -ne 0 ]; } \
  && ok "a Flux CRD that is not there (refused, never applied): BAD although every tag is at the pin" || bad "$(grep Flux "$W/out")"
reset; : >"$FX/flux.crd.unreadable"; run
{ [ -n "$(unkline 'whether the install is finished is UNCHECKED')" ] && [ "$rc" -ne 0 ]; } \
  && ok "the CRDs unreadable: UNKNOWN, not a pass" || bad "$(grep Flux "$W/out")"
# A refused UPDATE of an existing CRD leaves nothing in the cluster: the marker cluster-bootstrap-sync.sh writes is the only trace.
reset; : >"$C/.flux-apply-unfinished-management-stub"; run
{ [ -n "$(badline 'Flux controllers: at the pinned tags, but the install is not finished: the last apply of flux-install.yaml was refused or interrupted')" ] && [ "$rc" -ne 0 ]; } \
  && ok "the marker of a refused or interrupted apply: BAD although every tag, rollout and CRD looks right" || bad "$(grep Flux "$W/out")"

echo "--- mutation: the apps ref, both directions ---"
reset; mkgr refs/tags/0.3.2; run
{ [ -n "$(badline 'the GitRepository openaether follows refs/tags/0.3.2, git_ref declares refs/tags/0.4.0')" ] && has "task cluster-apps-ref PROVIDER=stub ROLE=management APPLY=1" && [ "$rc" -ne 0 ]; } && ok "live GitRepository behind the tfvars: BAD with the command" || bad "$(grep -i 'ref' "$W/out")"
reset; mkks refs/tags/0.3.2; run
[ -n "$(badline 'GIT_REF of the Kustomization openaether-platform is'"'"'refs/tags/0.3.2'"'"'')" ] || [ -n "$(badline "refs/tags/0.3.2', git_ref declares refs/tags/0.4.0")" ]
[ $? -eq 0 ] && [ "$rc" -ne 0 ] && ok "live GIT_REF differs: BAD" || bad "$(grep -i 'ref' "$W/out")"
reset; mkgr refs/tags/0.5.0; mkks refs/tags/0.5.0; run
{ [ -n "$(badline 'follows refs/tags/0.5.0, git_ref declares refs/tags/0.4.0')" ] && has "keep the cluster's ref"; } && ok "cluster AHEAD of the tfvars: BAD too, with the way to keep it" || bad "$(grep -i 'ref' "$W/out")"
reset; printf 'git_ref = "refs/tags/0.5.0"\ndeploy_flux = true\n' >"$TFV"; run
[ -n "$(badline 'git_ref declares refs/tags/0.5.0')" ] && ok "the tfvars changed and the cluster not: BAD" || bad "$(grep -i 'ref' "$W/out")"
reset; : >"$FX/gr.unreadable"; run
[ -n "$(unkline 'apps ref is UNCHECKED')" ] && ! has "both follow the declared git_ref" && ok "objects unreadable: UNKNOWN, not a pass" || bad "$(grep -i 'ref' "$W/out")"
reset; jq -nc '{spec:{ref:{tag:"0.4.0"}}}' >"$FX/gr.json"; run
[ -n "$(unkline 'no spec.ref.name')" ] && ok "another ref form: UNKNOWN" || bad "$(grep -i 'ref' "$W/out")"
reset; mkgr refs/heads/lab/x; mkks refs/heads/lab/x; printf 'git_ref = "refs/heads/lab/x"\ndeploy_flux = true\n' >"$TFV"; run
has "both follow the declared git_ref" && has "is a branch, a moving ref" && ok "a branch in sync passes but is warned about" || bad "$(grep -i 'ref' "$W/out")"
reset; EXTRA=TF_VAR_git_ref=refs/tags/0.3.2 run
[ -n "$(badline 'git_ref declares refs/tags/0.3.2')" ] && ok "TF_VAR_git_ref wins over the tfvars, like tofu" || bad "$(grep -i 'ref' "$W/out")"

echo "--- study LAB-B2: the platform CNPG Clusters run the 0.4.0 synchronous replication and archive ---"
SYNCB='{"method":"any","number":1,"dataDurability":"required","failoverQuorum":true}'
mkcl() { # <name> <instances> <sync json|null> <ContinuousArchiving status> [labels json] — the Clusters a list returns (one file)
  jq -nc --arg n "$1" --argjson i "$2" --argjson s "$3" --arg a "$4" --argjson l "${5:-{\}}" \
    '{metadata:{name:$n, labels:({"openaether.io/managed":"true"} + $l)}, spec:{instances:$i, postgresql:(if $s == null then {} else {synchronous:$s} end)},
      status:{currentPrimary:"\($n)-1", conditions:[{type:"ContinuousArchiving", status:$a}]}}'
}
cnpg_fx() { jq -sc '{items: .}' >"$FX/cnpg.json"; }
cnpg_ok() { printf 'ANY 1 ("db-2","db-3")\n' >"$FX/names.txt"; printf 'db-2|quorum\ndb-3|quorum\n' >"$FX/repl.txt"; }
CNPGH="The platform CNPG Clusters"
reset; run
! has "$CNPGH" && ok "no CNPG Cluster in the namespace: the section is silent" || bad "section printed"
reset; : >"$FX/cnpg.nocrd"; run
! has "$CNPGH" && ! has "could not list the CNPG" && ok "no CNPG CRD (a pure-infra cluster): silent, not UNKNOWN" || bad "$(grep -i cnpg "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; cnpg_ok; run
has "✓ foundation-databases/db: ContinuousArchiving True" && has "✓ foundation-databases/db: synchronous_standby_names set on db-1, 2 replica(s) quorum/sync" && has "✓ foundation-databases/db: the FailoverQuorum object exists" \
  && [ -z "$(badline 'foundation-databases/db')" ] && ok "a converged Cluster passes all four checks" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 null True | cnpg_fx; printf '\n' >"$FX/names.txt"; : >"$FX/repl.txt"; run
{ [ -n "$(badline 'foundation-databases/db: spec.postgresql.synchronous is not the 0.4.0 block')" ] && has "task cnpg-presync PROVIDER=stub ROLE=management APPLY=1" && [ "$rc" -ne 0 ]; } \
  && ok "a 0.3.x Cluster (no block): BAD with the command to run, run fails" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$(jq -c '.dataDurability = "preferred"' <<<"$SYNCB")" True | cnpg_fx; cnpg_ok; run
[ -n "$(badline 'is not the 0.4.0 block')" ] && ok "a weaker block (durability preferred) is BAD too" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" False | cnpg_fx; cnpg_ok; run
{ [ -n "$(badline 'ContinuousArchiving is False')" ] && has "docs/upgrade.md (break-glass R1, R2)" && has "task backup-verify"; } && ok "ContinuousArchiving False: BAD with the pointers" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; printf '\n' >"$FX/names.txt"; printf 'db-2|async\ndb-3|async\n' >"$FX/repl.txt"; run
{ [ -n "$(badline 'synchronous_standby_names is EMPTY on db-1')" ] && has "cloudnative-pg#11627" && has "select pg_reload_conf()"; } && ok "declared and synchronous_standby_names EMPTY: BAD with the reload" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 null True | cnpg_fx; cnpg_ok; run
[ -n "$(badline 'the running state and the declaration disagree')" ] && ok "running synchronous but not declared: BAD (the other direction)" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; printf 'ANY 1 ("db-2")\n' >"$FX/names.txt"; printf 'db-2|quorum\ndb-3|async\n' >"$FX/repl.txt"; run
[ -n "$(badline 'only 1 of 2 replica(s) are quorum/sync')" ] && ok "one replica not in the quorum: BAD" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; cnpg_ok; : >"$FX/fq.missing"; run
[ -n "$(badline 'FailoverQuorum object does not exist')" ] && ok "declared failoverQuorum and no object: BAD" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 null True | cnpg_fx; printf '\n' >"$FX/names.txt"; : >"$FX/repl.txt"; run
[ -n "$(badline 'a FailoverQuorum object exists but the spec does not declare')" ] && ok "an object the spec does not declare: BAD (the other direction)" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; cnpg_ok; : >"$FX/exec.unreadable"; run
[ -n "$(unkline 'could not ask the primary db-1')" ] && ! has "synchronous_standby_names set on" && [ "$rc" -ne 0 ] && ok "the primary cannot be asked: UNKNOWN, not a pass" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 "$SYNCB" True | cnpg_fx; cnpg_ok; : >"$FX/fq.unreadable"; run
[ -n "$(unkline 'could not read the FailoverQuorum object')" ] && ok "the FailoverQuorum object cannot be read: UNKNOWN" || bad "$(grep 'foundation-databases' "$W/out")"
reset; : >"$FX/cnpg.unreadable"; run
[ -n "$(unkline 'could not list the CNPG Clusters of foundation-databases')" ] && ok "the list fails (not 'no CRD'): UNKNOWN" || bad "$(grep -i cnpg "$W/out")"
reset; { mkcl db 3 "$SYNCB" True; mkcl app-ha 3 null False '{"openaether.io/db-profile":"ha"}'; mkcl rt-x 1 null False; } | cnpg_fx; cnpg_ok; run
! has "app-ha" && ! has "rt-x" && ok "a profile Cluster and an rt-* copy are not judged (same selection as cnpg-presync)" || bad "$(grep 'foundation-databases' "$W/out")"
reset; mkcl db 3 null False | cnpg_fx; run local
! has "$CNPGH" && ok "provider local: not judged" || bad "local judged"

echo "--- infra #430: the WAL archiving of the database-profile Clusters (all namespaces), red at once ---"
PCH="The profile CNPG Clusters"
ARCHMSG='rpc error: code = Unknown desc = unexpected failure invoking barman-cloud-wal-archive: exit status 1'
mkpc() { # <namespace> <name> <profile> <ContinuousArchiving status|none> <age in seconds|none> <plugin|none> [message] — one profile Cluster
  jq -nc --arg ns "$1" --arg n "$2" --arg p "$3" --arg a "$4" --arg c "$([ "$5" = none ] || date -u -d "@$(( $(date +%s) - $5 ))" +%FT%TZ)" --arg pl "$6" --arg m "${7:-}" \
    '{metadata:{namespace:$ns, name:$n, creationTimestamp:$c, labels:{"openaether.io/managed":"true","openaether.io/db-profile":$p}},
      spec:{instances:3, plugins:(if $pl == "plugin" then [{name:"barman-cloud.cloudnative-pg.io", isWALArchiver:true}] else [] end)},
      status:{conditions:(if $a == "none" then [] else [{type:"ContinuousArchiving", status:$a, reason:"ContinuousArchivingFailing", message:$m}] end)}}'
}
pcl_fx() { jq -sc '{items: .}' >"$FX/cnpgp.json"; }
reset; run
! has "$PCH" && ok "no profile Cluster: the section is silent" || bad "section printed"
reset; mkpc apps-team app-ha ha False 600 plugin "$ARCHMSG" | pcl_fx; run
{ [ -n "$(badline 'apps-team/app-ha (profile ha): ContinuousArchiving is False')" ] && has "unexpected failure invoking barman-cloud-wal-archive: exit status 1" \
  && has "kubectl cnpg status app-ha -n apps-team" && has "traps.md" && [ "$rc" -ne 0 ]; } \
  && ok "a profile Cluster with ContinuousArchiving False: BAD at once, naming the Cluster and the condition message, run fails" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
reset; mkpc apps-team app-ha ha False 20 plugin "$ARCHMSG" | pcl_fx; run
{ has "~ apps-team/app-ha (profile ha): ContinuousArchiving is False" && grep -qE 'created [0-9]+ s ago' "$W/out" && has "unexpected failure invoking barman-cloud-wal-archive" \
  && [ -z "$(badline 'app-ha')" ] && [ -z "$(unkline 'app-ha')" ] && ! has "✓ apps-team/app-ha"; } \
  && ok "False on a Cluster seconds old: a warning with its age and the message (a new Cluster is not archiving at second 0), never green" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
reset; { mkpc apps-team a-bad ha False none plugin "$ARCHMSG"; mkpc apps-team a-abs ha none none plugin; } | pcl_fx; run
{ [ -n "$(badline 'apps-team/a-bad (profile ha): ContinuousArchiving is False')" ] && [ -n "$(unkline 'apps-team/a-abs (profile ha): no ContinuousArchiving condition')" ]; } \
  && ok "an unreadable creation time never gives a grace: False is BAD, an absent condition is UNKNOWN" || bad "$(grep -i 'a-bad\|a-abs' "$W/out")"
reset; { mkpc apps-team a-fut ha False -3600 plugin "$ARCHMSG"; mkpc apps-team b-fut ha none -3600 plugin; mkpc apps-team c-skew ha False -20 plugin "$ARCHMSG"; } | pcl_fx; run
{ [ -n "$(badline 'apps-team/a-fut (profile ha): ContinuousArchiving is False')" ] && [ -n "$(unkline 'apps-team/b-fut (profile ha): no ContinuousArchiving condition')" ] \
  && grep -F 'a-fut' "$W/out" | grep -qF "ahead of this machine's clock" && grep -F 'b-fut' "$W/out" | grep -qF "ahead of this machine's clock"; } \
  && ok "a creation time far ahead of this clock (1 h): the age is unknown, so NO grace (False BAD, absent UNKNOWN), and the line says the clock is the reason" || bad "$(grep -i 'a-fut\|b-fut' "$W/out")"
{ has "~ apps-team/c-skew (profile ha): ContinuousArchiving is False" && [ -z "$(badline 'c-skew')" ] && [ -z "$(unkline 'c-skew')" ]; } \
  && ok "a creation time a few seconds ahead (ordinary clock skew): still a young Cluster, a warning" || bad "$(grep -i 'c-skew' "$W/out")"
reset; mkpc apps-team app-ha ha True 600 plugin | pcl_fx; run
{ has "✓ apps-team/app-ha (profile ha): ContinuousArchiving True" && [ -z "$(badline 'app-ha')" ] && [ -z "$(unkline 'app-ha')" ]; } && ok "ContinuousArchiving True: passes" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
reset; { mkpc team-a a-ha ha True 600 plugin; mkpc team-b b-std standard False 600 plugin "$ARCHMSG"; } | pcl_fx; run
{ has "✓ team-a/a-ha (profile ha): ContinuousArchiving True" && [ -n "$(badline 'team-b/b-std (profile standard): ContinuousArchiving is False')" ] && [ -z "$(badline 'team-a/a-ha')" ]; } \
  && ok "two namespaces: each Cluster judged on its own, the good one stays green" || bad "$(grep -i 'a-ha\|b-std' "$W/out")"
reset; mkpc apps-team app-ha ha none 600 plugin | pcl_fx; run
{ [ -n "$(unkline 'apps-team/app-ha (profile ha): no ContinuousArchiving condition')" ] && ! has "✓ apps-team/app-ha" && [ "$rc" -ne 0 ]; } \
  && ok "archiving declared and the condition still absent after the grace: UNKNOWN, not a pass" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
reset; mkpc apps-team app-ha ha none 20 plugin | pcl_fx; run
{ has "~ apps-team/app-ha (profile ha): no ContinuousArchiving condition yet" && [ -z "$(unkline 'app-ha')" ] && [ -z "$(badline 'app-ha')" ]; } \
  && ok "a Cluster 20 s old that has no condition yet: a warning, not a failure" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
reset; mkpc apps-team app-light light none 600 none | pcl_fx; run
! has "app-light" && ok "a Cluster that declares no WAL archiver (light) and has no condition: nothing to judge, no line" || bad "$(grep -i 'app-light' "$W/out")"
reset; mkpc apps-team app-light light False 600 none "$ARCHMSG" | pcl_fx; run
[ -n "$(badline 'apps-team/app-light (profile light): ContinuousArchiving is False')" ] && ok "a condition that IS False is BAD whatever the Cluster declares" || bad "$(grep -i 'app-light' "$W/out")"
reset; mkpc apps-team rt-abc ha False 600 plugin "$ARCHMSG" | pcl_fx; run
! has "rt-abc" && ok "an rt-* restore-test copy is not judged (same selection as the platform loop)" || bad "$(grep -i 'rt-abc' "$W/out")"
reset; : >"$FX/cnpgp.unreadable"; run
[ -n "$(unkline 'could not list the profile CNPG Clusters')" ] && [ "$rc" -ne 0 ] && ok "the profile list fails (not 'no CRD'): UNKNOWN" || bad "$(grep -i 'profile' "$W/out")"
reset; : >"$FX/cnpg.nocrd"; run
! has "$PCH" && ! has "could not list the profile" && ok "no CNPG CRD (a pure-infra cluster): silent, not UNKNOWN" || bad "$(grep -i 'profile' "$W/out")"
reset; mkpc apps-team app-ha ha False 600 plugin "$ARCHMSG" | pcl_fx; run local
! has "$PCH" && ok "provider local: not judged" || bad "local judged"
reset; { mkcl db 3 "$SYNCB" True; } | cnpg_fx; cnpg_ok; mkpc apps-team app-ha ha False 600 plugin "$ARCHMSG" | pcl_fx; run
{ has "✓ foundation-databases/db: ContinuousArchiving True" && [ -z "$(badline 'foundation-databases/db')" ] && [ -n "$(badline 'apps-team/app-ha')" ]; } \
  && ok "the platform lines are unchanged beside a failing profile Cluster" || bad "$(grep -i 'foundation-databases\|app-ha' "$W/out")"

echo "--- infra #409: the cluster-identity ConfigMap holds what the config renders ---"
IDH="The cluster-identity ConfigMap"
IDFIX="task cluster-identity-sync PROVIDER=stub ROLE=management APPLY=1"
reset; run
has "✓ the cluster-identity ConfigMap holds the 3 keys the config renders" && ok "in sync: passes" || bad "$(grep -i 'identity' "$W/out")"
reset; mkid '{"CLUSTER_NAME":"c-dev-stub","BACKUP_S3_ENDPOINT":"https://s3.example.invalid"}'; run
{ [ -n "$(badline 'the cluster-identity ConfigMap differs from the config: 1 key(s) missing or different (BACKUP_S3_BUCKET)')" ] && has "$IDFIX" && [ "$rc" -ne 0 ]; } \
  && ok "a rendered key missing on the cluster (an older release's ConfigMap): BAD, naming the key and the command, run fails" || bad "$(grep -i 'identity' "$W/out")"
reset; mkid '{"CLUSTER_NAME":"c-dev-stub","BACKUP_S3_BUCKET":"OTHER","BACKUP_S3_ENDPOINT":"https://s3.example.invalid"}'; run
{ [ -n "$(badline '1 key(s) missing or different (BACKUP_S3_BUCKET)')" ] && ! has "OTHER" && ! has "bkt-marker-7f3a"; } \
  && ok "a value that differs: BAD, and no value is printed (keys only)" || bad "$(grep -i 'identity' "$W/out")"
reset; mkid '{"CLUSTER_NAME":"c-dev-stub","BACKUP_S3_BUCKET":"bkt-marker-7f3a","BACKUP_S3_ENDPOINT":"https://s3.example.invalid","LOCAL_ONLY":"keep"}'; run
{ has "✓ the cluster-identity ConfigMap holds the 3 keys" && [ -z "$(badline 'cluster-identity')" ]; } \
  && ok "a key the config does not render is not judged (the sync leaves it alone too)" || bad "$(grep -i 'identity' "$W/out")"
reset; mkid '{}'; run
[ -n "$(badline '3 key(s) missing or different (BACKUP_S3_BUCKET, BACKUP_S3_ENDPOINT, CLUSTER_NAME)')" ] && ok "an empty ConfigMap: all three keys named, sorted" || bad "$(grep -i 'identity' "$W/out")"
reset; : >"$FX/cm.missing"; run
{ [ -n "$(badline 'the cluster-identity ConfigMap does not exist although deploy_flux = true')" ] && has "docs/upgrade.md" && [ "$rc" -ne 0 ]; } \
  && ok "no ConfigMap although Flux is on: BAD, with the pointer" || bad "$(grep -i 'identity' "$W/out")"
reset; : >"$FX/cm.unreadable"; run
{ [ -n "$(unkline 'could not read the ConfigMap cluster-identity')" ] && ! has "✓ the cluster-identity ConfigMap"; } && ok "the ConfigMap cannot be read: UNKNOWN, not a pass" || bad "$(grep -i 'identity' "$W/out")"
reset; : >"$FX/identity.unreadable"; run
{ [ -n "$(unkline 'could not read the cluster_identity output from the state')" ] && ! has "✓ the cluster-identity ConfigMap"; } && ok "the rendered map cannot be read: UNKNOWN" || bad "$(grep -i 'identity' "$W/out")"
reset; printf '{}' >"$FX/identity.want"; run
[ -n "$(unkline 'renders an empty cluster_identity although deploy_flux is true')" ] && ok "an empty rendered map with deploy_flux true: UNKNOWN (state and config disagree)" || bad "$(grep -i 'identity' "$W/out")"
reset; printf 'git_ref = "refs/tags/0.4.0"\n' >"$TFV"; mkid '{}'; run
! has "$IDH" && ok "deploy_flux not true: the identity ConfigMap is not asked for" || bad "identity checked without deploy_flux"
reset; mkid '{}'; run local
! has "$IDH" && ok "provider local: not judged" || bad "local judged"

echo "--- infra #430 and #409: a kubectl read is JSON on stdout only (stderr noise never decides), and an unparsable answer is never green ---"
reset; : >"$FX/warn.stderr"; mkid '{}'; mkpc apps-team app-ha ha False 600 plugin "$ARCHMSG" | pcl_fx; mkcl db 3 "$SYNCB" False | cnpg_fx; cnpg_ok; run
{ [ -n "$(badline '3 key(s) missing or different (BACKUP_S3_BUCKET, BACKUP_S3_ENDPOINT, CLUSTER_NAME)')" ] && ! has "✓ the cluster-identity ConfigMap"; } \
  && ok "identity: a warning on stderr with exit 0 does not turn an EMPTY ConfigMap green" || bad "$(grep -i 'identity' "$W/out")"
[ -n "$(badline 'apps-team/app-ha (profile ha): ContinuousArchiving is False')" ] \
  && ok "profile: a warning on stderr with exit 0 does not hide a False Cluster" || bad "$(grep -i 'app-ha\|profile' "$W/out")"
[ -n "$(badline 'foundation-databases/db: ContinuousArchiving is False')" ] \
  && ok "platform: a warning on stderr with exit 0 does not hide a False Cluster" || bad "$(grep -i 'foundation-databases' "$W/out")"
reset; echo 'this is not json' >"$FX/cm.json"; echo 'nor is this' >"$FX/cnpgp.json"; echo 'nor this' >"$FX/cnpg.json"; run
{ [ -n "$(unkline 'could not read the ConfigMap cluster-identity')" ] && ! has "✓ the cluster-identity ConfigMap"; } \
  && ok "identity: an answer that is not JSON: UNKNOWN, not a pass" || bad "$(grep -i 'identity' "$W/out")"
[ -n "$(unkline 'could not list the profile CNPG Clusters')" ] \
  && ok "profile: an answer that is not JSON: UNKNOWN, not silence" || bad "$(grep -i 'profile' "$W/out")"
[ -n "$(unkline 'could not list the CNPG Clusters of foundation-databases')" ] \
  && ok "platform: an answer that is not JSON: UNKNOWN, not silence" || bad "$(grep -i 'foundation-databases' "$W/out")"

echo "--- lab 0.6.1: a HelmRelease that never installs is red, although its Kustomization is Ready ---"
# <name> <age s> <Ready: True|False|Unknown|-> <Stalled: true|false> <failures> [suspend] [observedGeneration]
hr() { jq -nc --arg n "$1" --argjson age "$2" --arg r "$3" --argjson st "$4" --argjson f "$5" --argjson s "${6:-false}" --argjson g "${7:-1}" '
  (now - $age | todate) as $t | {metadata:{name:$n,namespace:"ns",generation:1,creationTimestamp:$t},spec:{suspend:$s},
   status:{observedGeneration:$g,installFailures:$f,conditions:((if $r == "-" then [] else [{type:"Ready",status:$r,reason:"R-\($n)",message:"line1\nline2",lastTransitionTime:$t}] end)
     + (if $st then [{type:"Stalled",status:"True",reason:"RetriesExceeded"}] else [] end))}}'; }
hrs() { jq -s '{items: .}' >"$FX/hr.json"; }
hrshow() { grep -i 'helmrelease' "$W/out"; }
reset; { hr good 9000 True false 0; hr off 9000 - false 0 true; } | hrs; run
{ has "✓ 1 HelmRelease(s) Ready" && [ -z "$(badline HelmRelease)" ] && ! has "ns/off"; } && ok "installed: passes, a suspended release is not judged" || bad "$(hrshow)"
reset; { hr good 9000 True false 0; hr zitadel 1200 False true 4; } | hrs; run
{ [ -n "$(badline 'HelmRelease ns/zitadel is failing: R-zitadel: line1 line2')" ] && has "✓ 1 HelmRelease(s) Ready" && [ "$rc" -ne 0 ]; } \
  && ok "helm-controller gave up (Stalled), even under the grace: BAD, naming the release and the reason" || bad "$(hrshow)"
reset; hr zitadel 300 Unknown false 1 | hrs; run
{ has "~ HelmRelease ns/zitadel is not installed yet" && [ -z "$(badline HelmRelease)" ] && ! has "HelmRelease(s) Ready"; } \
  && ok "still installing: a warning that names it, never counted as passed" || bad "$(hrshow)"
reset; hr zitadel 4000 Unknown false 2 | hrs; run
[ -n "$(badline 'ns/zitadel is failing')" ] && ok "past the grace and retrying after failures: BAD" || bad "$(hrshow)"
reset; hr zitadel 4000 False false 0 | hrs; run
[ -n "$(badline 'ns/zitadel is failing')" ] && ok "past the grace, Ready False for more than 5 minutes: BAD" || bad "$(hrshow)"
reset; hr grafana 90000 Unknown false 0 | hrs; run
{ has "~ HelmRelease ns/grafana is not installed yet" && [ -z "$(badline HelmRelease)" ]; } && ok "an upgrade in flight on an old release, no failure: a warning" || bad "$(hrshow)"
reset; hr grafana 90000 True false 0 false 0 | hrs; run
{ has "~ HelmRelease ns/grafana" && ! has "HelmRelease(s) Ready"; } && ok "Ready True for an older generation is not a pass" || bad "$(hrshow)"
reset; : >"$FX/hr.unreadable"; run
[ -n "$(unkline 'could not list the HelmReleases')" ] && ok "the list cannot be read: UNKNOWN" || bad "$(hrshow)"
reset; echo 'not json' >"$FX/hr.json"; run
[ -n "$(unkline 'could not read the HelmReleases')" ] && ok "an answer that is not JSON: UNKNOWN" || bad "$(hrshow)"

echo "--- K2 (lab 26): CoreDNS runs the declared replica count and spread, both directions ---"
reset; run
has "✓ CoreDNS runs the declared 3 replica(s) with a hard spread over nodes" && ok "3 nodes, 3 replicas, hard spread: passes" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 2 false; run
{ [ -n "$(badline 'CoreDNS has 2 replica(s) (spec), the config declares 3')" ] && has "BEHIND the declaration" \
  && has "kubectl -n kube-system patch deployment coredns --type merge --patch-file scripts/ops/coredns-ha-patch.json" && [ "$rc" -ne 0 ]; } \
  && ok "the Talos-created Deployment (2 replicas, no spread): BAD with the one-time command, run fails" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 5 true; run
{ [ -n "$(badline 'CoreDNS has 5 replica(s) (spec), the config declares 3')" ] && has "AHEAD of the declaration"; } && ok "more replicas than declared: BAD too (both directions)" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 3 false; run
{ [ -n "$(badline 'no hard spread over nodes')" ] && [ "$rc" -ne 0 ]; } && ok "the right count without the hard spread: BAD" || bad "$(grep -i coredns "$W/out")"
reset; : >"$FX/coredns.unreadable"; run
{ [ -n "$(unkline 'could not read Deployment kube-system/coredns')" ] && ! has "✓ CoreDNS runs the declared"; } && ok "unreadable: UNKNOWN, not a pass" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 2 false; printf 'coredns_ha = false\n' >>"$TFV"; run
! has "✓ CoreDNS runs the declared" && [ -z "$(badline 'CoreDNS has')" ] && ok "coredns_ha = false: the Talos Deployment is what is declared, nothing to compare" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 2 false; run local
! has "✓ CoreDNS runs the declared" && ok "provider local: not judged" || bad "local judged"
echo "--- infra #392: CoreDNS runs the declared image ---"
reset; run
has "✓ CoreDNS runs the declared image $DNSIMG" && ok "the module default runs: passes" || bad "$(grep -i 'coredns' "$W/out")"
reset; mkdns 3 true registry.k8s.io/coredns/coredns:v0.0.1; run
{ [ -n "$(badline "CoreDNS runs registry.k8s.io/coredns/coredns:v0.0.1, the config declares $DNSIMG")" ] && has "task cluster-coredns-ha PROVIDER=stub ROLE=management APPLY=1" && [ "$rc" -ne 0 ]; } \
  && ok "an older running tag (a Renovate bump of the default): BAD with the converge command, run fails" || bad "$(grep -i coredns "$W/out")"
reset; printf 'coredns_image_tag = "v9.9.9"\n' >>"$TFV"; run
[ -n "$(badline "the config declares registry.k8s.io/coredns/coredns:v9.9.9")" ] && ok "a tag set in the tfvars is the declared one" || bad "$(grep -i coredns "$W/out")"
reset; EXTRA="TF_VAR_coredns_image_tag=v8.8.8" run
[ -n "$(badline "the config declares registry.k8s.io/coredns/coredns:v8.8.8")" ] && ok "TF_VAR_coredns_image_tag wins over the tfvars" || bad "$(grep -i coredns "$W/out")"
reset; jq -c '.spec.template.spec.containers = []' "$FX/coredns.json" >"$FX/x" && mv "$FX/x" "$FX/coredns.json"; run
{ [ -n "$(unkline 'could not read the image of the coredns container')" ] && ! has "✓ CoreDNS runs the declared image"; } && ok "no coredns container: UNKNOWN, not a pass" || bad "$(grep -i coredns "$W/out")"
reset; mkdns 3 true registry.k8s.io/coredns/coredns:v0.0.1; printf 'coredns_ha = false\n' >>"$TFV"; run
[ -z "$(badline 'CoreDNS runs registry')" ] && ok "coredns_ha = false: the Talos image is not compared" || bad "$(grep -i coredns "$W/out")"
# the one-time patch must say what the manifest says (drift guard)
# (the patch is the 3-zone shape: the template rendered with zone_hard = true; cluster-coredns-ha.sh softens the zone term below 3 zones)
python3 -I - "$PWD/scripts/ops/coredns-ha-patch.json" "$PWD/infrastructure/opentofu/modules/talos/coredns.yaml.tftpl" <<'PY' && ok "scripts/ops/coredns-ha-patch.json equals the manifest's replicas, tolerations and spread (3 replicas, 3 zones: the zone term required)" || bad "the patch file drifted from coredns.yaml.tftpl"
import json, sys, yaml
patch = json.load(open(sys.argv[1]))
txt = open(sys.argv[2]).read().replace("${replicas}", "3").replace("${min_domains}", "3").replace("${image_tag}", "v0")
txt = txt.replace("${zone_when}", "DoNotSchedule").replace("${zone_min_domains}", "3")
txt = "".join(l for l in txt.splitlines(True) if not l.startswith("%{"))
zone = [c for c in patch["spec"]["template"]["spec"]["topologySpreadConstraints"] if c["topologyKey"] == "topology.kubernetes.io/zone"]
assert len(zone) == 1 and zone[0]["whenUnsatisfiable"] == "DoNotSchedule" and zone[0]["minDomains"] == 3 and zone[0]["nodeTaintsPolicy"] == "Honor", "the patch must carry the required zone term"
dep = next(d for d in yaml.safe_load_all(txt) if d and d["kind"] == "Deployment")
want = {"spec": {"replicas": dep["spec"]["replicas"], "template": {"spec": {k: dep["spec"]["template"]["spec"][k] for k in ("tolerations", "topologySpreadConstraints")}}}}
sys.exit(0 if patch == want else 1)
PY

echo "--- the Cilium operator runs 2 replicas (critical-path audit) ---"
reset; run
has "✓ the Cilium operator runs 2 replica(s)" && ok "2 replicas: passes" || bad "$(grep -i operator "$W/out")"
reset; mkop 1; run
{ [ -n "$(badline 'the Cilium operator has 1 replica(s), the manifest declares 2')" ] && has "kubectl -n kube-system patch deployment cilium-operator --type merge --patch-file scripts/ops/cilium-operator-ha-patch.json" && [ "$rc" -ne 0 ]; } \
  && ok "the Talos-created operator (1 replica): BAD with the one-time command, run fails" || bad "$(grep -i operator "$W/out")"
reset; : >"$FX/operator.unreadable"; run
{ [ -n "$(unkline 'could not read Deployment kube-system/cilium-operator')" ] && ! has "✓ the Cilium operator runs"; } && ok "unreadable: UNKNOWN, not a pass" || bad "$(grep -i operator "$W/out")"
reset; mkop 1; run local
! has "the Cilium operator has" && ok "provider local: not judged" || bad "local judged"
# the shipped manifest and the one-time patch say the same, and the local render keeps one replica
python3 -I - "$PWD/scripts/ops/cilium-operator-ha-patch.json" "$PWD/$REAL_M/cilium.yaml" "$PWD/$REAL_M/cilium-hubble-drops.yaml" <<'PY' && ok "cilium-operator-ha-patch.json equals the operator Deployment of both committed artifacts (2 replicas, zone preference, budget of one, required hostname anti-affinity)" || bad "the patch file or the committed Cilium artifacts drifted"
import json, sys, yaml
patch = json.load(open(sys.argv[1]))
for f in sys.argv[2:]:
    docs = [d for d in yaml.safe_load_all(open(f)) if d]
    dep = next(d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"] == "cilium-operator")
    pod = dep["spec"]["template"]["spec"]
    want = {"spec": {"replicas": dep["spec"]["replicas"], "strategy": dep["spec"]["strategy"], "template": {"spec": {"topologySpreadConstraints": pod["topologySpreadConstraints"]}}}}
    assert patch == want, f
    pdb = next(d for d in docs if d["kind"] == "PodDisruptionBudget" and d["metadata"]["name"] == "cilium-operator")
    assert pdb["spec"]["maxUnavailable"] == 1 and pdb["spec"]["selector"]["matchLabels"].items() <= dep["spec"]["template"]["metadata"]["labels"].items()
    anti = pod["affinity"]["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]
    assert any(t["topologyKey"] == "kubernetes.io/hostname" for t in anti), "hostnetwork pods must never share a node"
    assert dep["spec"]["replicas"] == 2
PY
grep -q -- '--set operator.replicas=1' scripts/bootstrap/render-bootstrap-manifests.sh && [ "$(grep -c -- '--set operator.replicas=1' scripts/bootstrap/render-bootstrap-manifests.sh)" = 1 ] \
  && ok "the local render keeps one operator replica (one Docker node); production renders 2" || bad "operator.replicas in the render script is not 1 (local) + 2 (production)"

echo
echo "pins-verify: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
