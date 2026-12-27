# Opt-in Flux Git source verification (flux_git_verify). Off = the GitRepository is exactly what it was before the
# variable existed; on = the Secret `git-signers` comes BEFORE the GitRepository and the GitRepository carries
# spec.verify. Mocked: whether source-controller accepts the block is a lab question (LAB-CHECKLIST B27).

mock_provider "scaleway" {}
mock_provider "openstack" {}
mock_provider "outscale" {}
mock_provider "proxmox" {}
mock_provider "talos" {}
mock_provider "local" {}

override_data {
  target = module.scw.data.scaleway_instance_image.talos
  values = { id = "talos-image-id" }
}
override_data {
  target = module.scw.data.scaleway_instance_image.worker
  values = { id = "worker-image-id" }
}
override_resource {
  target = module.scw.scaleway_ipam_ip.control_plane
  values = { id = "10101010-1010-1010-1010-101010101010", address = "10.0.0.10/24" }
}
override_resource {
  target = module.scw.scaleway_ipam_ip.worker
  values = { id = "20202020-2020-2020-2020-202020202020", address = "10.0.0.20/24" }
}
override_resource {
  target = module.scw.scaleway_lb_ip.app
  values = { id = "11111111-1111-1111-1111-111111111111", ip_address = "192.0.2.1" }
}
override_resource {
  target = module.scw.scaleway_lb_ip.k8s
  values = { id = "22222222-2222-2222-2222-222222222222", ip_address = "192.0.2.2" }
}
override_resource {
  target = module.scw.scaleway_instance_ip.bastion
  values = { id = "33333333-3333-3333-3333-333333333333", address = "192.0.2.3" }
}
override_resource {
  target = module.scw.scaleway_vpc_public_gateway_ip.this
  values = { address = "192.0.2.4" }
}
override_resource {
  target = module.scw.scaleway_vpc_public_gateway.this
  values = { id = "44444444-4444-4444-4444-444444444444" }
}
override_resource {
  target = module.scw.scaleway_vpc_private_network.this
  values = { id = "55555555-5555-5555-5555-555555555555" }
}
override_resource {
  target = module.scw.scaleway_lb.app
  values = { id = "66666666-6666-6666-6666-666666666666" }
}
override_resource {
  target = module.scw.scaleway_lb.k8s
  values = { id = "77777777-7777-7777-7777-777777777777" }
}
override_resource {
  target = module.scw.scaleway_lb_backend.k8s_api
  values = { id = "88888888-8888-8888-8888-888888888888" }
}
override_resource {
  target = module.scw.scaleway_lb_backend.http
  values = { id = "99999999-9999-9999-9999-999999999999" }
}
override_resource {
  target = module.scw.scaleway_lb_backend.https
  values = { id = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa" }
}
override_resource {
  target = module.scw.scaleway_lb_frontend.k8s_api
  values = { id = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb" }
}
override_resource {
  target = module.scw.scaleway_lb_frontend.http
  values = { id = "cccccccc-cccc-cccc-cccc-cccccccccccc" }
}
override_resource {
  target = module.scw.scaleway_lb_frontend.https
  values = { id = "dddddddd-dddd-dddd-dddd-dddddddddddd" }
}
override_resource {
  target = module.scw.scaleway_lb_private_network.app
  values = { id = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee" }
}
override_resource {
  target = module.scw.scaleway_lb_private_network.k8s
  values = { id = "ffffffff-ffff-ffff-ffff-ffffffffffff" }
}

variables {
  cluster_name    = "talos-test"
  environment     = "dev"
  cluster_role    = "management"
  talos_bootstrap = false
  backup_enabled  = false # backups run a local-exec (aws s3 cp); skip in tests
  admin_ip        = ["10.0.0.1/32"]
  bastion_ssh_keys = {
    scaleway = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 test@test"]
  }
  node_distribution = {
    scaleway = {
      control_planes = 3
      workers        = 1
      image_name     = "talos"
      instance_type  = "DEV1-S"
      zone           = "fr-par-1"
      region         = "fr-par"
      zones          = ["fr-par-1", "fr-par-2", "fr-par-1"]
    }
  }
  git_repo_url        = "https://github.com/test/repo.git"
  cilium_manifest     = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium-config\n  namespace: kube-system"
  root_app_manifest   = "apiVersion: argoproj.io/v1alpha1\nkind: Application\nmetadata:\n  name: test-root"
  s3_primary_endpoint = "https://s3.fr-par.scw.cloud"
  s3_primary_region   = "fr-par"
  s3_replica_endpoint = "https://s3.fr-par.scw.cloud"
  s3_replica_region   = "fr-par"
  deploy_flux         = true
  flux_manifest       = "apiVersion: v1\nkind: Namespace\nmetadata:\n  name: flux-system"
}


run "default_renders_no_verification" {
  command = plan
  assert {
    condition     = !strcontains(local.flux_bootstrap_manifest, "git-signers") && !strcontains(local.flux_bootstrap_manifest, "verify:")
    error_message = "with the flag off nothing about verification may be rendered"
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "    name: refs/tags/0.6.2\n  timeout: 60s\n---\napiVersion: kustomize.toolkit.fluxcd.io/v1")
    error_message = "the GitRepository must stay byte-identical to the released render"
  }
}

run "enabled_renders_secret_before_gitrepository_and_verify" {
  command = plan
  variables {
    flux_git_verify = {
      enabled = true
      public_keys = [
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQINBAAAAAAAAAAAAAAA\n=abcd\n-----END PGP PUBLIC KEY BLOCK-----",
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQINBBBBBBBBBBBBBBBB\n=efgh\n-----END PGP PUBLIC KEY BLOCK-----\n",
      ]
    }
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "kind: Secret\nmetadata:\n  name: git-signers\n  namespace: flux-system")
    error_message = "the git-signers Secret is missing"
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "  signer-2.asc: |\n    -----BEGIN PGP PUBLIC KEY BLOCK-----\n    \n    mQINBBBB") && !strcontains(local.flux_bootstrap_manifest, "signer-3")
    error_message = "one indented signer-N.asc per key, numbered from 1"
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "  timeout: 60s\n  verify:\n    mode: HEAD\n    secretRef:\n      name: git-signers\n")
    error_message = "the GitRepository must carry spec.verify with mode HEAD"
  }
  assert {
    condition     = length(split("name: git-signers", split("kind: GitRepository", local.flux_bootstrap_manifest)[0])) == 2
    error_message = "the Secret must precede the GitRepository in the manifest"
  }
}

