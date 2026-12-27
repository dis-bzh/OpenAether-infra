# Where we stand

What runs, what has been measured on a real account and when, and what is still
unproven. This is the first file to open at the start of a session: it says where
to pick up.

Open work is **not** here — it is in the GitHub issues, each naming what closes it
and the rung it needs. This file answers "what is true today", not "what is left".

**The current release is 0.6.2, a fix release of 0.6.1 cut from its tag (pairs with OpenAether-apps 0.6.2): Zitadel installs again on a new cluster, `cluster-verify` reads the HelmReleases; never run as a whole on a cluster, see `[0.6.2]` in `CHANGELOG.md`. Before it: 0.6.1, a security fix of 0.6.0 (pairs with OpenAether-apps 0.6.1): Cilium 1.20.6, one Scaleway lab (fresh install proven; in-place upgrade interrupts L7), see `[0.6.1]` in `CHANGELOG.md`. Before it: 0.6.0 (pairs with OpenAether-apps 0.6.0): see `[0.6.0]` in `CHANGELOG.md` for what was and was not run. Lab S (Scaleway, 2026-12-05) and the three M5 passes (Scaleway 2026-12-21, OVH 2026-12-24, Outscale 2026-12-25, the last on a reduced stack) ran once each on commits before the release commit; no existing cluster was upgraded. Before it: 0.5.2, a fix release of 0.5.1 (`[0.5.2]`). Before that: 0.5.1, a fix release of 0.5.0 (pairs with OpenAether-apps 0.5.1): see `[0.5.1]` in `CHANGELOG.md` for what was and was not run. Labs 0.5.1 L1 (Scaleway), L2 (OVH) and L3 (Outscale, then Scaleway) ran on 2026-11-15 and 16, each once, on commits before the release commit; Outscale ended with a degraded worker (#376). Upgrade supported from 0.5.0 only.**

**0.3.0 (released 2026-10-19) is described by its `[0.3.0]` section of `CHANGELOG.md`: hardening options (all off by default), a 50 GB default system disk, and labs 11 to 15c on Scaleway, OVH and Outscale (2026-10-16 to 2026-10-18), each once. The table below is the older 0.2.0 measurement and is not re-measured by those labs.**

**0.2.1 (a patch) is the infra half of the pair with OpenAether-apps 0.2.0; its real-cloud runs are in `CHANGELOG.md` under `[0.2.1]`
(Scaleway, OVH, Outscale reduced profile, 2026-10-15, once by hand, with apps branches). The rest of this file still describes 0.2.0, which 0.2.1 does not change.**
**0.2.0 is the release this file describes; 0.1.0, published 2026-08-20 as a pre-release, was the first to ship something proven.** Every 1.x tag was
deleted on both repositories; the versions they named never worked. Scope:
**one Talos cluster on one supported provider, floor = Cilium**. Flux is disabled
by default (`deploy_flux`, false) — disabled, not amputated, and it returns as a
user choice. CAPI and multi-cluster are an optional overlay, never the entry point.

**Measured on real clouds**, each row on the date in its `measured` column. Each
provider's first row is a deploy from an empty account; the Scaleway re-run is a
second cycle, not claimed from an empty account. This is the evidence the release
rests on.
`task evidence-check` compares the newest row per provider with the pin in
`infrastructure/opentofu/cluster/variables.tf` and with today.

<!-- Parsed by scripts/dev/check-evidence-age.sh: keep the measured, k8s and Talos headers, one YYYY-MM-DD per row. -->

| | measured | deploy | `task cluster-verify` | idempotency | k8s | Talos | longest outage |
|---|---|---|---|---|---|---|---|
| Scaleway | 2026-08-19 | ✅ 8 min 50, 72 resources | ✅ 11/11 | ✅ 3/3 | ✅ 1.36.2→1.36.3 | ✅ 6/6 nodes 1.13.7→1.13.8 | 5 s (16 fails in 575) |
| Scaleway, re-run | 2026-08-20 | — | ✅ 11/11 | ✅ `No changes.` ×2, one after the upgrade | unchanged at 1.36.3 | ✅ 6/6 nodes 1.13.8→1.13.9 | 2 s (13 fails in 577), Talos only, not comparable: [`upgrade.md`](upgrade.md) |
| Scaleway, 1.14 | 2026-10-03 | ✅ from an empty project, a fresh `bucket_suffix` and encrypted worker data disks | ✅ 13/13 | ✅ `No changes.` after the climb | ✅ 1.36.3→1.37.1 | ✅ 6/6 nodes 1.13.9→1.14.2, in place, a Longhorn volume attached | 2 s (6 fails in 764, Talos step; 9 in 805, Kubernetes step) |
| Scaleway, release code | 2026-10-10 | ✅ from an empty state under a fresh `bucket_suffix`, 3+2 across three zones with encrypted worker data disks, 650 s | ✅ 14/14, twice | ✅ the same nodes, no control plane rebooted, strict plan `No changes.` | ✅ 5/5 nodes 1.37.1 (the pin), no climb | ✅ 5/5 nodes 1.14.2 (the pin), no climb | not measured: a fresh deploy, no roll |
| Scaleway, tags 0.1.0 to 0.2.0 | 2026-10-12 | ✅ a cluster built by the `0.1.0` tag, 3+2, 9 min | ✅ 11/11 on `0.1.0`, 14/14 after each climb | ✅ the same nodes, no control plane rebooted, strict plan `No changes.` | ✅ 1.36.3→1.37.1 by `cluster-upgrade` | ✅ 5/5 nodes 1.13.9→1.14.2 | 1 s (10 fails in 844, Talos step alone); 2 s (2 in 399) and 3 s (5 in 448) in `cluster-upgrade`'s own probes, service probe 0 failed. The way back: [`upgrade.md`](upgrade.md), Going back |
| Scaleway, lab 0.5.1 L1 | 2026-11-15 | ✅ from an empty state under a fresh `bucket_suffix`, 3+3 across three zones with Flux and the app load balancer, one `cluster-up`, 715 s | ✅ 31/31 | ✅ plain plan `No changes.` after the install | 1.37.2, the default pin of the commit; the node versions were not read back | 1.14.4, the default pin and the image built by the lab; not read back per node | not measured: a fresh deploy, no roll |
| OVH | 2026-08-19 | ✅ | ✅ 11/11 | ✅ 3/3 | ✅ 1.36.2→1.36.3 | ✅ 6/6 nodes 1.13.7→1.13.8 | 7 s (9-10 in ~540) |
| OVH, 1.14 | 2026-10-03 | ✅ 3+3 across `eu-west-par-a/b/c` with encrypted worker data disks (the first attempt died on the example's `nova` zone, #236) | ✅ 13/13, read after the Flux and CNPG lab was removed (the closing verify of the `cluster-upgrade` found `flux-system` and ended 201), also with an `os:reader` talosconfig | ✅ plan empty after the climb and after the Kubernetes pin | ✅ 1.36.3→1.37.1 through `talosctl upgrade-k8s`, then the pin (#70) | ✅ 6/6 nodes 1.13.9→1.14.2 with a hand-installed Flux and CNPG lab in place, not a `deploy_flux` cluster (#64) | 1 s (3 in 583, Talos step); `upgrade-k8s` 10 s (11 in 430) |
| OVH, release code | 2026-10-10 | ✅ deployed and torn down twice in a row in one project, 3+2 across `eu-west-par-a/b/c` with encrypted worker data disks, 545 s the first time; the second `cluster-up` ended red (201) after 1349 s on one control plane silent from its first boot (#49), a hard reboot of that server by hand, then the same command resumed and ended green in 326 s | ✅ 14/14, twice, on both deploys | ✅ the same nodes, no control plane rebooted (on the second, since the reset), strict plan `No changes.` | ✅ 5/5 nodes 1.37.1 (the pin), no climb | ✅ 5/5 nodes 1.14.2 (the pin), no climb | not measured: a fresh deploy, no roll |
| OVH, lab 0.5.1 L2 | 2026-11-16 | ✅ from an empty state, 3+3 with Flux and the app load balancer, one `cluster-up`, 706 s; then the load balancer member migration (#418) and one worker replaced | not recorded after the install; red after the replacement until `cluster-replaced-node-cleanup -- --clean` | ✅ the plan after the member migration: `No changes.` | 1.37.2, the default pin of the commit; not read back | 1.14.4, the default pin; not read back per node | worker replacement: API 0 failed of 1632; HTTPS 5 failed samples, 66 to 94 s after the node was powered off |
| Outscale | 2026-08-20 | ✅ 51 resources, then 17 | ✅ 11/11 | ✅ 3/3 | ✅ 1.36.2→1.36.3 | ✅ 6/6 nodes 1.13.7→1.13.8 | 8 s (59 in 1179) |
| Outscale, 1.14 | 2026-10-03 | ✅ 3+3 `tinav5.c2r4p1` with encrypted worker data disks | ✅ 13/13 | ✅ `No changes.` ×3, one after the climb | ✅ 1.36.3→1.37.1 | ✅ 6/6 nodes 1.13.9→1.14.2 | 9 s (68 in 1535: 3 s on the Talos step, 9 s on Kubernetes); service probe 40 failed + 20 blind of 1490, longest 3 s |
| Outscale, release code | 2026-10-11 | ✅ from an empty state into a fresh Net, 3+2 `tinav5.c2r4p1` across three subregions with encrypted worker data disks, 1661 s, about 15 minutes of it the image build; the first attempt stopped before it spent anything, on the same-name image gate (an untracked image of that name, older than the run, which the account owner deleted) | ✅ 14/14, twice, with three subregions | ✅ the same nodes, no control plane rebooted, strict plan `No changes.` | ✅ 5/5 nodes 1.37.1 (the pin), no climb | ✅ 5/5 nodes 1.14.2 (the pin), no climb | not measured: a fresh deploy, no roll |
| Outscale, lab 0.5.1 L3 | 2026-11-16 | ⚠ `cluster-up` rc 0 in 1653 s (image build included, 3+3 with Flux), but the first day-1 seed timed out, Flux reached 43 of 43 only after a seed by hand, and one worker became unusable under the full platform (#376) | not recorded | ✅ plain plan `No changes.` after the install | 1.37.2, the default pin; not read back | 1.14.4, the image built by the lab; not read back per node | not measured |

Flux on, once: on 2026-10-12 one Scaleway lab ran `deploy_flux = true` on the 0.2.0 tag commit (management role, 3 control planes + 2 workers, OpenAether-apps 0.1.0 as `git_ref`). `cluster-up` ended 201 on the `flux-system` assertion (13 passed, 1 failed); Flux reached every Kustomization Ready only after the manual OpenBao seeding (before it, 29 of 35 for about 17 minutes; 114 s from the start of the seeding to the last one). Teardown was clean. Not proven: a second `cluster-up`, an upgrade or roll with Flux, the `workload` role, another cloud, an unattended run, backups, the HTTPS gateway, the PKI signing. Details: [`CHANGELOG.md`](../CHANGELOG.md), `[Unreleased]`.

The August rows predate the failure-domain check (#38, merged). It was read on real accounts on
2026-10-03: red on Outscale in one subregion (`3 of 3 control planes share one failure domain`), green
with three control planes in three subregions there and in three OVH availability zones. Scaleway over
2 zones is a 2+1 split: still green, with a warning, because the zone holding two takes etcd's quorum
with it. That warning is mocked only: no tracked record shows a real Scaleway cluster reading it.
Scaleway across three zones read green on 2026-10-10 (table above).

Three things about that table are the point of it:

- **Versions were read from the kubelets and from each node's own Talos API**,
  never from the tool that performed the upgrade. Talos itself reports
  `stage=running` on 6/6 and the META upgrade fallback dropped — so the upgrade
  survives a reboot, which is what the earlier "6/6 report the new version" never
  established.
- **Idempotency is three assertions, not one**: an empty plan, the SAME nodes
  (name and creationTimestamp), and a kubeconfig that still reaches the apiserver.
- **The interruption got WORSE, and that is a regression, not a footnote.** The
  earlier records were 3 s on Scaleway, 1 s on OVH and 1 s on Outscale. All three
  clouds moved the same way in the same week. First entry below.

**Scaleway re-run on 2026-08-20**, after the roll was changed to take the etcd
leader last: `cluster-up` → `cluster-up` → `cluster-upgrade` → `cluster-up`, all
four green. The two re-runs are the idempotency evidence and they are the command
itself, not a script — `No changes.` on all three roots, `0 added, 0 changed, 0
destroyed`. **The second re-run is new**: idempotency AFTER an upgrade had never
been checked, and it holds because `cluster-upgrade` writes the new pin back into
the tfvars, so a later `cluster-up` does not try to revert. That upgrade moved
Talos v1.13.8→v1.13.9 on 6/6 nodes, `cluster-verify` 11/11. Longest outage 2 s
(13 fails in 577) — see [`upgrade.md`](upgrade.md) for why that does NOT establish
the leader-last fix: that run moved Talos only, the 5 s one also moved Kubernetes.

**Scaleway, third run, 2026-10-02**, from an empty project and under a fresh `bucket_suffix` (#68): `cluster-up`, `cluster-verify` (12/12: the verifier has gained a check since the August rows) and two `cluster-idempotency` passes. Then `cluster-upgrade` to Talos 1.14.2 and Kubernetes 1.37.1. The Talos step rolled six nodes with the apiserver failing 6 times in 474 one-second probes, longest 1 s. The Kubernetes step failed in our own tooling: `infra-apply` read an unreadable state as "no bootstrap" and dropped the Talos resources from the state (#223). The cluster was untouched; `adopt-bootstrap` (#214) and a plain `cluster-up` brought the state back and ended on 1.37.1 everywhere. Also measured: a size change through the roll resized the three control planes at once and took the API down for 56 s (#222), where one node at a time, in place, costs 1 s blips; a control plane powered off for 80 s (3 failed probes in 360, a write succeeded); a second `plan` refused by the state lock (#56, Scaleway); `cluster-up` red when the verifier is (#84); a node added to a live cluster needing a targeted config apply (#59, since fixed: `grow-nodes.sh`, run live three times on 2026-10-03 and merged as #232). Torn down and proven clean the same night.

**Scaleway, the 1.14 climb, 2026-10-03**, from an empty project with encrypted worker data disks. `cluster-up` was interrupted twice on purpose in phase 2 and recovered each time (#40 and #67, closed): the tunnels killed before the bootstrap call (a plain re-run resumed), and `SIGKILL` right after it (`adopt-bootstrap` found 3 etcd members and imported the bootstrap; the stale state lock the kill left needed a `tofu force-unlock`, which `explain-failure.sh` now names). Longhorn 1.13 on the encrypted user volumes at Talos 1.13.9, a 5 MiB blob written, then `cluster-upgrade` 1.13.9/1.36.3 → 1.14.2/1.37.1 with a one-replica stateful pod and a Service probe running: 6 failed apiserver probes in 764 for the Talos step and 9 in 805 for the Kubernetes step (longest 2 s each), the Service 0 failed, the blob's hash unchanged, the stateful pod gapped 20 s and 16 s. The roll stopped once on a defect of ours, the Longhorn gate waiting for a rebuild its own cordon prevented (#229). The same day, on the exact pair #181 names (Talos 1.14.1, Kubernetes 1.37.0): Longhorn written, read from other workers and across a node reboot, and the worker volumes read back by `cluster-verify` (#62). Workers then went 3 to 6, one `task cluster-up` each (`grow-nodes.sh`, #59; the first of the three configured a node an earlier, interrupted attempt had created). This row is what moved the pin to 1.14.2 / 1.37.1.

**Removing nodes, 2026-10-04**, on the three clouds' 3-control-plane clusters at Talos 1.14.2: `task cluster-shrink` took a worker and then one control plane (3 to 2, `--allow-below-ha`) off each of Scaleway, OVH and Outscale, `cluster-verify` green after every run, the provider's API listing exactly the machines left. The load balancer kept sending one request in three to the control plane that had left etcd for 40 to 76 s: a few failed `/readyz` probes, which a client that retries does not see. Longhorn ran on Scaleway only, where its eviction was measured (a sole replica moved off the node, data intact, a two-replica volume refused); CNPG ran there too (a replica moved with its volume, data intact; a primary on the departing node failed over: 2 of 368 inserts failed, none acknowledged lost). Figures and mechanism: [`upgrade.md`](upgrade.md#removing-nodes).

**What the release delivers besides a cluster.** Every task is `<noun>-<verb>`
(`cluster-up`, `infra-plan/apply/down`, `tunnels-up`, `cluster-verify/upgrade/roll/down`).
`APPROVE=auto|ask` names WHO answers the approval, never whether there is one:
every apply plans to a file and applies THAT file, and a saved plan never prompts.
Destroy always takes two commands and no flag collapses them (a dev tfvars has `task teardown-all`, behind a guard). S3 credentials are
namespaced by the cloud that HOLDS the bucket, and a cross-provider backup is
proven — an encrypted tfstate at Outscale while the cluster runs on Scaleway.
Every offline assertion is mutation-tested; the count and harness total are not
written here as a number — a hand-typed one drifted from what `task
test-scripts` actually ran **four** times running (333, then 413, then 468,
then 486, each one stale before the next edit — the last of those from a
branch that, while fixing the same symptom, kept writing a number here; see
[#111](https://github.com/dis-bzh/OpenAether-infra/issues/111)). Measure it
instead: `task test-scripts 2>&1 | grep -oE '^[0-9]+ passed' | awk '{s+=$1;
n++} END {print s, n}'`. The emulated lane's Feint pin, and what it proves:
[`emulated-cloud.md`](emulated-cloud.md).

**The root cause behind a week of upgrade failures is fixed**, and it was ours:
the shared schematic shipped `siderolabs/qemu-guest-agent`, which never starts on
OVH or Outscale (no `hw_qemu_guest_agent` on the image, so the virtio port it
waits for never appears). The boot sequence never finished, Stage never became
Running, the META `Upgrade` key was never dropped, and the next reboot reverted
the upgrade — one extension behind the hung watch, the lost upgrade and the revert.

**Outscale needs a fresh Net, and leaves one behind.** The LBU that sat in
`provisioning` for over an hour was diagnosed by Outscale as a timeout inside
their own load balancer service: it stops waiting after 10 s for an internal VM
that takes about 10.7, so the workflow fails, the resources it already created
stay, and the LBU never leaves `provisioning`. Their instruction is to create no
further LBU in that Net and use a new one — a redeploy on a fresh Net succeeded
on 2026-08-20, the new LBU `active` with 3 backends, and **request 399530 is
closed**. One Net from before the fix still refuses deletion on a dependency no
read returns; only Outscale can clear that, and a second request is open for it.

**A bumped pin used to land nowhere, and every signal said otherwise.** Measured
on a live Scaleway cluster 2026-08-21: with `talos_version` bumped and NOT
applied, `cluster-verify` answered `11 passed, 0 failed`, exit 0 — the fleet a
version behind its own configuration and nothing red anywhere, because the check
compared the running *schematic*, which a version bump does not change. The
verifier now compares the running versions too and answers `12 passed, 1 failed`
on that same state. The convergence half was measured the same day: a seven-step
climb from (Talos 1.12.7, Kubernetes 1.30.0) to (1.13.9, 1.36.3) on six nodes,
longest apiserver outage **5 s**.

**Dependency watch, since 2026-08-24.** Cléa (`scripts/clea/`, `docs/clea.md`)
reads every version this repository claims, resolves what upstream published,
and probes a bump by installing it from cold and upgrading over the old one in
a bare container — daily for tools, weekly for the local Talos/Kubernetes pair,
never for a cloud. Renovate keeps proposing the bumps; Cléa watches, probes and
reports into one issue, rewritten in place.

It found nine of twenty-one version anchors inert (Renovate had never been told
to read them, now fixed), and that Renovate had proposed nothing since its
config landed — its nine pull requests predate `renovate.json5` by three hours,
and helm 4.2.4 (published 2026-08-13) and flux 2.9.4 (2026-08-07) both sat
unproposed through their scheduled windows. The cause was not the schedule: Mend's
hosted job ran in `mode: silent`, so it found the updates and wrote no issue and no
pull request (#88, closed). `renovate.json5` now sets `mode: "full"` behind a
Dependency Dashboard approval box, and the dashboard appeared within a minute of the merge.

Running it, on a workstation rather than only in CI, found five more defects
that a green pipeline never showed: `command -v sudo` asking whether sudo
*exists* rather than whether it can be *used* (eight sites); `install_tofu`
preferring snap, which cannot install a named version; a tool's version
assembled from two commands; the CoreDNS readiness gate failing on a cluster it
had just watched come up; and the teardown proof printing nothing on a clean
account, indistinguishable from a check that never ran. All five are fixed.

**The local and cloud roots now pin the same Talos and Kubernetes.** They had
drifted to `v1.13.3` / `v1.35.3` against `v1.13.9` / `v1.36.3` before either
was anchored; `infrastructure/opentofu-local/variables.tf` now carries the
cloud root's exact pin. Measured 2026-08-24 on the Docker lane at the shipped
default topology (3 control planes + 3 workers, not a smaller probe): all six
nodes Ready, Cilium on 6/6, `task local-verify` 6/6, versions read from the
cluster itself rather than the tool that deployed it — `kubectl get nodes`
reports `v1.36.3` on all six, and `talosctl version` against the control
plane's own API reports server tag `v1.13.9`. `task local-down` afterward left
no container, volume, network or credential.
[#87](https://github.com/dis-bzh/OpenAether-infra/issues/87) is closed on that
basis; what it does not answer is below.

**Failover ([#57](https://github.com/dis-bzh/OpenAether-infra/issues/57)), measured 2026-10-05**: A = OVH (1 control
plane + 1 worker) with its replica on Scaleway's store, B = Scaleway (1 + 1) with its replica on Outscale's. A's kubeconfig
and talosconfig read back byte-identical from both of A's stores; A destroyed; then, in a shell holding only B's and
Outscale's keys (a negative control confirmed A's primary store was out of reach), the same files from the replica
alone were identical again, `restore-state` put A's PKI in B's state key, `cluster-up` reached `cluster-verify`
13/13 with an empty strict plan, A's saved kubeconfig and talosconfig opened B, and A's stores were unchanged
afterwards. B's own files read back byte-identical from both of its stores too. Untested: any other provider pair, three control planes, Talos discovery with a live A, etcd contents
(a rebuild, not a restore).

**The image lane ([#69](https://github.com/dis-bzh/OpenAether-infra/issues/69)), measured 2026-10-05** on Scaleway and Outscale, real cloud by hand, one control plane and one worker at Talos 1.14.2. The legacy single state was copied to its version's key with nothing rebuilt and a second version built beside it. A worker created with an `image_name` naming the older version booted that image, joined Ready on the older Talos and stayed there after its config was applied; `cluster-verify` read the fleet `MIXED` until `cluster-up` rolled the node. `PRUNE=1` destroyed one version. `RETAIN=1` kept the cluster's version and the one below it, kept a version a second tfvars named and destroyed it once that file was gone, and said `nothing to destroy` the second time, the provider's own listing agreeing. The prompt `cluster-up` shows for the retention was driven with a stub, not a real tofu prompt. Untested: OVH, Proxmox, a minor-skew node, a control plane on an older image.

**Not proven**: no lane has ever run unattended to completion; and a control-plane roll with zero failed probes has
not happened on any cloud (#42; figures per cloud and step, and the longer gap on an Outscale cluster built by 0.1.0: `CHANGELOG.md`, Known limits).

**Talos provider 0.12.0 is pinned** ([#241](https://github.com/dis-bzh/OpenAether-infra/issues/241)); a 1.14 node
is rendered under a capped contract, and `config_contract` in `modules/talos/main.tf` says why. Measured on Scaleway on
2026-10-05, one control plane and one worker at Talos 1.14.2 and Kubernetes 1.37.1, no Flux: a cluster built under 0.11
planned empty under the pin and `cluster-up` changed nothing (`cluster-verify` 12/12); rebuilt from an empty state under
0.12.0, `cluster-up` ended on `cluster-verify` 12/12 and `cluster-idempotency` was green. Inside the 1.13 contract 0.12.0
had already run through on OVH and on Outscale (a fresh deploy and a bump 1.13.9→1.13.11, 13/13, plan empty after), with
our `replace_triggered_by` workaround still in (#83, closed).
Since then, under 0.12.0 and real cloud by hand: `cluster-upgrade` 1.13.9 to 1.14.2 on clusters built from the 0.1.0 tag
(3 control planes + 2 workers) on all three clouds, 2026-10-06, on an earlier commit than the release code: Scaleway and OVH
in one run once the defects their first attempts found were fixed, Outscale in a second run that ended red on the
single-subregion verdict (figures in the CHANGELOG). A fresh 1.14.2 cluster of that shape ran on each on 2026-10-10 and 11
(table above). **Not proven**: a run without
`replace_triggered_by`; `task local-up` at 1.14.2, which needs a host kernel of 6.15 or newer
([#291](https://github.com/dis-bzh/OpenAether-infra/issues/291): it did not start on either of the two kernel 6.12 hosts tried, and
booted once on a hosted runner at kernel 6.17, Cléa's weekly lane, 1 control plane + 1 worker, 2026-10-11), so the
container-mode install image change (v1.13.0 to v1.14.0) is unmeasured at the default 3 + 3; `talos_machine`
([#44](https://github.com/dis-bzh/OpenAether-infra/issues/44)) is not adopted.

**The release code on three clouds, 2026-10-10 and 11** (code at 893a395, the release commit adding documentation only; real cloud once by hand, each from an empty state under a fresh `bucket_suffix`, 3 control planes across 3 zones + 2 workers at the pin, under provider 0.12.0, no climb). On each: `cluster-verify` 14/14 twice, `cluster-idempotency` with the same nodes and no control plane rebooted, an empty strict plan, a stand-alone `etcd-snapshot` written encrypted to both buckets, `backup-state` replicating the client-encrypted state to the other cloud's store, then teardown in two commands. Scaleway and OVH ended `purge-orphans` clean on the first pass, and OVH was deployed and torn down twice in a row in one project with no Octavia load balancer reused or orphaned. On Outscale `purge-orphans` (dry run) exited 1 as expected, its targets the stuck Net of #43 and nothing of the run's own, and `verify-provider-clean` exited 0. OVH's second deploy first ended red on a control plane that froze at its first boot ([#49](https://github.com/dis-bzh/OpenAether-infra/issues/49), again; its row above). Not run: any climb (so no outage figure), anything unattended, OVH's one-zone red, `verify-provider-clean` in its `openstack` mode, which is OVH's (not called by the lab), `task security` (trivy absent on the host).

**Six gates were green on something they had stopped checking**, found on
2026-08-28 by auditing what the pipeline actually constrains rather than what it
runs. Each is reproduced in both directions and fixed — see the CHANGELOG. The
two that would have cost money: `tofu validate` answered `Success!` with a
required provider-contract output deleted (`try()` cannot tell an inactive
provider from a missing attribute), and `talos-image.sh` went straight to "image
already up to date" when the Factory answered without a schematic id, one step
from a billable publish with the pin never verified. `tflint` was linting one
directory in fourteen. `provider-contract.md` — the document `CLAUDE.md` calls
the authority — required a variable no module has ever declared.

**Resume here**: the pin is 1.14.2 / 1.37.1 and every cloud's newest row says so. Still unseen on a real
cloud: a roll with zero failed probes (#42), a Proxmox apply (#48, #201: no hardware),
and the wider cases of #66. Its CA mismatch was reproduced on Scaleway (1 control plane, 2026-10-04) through
`infra-down-plan`'s untracking and recovered two ways (`cluster/README.md`, "Lost the Talos secrets"); the version
flip is refused by `prevent_destroy` and the interrupted-apply path was not broken. Followed again on OVH, the incident's provider (2026-10-05, same size): the symptom, the refusals, the replica as the undo and recovery 2. Unseen: Outscale, three
control planes, a replica on another provider. A cluster with no talosconfig and no replica copy has no measured way
back, only a written decision (a rebuild, `cluster/README.md`); the replica generations behind it (#267) were read on two real stores
(Scaleway's and OVH's S3, 2026-10-06); a restore from one and Outscale's store as a replica were not run. Standing items
only a person can close are in the issues: #43 (Outscale support) and #61. The buckets of the validation runs stand on the
accounts they ran on, and only their owner empties them. Upstream, Feint's fix for #179 is on its `main` and waits for
their next release.
