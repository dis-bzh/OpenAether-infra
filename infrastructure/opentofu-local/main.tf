provider "talos" {}

# ==============================================================================
# Local 3-CP Talos cluster on Docker — exercises the PRODUCTION modules/talos
# (config generation, bootstrap, health, kubeconfig) with config_delivery=userdata.
#
# Node IPs and endpoints are deterministic (computed from static inputs), so we
# derive them in the root and feed modules/talos. This avoids a module cycle:
#   modules/talos (config) → modules/providers/local (containers via USERDATA)
# while modules/talos.bootstrap reaches nodes via the static 127.0.0.1 endpoints
# (retrying until the containers are up).
# ==============================================================================

locals {
  net_prefix       = "10.5.0"
  cp_count         = var.control_plane_count
  cp_ips           = [for i in range(local.cp_count) : "${local.net_prefix}.${10 + i}"]
  cp_endpoints     = [for i in range(local.cp_count) : "127.0.0.1:${var.talos_api_port_base + i}"]
  cluster_endpoint = "https://${local.cp_ips[0]}:6443" # cp0 is the API endpoint (no LB locally)

  # Workers share the same deterministic scheme: IPs at .20+ (worker_ip_base) and
  # host port mappings at talos_api_port_base + 10 + i, matching
  # modules/providers/local. Dedicated workers stay untainted (schedulable).
  worker_count     = var.worker_count
  worker_ips       = [for i in range(local.worker_count) : "${local.net_prefix}.${20 + i}"]
  worker_endpoints = [for i in range(local.worker_count) : "127.0.0.1:${var.talos_api_port_base + 10 + i}"]

  # ⚠️ The manifests live under opentofu/CLUSTER/bootstrap-manifests. The path
  # without `cluster/` pointed at a directory that does not exist, so the
  # `file(...)` fallback could NEVER succeed. The defect stayed invisible
  # because the local-up task always passes TF_VAR_cilium_manifest, which
  # short-circuits that branch — a hand-run `tofu apply` here would fail.
  # Same family as the phantom directory in render-bootstrap-manifests.sh.
  manifests_dir = "${path.module}/../opentofu/cluster/bootstrap-manifests"
  cilium_manifest_raw = var.cilium_manifest != null ? var.cilium_manifest : (
    fileexists("${local.manifests_dir}/cilium-local.yaml")
    ? file("${local.manifests_dir}/cilium-local.yaml")
    : file("${local.manifests_dir}/cilium.yaml")
  )

  # The machine config reaches the container as ONE env string (USERDATA, base64), and the
  # kernel refuses any single string over 128 KiB at exec: the helm output, indented under
  # inlineManifests, overshot it (131452 B) and failed every weekly lane (#523). Re-encoded
  # as one-line JSON per document, comments and indentation drop out (about 30 % smaller,
  # same objects; JSON is valid YAML). yamldecode reads 0400 as decimal 400 where Kubernetes
  # reads 256, hence the rewrite of the file modes, and the guard below for any other octal.
  cilium_manifest_modes = replace(replace(replace(local.cilium_manifest_raw,
    "defaultMode: 0400", "defaultMode: 256"),
    "defaultMode: 0444", "defaultMode: 292"),
  "defaultMode: 0644", "defaultMode: 420")
  cilium_manifest_octal_left = regexall("(?m)^\\s*[A-Za-z]+: 0[0-7]+\\s*$", local.cilium_manifest_modes)
  cilium_manifest = join("\n---\n", [
    for d in split("\n---\n", "\n${local.cilium_manifest_modes}\n") : jsonencode(yamldecode(d))
    if length(regexall("(?m)^\\s*[^#\\s]", d)) > 0
  ])
}

check "cilium_manifest_octal" {
  assert {
    condition     = length(local.cilium_manifest_octal_left) == 0
    error_message = "cilium manifest holds an octal integer yamldecode would read as decimal: ${join(", ", local.cilium_manifest_octal_left)}. Add it to cilium_manifest_modes."
  }
}

# ==============================================================================
# Talos — secrets, config generation, bootstrap, health, kubeconfig
# (the real production module; only config delivery differs from cloud)
# ==============================================================================

module "talos" {
  source = "../opentofu/modules/talos"

  cluster_name       = "${var.cluster_name}-${var.environment}"
  cluster_endpoint   = local.cluster_endpoint
  kubernetes_version = var.kubernetes_version
  talos_version      = var.talos_version

  control_plane_count = var.talos_bootstrap ? local.cp_count : 0
  worker_count        = var.talos_bootstrap ? local.worker_count : 0

  control_plane_ips       = local.cp_ips
  worker_ips              = local.worker_ips
  control_plane_endpoints = local.cp_endpoints
  worker_endpoints        = local.worker_endpoints
  k8s_lb_ip               = local.cp_ips[0]

  # Container/Docker specifics
  container_mode  = true
  config_delivery = "userdata"

  # The talos_cluster_health data source stalls behind WSL2/Docker port mappings;
  # the local test verifies health out-of-band via `talosctl health` instead.
  skip_health_check = true

  # Inject Cilium only (Flux is too large for USERDATA — deployed post-bootstrap
  # via `flux install` + `kubectl apply -k apps/flux/local`).
  # bootstrap_manifests_enabled stays true so the cluster gets its CNI on first boot.
  bootstrap_manifests_enabled = true
  cilium_manifest             = local.cilium_manifest
  flux_manifest               = ""
  flux_bootstrap_manifest     = ""
}

# ==============================================================================
# Docker containers — 3 CP, config injected via USERDATA
# ==============================================================================

module "local" {
  source = "../opentofu/modules/providers/local"

  cluster_name        = "${var.cluster_name}-${var.environment}"
  talos_version       = var.talos_version
  control_plane_count = local.cp_count
  worker_count        = local.worker_count

  network_cidr        = "${local.net_prefix}.0/24"
  cp_ip_base          = 10
  worker_ip_base      = 20
  talos_api_port_base = var.talos_api_port_base
  k8s_api_port        = var.k8s_api_port

  # Generated configs from modules/talos (one per node — identical, node-agnostic)
  control_plane_configs = module.talos.control_plane_machine_configs
  worker_configs        = module.talos.worker_machine_configs
}

# ==============================================================================
# Operator config files
# talosconfig endpoints already point at 127.0.0.1 (control_plane_endpoints).
# kubeconfig server is the cluster endpoint (10.5.0.10) — rewrite it to the
# host-reachable 127.0.0.1:6443 port mapping.
# ==============================================================================

resource "local_file" "talosconfig" {
  content         = module.talos.talosconfig
  filename        = "${path.module}/talosconfig"
  file_permission = "0600"
}

resource "local_file" "kubeconfig" {
  count = var.talos_bootstrap ? 1 : 0
  content = replace(
    module.talos.kubeconfig_raw,
    "https://${local.cp_ips[0]}:6443",
    module.local.k8s_api_host_endpoint
  )
  filename        = "${path.module}/kubeconfig"
  file_permission = "0600"
}
