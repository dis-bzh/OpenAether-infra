#!/usr/bin/env bash
# OpenAether — rolling node replacement (zero-downtime ForceNew apply)
#
# The Talos image changes what a node must boot, and a plain `tofu apply` acts on
# every node AT ONCE → the 3 control planes go together → etcd loses quorum. This
# script does one node at a time: cordon+drain → targeted apply → wait for
# etcd/Longhorn → uncordon. Not for a node size change: an in-place update of
# every node that the roll refuses to mix in (foreign_changes); see docs/upgrade.md.
#
# Each node takes TWO applies: the instance first, then its Talos config once the
# new VM exists. The graph does not order those — modules/talos reads each node's
# address from IPAM, not from the instance — so in a single apply tofu configured
# the OLD VM a second before destroying it, and the replacement came up in
# maintenance mode. Every "kubelet not healthy after 600s" traced back to that.
#
# Before each node it PLANS and counts what would be destroyed, and refuses if
# that exceeds the resources it targets. "One node at a time" used to be an
# intention nothing checked: on 2026-08-12 one extra -target pulled a whole
# provider module in and a per-node apply replaced all three control planes
# together. The count is now the check.
#
# Four non-obvious points:
#   * `-replace` on the INSTANCE is ESSENTIAL, and `-target` is not enough:
#     -target narrows the plan, it forces nothing. Whether an image change is
#     ForceNew is provider-specific — true on Scaleway, false on OpenStack,
#     where image_id updates in place. Without the explicit replace, a Talos
#     version bump on OVH rewrote the attribute and left the VM booted on the
#     old image: state said v1.13.8, every node reported v1.13.7 (2026-08-12).
#   * `-replace` on talos_machine_configuration_apply is ESSENTIAL — it never
#     references the instance ID, so a replaced VM yields no diff and would stay
#     in maintenance mode, unconfigured.
#   * The target list EXCLUDES the data-volume resources (they must survive) but
#     INCLUDES the attach/link ones (they point at the old instance ID).
#
# Order: workers first, then control planes strictly one at a time, gated on
# etcd back to 3/3. Stops on the first failed gate.
#
# ⚠️ Exercised live on Scaleway, OVH and Outscale (--upgrade on all three;
# replacement only on Scaleway). Never on Proxmox. On Proxmox
# the worker data disk is inline on the VM: replacing a worker WIPES it and
# Longhorn rebuilds from the surviving replicas — check they are healthy first.
#
# Usage: rolling-replace.sh <provider> [--workers-only|--cp-only] [--upgrade]
#                          [--dry-run] [--yes] [--node=NAME|--ip=ADDR [--dead]]
#                          [--accept-sole-copy=<namespace>/<name>]...
#   --node / --ip: act on THIS node only (by Kubernetes node name, or private address when the Node object is gone).
#   --dead: the node does not answer (0.4.0 M4, `task cluster-replace-node`). No drain: the node is cordoned, its etcd
#   member removed (control plane), its Node object deleted so that its pods are freed at once, then the same two
#   applies recreate it. The survivors are checked first (etcd quorum, every other node Ready); replacement only.
#   --upgrade: `talosctl upgrade` in place (version changes) instead of
#   replacing the VM. Reads the target from talos_version in the tfvars.
#   --accept-sole-copy=<namespace>/<name>: a replacement wipes the node's disk, and a CNPG Cluster with ONE instance on a node-local
#   volume (the `light` profile) has no other copy (infra #425). The survey names such Clusters and asks; --yes does NOT answer it.
#   Unattended, each Cluster whose loss you accept is named with this flag (repeatable). Not asked with --upgrade (the disk is kept).
#   Needs: tofu init, AWS_* creds, open Talos tunnels, ./talosconfig + ./kubeconfig.
# ==============================================================================
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

