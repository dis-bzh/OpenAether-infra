# OpenAether-infra

> **Store Anywhere, Run Anywhere.**
> An idempotent Talos cluster on any environment — local (Docker), on-prem
> (Proxmox) or cloud (Scaleway/OVH/Outscale) — with one fixed foundation:
> **Cilium**. Applications are a separate choice, in `OpenAether-apps`.

🇫🇷 [Version française](README.fr.md)

## Where to go

Two different people land here, and they want different pages.

**You want a cluster.** The one that needs no account and no credentials is
`task local-up`, a six-node Talos cluster in Docker; at the shipped Talos 1.14.8
it needs a host kernel of 6.15 or newer (#291), and `task local-up` refuses a host
below that in a second. Then
[Quick start](#quick-start) for a cloud, or
[`docs/first-cluster.md`](docs/first-cluster.md) for the walked-through version,
bare machine to a cluster you can reach, upgrade and destroy.

**You want to contribute.** [`CONTRIBUTING.md`](CONTRIBUTING.md) has the rules
that are not obvious — what counts as proof, the four rungs a change has to
climb, and how commits made with an AI assistant are signed. The open work is
[the open issues](https://github.com/dis-bzh/OpenAether-infra/issues), and each one names the rung it
needs: `task test` and `mocked` are the ones you can close without a cloud
account.

## Version

**Current release: 0.6.2**, a fix release of 0.6.1 (pairs with OpenAether-apps 0.6.2): Zitadel installs again on a new cluster (0.6.0 and 0.6.1 do not install it), and `cluster-verify` fails when an application is not installed. See `[0.6.2]` in `CHANGELOG.md`. No guarantee and no support. Before it: 0.6.1, a security fix release of 0.6.0 (pairs with OpenAether-apps 0.6.1): Cilium 1.20.6 and the image bumps for CVE-2026-37236. **Upgrading Cilium in place interrupts all L7 traffic**: read `[0.6.1]` in `CHANGELOG.md` and `docs/upgrade.md` first. No guarantee and no support. Before it: 0.6.0, the "enterprise" release (pairs with OpenAether-apps 0.6.0): an off-cluster audit sink with its watcher, read-only key pairs for the backup verifier, CNPG 1.31, Talos 1.14.8 and Kubernetes v1.37.4. Measured once per cloud, Outscale on a reduced stack, no upgrade of an existing cluster run. See `[0.6.0]` in `CHANGELOG.md` for what was and was not proven. Upgrade from 0.5.2 only. Before it: 0.5.2, a fix release of 0.5.1 (pairs with OpenAether-apps 0.5.2): `git_commit` pins the apps by commit, `infra-apply` refuses a plan that would create a node, Talos tunnels hold above 10 nodes, flux2 2.10.1 (not run on a cluster). See `[0.5.2]` in `CHANGELOG.md` for what was and was not proven. Upgrade from 0.5.1 only. Before it: 0.5.1, a fix release of 0.5.0 (pairs with OpenAether-apps 0.5.1): a grow no longer touches the nodes that stay, the Scaleway app load balancer allow list installs in one pass, new bastions run Ubuntu 24.04, OVH load balancer members are one set per pool, `task backup-final`, and `cluster-security` asks the cluster. No Talos, Kubernetes, Cilium or Flux pin moves. See `[0.5.1]` in `CHANGELOG.md` for what was and was not proven. Upgrade from 0.5.0 only.

**0.5.0** (released 2026-11-15; `CHANGELOG.md`, `[0.5.0]`): a performance and sizing release, 3 workers (one per zone) of a bigger type instead of 4, bounded retry of a provider "out of stock", OVH verify fixes, Kubernetes v1.37.2.

**0.3.0** (released 2026-10-19; `CHANGELOG.md`, `[0.3.0]`) — a security hardening wave, every option off by default, and a 50 GB default system disk on Scaleway. It is the infra half of the pair with OpenAether-apps 0.3.0 (the component upgrades are in the apps repository). It follows ANSSI recommendations as far as possible and claims no compliance with any ANSSI document. Run on real clouds once by hand or script on Scaleway, OVH and Outscale (labs 11 to 15c); the history is unsigned for now. The CHANGELOG lists the known limitations and what was not run.

**0.2.1** (a patch) — no new scope. It is the infra half of the pair with OpenAether-apps 0.2.0: Day-1 seeding without a root
token, a bucket of its own for Loki, a language check shared with the apps, and the Day-1 documentation corrected. It was run on real clouds by
hand once (Scaleway and OVH with the apps 0.2.0 tag as pinned, Outscale with the reduced apps profile on a branch); see `CHANGELOG.md` for what was and was not observed. A cluster built by 0.2.0 (apps 0.1.0) cannot be moved to
it in place.

**0.2.0** — the same scope as 0.1.0 and nothing above it: Talos and Cilium, Flux
off, no CAPI, no applications. It adds what comes after the deploy: Talos v1.14.2
and Kubernetes v1.37.1 as the default pin, in-place upgrades to them, nodes added
to and removed from a live cluster, a check of where the control planes sit, and a
cluster rebuilt on a second cloud from its replica. Evidence, all real cloud, by
hand, and none of it unattended: the upgrades, the node growth and the node
removal between 2026-10-02 and 2026-10-04, and the rebuild on 2026-10-05. On
2026-10-10 and 2026-10-11 each of Scaleway, OVH and Outscale was deployed from an
empty state at the release code, `cluster-verify` passed, a second `cluster-up`
changed nothing, and the teardown was checked against the provider's own API (on
Outscale the stuck Net of #43 still stands). OVH's second deploy first stopped on
a control plane frozen at first boot (#49); a Nova hard reboot of that node and
the same command brought the deploy to green.

**0.1.0** — published 2026-08-20 as a pre-release. Infrastructure only. Five
things and nothing else:
deploy, a healthy HA cluster (Talos + Cilium), idempotency, Kubernetes and Talos
upgrades, and an OpenTofu state encrypted client-side in S3 with an optional
replica on a second provider. kubeconfig and talosconfig get the same treatment.

Flux is present in the code and **off** (`deploy_flux = false`); it returns as a
user choice in a later release. Every 1.x tag and release was deleted and none
of them ever ran — **0.1.0 is the first release that ships something proven**.

**Honest status**, measured on real accounts — three clouds, the same five
pillars on each. Scaleway from an empty account on 2026-08-19: deploy 8 min 50
for 72 resources, `cluster-verify` 11/11, idempotency 3/3, Kubernetes v1.36.2
→ v1.36.3 then Talos v1.13.7 → v1.13.8, confirmed on 6/6 nodes by each node's
own Talos API. OVH the same day, Outscale on 2026-08-20. An upgrade is not
seamless: the longest apiserver outage was 5 s on Scaleway, 7 s on OVH and 8 s
on Outscale. The climb 0.2.0 adds was read on 2026-10-03, not part of 0.1.0:
all three clouds climbed to Talos v1.14.2 and Kubernetes v1.37.1, `cluster-verify`
13/13, under the Talos provider 0.11 and not the 0.12.0 that 0.2.0 pins (the climb from a 0.1.0 cluster was repeated under
0.12.0 on all three clouds on 2026-10-06, `CHANGELOG.md`, Validated), with the
control planes spread over three zones on OVH and Outscale (the failure-domain
check, #38; Scaleway's 2+1 warning over two zones was only ever read in a mocked
test), the longest API gap 1 to 3 s on the Talos step and 2 to 10 s on the
Kubernetes step, longer on an Outscale cluster built by 0.1.0 (`CHANGELOG.md`,
Known limits). Figures and dates: [`docs/status.md`](docs/status.md). Proxmox has
**never been applied on real hardware**.

**Not proven, and not claimed:** an unattended run of any lane; a control-plane
roll with zero failed probes (#42); rolling an upgrade back (#270); the `workload`
role on any cloud; worker growth, and Longhorn and CNPG under node removal, on OVH
and Outscale; the failover on any pair but OVH to Scaleway, which was a rebuild at
one control plane and one worker with no etcd contents; `deploy_flux = true` beyond one
deploy (Scaleway, management role, 2026-10-12) that ended 201 on the `flux-system`
assertion and reached every Kustomization Ready only after the manual OpenBao seeding:
no second `cluster-up`, no upgrade, no `workload` role, no other cloud, not unattended.
Each with its rung: [`CHANGELOG.md`](CHANGELOG.md), Known limits.

Open items:
[the open issues](https://github.com/dis-bzh/OpenAether-infra/issues).

## Architecture

```
A standalone Talos cluster (fixed foundation: Cilium)
  └── LATER, a modular pick from OpenAether-apps (scripts/pick.py):
      OpenBao, ESO, cert-manager/PKI, Istio ambient, gateway, CNPG,
      Longhorn, observability, Zitadel, Kyverno, restic backups…

OPTIONAL layer — management cluster (CAPI picked):
  Management (hub) ──CAPI+Talos──▶ client clusters (kubeception)
                    ──Flux kubeConfig──▶ Cilium+Flux injected remotely,
                    then each child reconciles ITS OWN git profile (gitception)
```

**Design principle:** the management cluster is **not** in the client data path.
If it becomes unavailable, client workloads keep running — each child has its
own Flux.

## Two ways to birth the first cluster

| Path | When | What it creates |
|---|---|---|
| **OpenTofu** (default) | Every ordinary case | The whole substrate: network, router, security groups, LB, bastion, volumes, S3 buckets — then Talos |
| **CAPI** (optional) | You want the management described like any other cluster, plus CAPI's day-2 tooling | A throwaway cluster creates the management, which then becomes self-managed (`clusterctl move`) |

The CAPI path **does not replace** OpenTofu: on OVH, most of what OpenTofu
creates is not a compute instance. It is an optional overlay and **OpenTofu deploys no
CAPI**: with `deploy_flux = true` the apps `management` profile installs the CAPI
operator, its providers and ORC (four Kustomizations; Running 1/1, 0 restarts on the
2026-10-12 lab, apps 0.1.0), and no child cluster exists until a file of `apps/clusters/` is enabled.
The pivot procedure from a throwaway cluster is kept as an option:
**[docs/capi-bootstrap.md](docs/capi-bootstrap.md)**.

## Layer status

| Layer | Technology | Status |
|-------|------------|--------|
| **IaC** | OpenTofu 1.13.x | ✅ |
| **OS** | Talos Linux v1.14.x (immutable) | ✅ |
| **CNI** | Cilium 1.20.6 (WireGuard) | ✅ shipped, inline manifest — the whole of this release's platform |
| **GitOps** | Flux v2.10.2 | ⬜ code present, `deploy_flux = false` — returns as a choice in a later release |

Everything else — secrets, PKI, mesh, database, storage, identity, observability,
policy, Cluster API — lives in
[`OpenAether-apps`](https://github.com/dis-bzh/OpenAether-apps) and is **not
deployed by this release**. The versions this table used to list were that
repository's, and no string in this one could confirm any of them.

## Providers

One contract for all (`modules/providers/provider-contract.md`) — the
Talos/cluster stack is provider-agnostic. Details:
`docs/deployment-test-matrix.md`.

| Provider | Status | Region / target | Notes |
|----------|--------|-----------------|-------|
| **Scaleway** | ✅ five pillars measured 2026-08-19, the 1.14 climb 2026-10-03 | fr-par | Reference implementation; deploy, verify, idempotency and both upgrades. Measured over 2 zones, and over 3 (2026-10-10, from an empty state) |
| **OVH** | ✅ the same five, the same day, and the 1.14 climb 2026-10-03 over three zones | EU-WEST-PAR (OpenStack) | Octavia LB, floating IPs, SNAT router, private network. A control plane can stay `ACTIVE` while dead at first boot (#49: seen 2026-10-06 and 2026-10-10, cause unknown, a Nova hard reboot clears it) |
| **Outscale / Numspot** | ✅ the same five, measured 2026-08-20, and the 1.14 climb 2026-10-03 over three subregions | eu-west-2 | Redeployed on a **fresh Net** after an internal LBU timeout upstream left one stuck in `provisioning` (request 399530, closed). Two scars: a Net created before that fix still refuses deletion and only the provider can clear it (#43; until then `purge-orphans` cannot end clean there), and the object store ignores `If-None-Match`, so the `use_lockfile` state lock is deliberately off here |
| **Proxmox (on-prem)** | 🧪 code-complete, unit-tested — **never applied for real** | PVE single/multi-host | Talos VIP (no managed LB), host nftables NAT/DNAT, manual prerequisites |
| **Local (Docker)** | ⚠️ validated 2026-08-24 at Talos 1.13.9; at the shipped 1.14.2 it needs a host kernel of 6.15 or newer (#291): it did not start on the two kernel 6.12 hosts tried and booted on a hosted runner (kernel 6.17) at 1 CP + 1 worker (2026-10-11) | WSL2 / Docker | 3 CP + 3 workers, etcd quorum, Cilium — credential-free proof of `modules/talos` |

## Repository structure

```
infrastructure/opentofu/
  cluster/        # cluster root (management + workload); envs/ = one tfvars per cluster
  talos-image/    # image builder, its own state
  opentofu-local/ # local Docker root, reuses modules/talos
  modules/talos/  # secrets, config, bootstrap — provider-agnostic
  modules/providers/{scw,ovh,outscale,proxmox,local}/   # provider-contract.md = the contract
scripts/
  bootstrap/  # lifecycle (rare)
  ops/        # day to day: fleet-down, edge-down, rolling-replace, etcd-snapshot,
              # preflight-quotas, check-cilium-parity, purge-orphans…
  internal/   # called by the Taskfile
```

Kubernetes manifests live in
[dis-bzh/OpenAether-apps](https://github.com/dis-bzh/OpenAether-apps).

## Quick start

> **First time here?** Read **[docs/first-cluster.md](docs/first-cluster.md)**
> instead — the same path, step by step, with every value you must supply, what
> each command creates, what tells you it worked, and an honest list of what is
> not proven yet. What follows is the short form for someone who has done it.

### Prerequisites

```bash
./scripts/setup.sh          # tofu, talosctl, kubectl, task, helm, yamllint…

# CLOUD only — local testing needs no credentials at all.
cp .env.example .env.sh     # then edit it
source .env.sh              # git-ignored; also holds TF_VAR_encryption_passphrase
```

⚠️ **Always `source .env.sh` before any cloud-facing `task`.** Without it,
`tofu` prompts interactively for `var.encryption_passphrase` and the command
fails — including a teardown, which can then *look* successful while destroying
nothing.

### Local cluster (Docker — no cloud, no credentials)

Brings up a real **3 control plane + 3 worker** Talos cluster in Docker, on the
**same `modules/talos/` used in production**. Last passing 3 + 3 run: Talos 1.13.9,
2026-08-24; at the shipped 1.14.2 it needs a host kernel of 6.15 or newer (#291): it did not start on the two kernel 6.12 hosts
tried and booted on a hosted runner (kernel 6.17) at 1 control plane + 1 worker (2026-10-11).

```bash
task local-up        # full deploy
task local-status    # etcd members + nodes + Flux
task local-down      # tear down (containers + volumes + state)
```

⚠️ **On Windows/WSL2**: Hyper-V reserves blocks of ports above 49152, and those
blocks move across reboots. The host port base is therefore configurable
(`talos_api_port_base`, default 45000). Diagnose with
`netsh.exe int ipv4 show excludedportrange protocol=tcp`.

### Management cluster (cloud)

```bash
source .env.sh

cp infrastructure/opentofu/cluster/envs/management-scaleway.tfvars.example \
   infrastructure/opentofu/cluster/envs/management-scaleway.tfvars
```

Six fields have no default and the deploy will not start without them. Everything
else in the example already has a working value.

| field | what to put in it |
|---|---|
| `environment` | `dev` or `prod` — nothing else is accepted. It names the buckets and the resources, and `prod` additionally requires `s3_replica_endpoint` to be a **different** provider: `task cluster-up` refuses before spending when it is the primary's endpoint or cloud, unless the cluster name already has a state object (then it only warns before spending, and fails at its verify step) |
| `admin_ip` | your public IP as a CIDR. It is the SSH allow-list AND the apiserver LB ACL |
| `s3_primary_endpoint` / `s3_primary_region` | S3 for the encrypted tfstate, on the **same** provider as the cluster (e.g. `https://s3.fr-par.scw.cloud` / `fr-par`) |
| `s3_replica_endpoint` / `s3_replica_region` | S3 for the **backup copy**. In production put it on a **different provider** — a state you can only read from the cloud that just failed is not a backup. It is opened with THAT cloud's `<PU>_AWS_*` keys, so an Outscale replica reads `OUTSCALE_AWS_*` |

Also `bastion_ssh_keys`: the **public** half of the key you will pass as `KEY=`.
They are a pair, and `task cluster-up` refuses to start if they do not match — before it
spends anything. `git_repo_url` + `git_ref` matter only if you turn `deploy_flux`
on (it is off) and run your own fork of OpenAether-apps; the defaults point at
ours, and its `apps/clusters` is not yours.

```bash
# Quotas: OVH and Outscale only — the script does not cover Scaleway.
# On Scaleway, check the console: 3 control planes + 4 workers needs 7 instances
# of the type in your tfvars, and a new account may be capped at 1.
task preflight-quotas PROVIDER=ovh

task cluster-up ROLE=management PROVIDER=scaleway KEY=~/.ssh/yourkey
```

`task cluster-up` is the one command, and it is idempotent: it builds the Talos image if
the account lacks it, renders the bootstrap manifests, applies the
infrastructure, opens the tunnels and bootstraps Talos, then asks the cluster
(`task cluster-verify`) and fails if the cluster says no. Re-run it after fixing
any failure and it resumes. CI runs it only against stubs
(`scripts/dev/test-cluster-up.sh`); a real run is by hand. The individual steps
(`task image-build`, `task infra-apply`, `task bootstrap-phase2`) still exist
for when you want to drive one of them alone.

**After deployment**: an infrastructure-only cluster has no day-1 step left, since
`cluster-up` ended with `task cluster-verify`; re-run that alone at any time. The
application platform's day-1 path — escrow, offline PKI signing, UI access — is
[docs/admin-access.md](docs/admin-access.md); it applies to any cluster built with
`deploy_flux = true`, whose Flux DAG does not converge until its § 3 (`scripts/ops/seed-openbao.sh`) has run.

### Teardown

Two commands, always, and no flag collapses them into one. The exception is a cluster whose tfvars say
`environment = "dev"`: `task teardown-all`, behind a guard ([docs/first-cluster.md](docs/first-cluster.md#8-tear-it-down)).

```bash
source .env.sh
task cluster-down PROVIDER=ovh                                    # computes, destroys nothing
task cluster-down PROVIDER=ovh PLAN=destroy-management-ovh.tfplan APPROVE=auto
python3 scripts/ops/purge-orphans/ovh.py    # dry-run: confirm nothing is left
```

Same vocabulary as `cluster-up`. `fleet-down` still rules out CAPI children
first, but it now reads why the query failed: absent CRDs mean there are none by
definition, and it says so. `--force-no-edges` remains as an escape hatch for a
cluster it cannot reach at all.

⚠️ Floating IPs pre-allocated outside OpenTofu do not disappear on their own.

### Emulated cloud (Feint — no cloud account, no credentials)

Points the **real** Scaleway and Outscale providers at a local emulator of their
APIs. One step past the mocked `tofu test`: real HTTP, real decode, no bill.

```bash
task feint-up                        # start the emulator (pinned binary, checksum-verified)
task feint-plan   PROVIDER=scaleway  # plan the REAL cluster root, zero credentials
task feint-apply  PROVIDER=outscale  # apply/destroy cycle on the reduced fixture
task feint-record PROVIDER=scaleway  # rank the operations we call that no pack serves
task feint-down
```

⚠️ It does **not** prove a real deployment works — the emulator has no
inventory, no load balancer and no quotas. See
[docs/emulated-cloud.md](docs/emulated-cloud.md).

### Static checks (no cloud, no Docker)

```bash
task lint                # tofu fmt, YAML
task validate            # tofu validate
task test                # tofu test, mocked
task apps-validate       # Flux DAG integrity + pick.py profiles up to date (needs ../OpenAether-apps beside this checkout)
task security            # hardening checks
```

## Documentation

| File | Contents |
|---|---|
| [docs/first-cluster.md](docs/first-cluster.md) | **Start here.** Bare machine to a cluster you can reach, upgrade and destroy — and what is not proven |
| [docs/admin-access.md](docs/admin-access.md) | Day-1 path for the application platform: escrow, offline PKI, UI access, browser tests. **Not needed for an infrastructure-only cluster** |
| [docs/capi-bootstrap.md](docs/capi-bootstrap.md) | Bootstrap a management via CAPI and make it self-managed |
| [docs/deployment-test-matrix.md](docs/deployment-test-matrix.md) | What is validated, where, and how |
| [docs/resilience.md](docs/resilience.md) | Losing a node, a control plane or a zone: what survives, the commands to run, the drills and their pass criteria |
| [docs/capacity.md](docs/capacity.md) | What a cluster consumes per provider, and the sizing floor |
| [docs/clea.md](docs/clea.md) | What the dependency report pins, and what a green report may claim |
| [docs/emulated-cloud.md](docs/emulated-cloud.md) | Testing Scaleway/Outscale against a local emulator — and the limits of that |
| [docs/upgrade.md](docs/upgrade.md) | Moving Kubernetes and Talos on a cluster that has to stay up |
| [docs/supply-chain.md](docs/supply-chain.md) | Locked providers and boot images, the SBOM, who may run the cloud workflow, rulesets as code |
| [docs/patching.md](docs/patching.md) | The patch deadline, what is pinned, and the signals that say a fix exists |
| [docs/support.md](docs/support.md) | No guarantee by default; conditional N and N-1 policy, provider tiers, the one-holder escrow limit, what a release publishes, the CVE/VEX process |
| [docs/key-management.md](docs/key-management.md) | Every key: period, impact if lost or leaked, replacement, erasure, recorded deviations (TLS-12, TLS-19) |
| [docs/incident-response.md](docs/incident-response.md) | Suspected compromise, in order: evidence, backups, containment, rotation table, restore point, register |
| [docs/backup-policy.md](docs/backup-policy.md) | Per dataset: mechanism, RPO/RTO target, retention, destination, key holder, restore test, destruction; what is not backed up |
| [docs/audit-sink.md](docs/audit-sink.md) | The second, out-of-cluster, object-locked and encrypted copy of the audit log (class A): placement choices and their guarantees, data path, keys, failure behaviour, limits, lab pass criteria |
| [docs/availability-contract.md](docs/availability-contract.md) | What is promised, what was measured per provider, and how many times (a figure seen once is not an SLO); the toleration to give client RWO apps |
| [docs/formal-models.md](docs/formal-models.md) | TLA+ models of the rebuild from a backup and of the control-plane replacement: what they prove, and what they cannot say |
| [docs/drill-plan.md](docs/drill-plan.md) | Plan of the first disaster-recovery drill and the first incident drill (criteria written before the lab) |
| [docs/disaster-recovery.md](docs/disaster-recovery.md) | The one ordered recovery chain (OpenBao before Zitadel's database), prerequisites, time targets, the yearly drill |
| [docs/security-architecture.md](docs/security-architecture.md) | Assets, administration paths and how each is authenticated, privileged accounts, accepted deviations |
| [docs/network.md](docs/network.md) | Trust zones, CIDR plan, the two enforcement layers, the flow matrix (generated from the Terraform), known gaps |
| [docs/hardening.md](docs/hardening.md) | Talos by design vs controls vs written deviations (BP-028, NT-007), and the vulnerability watch routine |
| [docs/threat-model.md](docs/threat-model.md), [docs/component-selection.md](docs/component-selection.md), [docs/audit-register.md](docs/audit-register.md) | The delivery chain's threats; why each component and the VEX register; audits and corrective actions |
| [docs/release-checklist.md](docs/release-checklist.md) | What to run before tagging a release, in the order that fails cheapest (English only) |
| [docs/status.md](docs/status.md) | **Source of truth**: what runs, what is measured on a real account and since when (English only — living working document; open work is in the issues) |
| [CONTRIBUTING.md](CONTRIBUTING.md) | **Read before a first pull request**: what counts as proof, the four rungs, commit trailers, AI-assisted contributions |

## Security

| Control | Implementation |
|---------|----------------|
| No public IPs on cluster nodes | VPC-only, bastion SSH tunnel |
| Bastion SSH | Dedicated unprivileged user, key-only (root login and passwords disabled) |
| State encryption | Client-side AES-GCM + PBKDF2 (`encryption{}`) before S3 |
| Artifact encryption | Client-side authenticated gpg AES-256, plus S3 SSE on top |
| Replication / DR | State and artifacts mirrored to a `-backup` store (prod: a different provider, separate credentials) |
| Kubernetes API access | LB ACL restricted to `admin_ip` |
| Talos API access | SSH tunnel only (port 50000, never on the LB) |
| Inter-node encryption | Cilium WireGuard |
| Limits | `bastion-harden-check.sh` ran on real bastions on the three clouds (labs 15A, 15B and 16, 2026-10-17 and 18: 37/37 on Scaleway and OVH, 38/38 on Outscale); the admin kubeconfig (`system:masters`) cannot be revoked, and `task talosconfig-new`, which issues a read-only talosconfig that expires, has run on one real cloud only, OVH ([docs/admin-access.md](docs/admin-access.md)) |

## Roadmap

| Release | Deliverable | Status |
|---------|-------------|--------|
| **0.1.0** | One Talos cluster + Cilium on Scaleway, OVH or Outscale, encrypted state and artifacts, in-place upgrades | ✅ published 2026-08-20 (pre-release) |
| 0.2.0 | Talos v1.14 and Kubernetes v1.37 on all three clouds, adding and removing nodes on a live cluster, the failure-domain check | ✅ see the `[0.2.0]` section of [`CHANGELOG.md`](CHANGELOG.md), which also lists what it does not claim |
| 0.3.0 | Security hardening (opt-in), a 50 GB default system disk, checks and tooling; pairs with apps 0.3.0 | 🔜 packaged, awaiting the owner's go: see the `[0.3.0]` section of [`CHANGELOG.md`](CHANGELOG.md) |
| after | Flux back as a user choice, then the modular pick from `OpenAether-apps` | ⏳ planned |
| later | CAPI overlay: a management cluster driving children | ⏳ planned |
| open | Proxmox on real hardware, the full cross-provider failover, rolling an upgrade back (#270), the Outscale Net only the provider can delete | ⏳ |

## License

**OpenAether** is licensed under the
[Apache License 2.0](LICENSE). It was AGPLv3 earlier in its history; the change is a
relaxation, so anything you already had under AGPLv3 stays yours under it.

Source: **https://github.com/dis-bzh/OpenAether-infra**