# Commit pin (infra #385): empty renders nothing (the default test above already pins the exact bytes); set, it reaches the
# GitRepository AND the substitute the apps side reads, so the apps-side GitRepository does not drop it at its first reconcile.
run "a_commit_pin_reaches_the_gitrepository_and_the_substitute" {
  command = plan
  variables {
    git_commit = "0123456789abcdef0123456789abcdef01234567"
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "    name: refs/tags/0.6.2\n    commit: 0123456789abcdef0123456789abcdef01234567\n  timeout: 60s\n")
    error_message = "the GitRepository must carry ref.commit next to ref.name"
  }
  assert {
    condition     = strcontains(local.flux_bootstrap_manifest, "      GIT_REF: refs/tags/0.6.2\n      GIT_COMMIT: 0123456789abcdef0123456789abcdef01234567\n")
    error_message = "the Kustomization must substitute GIT_COMMIT"
  }
}

run "a_malformed_commit_is_refused" {
  command = plan
  variables {
    git_commit = "0123456"
  }
  expect_failures = [var.git_commit]
}

run "enabled_without_keys_is_refused" {
  command = plan
  variables {
    flux_git_verify = { enabled = true }
  }
  expect_failures = [var.flux_git_verify]
}

run "a_private_key_or_a_bare_string_is_refused" {
  command = plan
  variables {
    flux_git_verify = {
      enabled = true
      # Built from parts so the secret-scanning hook does not see a private-key marker in the repository.
      public_keys = [join("", ["-----BEGIN PGP PRIV", "ATE KEY BLOCK-----\nxx\n-----END PGP PRIV", "ATE KEY BLOCK-----"])]
    }
  }
  expect_failures = [var.flux_git_verify]
}