# --- args --------------------------------------------------------------------
unset PLAN_ASSERT   # a hook of the shrink, not something the environment may set
PROVIDER="${1:-scaleway}"
shift || true
SCOPE="all"        # all | workers | cp
DRY_RUN=0
ASSUME_YES=0
ONLY_NODE=""      # --node=: replace/upgrade this node only
ONLY_IP=""        # --ip=: the same, by private address (the Node object may be gone)
DEAD=0            # --dead: the node does not answer; see the header
ACCEPT_SOLE_COPY=()   # --accept-sole-copy=<namespace>/<name>, repeatable: the single-instance Clusters whose loss is accepted
UPGRADE=0         # --upgrade: in-place `talosctl upgrade`, no VM replacement
# The role used to be the literal "management", here and in the Taskfile, while
# `task cluster-roll` declared a ROLE variable nothing read. So `cluster-upgrade
# ROLE=workload` applied the workload tfvars in both its phases and then rolled
# against the MANAGEMENT state. Defaulted, so every existing caller is unchanged.
ROLE="management"
# `--role=x`, one token: the loop below is a `for` over "$@" and cannot consume a
# following word. Splitting it into a while/shift parser to gain a space would
# rewrite the argument handling of every other flag for no benefit.
for arg in "$@"; do
  case "$arg" in
    --workers-only) SCOPE="workers" ;;
    --cp-only)      SCOPE="cp" ;;
    --dry-run)      DRY_RUN=1 ;;
    --upgrade)      UPGRADE=1 ;;
    --yes|-y)       ASSUME_YES=1 ;;
    --node=*)       ONLY_NODE="${arg#--node=}" ;;
    --ip=*)         ONLY_IP="${arg#--ip=}" ;;
    --dead)         DEAD=1 ;;
    --accept-sole-copy=*)
      [[ "${arg#--accept-sole-copy=}" == */* ]] || { echo "✗ --accept-sole-copy needs <namespace>/<name> (as the survey prints it): $arg" >&2; exit 2; }
      ACCEPT_SOLE_COPY+=("${arg#--accept-sole-copy=}") ;;
    --role=*)       ROLE="${arg#--role=}" ;;
    *) echo "✗ unknown flag: $arg" >&2; exit 2 ;;
  esac
done
[ -n "$ROLE" ] || { echo "✗ --role= given with no value" >&2; exit 2; }
if [[ $DEAD -eq 1 ]]; then
  [[ -n "$ONLY_NODE$ONLY_IP" ]] || { echo "✗ --dead needs --node=NAME or --ip=ADDR: it acts on one node" >&2; exit 2; }
  [[ $UPGRADE -eq 0 ]] || { echo "✗ --dead replaces a machine; it cannot be combined with --upgrade" >&2; exit 2; }
fi

# Provider → module name in cluster/main.tf (junction modules, count-gated).
case "$PROVIDER" in
  scaleway) MOD="scw" ;;
  ovh)      MOD="ovh" ;;
  outscale) MOD="outscale" ;;
  proxmox)  MOD="proxmox" ;;
  *) echo "✗ unknown provider: $PROVIDER (expected scaleway|ovh|outscale|proxmox)" >&2; exit 2 ;;
esac
# --upgrade has been exercised live on all three clouds (2026-08-13); the
# REPLACEMENT path (no --upgrade) on Scaleway, and for the control planes on OVH. Warn about the one that
# is actually unproven, not about the whole script — the blanket warning
# contradicted this file's own header and taught readers to ignore it.
if [[ "$PROVIDER" == "ovh" && "$UPGRADE" -eq 0 ]]; then
  # --cp-only was exercised live on OVH (2026-10-17); a worker replacement ran in lab 28 (O11) with one Octavia member per worker,
  # and has not run since the members became one set per pool (#418).
  echo "⚠ ovh: the control-plane REPLACEMENT has been exercised on a live cluster; the worker replacement has not run since" >&2
  echo "  the pool members became one set per pool (#418, docs/resilience.md) — run --dry-run first and review the targets." >&2
elif [[ "$PROVIDER" != "scaleway" && "$UPGRADE" -eq 0 ]]; then
  echo "⚠ ${PROVIDER}: the node-REPLACEMENT path has never been exercised on a live" >&2
  echo "  cluster (only --upgrade has) — run --dry-run first and review the targets." >&2
fi
if [[ "$PROVIDER" == "proxmox" ]]; then
  echo "⚠ proxmox: worker data disks are inline on the VM — replacing a worker WIPES its" >&2
  echo "  Longhorn disk (rebuild from surviving replicas). Check volume health/replicas first." >&2
fi

# --- config ------------------------------------------------------------------
TFVARS="envs/${ROLE}-${PROVIDER}.tfvars"
TALOSCONFIG_FILE="${TALOSCONFIG:-./talosconfig}"
KUBECONFIG_FILE="${KUBECONFIG:-./kubeconfig}"
# 300s was not enough for a database switchover, and the run continued anyway.
# A switchover is a legitimate reason to wait; a drain that never finishes is now
# fatal, so the budget has to be generous enough to tell the two apart.
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-900s}"
NODE_READY_TIMEOUT="${NODE_READY_TIMEOUT:-600}"   # seconds
# Ceiling on `talosctl upgrade --wait`, which has none. A Talos node reboots in
# one to three minutes; past this we stop watching and ask the node what it runs.
UPGRADE_WATCH_TIMEOUT="${UPGRADE_WATCH_TIMEOUT:-420}"
# Reaching stage=running takes seconds. A node that never will does not in 120.
UPGRADE_CONFIRM_TIMEOUT="${UPGRADE_CONFIRM_TIMEOUT:-120}"
# Set by the INT/TERM trap and by an interrupted upgrade. Checked BETWEEN nodes:
# the node in flight finishes and returns to rotation, then the run stops. Halting
# between drain and reboot would leave the cordoned, half-upgraded node that has already ruined one diagnosis.
# One exception, the drain itself: drain_watched runs kubectl drain in the background, and a signal that arrives WHILE it runs
# kills it (a background command would ignore Ctrl+C and outlive the run), then runs this trap. The drain counts as failed and
# takes the failure path of cordon_drain: the node is uncordoned and, unattended, the run dies with the budgets and Flux restored
# (attended, the usual "Continue ... anyway?" is asked, as it was when the terminal killed the foreground drain). That was always
# so for Ctrl+C; a SIGTERM sent to the script alone now does the same. A stop asked BEFORE the drain started does not end it:
# the node in flight finishes.
STOP_REQUESTED=0
trap 'STOP_REQUESTED=1; printf "\n⚠ stop requested — finishing the node in flight, then stopping (a drain in progress is ended and its node given back).\n" >&2' INT TERM
ETCD_TIMEOUT="${ETCD_TIMEOUT:-300}"               # seconds
API_TIMEOUT="${API_TIMEOUT:-300}"                 # seconds, for the kube-apiserver of a control plane to serve (#42)
API_STABLE_POLLS="${API_STABLE_POLLS:-3}"         # consecutive Ready polls: one lucky poll between two restarts is not serving
LONGHORN_TIMEOUT="${LONGHORN_TIMEOUT:-600}"       # seconds
POLL=10                                           # seconds between health polls

export TALOSCONFIG="$TALOSCONFIG_FILE"
KCTL=(kubectl --kubeconfig "$KUBECONFIG_FILE")

# The gates and helpers live in the lib so other scripts can reuse them.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/roll-gates.sh"

# --- preflight ---------------------------------------------------------------
for bin in tofu jq talosctl; do
  command -v "$bin" >/dev/null 2>&1 || die "$bin is required"
done
command -v kubectl >/dev/null 2>&1 || die "kubectl is required"
[[ -f "$TFVARS" ]] || die "tfvars not found: $TFVARS (run from infrastructure/opentofu/cluster)"
[[ -f "$TALOSCONFIG_FILE" ]] || die "talosconfig not found: $TALOSCONFIG_FILE"
[[ -f "$KUBECONFIG_FILE"  ]] || die "kubeconfig not found: $KUBECONFIG_FILE"
# Every plan below sets talos_bootstrap=true: from a state without the Talos secrets it would mint a new PKI (#66).
"$(dirname "${BASH_SOURCE[0]}")/../internal/bootstrap-in-state.sh" >/dev/null || exit 1

OUTPUTS="$(tofu output -json 2>/dev/null || echo '{}')"
# Node identity prefix is "<cluster_name>-<environment>" (cluster/main.tf:249).
# Derive it from the tfvars (single source of truth) rather than guessing.
CN="$(grep -E '^[[:space:]]*cluster_name[[:space:]]*=' "$TFVARS" | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"#]*)"?.*/\1/' | sed 's/[[:space:]]*$//')"
ENVN="$(grep -E '^[[:space:]]*environment[[:space:]]*=' "$TFVARS" | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"#]*)"?.*/\1/' | sed 's/[[:space:]]*$//')"
[[ -n "$CN" && -n "$ENVN" ]] || die "could not read cluster_name/environment from $TFVARS"
NODE_PREFIX="${CN}-${ENVN}"

# --upgrade needs the installer image, and it must be THE ONE THE MACHINE CONFIG
# NAMES. This used to rebuild the string itself as
# `ghcr.io/siderolabs/installer:<talos_version>` — a real image, the right
# version, and no system extensions. So an upgrade reinstalled every node
# without iscsi-tools, longhorn-manager crash-looped on the missing iscsiadm and
# storage-backup-target could not apply, on a cluster whose API had not blinked
# (Scaleway, 2026-08-15). The comment here even said a Factory schematic "is not
# derivable from a version" and then derived it anyway.
# `installer_image` is now a root output, so there is one source and it is the
# config's own. TALOS_IMAGE still overrides, for a deliberate one-off.
if [[ $UPGRADE -eq 1 && -z "${TALOS_IMAGE:-}" ]]; then
  TALOS_IMAGE="$(jq -r '.installer_image.value // empty' <<<"$OUTPUTS")"
  if [[ -z "$TALOS_IMAGE" ]]; then
    TV="$(grep -E '^[[:space:]]*talos_version[[:space:]]*=' "$TFVARS" | head -1 | sed -E 's/^[^=]*=[[:space:]]*"?([^"#]*)"?.*/\1/' | tr -d '[:space:]')"
    [[ -n "$TV" ]] || die "--upgrade: no installer_image output and no talos_version in ${TFVARS}."
    die "--upgrade: the state has no installer_image output (pre-2026-08-15 apply).
  Re-run \`task infra-apply\` so the root republishes it, or pass it explicitly:
    TALOS_IMAGE=factory.talos.dev/installer/<schematic-id>:${TV}
  Do NOT fall back to ghcr.io/siderolabs/installer — it has no extensions."
  fi
fi

mapfile -t CP_IPS < <(jq -r '.control_plane_private_ips.value[]? // empty' <<<"$OUTPUTS")
mapfile -t WK_IPS < <(jq -r '.worker_private_ips.value[]? // empty' <<<"$OUTPUTS")
[[ ${#CP_IPS[@]} -gt 0 ]] || die "no control_plane_private_ips in tofu output — is the infra deployed?"

info "Cluster: ${NODE_PREFIX} on ${PROVIDER}  (${#CP_IPS[@]} CP, ${#WK_IPS[@]} workers)"
# --node / --ip: which entry of the state is it? The private address is the identity all providers agree on.
ONLY_T=""; ONLY_I=""
if [[ -n "$ONLY_NODE$ONLY_IP" ]]; then
  only_ip="$ONLY_IP"
  if [[ -z "$only_ip" ]]; then
    only_ip="$("${KCTL[@]}" get node "$ONLY_NODE" -o jsonpath="{.status.addresses[?(@.type=='InternalIP')].address}" 2>/dev/null)" || only_ip=""
  fi
  if [[ -z "$only_ip" ]]; then
    # A worker needs it as much as a control plane (lab 27 sitting 3). Name the exact flag, the whole command, and the
    # addresses the state holds: the number in the node name is the index into its list.
    echo "✗ cannot tell the address of node ${ONLY_NODE}: no Node object answers (it is gone, or it never registered)." >&2
    echo "  --ip=<private address> is needed for a WORKER as well as for a control plane. Run again with it:" >&2
    echo "    task cluster-replace-node PROVIDER=${PROVIDER}$([[ $ROLE == management ]] || echo " ROLE=${ROLE}") NODE=${ONLY_NODE} -- --even-if-running --ip=<private address>" >&2
    echo "  Addresses in the state (the number in the node name is the position): control planes: ${CP_IPS[*]:-none}; workers: ${WK_IPS[*]:-none}" >&2
    echo "  (or: tofu output control_plane_private_ips / worker_private_ips)" >&2
    exit 1
  fi
  for k in "${!CP_IPS[@]}"; do if [[ "${CP_IPS[$k]}" == "$only_ip" ]]; then ONLY_T="cp"; ONLY_I="$k"; fi; done
  for k in "${!WK_IPS[@]}"; do if [[ "${WK_IPS[$k]}" == "$only_ip" ]]; then ONLY_T="worker"; ONLY_I="$k"; fi; done
  [[ -n "$ONLY_T" ]] || die "no node of this state has the address ${only_ip} - wrong PROVIDER or ROLE?"
  info "Single node: ${ONLY_T} ${ONLY_I} (${only_ip})$([[ $DEAD -eq 1 ]] && echo ', dead: no drain')"
fi
info "Scope: ${SCOPE}   dry-run: $([[ $DRY_RUN -eq 1 ]] && echo yes || echo no)"

# --- talos endpoint per node (matches talos-tunnels.sh: CP 50000+i, WK 50100+i,
# both shifted by TALOS_TUNNEL_OFFSET) ---
# Talos node identity is the private IP; we reach its API via the localhost tunnel.
TUNNEL_OFFSET="$(oa_tunnel_offset)" || exit 1

# stop_here answers "was a stop asked for?" and says so once, at the only place
# it is safe to obey: before touching the next node.
stop_here() {
  (( STOP_REQUESTED == 1 )) || return 1
  warn "stopping before the next ${1}: the cluster is consistent, and the nodes not yet"
  warn "reached are still on the previous version. Re-run to continue where this left off."
  return 0
}

# infra #425: the nodes this run wipes, by Kubernetes name, and the question whether one of them holds the only copy of a database.
# The names are read from the cluster, one address at a time, and an address that gives no name is NOT left out: the question
# would then be asked about fewer nodes than the run replaces, and answered "nothing" for the one it could not name (a failed read,
# a Node object that is gone). The run refuses, and says which address. A dead node is named by --node (the name its volumes are
# pinned to, which an IP does not give back once the Node object is gone), else by the cluster.
roll_sole_copy_gate() {
  local ip name ips=() names=() unresolved=""
  if [[ $DEAD -eq 1 ]]; then
    name="$ONLY_NODE"
    [[ -n "$name" ]] || name="$(k8s_node_for_ip "$ONLY_IP" || true)"
    [[ -n "$name" ]] || die "cannot name the dead node at ${ONLY_IP}: no Node object has that address, so the volumes pinned to it cannot be looked up, and whether it held the only copy of a database cannot be told.
  Add --node=<the name the node had> (task cluster-replace-node passes it) and run again. Nothing was changed."
    names=("$name")
  else
    if [[ -n "$ONLY_T" ]]; then
      if [[ "$ONLY_T" == cp ]]; then ips=("${CP_IPS[$ONLY_I]}"); else ips=("${WK_IPS[$ONLY_I]}"); fi
    else
      if [[ "$SCOPE" == all || "$SCOPE" == workers ]]; then ips+=(${WK_IPS[@]+"${WK_IPS[@]}"}); fi
      if [[ "$SCOPE" == all || "$SCOPE" == cp ]]; then ips+=(${CP_IPS[@]+"${CP_IPS[@]}"}); fi
    fi
    for ip in ${ips[@]+"${ips[@]}"}; do
      if name="$(k8s_node_for_ip "$ip")"; then names+=("$name")
      elif [[ -n "$ONLY_T" && -n "$ONLY_NODE" ]]; then names+=("$ONLY_NODE")
      else unresolved+=" ${ip}"; fi
    done
    [[ -z "$unresolved" ]] || die "cannot name the node(s) at${unresolved}: the cluster gave no name for them (a failed read, or no such node), so whether they hold the only copy of a database cannot be told.
  Refusing to replace without the question. Check 'kubectl get nodes', then run the same command again. Nothing was changed."
  fi
  sole_copy_gate ${names[@]+"${names[@]}"}
}

replace_node() { # <type: cp|worker> <index>
  local t="$1" i="$2"
  local node_name node_ip ep cfg_addr tf_t
  if [[ "$t" == "cp" ]]; then
    node_ip="${CP_IPS[$i]}"; tf_t="control_plane"
  else
    node_ip="${WK_IPS[$i]}"; tf_t="worker"
  fi
  # Ask the cluster what this node is called instead of assuming the naming
  # convention. Scaleway and OVH get their hostname from the machine config
  # (<cluster>-<env>-cp-N); on Outscale Talos keeps the platform hostname, so
  # the nodes are ip-10-0-0-53 and every `kubectl cordon` here failed on "node
  # not found" — the dry-run printed the invented names and looked fine.
  # The private IP is the one identity all providers agree on.
  if ! node_name="$(k8s_node_for_ip "$node_ip")"; then
    # A dead node whose Node object is already gone (an earlier, interrupted attempt) is still replaceable by name.
    if [[ $DEAD -eq 1 && -n "$ONLY_NODE" ]]; then node_name="$ONLY_NODE"
    else die "no Kubernetes node has internal IP ${node_ip} — is the cluster the one this state describes?"; fi
  fi
  ep="$(talos_ep "$t" "$i")"
  cfg_addr="module.talos.talos_machine_configuration_apply.${tf_t}[${i}]"

  local -a targets=()
  local addr
  while IFS= read -r addr; do targets+=("-target=${addr}"); done < <(node_targets "$tf_t" "$i")
  [[ ${#targets[@]} -gt 0 ]] \
    || die "no state resources match module.${MOD}[0].*.${tf_t}[${i}] — wrong PROVIDER, or state not initialized?"

  # -target only NARROWS the plan; it does not force anything to be replaced.
  # The header of this script assumes a Talos image change is ForceNew, which is
  # true on Scaleway and false on OpenStack: there image_id updates in place, so
  # a version bump rewrote the attribute and left the VM booted on the old image
  # — state claiming v1.13.8 while every node reported v1.13.7 (2026-08-12).
  # Name the instance and replace it explicitly. NOT the port: recreating that
  # would hand the node a new private IP, which is its identity.
  local inst_addr
  inst_addr="$(printf '%s\n' "${targets[@]#-target=}" | grep -E '\.(scaleway_instance_server|openstack_compute_instance_v2|outscale_vm|proxmox_virtual_environment_vm)\.' | head -1)"
  [[ -n "$inst_addr" ]] \
    || die "no compute instance among the targets for ${node_name} — new provider whose instance resource this script does not know?"

  # The machine config lives under module.talos, and node_targets only collects
  # module.<provider>[0].* — so -target excluded it and the -replace naming it
  # below was silently dropped: tofu said "some changes requested in the
  # configuration may have been ignored" and carried on, the fresh VM booted into
  # maintenance mode, and the health gate waited 600s for a kubelet that was
  # never coming. Seen identically on OVH and Scaleway, 2026-08-12.
  #
  # Safe to target only because cluster/main.tf no longer gives module.talos a
  # module-level depends_on over the provider modules; with it, this single line
  # pulled every instance into the plan. Check the blast radius with --dry-run
  # and a plan before trusting it on a cluster you care about.
  targets+=("-target=${cfg_addr}")

  # And the port-ready guard the config apply depends on. Its triggers_replace is
  # the node ENDPOINT, which is unchanged by a replacement (same private IP), so
  # it is never re-created on its own — and being in module.talos it was outside
  # -target too. Without it the config apply fired against a node that had not
  # finished booting and reported "Creation complete after 0s" having done
  # nothing; the health gate then waited 600s for a kubelet that never started.
  # Absent from state when skip_port_ready_wait is set, hence the lookup.
  local guard_addr=""
  if tofu state list 2>/dev/null | grep -qxF "module.talos.terraform_data.talos_port_ready_${tf_t}[${i}]"; then
    guard_addr="module.talos.terraform_data.talos_port_ready_${tf_t}[${i}]"
    targets+=("-target=${guard_addr}")
  fi

  # Split for the two applies below: the instance alone, then the config.
  local -a infra_targets=() cfg_targets=(-target="$cfg_addr" -replace="$cfg_addr")
  local cfg_max=1 tgt tainted
  for tgt in "${targets[@]}"; do
    [[ "$tgt" == "-target=${cfg_addr}" || "$tgt" == "-target=${guard_addr}" ]] || infra_targets+=("$tgt")
  done
  if [[ -n "$guard_addr" ]]; then
    cfg_targets+=(-target="$guard_addr" -replace="$guard_addr"); cfg_max=2
  fi
  # OVH: the pool member sets follow a worker's new address (F-OVHREPL), in place. Named in the targets so the config apply does
  # it; no destroy to add to the bound.
  local lb_sets lb_set
  lb_sets="$(node_lb_members "$tf_t" "$i")" \
    || die "the state still holds the per-member Octavia resources of before #418 — run task cluster-up once (it adopts them, removing no member), then roll"
  while IFS= read -r lb_set; do
    [[ -n "$lb_set" ]] && cfg_targets+=(-target="$lb_set")
  done <<<"$lb_sets"

  hr
  info "Node ${node_name}  (ip ${node_ip}, talos ${ep})"

  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ $UPGRADE -eq 1 ]]; then
      echo "  would: talosctl upgrade -e ${ep} -n ${node_ip} --image ${TALOS_IMAGE} --wait"
      echo "         (Talos cordons and drains the node itself, and refuses a CP that would cost etcd its quorum)"
      echo "  would: wait Talos health @ ${ep}, node Ready, $( [[ $t == cp ]] && echo 'etcd 3/3, kube-apiserver serving, ' )Longhorn healthy"
      return 0
    fi
    echo "  would: kubectl cordon ${node_name}"
    if [[ $DEAD -eq 1 ]]; then
      echo "  would: NOT drain (the node is dead)"
    else
      echo "  would: kubectl drain ${node_name} --ignore-daemonsets --delete-emptydir-data --timeout=${DRAIN_TIMEOUT}"
    fi
    if [[ $t == cp && $DEAD -eq 0 ]]; then
      echo "  would: talosctl shutdown -e ${ep} -n ${node_ip} --force --wait=false, then wait up to ${GRACEFUL_STOP_TIMEOUT}s until the node stops answering"
      echo "         (only if all ${#CP_IPS[@]} control planes report a healthy etcd and there are at least 3; otherwise skipped with a warning)"
    fi
    [[ $t == cp ]] && echo "  would: talosctl etcd remove-member ${node_name} (via a healthy peer CP)"
    [[ $DEAD -eq 1 ]] && echo "  would: kubectl delete node ${node_name} (frees its pods at once)"
    echo "  would: tofu plan -out=<instance.tfplan> ${infra_targets[*]} -replace='${inst_addr}' \\"
    echo "                    -var-file='${TFVARS}' -var talos_bootstrap=true"
    echo "         count its deletes from 'tofu show -json', then: tofu apply <instance.tfplan>"
    echo "  would: tofu plan -out=<config.tfplan> ${cfg_targets[*]} \\"
    echo "                    -var-file='${TFVARS}' -var talos_bootstrap=true"
    echo "         count its deletes from 'tofu show -json', then: tofu apply <config.tfplan>"
    echo "  would: wait Talos health @ ${ep}, node Ready, $( [[ $t == cp ]] && echo 'etcd 3/3, kube-apiserver serving, ' )Longhorn healthy"
    echo "  would: kubectl uncordon ${node_name}"
    return 0
  fi

  # ── in-place upgrade: what Talos actually supports ──────────────────────────
  # `talosctl upgrade` writes the new system partition and reboots into it. The
  # node keeps its identity, its disk and its etcd membership, so none of the
  # replacement machinery below applies: no config to re-apply, no maintenance
  # mode, no stale etcd member to evict, and no orphan Kubernetes node object
  # from a kubelet that registered under a temporary hostname.
  #
  # Talos cordons and drains the node itself (--drain, on by default) and
  # refuses to upgrade a control plane if that would cost etcd its quorum. The
  # gates further down still run: they are ours to keep, and they are what makes
  # this one node at a time.
  if [[ $UPGRADE -eq 1 ]]; then
    # Re-runnable: a node already on the target version is left alone. Without
    # this, resuming an interrupted roll reboots the nodes it already did.
    local running
    running="$(node_talos_version "$ep" "$node_ip")"
    if [[ -z "$running" ]]; then
      # Retry once: this is the first thing touched after the previous node's
      # reboot, and the tunnel behind it may be a second from re-establishing.
      sleep "$POLL"; running="$(node_talos_version "$ep" "$node_ip")"
    fi
    if [[ -z "$running" ]]; then
      # Say WHICH end is silent. oa_talos_endpoint_ok demands a TLS answer, so
      # it separates "the tunnel is gone" from "the node is gone" — `nc -z`
      # cannot, because ssh -L keeps listening after the far end dies.
      if oa_talos_endpoint_ok "${ep%%:*}" "${ep##*:}"; then
        die "${node_name}: ${ep} answers TLS but talosctl will not report a version.
  The tunnel is up, so this is the node or the talosconfig, not the network."
      fi
      die "${node_name}: nothing is answering on ${ep}.
  The Talos tunnels are down. Reopen them and re-run — an upgrade is re-runnable
  and skips every node already on the target version:
    task tunnels-up PROVIDER=<provider> KEY=<your key>"
    fi
    if [[ "$running" == "${TALOS_IMAGE##*:}" ]]; then
      # Same version is not the same image. Ask for the schematic too, or a
      # change to the extensions can never be rolled out: on 2026-08-19 a fleet
      # sat on the schematic that broke OVH while its config named the fixed
      # one, and this line greeted every node with "already runs — skipping".
      local want_sch have_sch
      want_sch="${TALOS_IMAGE#*/installer/}"; want_sch="${want_sch%%:*}"
      have_sch="$(node_schematic "$ep" "$node_ip")"
      if [[ -n "$want_sch" && -n "$have_sch" && "$want_sch" != "$have_sch" ]]; then
        info "${node_name} runs ${running} but from schematic ${have_sch:0:12}…, not ${want_sch:0:12}… — rolling it to align"
      else
        ok "${node_name} already runs ${running} — skipping"
        return 0
      fi
    fi
    # The endpoint must be a CONTROL PLANE, even when the target is a worker.
    # talosctl fetches a kubeconfig from the endpoint to drain the node, and a
    # worker answers "kubeconfig is only available on control plane nodes" — so
    # the install succeeds and the command still exits non-zero. -n keeps naming
    # the node to act on; apid proxies.
    local up_ep="$ep"
    if [[ "$t" != "cp" ]]; then
      local cp_peer
      cp_peer="$(healthy_peer_cp -1)" || die "no healthy control plane to drive the upgrade of ${node_name}"
      read -r up_ep _ <<<"$cp_peer"
    fi
    cordon_drain "$node_name"
    info "talosctl upgrade ${node_name} ${running:-?} → ${TALOS_IMAGE}"
    # --drain=false: we just drained, tolerantly. Talos's own drain is all-or-
    # nothing and dies on the first PDB that forbids eviction.
    # BOUNDED. `--wait` has no deadline of its own, and on OVH it does not return:
    # the node reboots, reports `stage: BOOTING ready: true unmetCond: []`, never
    # reaches Running as far as the watcher is concerned, and the operator waits
    # forty minutes for nothing (measured 2026-08-17). The recovery below already
    # knew how to ask the node directly — it was simply unreachable, because a
    # command that hangs never returns non-zero.
    upgrade_rc=0
    timeout "$UPGRADE_WATCH_TIMEOUT" talosctl upgrade -e "$up_ep" -n "$node_ip" \
      --image "$TALOS_IMAGE" --wait --drain=false || upgrade_rc=$?
    if (( upgrade_rc != 0 )); then
      # The CLIENT'S WATCH IS NOT THE VERDICT. On OVH 2026-08-16 the installer
      # logged "installation of v1.13.8 complete" and "Exit code: 0", then
      # talosctl spent 14 minutes being GOAWAY'd — ENHANCE_YOUR_CALM,
      # "too_many_pings" — following the node through its own reboot over an SSH
      # tunnel, and returned non-zero. The node was Ready on the new version the
      # whole time, and the roll aborted anyway. Ask the node, not the client.
      case "$upgrade_rc" in
        124) warn "the upgrade watch did not return within ${UPGRADE_WATCH_TIMEOUT}s on ${node_name} — asking the node itself" ;;
        130 | 2)
          # SIGINT. The operator asked to stop, and until 2026-08-17 this branch
          # read the interrupt as a lost watch, confirmed the node was on the new
          # version, and rolled on to drain the NEXT one. Pressing Ctrl+C must
          # stop the roll, not accelerate it.
          STOP_REQUESTED=1
          warn "interrupted during the upgrade of ${node_name} — finishing this node, then stopping" ;;
        *) warn "talosctl upgrade --wait returned ${upgrade_rc} on ${node_name}; asking the node itself" ;;
      esac
      local back=0 deadline=$(( SECONDS + NODE_READY_TIMEOUT ))
      while (( SECONDS < deadline )); do
        running="$(node_talos_version "$ep" "$node_ip")"
        [[ "$running" == "${TALOS_IMAGE##*:}" ]] && { back=1; break; }
        sleep "$POLL"
      done
      (( back == 1 )) || die "upgrade failed on ${node_name} — it reports ${running:-no version at all}, not ${TALOS_IMAGE##*:}.
  The node kept its disk and its etcd membership; investigate before retrying."
      ok "${node_name} came back on ${running} — the watch failed, the upgrade did not"
    fi
    ok "${node_name} upgraded, waiting for it to come back"
  else

  # 0. Both plans of step 2, made now and applied to nothing: the second one only
  # shows what it drags in once the node exists, and refusing then would leave a
  # fresh VM with no config.
  saved_plan_apply "${node_name}-instance" "$t" "$i" "${#infra_targets[@]}" "" check \
    "${infra_targets[@]}" -replace="$inst_addr"
  # A node whose earlier replacement stopped after the destroy (the provider was out of stock) has a TAINTED server in the
  # state. The config plan then also deletes that server, which counted as "more than one resource" and refused the re-run until
  # an operator ran `tofu untaint` by hand (lab 27, F-STOCK: 71 min). The instance apply below replaces it anyway: allow for it.
  tainted="$(tainted_count "${infra_targets[@]#-target=}")"
  if (( tainted > 0 )); then
    warn "${tainted} resource(s) of ${node_name} are tainted: an earlier replacement stopped after the destroy. This run replaces them; nothing to untaint by hand."
  fi
  saved_plan_apply "${node_name}-config" "$t" "$i" "$(( cfg_max + tainted ))" "" check "${cfg_targets[@]}"

  # 1. cordon + drain (evacuate workloads, trigger Longhorn rebuild / app failover). A dead node cannot be drained:
  # it is cordoned, and its Node object is deleted once its etcd member (control plane) is gone.
  if [[ $DEAD -eq 1 ]]; then
    cordon_dead "$node_name"
  else
    cordon_drain "$node_name"
  fi

  # 1a. control plane, alive: stop it gracefully now that it is drained (lab 27 sitting 3: the workers' Lease stalls of 46-97 s
  # at every replacement went to 8-9 s). Not for a dead node, which cannot answer; skips itself when a gate does not hold.
  if [[ "$t" == "cp" && $DEAD -eq 0 ]]; then
    stop_cp_gracefully "$node_name" "$node_ip" "$i"
  fi

  # 1b. control plane: evict the stale etcd member BEFORE destroying the VM, while
  # the remaining peers still hold quorum. (tofu destroy = ungraceful leave.)
  if [[ "$t" == "cp" ]]; then
    etcd_remove_member "$node_name" "$node_ip" "$i"
  fi
  if [[ $DEAD -eq 1 ]]; then delete_dead_node_object "$node_name"; fi

  # 2. TWO applies, and the split is the whole point.
  #
  # modules/talos takes each node's address from the provider module's IPAM
  # resource, never from its instance, so nothing in the graph says "configure
  # the node after you have rebuilt it". In one apply tofu is free to order it
  # the other way round, and it does: observed 2026-08-13, the config applied to
  # the OLD VM one second before that VM was destroyed, and the replacement then
  # booted into maintenance mode with no config at all — which is what every
  # "kubelet not healthy after 600s" of the last two days actually was.
  #
  # The ordering has to come from here. First the instance, alone. Then the
  # guard and the config, against a node that now exists. The second plan is
  # made after the first apply: a saved plan goes stale once the state moves.
  #
  # Each plan's blast radius is counted before it applies. "One node at a time"
  # was an intention this script never checked: on 2026-08-12 a single extra
  # -target pulled the whole provider module into the plan and one "per-node"
  # apply replaced all three control planes together, taking etcd down.
  info "tofu 1/2 — recreate ${node_name} (instance, NIC/IP)…"
  info "targets: ${infra_targets[*]#-target=}"
  saved_plan_apply "${node_name}-instance" "$t" "$i" "${#infra_targets[@]}" \
    "tofu apply (instance) failed for ${node_name} — cluster left with ${node_name} cordoned; investigate before retrying" \
    apply "${infra_targets[@]}" -replace="$inst_addr"

  # The address of an OVH worker follows its instance, and the tunnel to its Talos API, the port check of the config apply and the
  # identity every talosctl call below names were all made for the OLD one (lab 27, F-OVHREPL: 4 min 50 s on a tunnel to a
  # machine that was gone). Read the new one from the state the apply just wrote, refresh the outputs, open the tunnels again.
  # Not "re-run": the pre-flight of a roll refuses a cluster with a node missing (formal/ControlPlaneRoll.tla, HintIsAccepted).
  local new_ip way_out
  way_out="Finish THIS node with: task cluster-replace-node PROVIDER=${PROVIDER}$([[ $ROLE == management ]] || echo " ROLE=${ROLE}") NODE=${node_name} -- --even-if-running --ip=${node_ip}   (the same roll again would be refused: a node is missing). docs/upgrade.md, 'A replacement that stops after the old VM was destroyed'"
  new_ip="$(instance_address "$inst_addr")"
  if [[ -n "$new_ip" && "$new_ip" != "$node_ip" ]]; then
    info "${node_name} came back on ${new_ip}, not ${node_ip}: refreshing the outputs and the Talos tunnels before its config…"
    refresh_state_outputs || die "could not refresh the outputs after the new address of ${node_name} — the VM exists but is unconfigured. ${way_out}"
    way_out="${way_out/--ip=${node_ip}/--ip=${new_ip}}"
    "$(dirname "${BASH_SOURCE[0]}")/../bootstrap/talos-tunnels.sh" open . \
      || die "could not reopen the Talos tunnels — the VM exists but is unconfigured. Run task tunnels-up first. ${way_out}"
    node_ip="$new_ip"
    if [[ "$t" == worker ]]; then WK_IPS[i]="$new_ip"; fi
  fi

  info "tofu 2/2 — wait for the new node, then apply its Talos config…"
  saved_plan_apply "${node_name}-config" "$t" "$i" "$cfg_max" \
    "tofu apply (config) failed for ${node_name} — the VM exists but is unconfigured (maintenance mode). ${way_out}" \
    apply "${cfg_targets[@]}"

  fi  # end of the replacement path

  # 4. Talos services up on the fresh VM (-e tunnel connects, -n real IP = identity)
  info "Waiting for Talos to come up on ${node_name} (${ep} → ${node_ip})…"
  local td=$(( SECONDS + NODE_READY_TIMEOUT ))
  until talosctl -e "$ep" -n "$node_ip" service kubelet 2>/dev/null | grep -qE 'HEALTH[[:space:]]+OK'; do
    (( SECONDS < td )) || die "Talos kubelet not healthy on ${node_name} after ${NODE_READY_TIMEOUT}s"
    sleep "$POLL"
  done
  ok "Talos services up on ${node_name}"

  # 5. node Ready in k8s
  wait_node_ready "$node_name" || die "node ${node_name} not Ready in time — STOP"

  # 5b. and Talos must have ACCEPTED it, not merely booted it.
  # An `if` rather than `[[ … ]] && …` for legibility. The && form was checked
  # and is safe here — bash does not apply `set -e` to an AND-list whose test is
  # simply false — but it stops being safe the moment it becomes the last
  # statement of a function, and this block moves.
  if [[ $UPGRADE -eq 1 ]]; then
    assert_upgrade_confirmed "$ep" "$node_ip" "$node_name"
  fi

  # 6. for control planes: etcd must be back to full membership before the next CP
  if [[ "$t" == "cp" ]]; then
    wait_etcd_healthy "${#CP_IPS[@]}" || die "etcd did not return to ${#CP_IPS[@]}/${#CP_IPS[@]} healthy — STOP (do NOT replace another CP)"
    # And its kube-apiserver must serve before the next control plane goes down (#42): etcd 3/3 and a Ready node do
    # not say so, and the load balancer's TCP check keeps a not-ready apiserver in rotation for up to 75 s.
    wait_apiserver_ready "$node_name" || die "kube-apiserver on ${node_name} does not serve after ${API_TIMEOUT}s — STOP (do NOT touch another control plane)"
  fi

  # 7. back into rotation, BEFORE the Longhorn gate: Longhorn does not schedule a
  # replica onto a cordoned node, so with as many replicas as workers (the default 3
  # on 3) the node this gate waits for is the one it keeps from rebuilding. Measured
  # on Scaleway 2026-10-03: degraded for 600 s until a manual uncordon, healthy 63 s later.
  "${KCTL[@]}" uncordon "$node_name" || warn "uncordon failed for ${node_name} (re-run manually)"

  # 8. Longhorn rebuild complete (no degraded/faulted) before the next node is touched
  wait_longhorn_healthy || die "Longhorn not healthy after replacing ${node_name} — STOP"
  ok "Node ${node_name} $([[ $UPGRADE -eq 1 ]] && echo upgraded || echo replaced) and back in rotation"
  # A drained replace KEEPS the Node object, so the volumes of the old disk are not "older than the Node" and
  # `cluster-replaced-node-cleanup` finds none by itself (lab 26, C1): name the exact command while it matters.
  if [[ $UPGRADE -eq 0 && $DEAD -eq 0 && "$t" == worker ]]; then
    info "Pods of ${node_name} that crash-loop on 'mkdir ... permission denied' (a CNPG replica, loki, vmselect: local-path volumes of the old disk) are dropped with:"
    info "  task cluster-replaced-node-cleanup NODE=${node_name} -- --disk-replaced   (prints the commands; add --clean to run the safe ones)"
  fi
}

# ==============================================================================
# Main
# ==============================================================================
# Global pre-check: cluster must be healthy BEFORE we start pulling nodes.
hr
info "Pre-flight health check…"
if [[ $DRY_RUN -eq 0 ]]; then
  if [[ $DEAD -eq 0 ]]; then
    wait_etcd_healthy "${#CP_IPS[@]}" || die "etcd is not ${#CP_IPS[@]}/${#CP_IPS[@]} healthy — refusing to start a rolling replace on an unhealthy cluster"
  fi
  "${KCTL[@]}" get nodes >/dev/null 2>&1 || die "kubectl cannot reach the API via ${KUBECONFIG_FILE}"
  # WAIT, do not sample once. cluster-upgrade.sh calls this immediately after a
  # Kubernetes version bump, and a kubelet that has just restarted is NotReady
  # for a few seconds while reporting the new version — so a single sample
  # refused the whole Talos roll on a cluster that was fine moments later
  # (OVH, 2026-08-16). The etcd check one line above already waits; this is the
  # same requirement, and it was the only one asserted instantaneously.
  #
  # "Ready,SchedulingDisabled" is Ready. Matching the column exactly counted a
  # merely cordoned node as unhealthy — and a cordoned node is the state THIS
  # script leaves behind when it stops mid-node, so the check blocked its own
  # retry until someone uncordoned by hand.
  nodes_deadline=$(( SECONDS + NODE_READY_TIMEOUT ))
  info "Waiting for every node to be Ready…"
  while [[ $DEAD -eq 0 ]]; do
    # A FAILED query is not "every node is Ready". Keeping the exit status is
    # the difference between waiting and draining a cluster we cannot see.
    if raw="$("${KCTL[@]}" get nodes --no-headers 2>/dev/null)" && [[ -n "$raw" ]]; then
      not_ready="$(awk '$2 !~ /^Ready/{printf "%s ", $1}' <<<"$raw")"
      # An EMPTY node list has no not-Ready node either, and would read as
      # "everything is fine" — the same shape as the failed query above.
      [[ -z "$not_ready" ]] && { ok "all $(wc -l <<<"$raw") nodes Ready"; break; }
    else
      not_ready="(apiserver did not answer)"
    fi
    (( SECONDS < nodes_deadline )) ||
      die "still not Ready after ${NODE_READY_TIMEOUT}s: ${not_ready}— stabilize the cluster first"
    sleep "$POLL"
  done
  cordoned="$("${KCTL[@]}" get nodes --no-headers 2>/dev/null | awk '$2 ~ /SchedulingDisabled/{printf "%s ", $1}')"
  [[ -z "$cordoned" ]] || warn "already cordoned (interrupted run?): ${cordoned}— uncordon by hand any node this run does not touch."
  ok "Cluster healthy — proceeding"
else
  ok "dry-run — skipping live pre-flight"
fi

if [[ $DRY_RUN -eq 0 && $ASSUME_YES -eq 0 ]]; then
  hr
  if [[ $DEAD -eq 1 ]]; then
    warn "This will DESTROY and recreate the DEAD node ${ONLY_NODE:-${ONLY_IP}} on ${PROVIDER}: its system disk is wiped."
    warn "Local-path data on it (OpenBao raft member, a CNPG instance, a vmstorage replica) is lost and rebuilt from the peers."
    read -rp "Proceed with replacing the dead node? [y/N] " a
  # The prompt described the REPLACE path in both modes. `--upgrade` destroys
  # nothing and wipes nothing — it reboots each node into a new Talos version and
  # keeps its disk, identity and etcd membership — so the warning was frightening
  # and wrong for half the runs that reach it.
  elif [[ $UPGRADE -eq 1 ]]; then
    warn "This will upgrade Talos IN PLACE, one node at a time, on ${PROVIDER}."
    warn "No instance is destroyed and no disk is wiped; each node reboots once."
    read -rp "Proceed with the rolling upgrade? [y/N] " a
  else
    warn "This will DESTROY and recreate node instances one at a time on ${PROVIDER}."
    warn "System disks are wiped (OS only); Longhorn data disks are preserved."
    read -rp "Proceed with rolling replacement? [y/N] " a
  fi
  [[ "$a" == [yY] ]] || die "aborted by operator"
fi

# Tell CNPG a maintenance is on for the whole roll, and take it back off however
# this ends — including on failure, where leaving the budgets relaxed would be
# worse than the drain that failed.
if [[ $DRY_RUN -eq 0 ]]; then
  # Trap FIRST. cnpg_maintenance suspends Flux and patches enablePDB before it
  # confirms the budgets are gone, and that confirmation can die — so installing
  # the trap after the call leaves a suspended Kustomization and relaxed budgets
  # behind with nothing to restore them. Restoring a cluster that was never
  # changed is a no-op; not restoring one that was is the failure that matters.
  trap finish_roll EXIT
  if [[ $DEAD -eq 1 ]]; then
    # Nothing is drained, so no budget needs relaxing: the survivors are what has to be checked.
    dead_name="${ONLY_NODE:-$(k8s_node_for_ip "${ONLY_IP}" || echo "${ONLY_IP}")}"
    dead_node_survey "$ONLY_T" "$ONLY_I" "$dead_name"
    # The disk of a dead node is wiped like any other's, and may still hold the only copy of a database (infra #425).
    roll_sole_copy_gate
  else
    cnpg_maintenance true
    # Now that the budgets are actually gone, ask everything else that is knowable
    # before the first node is touched — see preflight_roll.
    preflight_roll
    # A replacement wipes each node's disk; --upgrade keeps it. A Cluster whose ONLY copy is on a node of this run is named, and
    # --yes does not answer for it (infra #425).
    if [[ $UPGRADE -eq 0 ]]; then
      roll_sole_copy_gate
    fi
  fi
fi

# Workers first (heavy stateful load), then control planes (etcd-gated).
if [[ "$SCOPE" == "all" || "$SCOPE" == "workers" ]]; then
  for j in "${!WK_IPS[@]}"; do
    [[ -z "$ONLY_T" || ( "$ONLY_T" == worker && "$ONLY_I" == "$j" ) ]] || continue
    stop_here worker && break; replace_node worker "$j"
  done
fi
if [[ "$SCOPE" == "all" || "$SCOPE" == "cp" ]]; then
  for j in $(cp_roll_order); do
    [[ -z "$ONLY_T" || ( "$ONLY_T" == cp && "$ONLY_I" == "$j" ) ]] || continue
    stop_here cp && break
    # Every apiserver serves BEFORE this control plane is touched: two out together is an API outage (#42).
    if [[ $DRY_RUN -eq 0 ]]; then
      # The dead control plane serves nothing: the other ones all must.
      api_want=$(( ${#CP_IPS[@]} - DEAD ))
      wait_apiservers_all_ready "$api_want" || die "not every kube-apiserver serves after ${API_TIMEOUT}s — refusing to take a control plane down"
    fi
    # Re-read each time: leadership can move for reasons that are not ours.
    if [[ $DRY_RUN -eq 0 && $DEAD -eq 0 && "$j" == "$(etcd_leader_index || true)" ]]; then
      forfeit_leadership "$j"
    fi
    replace_node cp "$j"
  done
fi

# A drained node's pods went to the nodes that were left and stay there once it is back (lab 27 part C, E4): put the critical
# ones (Gateway, Barman Cloud plugin, CNPG operator, istiod, CoreDNS, Cilium operator) back one per node. Not fatal here: the
# verdict is cluster-verify, which fails on it; this only names the command when it could not.
if [[ $DRY_RUN -eq 0 && $STOP_REQUESTED -eq 0 ]]; then
  REBALANCE_CMD="${REBALANCE_CMD:-python3 $(dirname "${BASH_SOURCE[0]}")/cluster-rebalance.py}"
  # shellcheck disable=SC2086  # the command line is meant to split (the tests replace it)
  KUBECTL="kubectl --kubeconfig ${KUBECONFIG_FILE} --request-timeout=30s" $REBALANCE_CMD --apply \
    || warn "critical pods still share a node: run  task cluster-rebalance PROVIDER=${PROVIDER} APPLY=1  (cluster-verify fails on it)"
fi

hr
# A real run's "complete" line is finish_roll's: it cannot be said before the check.
if [[ $DRY_RUN -eq 1 ]]; then
  ok "dry-run complete — no changes made"
fi