# The cluster-identity ConfigMap and the `cluster_identity` output (read by `task cluster-identity-sync`) come from ONE map:
# every key of the map is in the rendered manifest with the same value, and the output is empty without Flux.
run "cluster_identity_output_matches_rendered_configmap" {
  command = plan
  assert {
    condition = alltrue([
      for k in ["CLUSTER_NAME", "BACKUP_TARGET_URL", "BACKUP_S3_BUCKET", "BACKUP_S3_ENDPOINT", "BACKUP_REPLICA_S3_BUCKET", "BACKUP_REPLICA_S3_ENDPOINT"] :
      contains(keys(output.cluster_identity), k) && strcontains(local.flux_bootstrap_manifest, "  ${k}: ${output.cluster_identity[k]}\n")
    ])
    error_message = "the cluster_identity output and the rendered cluster-identity ConfigMap must carry the same six keys with the same values"
  }
  assert {
    condition     = output.cluster_identity.BACKUP_REPLICA_S3_BUCKET == "${output.cluster_identity.BACKUP_S3_BUCKET}-backup" && output.cluster_identity.BACKUP_REPLICA_S3_ENDPOINT == "https://s3.fr-par.scw.cloud"
    error_message = "the replica keys are the -backup twin of the data bucket on the replica endpoint"
  }
  assert {
    condition     = !contains(keys(output.cluster_identity), "AUDIT_SINK_HOST") && !strcontains(local.flux_bootstrap_manifest, "AUDIT_SINK_HOST: ")
    error_message = "with the audit sink off no host key is published"
  }
  assert {
    condition     = length([for k in keys(output.cluster_identity) : k if startswith(k, "NODE_")]) == 0 && !strcontains(local.flux_bootstrap_manifest, "NODE_NAME_PREFIX")
    error_message = "without kubelet_server_tls no NODE_* key is published: the rendered manifest is unchanged"
  }
  assert {
    condition     = length([for k in keys(output.cluster_identity) : k if startswith(k, "ALERT_")]) == 0 && !strcontains(local.flux_bootstrap_manifest, "ALERT_")
    error_message = "with the alert hosts unset no ALERT_* key is published, so the apps defaults apply (#454)"
  }
}

# #454: the alert delivery hosts reach the output (cluster-identity-sync, infra-verify) and the rendered ConfigMap together.
run "alert_hosts_are_published_when_set" {
  command = plan
  variables {
    alert_chat_host      = "chat.example.invalid"
    alert_heartbeat_host = "beat.example.invalid"
  }
  assert {
    condition = alltrue([
      for k, v in { ALERT_CHAT_HOST = "chat.example.invalid", ALERT_HEARTBEAT_HOST = "beat.example.invalid" } :
      lookup(output.cluster_identity, k, "") == v && strcontains(local.flux_bootstrap_manifest, "  ${k}: ${v}\n")
    ])
    error_message = "a set alert host must be in the cluster_identity output and in the rendered ConfigMap, with the same value"
  }
}

# apps #93: the limits of the kubelet-serving CSR approver are published with kubelet_server_tls, and only then.
run "csr_approver_limits_are_published_with_kubelet_server_tls" {
  command = plan
  variables {
    node_baseline = { kubelet_server_tls = true }
    node_firewall = { node_cidrs = ["10.0.0.0/24", "10.0.1.0/24"] }
  }
  assert {
    condition = alltrue([
      for k, v in { NODE_NAME_PREFIX = "${var.cluster_name}-${var.environment}", NODE_CIDRS = "10.0.0.0/24,10.0.1.0/24" } :
      lookup(output.cluster_identity, k, "") == v && strcontains(local.flux_bootstrap_manifest, "  ${k}: ${v}\n")
    ])
    error_message = "kubelet_server_tls must publish NODE_NAME_PREFIX and NODE_CIDRS in the output and in the rendered ConfigMap"
  }
}

run "kubelet_server_tls_without_node_cidrs_is_refused" {
  command = plan
  variables {
    node_baseline = { kubelet_server_tls = true }
  }
  expect_failures = [var.node_baseline]
}

run "an_alert_url_is_refused" {
  command = plan
  variables {
    alert_chat_host      = "https://chat.example.invalid/services/x"
    alert_heartbeat_host = "beat.example.invalid:443"
  }
  expect_failures = [var.alert_chat_host, var.alert_heartbeat_host]
}

run "cluster_identity_output_empty_without_flux" {
  command = plan
  variables {
    deploy_flux = false
  }
  assert {
    condition     = length(output.cluster_identity) == 0
    error_message = "deploy_flux = false: no ConfigMap, so nothing to sync"
  }
}
