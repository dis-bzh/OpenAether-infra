# Release checklist — 0.6.2

0.6.2 (2026-12-27): a fix release cut from the 0.6.1 tag, not from `main`; evidence is in `CHANGELOG.md` `[0.6.2]` (local Docker, mocked, one live patch in the 0.6.1 lab). The sections below are those of earlier releases and were not re-run for this one.

0.6.1 (2026-12-25): a security fix release; evidence is one Scaleway lab and a local Talos-in-Docker run, in `CHANGELOG.md` `[0.6.1]`. The sections below are those of earlier releases and were not re-run for this one.

0.6.0 (2026-12-25): evidence is the four labs of `CHANGELOG.md` `[0.6.0]` (lab S and M5 on Scaleway, OVH, Outscale, each once); the sections below are those of earlier releases and were not re-run for this one.

0.5.2 (2026-12-04): scope reduced by the owner to proven items plus code checked without a cluster; evidence and gaps in `CHANGELOG.md` `[0.5.2]`. The sections below are those of earlier releases and were not re-run for this one.

English only: rewritten each release, and two copies would drift.

What to run before tagging 0.4.5 (a hotfix release of 0.4.4: this repository has no code change, the version cut moves the apps pin and adds documentation, and no Talos, Kubernetes, Cilium, Flux or provider pin moved; the tables below are those of 0.3.0 unless a line says 0.4.0, 0.4.1, 0.4.2, 0.4.3, 0.4.4 or 0.4.5; its evidence is in `CHANGELOG.md` `[0.4.5]`, and `[0.4.1]` for the code of the resilience hardening) and telling anyone about it. Ordered by what
fails cheapest. **Stop at the first red** — every later step assumes the earlier
ones held.

Nothing below is ticked: a checklist records what to run, not what was run. Write
the result next to each line as you go — a date, a number, the command's own
words. A line with no result is a line nobody ran, and that is the answer this
checklist exists to make visible. What a line says `docs/status.md` records is an
older measurement, not a result for this release; re-read that file at the release
commit, it moves. Name the rung every claim reached: mocked, emulated, local
Docker, or real cloud — once by hand, or repeated. Nothing has run unattended to
completion.

**0.3.0 is a hardening and upgrade release, and the sections below were written for 0.2.0.** What was run for it before the tag, and what was not:

| Section | 0.3.0 |
|---|---|
| §1 clean machine | To run at the release commit (the stranger clone of §9). |
| §2 local Docker | **Not run**: the kernel of the maintainer's host is older than 6.15 (`check-host-overlay-fd.sh`). |
| §3 emulated cloud | CI lane only; not run by hand for 0.3.0. |
| §4–§6 clouds | Labs 11 to 15c (2026-10-16 to 2026-10-18): Scaleway, OVH, Outscale, each once; see the `[0.3.0]` section of `CHANGELOG.md` for what ran and what did not. Run again with the **tags** pinned before tagging. |
| §7 upgrade, growth, removal | Scaleway lifecycle from 0.2.1 + apps 0.2.0 (lab 15c); the etcd restore and real node replacement through the roll were **not run**. |
| §8 mechanics, §9 stranger | To run at the cut. |
| Before the tag | 0.5.1: `git_ref` of the tfvars examples and of `variables.tf` points at `refs/tags/0.5.1` of OpenAether-apps (0.4.4 pinned `refs/tags/0.4.4`), which must exist first (released first), and the examples, `variables.tf` (default and the comment above it) and `tests/flux-git-verify.tftest.hcl` agree: `git grep -n 'refs/tags/0\.4\.5' -- infrastructure` lists the twelve examples, the default, its comment and the one tftest line (unscoped, it also lists `CHANGELOG.md`, the two READMEs, this row and `docs/upgrade*.md`), and `git grep -n 'refs/tags/0\.4\.4'` lists nothing outside `CHANGELOG.md`, the "From 0.4.4 to 0.4.5" sections of `docs/upgrade.md` (and its French twin) and this row. The cloud proof ran this repository's code at the 0.4.4 tag (`ba685ea`) in every stage, with the apps candidates `b70c90a` and `0064d2e` and Flux following the apps BRANCH refs, never the tag, and the release head differs from that tag by the version cut, the docs and the CHANGELOG only: `git diff --stat 0.4.4 <infra release head>` here must show the twelve examples, `variables.tf`, the tftest, the two READMEs, `docs/status.md`, `docs/upgrade.md` and its twin, `docs/admin-access.md` and its twin, this checklist and `CHANGELOG.md` (no script, no resource, no manifest), and `git diff --stat 0064d2e <apps release head>` in OpenAether-apps must show its version cut, its docs, its CHANGELOG and the comment lines above the H7 values in its four child cluster files (`apps/clusters/edge-1.yaml`, `edge-2.yaml`, `edge-3.yaml`, `example-scaleway.yaml.example`) and nothing else; a path outside those lists is read before the tag, not waved through. A tag-pinned install or move is NOT proven by the proof runs; say so in the notes. The proof and its results are written in `CHANGELOG.md` `[0.4.5]`, in one place. Fresh receipts for the release head (`task receipts`, about 25 minutes; only for what CI does not run: the mocked rung is the CI test jobs, required checks of their own and green on the head, no receipt) and the apps CI come before the merge. The `SBOM` procedure of §8 ran on a tag for the first time at 0.4.2; 0.4.5 is its fourth run. The branch history is unsigned (squash merge, signed by GitHub; #332, #333). |

---|---|
| §1 clean machine | Run at the release commit (the stranger clone of §9). |
| §2 local Docker | **Not run**: the kernel of the maintainer's host is older than 6.15 (`check-host-overlay-fd.sh`). |
| §3 emulated cloud | **Not run** for 0.2.1: nothing in it changes the emulated lane. |
| §4–§6 clouds | Run once by hand on Scaleway and OVH (full apps DAG) and Outscale (reduced apps profile) with the apps 0.2.0 candidate branches (CHANGELOG, Validated); run again with the **tag** pin before tagging. |
| §7 upgrade, growth, removal | **Not run**: 0.2.1 does not change the upgrade path, except `cluster-upgrade`'s pre-upgrade snapshot (#270), which has never run on a cloud. |
| §8 mechanics, §9 stranger | Run at the cut. |

---

## 1. Clean-machine bootstrap (the first five minutes)

Not your working tree: it has files a clone does not, which is how the CNI defect
survived, and your workstation is no clean machine either. Clone the **release
commit** into a bare container, as a newcomer would — this is also §9. A clone and
not an unpacked `git archive`: `task lint` lists files with `git ls-files`, so a
tree with no `.git` cannot run `task preflight`.

```bash
docker run --rm ubuntu:24.04 bash -c '
  apt-get update -qq && apt-get install -y -qq curl ca-certificates git >/dev/null
  git clone -q https://github.com/dis-bzh/OpenAether-infra.git /oa && cd /oa &&
  git checkout -q <release commit> && ./scripts/setup.sh'
```

- [ ] `setup.sh` completes and installs **helm**. Record the versions it prints:
      they are its own pins, so they are not copied here.
- [ ] **`nc`** is absent from the image: `setup.sh` says so and installs netcat.
      It only warns where `apt-get` is absent.
- [ ] every command the README quick start names exists (`task --list-all` plus
      aliases) and its example values are accepted. Check it can fail: an
      invented name must come back absent.
- [ ] `task preflight` green. Record the totals it prints and never type them
      here: a hand-typed count drifted repeatedly (#111). It also warns on a
      `docs/status.md` row older than 45 days and fails if that table cannot be
      read. It does not cover `render-check` offline (it says INCOMPLETE), `task
      security` (trivy, checkov), `task apps-validate` (needs
      `../OpenAether-apps`) or `task check-flux-digests` (network, outside lint
      and CI): a skip is not a pass.
- [ ] no bucket is orphaned by a rename in this release. The old
      `…-talos-staging` buckets were emptied and deleted on 2026-10-06 (#73,
      closed): name in the notes, by kind and never by suffix, the buckets that
      stand now, those of the failover drill (§7), of the image lane and of each
      validation run, which stay on the accounts they ran on. No script
      enumerates buckets (`verify-provider-clean.py`'s `UNCHECKED` list says what
      each check does not), so check each cloud's by hand.

## 2. Local Docker — the credential-free rung

On a Docker host, from the same clone, no `.env.sh`: `task local-up`,
`local-status`, `local-test`, `local-down`. A host that fails the guards cannot
boot Talos in Docker and is refused in about a second (PR #138; a kernel under
6.15 since #291): record a skip, not a pass. One that passes them can still fail
later: record what happened, not a pass.

- [ ] `local-up` renders `cilium-local.yaml` itself when the manifest is absent,
      and a second `local-up` does not re-render it (same mtime, size, inode).
- [ ] **Cilium is actually running** on every node, and `local-status` prints the
      etcd members.
- [ ] `local-test` is green **and** its checks are fatal: delete the `cilium`
      daemonset in `kube-system` and it must go RED (exit 201, `no working CNI`).
- [ ] `local-down` leaves no container, volume or network behind: snapshot before
      and after, and test the diff on two deliberately different snapshots first —
      a diff of a file that does not exist reports zero.
- [ ] at the shipped pin: `docs/status.md` records the Docker lane only at Talos
      1.13.9 / Kubernetes 1.36.3 (2026-08-24), the commit that moved the pin says it
      did not run the lane at the new pair on the host that made it, and `task
      local-up` at 1.14.2 needs a host kernel of 6.15 or newer (#291; it was refused on
      the two kernel 6.12 hosts tried): record what your host does, and its kernel.

## 3. Emulated cloud — no account, real provider binaries

The lane is pinned to Feint 0.16.0, running against the same Scaleway provider
version the clusters run (uncapped since Feint 0.14.0 serves the NIC detach, #179).

```bash
task feint-up                          # idempotent: feint-test below reuses it
task feint-plan PROVIDER=scaleway      # loopback endpoint: accepted, exit 0
task feint-record PROVIDER=scaleway    # and outscale
task feint-plan PROVIDER=scaleway FEINT_ENDPOINT=https://api.scaleway.com   # must REFUSE
task feint-test                        # both providers, plan + CRUD, then stops the emulator
```

`feint-test` stops the emulator it ends with: `feint-plan` and `feint-record` run
before it, never after (they then exit 1, `no emulator`). The refusal runs before
the emulator check and works either way.

- [ ] both providers green on plan and on apply/destroy, each with an empty re-plan
      and a destroy confirmed against the API. Record the counts it prints.
- [ ] the `feint-record` ranking shows no operation that was not there at the last
      run: a NEW entry is the alarm, an empty ranking is not.
- [ ] the guard refuses a non-loopback endpoint **both ways**, as a Task variable
      and as an environment variable (a Task variable is not an environment
      variable, and this test once passed without testing anything): exit 201,
      `endpoint https://api.scaleway.com is not local; this lane drives an
      emulator, never a real cloud`. **And the normal case**: the loopback
      endpoint is accepted, exit 0.

## 4. Cloud — Scaleway first, it is the reference

Use a **throwaway project**, not one holding anything real. Copy
`envs/management-scaleway.tfvars.example` to `.tfvars`, edit it, `source .env.sh`,
then `task cluster-up ROLE=management PROVIDER=scaleway KEY=~/.ssh/your-key`.
`preflight-quotas` has no Scaleway backend (`ovh` or `outscale` only), and
`cluster-up` refuses before spending if the env file, the SSH key, an S3
credential pair or the passphrase is missing, and ends by asking tofu's own yes
for each old image the retention destroys (§7, image lane).

- [ ] **deploy from an empty project** under a fresh `bucket_suffix` (`task
      bucket-suffix`; recorded on Scaleway, #68, and on OVH, the failover drill
      of §7). Record duration and resource count. A fresh suffix is an empty
      Talos image state: the image is built again, and an image of the same name
      left in the project by another suffix is duplicated (not tested) or
      replaced; delete the old images first (`upgrade.md`, #451).
- [ ] **`task cluster-verify`** green. A warning is a finding: it now reads each
      control plane's failure domain and each worker's data volume (the volume read
      needs `task tunnels-up`; without a tunnel it warns instead of passing).
      It also reads STATE and EPHEMERAL back as LUKS2 and the apiserver's etcd-encryption flag.
- [ ] **the network, asked of the network**: `task cluster-exposure` (and once with `FROM=denied`
      from an address outside `admin_ip`), `task cluster-netcheck`, `task cluster-security`, `task rbac-review`.
- [ ] **idempotency is three assertions, not one**: an empty plan, the *same*
      nodes (name and `creationTimestamp`), and a kubeconfig that still reaches
      the apiserver. Two of the three can pass while the cluster was rebuilt.
- [ ] **the replica really is elsewhere**: an encrypted tfstate in a `-backup`
      store at another cloud, opened with THAT cloud's keys (S3 credentials are
      namespaced by the cloud that holds the bucket).
- [ ] `task etcd-snapshot PROVIDER=scaleway` writes to both buckets. It ran inside
      the three real control-plane removals of 2026-10-04 (§7, each rc 0);
      a stand-alone run is recorded on all three clouds (2026-10-10 and
      2026-10-11, to both buckets), and its retention once deleted almost
      everything (PR #167, found by a mocked harness).
- [ ] **teardown**, two commands and then the provider's own answer:
      ```bash
      task cluster-down PROVIDER=scaleway
      task cluster-down PROVIDER=scaleway PLAN=destroy-management-scaleway.tfplan APPROVE=auto
      python3 scripts/ops/purge-orphans/scaleway.py
      ```
      Record the counts, volumes included: an empty server list is not an empty
      account (teardown skill). The plan step replicates the state before it
      untracks the Talos secrets and prints the undo (#66): read it before you
      decline a destroy.
- [ ] **a bucket renamed this release is emptied by hand on every cloud.** `purge-orphans` matches the project's
      resources, not buckets, and `fleet-down` only lists them: the old `…-talos-staging` bucket sat on two clouds for
      six weeks after its rename (#73). List the old name with each cloud's own S3 keys, then `aws s3 rb … --force`.
- [ ] if the budget allows, none with a recorded result: the **`workload` role on
      any cloud** (`SCW-work-ha`, `SCW-storage`, `OVH-work-ha`, `OVH-storage`,
      `OSC-work-ha`: all untested; worker volumes were read back on the management
      role only) and **bastion hardening**,
      `scripts/ops/bastion-harden-check.sh <bastion_ip> <bastion_user> <ssh_key>`
      (never against the reference cluster; `BASTION_BASELINE=1` adds the checks of the opt-in
      `bastion_baseline`, `BASTION_AUDIT=0` with `audit_logging = false`, and `task bastion-baseline-check` is the offline proof to run first).

## 5. Cloud — OVH

`task preflight-quotas PROVIDER=ovh`, then `task cluster-up ROLE=management
PROVIDER=ovh`.

- [ ] the same pillars as §4 on the example's three `availability_zones`
      (`eu-west-par-a/b/c`; the first attempt on the old `nova` default died,
      #72), `cluster-verify` green. One zone must end red (§7): read from the
      config, never seen on a real OVH account.
- [ ] teardown **twice**: an Octavia LB orphaned by one teardown was silently
      reused by the next deploy, and only a second teardown proves the check that
      covers it. **No tracked file records a second teardown.**
- [ ] `python3 scripts/ops/purge-orphans/ovh.py` clean on the first pass.
- [ ] `OVH-vip`, if budget allows: `k8s_lb_mode=vip` has never been applied on OVH.

## 6. Cloud — Outscale

`task preflight-quotas PROVIDER=outscale`, then `task cluster-up ROLE=management
PROVIDER=outscale`, into a **fresh Net** (`docs/status.md` says why). The control
planes land in the subregions of `availability_zones` (#58); a cluster built
before that keeps its one-subregion layout and still ends red (the red was seen
on the old module; the kept layout is the mocked plan's reading).

- [ ] the same pillars as §4, `cluster-verify` green with three subregions.
- [ ] teardown as in §4, then the two reads below instead of "clean". After
      `fleet-down` the account lists a load balancer and a Net as `deleting` for
      about three minutes (PR #269): read again before calling anything dirty.

**Outscale exemption: `purge-orphans` cannot end clean here, and its line is never
ticked as clean.** While the pre-fix Net of #43 exists, the purge lists its
resources and every deletion is refused (`A load balancer is present on Net`, then
`The Subnet is in use. It has NICs`, then `The Net is in use. It has Subnet(s)`);
with `--apply` it ends `N of M deletion(s) failed — the account is NOT clean`,
exit 3. Read instead, and write down:

- [ ] `python3 scripts/ops/purge-orphans/outscale.py` (dry run) exits **1**, as
      expected; exit 2 is the failure to watch. Every target belongs to the stuck
      Net, matched by id against the ids you noted for it in private (never in this
      repository), and none is a load balancer, NAT service or public IP of the run
      you are proving. Its images and snapshots block lists the Talos image(s) the
      lane built, kept on purpose (`never auto-purged`): match their ids against
      what you built, in private.
- [ ] `python3 scripts/ops/verify-provider-clean.py <cluster> outscale` exits 0: no
      VM left, no unassociated public IP. It asks the native API; the
      EC2-compatible endpoint returned zero VMs while seven ran. Neither read may
      exit 2: a refused call is not an all-clear.

Anything outside the stuck Net and those kept images is yours.

**One rule stays here.** This object store accepts a second conditional write, so
`use_lockfile` is on for Scaleway and OVH and deliberately **off** here, where it
would claim a state lock and hold nothing: one operator at a time. Re-measured
2026-10-03: no `.tflock` object appears while an apply waits; on OVH the second
run was refused, HTTP 412.

## 7. Upgrades, growth and removal — a cluster that has to stay up

§§1-6 prove a cluster can be built. They prove nothing about keeping, growing,
shrinking or rebuilding one elsewhere, which is what 0.2.0 adds. The upgrade
procedure is [`upgrade.md`](upgrade.md); what a *release* adds to it:

- [ ] the one-second probe up throughout, and the claim made as a number: the
      LONGEST consecutive run of failed `/readyz` samples, not the total, per step
      (Talos, Kubernetes) because they differ. "No interruption" is not
      measurable, and the leader-last roll is not shown to explain any figure
      (`upgrade.md`).
- [ ] on **three clouds**, every node upgraded **in place** under its own name,
      the running SCHEMATIC compared, not just the version tag; then
      `infra-plan ... STRICT=1` exits 0 and `cluster-up` prints `No changes.`
      `cluster-upgrade.sh` does not retry a failing apply, on purpose.
- [ ] the way back, on one cloud: a worker `talosctl rollback` with the probe
      running (failed requests recorded, `cluster-verify` green again); the control
      plane route is a snapshot restore, never a second `rollback` (`upgrade.md`, #270).

### Proof rows new since 0.1.0

What to run, what `docs/status.md` records (rung and date), and what it does
**not**: a gap to run, or to name under Known limits.

- [ ] **The 1.14 climb** — `task cluster-upgrade`, then `cluster-verify`,
      `infra-plan STRICT=1`.
      *Recorded:* a row per cloud (Scaleway two), 2026-10-02 and 2026-10-03, real
      cloud by hand; verify green, plan empty after. All under Talos provider 0.11:
      0.12.0, the shipped pin, was built and verified from empty on Scaleway at 1+1
      (2026-10-05) and ran the 1.13 contract on OVH and Outscale.
      **Not recorded:** a second climb run start to finish without a stop
      (Scaleway's 2026-10-02 Kubernetes step ended in PR #223's defect, its
      2026-10-03 roll stopped once on PR #229's); zero failed probes (#42, open);
      Proxmox; the climb under provider 0.12.0 (#241), or a 1.14 cluster under it
      with three control planes or on OVH or Outscale; a cluster built by the 0.1.0
      tag (every row is a fresh deploy); a plain `cluster-up` carrying a minor
      climb (it rolled one worker, v1.14.1 to v1.14.2, on Scaleway and Outscale
      2026-10-05).
- [ ] **Node growth** — raise a count, `task cluster-up` (`grow-nodes.sh`, #59).
      *Recorded:* Scaleway, a worker added by one `cluster-up` three times
      running, 3 to 6, 2026-10-03, real cloud by hand. Only in the matrix and
      `first-cluster.md`: control planes 1 to 3 on all three clouds.
      After the three worker growths the next full plan was not empty (`0 to add,
      N to change`; commit 23b6c19 did not look further); only the 2026-10-04
      grow-back ended with `cluster-idempotency` passing. **Not recorded:** worker
      growth on OVH and Outscale. `first-cluster.md` says Scaleway "3 to 5
      workers", `status.md` says 3 to 6: reconcile.
- [ ] **Node removal** (#249) — lower the count in the tfvars, `task
      cluster-shrink-plan PROVIDER=… [-- --allow-below-ha]`, read the file, `task
      cluster-shrink PROVIDER=… PLAN=<file> [-- --allow-below-ha]` (below three
      control planes both commands take the flag; `cluster-verify` runs at its
      end), then the provider's own listing.
      *Recorded:* a worker, then a control plane (3 to 2), on Scaleway, OVH and
      Outscale, 2026-10-04, real cloud once by hand: verify green, the API listing
      exactly the machines left, failed `/readyz` for 40 to 76 s while the load
      balancer still served the departed control plane (figures: `upgrade.md`,
      Removing nodes). On Scaleway only, Longhorn's eviction (1.13.0) and CNPG
      (1.30.1: a replica moved, a primary failed over), 2026-10-04 (`status.md`,
      `upgrade.md`). In the matrix and changelog only: a lowered count refused on
      two real Scaleway plans, applied nowhere.
      **Not recorded:** Longhorn and CNPG on OVH and Outscale; a removal that stops
      half-way; Proxmox; a real refusal for a node not Ready, a short etcd, too
      little CPU or a plan that moved (mocked only).
- [ ] **Failure-domain verdict** — `cluster-verify` fails when all control planes
      share one zone (#38); a 2+1 split warns.
      *Recorded:* read on real accounts 2026-10-03: red on Outscale in one
      subregion; green with three control planes in three subregions there and in
      three OVH zones, matching the provider's own listing (commit 7190d59).
      `status.md` also says Scaleway over 2 zones is 2+1, green with a warning, but
      that commit says Scaleway was not deployed for the check: read the warning as
      mocked.
      Scaleway over three zones read green on 2026-10-10 (three failure domains,
      real cloud by hand). **Not recorded:** the `SCW-mgmt-ha` matrix row, still
      ⬜; OVH red on one zone (read from the
      config); Proxmox (mocked only). Outscale clusters built before #58 end red:
      an upgrade note.
- [ ] **A real roll with Flux and CNPG** — a roll on a cluster running both, ending
      on the roll's restore check (`<name>-primary` budget, Kustomizations resumed).
      *Recorded:* OVH only, 2026-10-03, real cloud once. `status.md` says only "with
      Flux and a CNPG cluster in place" (#64), on the same row as 13/13. Commit
      cedc343's message says how: a hand-installed lab (vendored Flux controllers,
      CNPG 1.23.1, local-path storage), a three-instance CNPG cluster, and
      `cluster-upgrade` ended 201 at its closing verify (it found `flux-system`);
      verify read 13/13 only after the lab was removed. Never proof of
      `deploy_flux`.
      **Not recorded:** that account in `status.md` (write it there); the failure
      branches, a real Ctrl+C and the task effects after a non-zero exit (mocked
      only); another cloud. CNPG 1.23.1 creates `<name>-primary` for a ONE-instance
      cluster on local Docker (scratch script, no receipt); no real cloud has seen
      one.
- [ ] **An interrupted bootstrap** — kill `cluster-up` in phase 2, run it again
      (`adopt-bootstrap`, #67).
      *Recorded:* Scaleway only, real cloud by hand. 2026-10-03: killed before the
      bootstrap call, a plain re-run resumed; `SIGKILL` right after it,
      `adopt-bootstrap` found three etcd members, and the stale lock needed
      `tofu force-unlock`. 2026-10-02: a state lost to PR #223's defect, adopted.
      **Not recorded:** OVH, Outscale.
- [ ] **State lock** — a second plan against the same state.
      *Recorded in `status.md`:* Scaleway refused it (2026-10-02). **Not there:**
      OVH's refusal (HTTP 412, undated anywhere) and Outscale's absent lock (§6,
      the changelog): move them.
- [ ] **`task restore-artifacts`** — kubeconfig and talosconfig out of a real
      bucket, and out of the replica with `FROM=replica`.
      *Recorded:* byte-identical from the primary and from a replica on another
      cloud's store, an OVH and a Scaleway cluster, 2026-10-05 (`status.md`; the
      failover row below), and from both stores of an Outscale cluster on its own endpoint (2026-10-03, issue #57).
      **Not recorded:** an Outscale cluster's artifacts from a replica on another cloud's store.
      #271 fixed defects of the replica path; the drill itself found
      `image-build` ignoring `ROLE=` (#57, Fixed).
- [ ] **Reader talosconfig** — `task talosconfig-new`, then `TALOSCONFIG=<it> task
      cluster-verify`.
      *Recorded:* OVH only, 2026-10-03, real cloud: verify green with it; `get
      machineconfig` refused (`admin-access.md`). That a reader cannot mint an
      admin config: local Docker, `task local-rbac`. **Not recorded:** Scaleway,
      Outscale; an expired config. The Taskfile's comment on `talosconfig-new` still
      says its cloud path never ran: amend it (§8).
- [ ] **Service probe** — `cluster-upgrade`'s workload behind a Service: failures,
      longest outage, BLIND samples apart; reported, never gated.
      *Recorded in `status.md`:* Scaleway 0 failed; Outscale 40 failed and 20 blind
      of 1490, longest 3 s (2026-10-03, real cloud once). **Not there:** OVH: the
      `upgrade-k8s` step (6 s) is in `upgrade.md`, the Flux/CNPG Talos step (3
      failed, 3 blind of 621, longest 1 s) in commit cedc343's message only; any
      threshold. Quote numbers, never "zero downtime".
- [ ] **A changed `admin_ip`** — `OA_SKIP_TUNNEL_GUARD=1
      TF_VAR_skip_health_check=true task infra-apply` (`admin-access.md`).
      *Recorded:* Scaleway only, 2026-10-04, real cloud once (changelog and
      `admin-access.md`, not `status.md`): the plain apply stops at the tunnel
      check, the bypass lands, SSH to the bastion works, verify green.
      **Not recorded:** OVH, Outscale.
- [ ] **Failover** (#57), per release — the drill in
      `infrastructure/opentofu/cluster/README.md`, "Cross-provider failover": A on
      one cloud with its replica on a second cloud's store, B on another; destroy A
      in the two commands, then, in a shell holding only B's and the replica
      store's keys, `task restore-artifacts PROVIDER=<a> FROM=replica OUT=<dir>`,
      `task restore-state PROVIDER=<b> ROLE=failover FROM=<A's env name>` (the file
      under `envs/` without `.tfvars`, e.g. `management-<a>`), `task cluster-up
      PROVIDER=<b> ROLE=failover`. Pass when `cluster-verify` is green, the strict
      plan is empty, A's saved kubeconfig and talosconfig open B, and A's objects
      are unchanged afterwards.
      *Recorded:* one pair, OVH to Scaleway (B's replica on Outscale's store), 1+1,
      `prod`, 2026-10-05, real cloud once by hand: 13/13, `No changes`.
      **Not recorded:** any other pair; three control planes; Talos discovery with
      a live A; etcd contents (a rebuild, not a restore). The drill leaves its
      buckets on three accounts: name them in the notes (§1).
- [ ] **Image lane and retention** (#69) — after a verified climb, on each cloud:
      `task image-build PROVIDER=<p> LIST=1`, then `RETAIN=1`
      (`infrastructure/opentofu/talos-image/README.md`). Pass when the lane holds
      the cluster's version N and the one below it (plus what a tfvars names), the
      provider's own listing agrees (images and snapshots), a second `RETAIN=1`
      says `nothing to destroy`, and a worker created on the previous image joins
      and reads `MIXED` until `cluster-up` rolls it. Retention never prunes under
      `APPROVE=auto` and `cluster-upgrade` never runs it: a release run with
      `APPROVE=auto` keeps every image, and the notes say so.
      *Recorded:* Scaleway and Outscale, 2026-10-05, real cloud by hand: the legacy
      state migrated, two versions at once, the older-image worker, `PRUNE=1`,
      `RETAIN=1` (the hook was driven with a stub, not a real tofu prompt).
      **Not recorded:** what Known limits of the changelog lists for the lane.

- [ ] **Node resolver** — `node_nameservers`: unset plans empty, the list applies
      without a reboot, nodes and pods resolve over DoT. Before any reboot with a
      list, `nc -zvw5 <ip> 853` from a pod: `cluster-verify` does not read the
      resolver and an unreachable list is found at the next reboot.
      *Recorded:* DoT on OVH only, 1+1, Talos 1.14.2, 2026-10-05, real cloud once
      (matrix, `OP-node-dns`). **Not recorded:** what the changelog's Added bullet
      lists (DoH and Do53 have no node run).
- [ ] **Lost Talos secrets** (#66) — `task infra-down-plan`, decline the destroy,
      then `task cluster-up`: refused before any plan; the replica put back, or
      recovery 2 of `cluster/README.md`, "Lost the Talos secrets".
      *Recorded:* Scaleway (2026-10-04 and 05) and OVH (2026-10-05), 1+1, real
      cloud by hand: the symptom, the refusals, both recoveries on Scaleway,
      recovery 2 on OVH. **Not recorded:** anything real at the merged head (the
      reworked untrack printing and the `backup-state.sh` and `cluster-roll`
      guards are mocked only); the rest is in the changelog's Known limits. A
      cluster with no talosconfig and no replica copy is not recoverable here.

Not a row, because there is no script to run: **rolling an upgrade back** (#270).
The lane keeps the previous image, which only lets a NEW node boot the previous
Talos; `converge-versions.sh` refuses a pin below what the fleet runs and no
script wraps `talosctl rollback`. A runbook exists, "Going back" in `upgrade.md`
(a worker: `talosctl rollback`; control planes across 1.13 to 1.14: a restore of
the pre-upgrade snapshot), drilled by hand on Scaleway on 2026-10-12 and, for one
worker at patch level only, on 2026-11-24; the copy-back of the state is not measured. The supported route, the Kubernetes rule
and a per-release drill are the owner's decisions (#270, open).

## 8. Release mechanics

Only once everything above is green. There is **no release workflow**
(`.github/workflows` holds `ci`, `clea`, `repo-settings`, `release-tag` (it only checks the tag), `security`, and the manual,
dormant `real-cloud-regression`, which is not one): the tag and
the GitHub release are made by hand. Name the release commit by sha, not `HEAD`.

- [ ] the release commit is on `main` with green checks, `repo-settings` included,
      and `docs/deployment-test-matrix.md` carries what you ran, failures
      included: a row for each §7 row, or a line saying why not.
- [ ] the issues: close what its own observation made done, open what this shook
      out, including what you chose not to fix (`CLAUDE.md`: an audit is not a
      PR). Never write a closing keyword before an issue number in a commit, PR
      or the notes: GitHub reads prose, and an open issue was closed that way.
- [ ] `CHANGELOG.md`: `[0.4.5]` carries its date and anything merged since
      the text was written is folded into it (`[Unreleased]` stays empty), in the
      voice of 0.1.0: what it claims **and** what it does not, each with its rung,
      no hand-typed counts. Upgrade notes: unset pins inherit the new default and
      `cluster-up` is built to converge the fleet onto it (a minor climb through it
      has only run mocked; the measured climbs used `cluster-upgrade`);
      `tofu init -backend=false -upgrade` after pulling the provider pin; three
      control planes in one failure domain now end red (OVH on `nova`, Outscale
      built before #58); OVH's default zones moved off `nova`.
- [ ] lines the runs above contradict, amended before the tag: the Taskfile's
      comment on `talosconfig-new` ("never been run"; OVH ran it 2026-10-03);
      `docs/status.md`'s OVH 1.14 row (13/13 was read after the lab was removed)
      and its Scaleway 2+1 sentence; `docs/first-cluster.md` ("3 to 5 workers"
      against 3 to 6, and its "What is not proven": OVH and Outscale read red,
      11/11, and the artifacts "never fetched back out of a real bucket" against
      the failover drill, which read both stores; its `bucket_suffix` line, "Scaleway
      only", against the drill's OVH cluster); `talos-image/README.md` ("Not
      measured (#69)": a node on the older image, which PR #269's message measured on
      Scaleway and Outscale); the French twins. `docs/status.md` and the matrix
      have no row for the image lane, #66's recoveries or the provider pin: add
      them or say why not (the first bullet of this section).
- [ ] the self-version anchors agree (no VERSION file or bump config exists):
      ```bash
      git grep -n '0\.1\.0' -- . ':!CHANGELOG.md'     # read every hit, FR twins too
      ```
      History stays; a sentence saying what the *current* release is or is not
      changes: the README (version section; the roadmap's 0.2.0 row exists and still
      points at `[Unreleased]`, in `README.fr.md` too), the
      lede of `docs/status.md`, `first-cluster.md`, `capacity.md`,
      `admin-access.md`, `capi-bootstrap.md`, the matrix header, the `deploy_flux`
      text in `cluster/variables.tf`, code comments, `CONTRIBUTING.md`, the
      `release` and `cluster-upgrade` skills (`check-skill-parity.sh` skips with
      exit 0 when `../OpenAether-apps` is missing: a skip is not a pass).
- [ ] the tag cannot move: a repository admin runs
      `GITHUB_TOKEN="$(gh auth token)" ./scripts/dev/check-required-checks.sh dis-bzh OpenAether-infra`
      and it says `no bypass actors`. CI's token cannot read that list, so
      `repo-settings.yml` only warns about it. The `tags` ruleset blocks moving
      or deleting any tag, so **0.1.0's re-cut is not available**: §9 runs first,
      and the release skill's "Withdrawing a tag" needs an admin to relax it.
- [ ] the tag is **annotated and signed** by a key of the signer table (`docs/signed-commits.md`, #386), made on the
      release sha and pushed before the release exists:
      ```bash
      git tag -s -u 1D5895FDC14F5BAD6D1B170B5CA26229559044A2 -m "OpenAether-infra <tag>" <tag> <release sha>
      apps_sha="$(git -C ../OpenAether-apps rev-parse "<apps tag>^{commit}")"    # the apps tag that git_ref pins
      ./scripts/dev/check-release-tag.sh <tag> --notes notes.md --apps-sha "$apps_sha"   # annotated, signer in the table, notes name both shas
      git push origin <tag>
      # the SBOM workflow starts on the tag, creates the DRAFT release and attaches the inventory to it.
      # Take ITS run by the tag commit (the newest SBOM run can be the previous release's); empty just after the push: ask again.
      gh run list --workflow SBOM --event push --commit <release sha> --json databaseId,headSha,headBranch,event,conclusion
      # read the row before taking it: event is push, headSha is the release sha, headBranch is the tag
      run=<its databaseId>
      gh run watch "$run" --exit-status                                                  # rc 0 only when every job ended green
      gh release view <tag> --json isDraft,assets --jq '[.isDraft, (.assets[].name)]'   # true and openaether-infra-<tag>.cdx.json
      gh release edit <tag> --notes-file notes.md --draft=false                          # the publish: nothing can be added after
      ```
      Read the run's conclusion, do not assume it. A red `Scan …` job makes the whole run red and `--exit-status` ends rc 1:
      then read the attach job alone, which must print `success`:
      `gh run view "$run" --json jobs --jq '.jobs[] | select(.name | startswith("Attach")) | .conclusion'`.
      Never `gh release create <tag>` without `--draft`: an immutable release takes no asset once published (infra #395).
      If `--commit` matches nothing a few minutes after the push (that the `head_sha` of a tag-push run of an annotated
      tag is the release commit has not been observed), list by event and tag instead and read the same columns:
      `gh run list --workflow SBOM --event push --branch <tag> --json databaseId,headSha,headBranch,event,conclusion`.
      The `--commit` flag was tried read-only on gh 2.46.0; no other version was tried.
      If the run never started, or its `Attach` job is red, make the draft by hand and point the workflow at it:
      `gh release create <tag> --draft --verify-tag --title <tag> --notes-file notes.md`, then `gh workflow run sbom.yml -f tag=<tag>`.
      That run has the event `workflow_dispatch`, so the lookups above never find it: take the newest
      `gh run list --workflow SBOM --event workflow_dispatch --limit 3 --json databaseId,headSha,headBranch,event,conclusion,createdAt`
      row created after the dispatch. Its scan jobs run too, so read its `Attach` job alone
      as above; check the asset, then publish.
      The notes carry the release commit sha in full: the squash-merge commit on `main` that the tag points at, not the
      head of the pull-request branch (`check-release-tag.sh --notes` refuses notes that do not name
      `git rev-parse <tag>^{commit}`), and the full commit sha of the OpenAether-apps tag that `git_ref` pins
      (`--apps-sha` refuses notes without it; infra #385: a tag can be force-replaced upstream, a sha cannot). The
      `CHANGELOG.md` section names that apps sha too: apps is tagged first, so it is known before the cut, while the
      infra release sha cannot be written inside its own commit and lives in the notes only. A client verifies with `git verify-tag <tag>` (public key
      `docs/signers/release-vps.asc`, fingerprint compared with the table) and `git rev-parse <tag>^{commit}` against the
      notes. Immutable releases are on (owner, 2026-10); `.github/workflows/release-tag.yml` repeats the check when a tag
      arrives. It is a verdict after the fact: run it before pushing.
- [ ] §9's stranger clone ran on the release commit; then tag it. `git describe
      --tags` is clean and `git rev-parse 0.2.0^{commit}` is the sha §9 tested.
- [ ] a GitHub Release by hand, whose notes name the limits and end with an **Open
      items** list built from the open issue titles that day (`gh issue list
      --state open`): several known limits appear in no tracked file. Link the
      issues, not a backlog file. Not a pre-release (the owner's decision, 2026-10-12).
- [ ] the release carries `openaether-infra-<tag>.cdx.json` (the `SBOM` workflow attaches it to the draft when the tag is
      pushed, and its `release-has-asset` job goes red when a published release lacks it; `gh release view <tag> --json assets`)
      and the SBOM run's image scans on the tag are green
      or each red one is in `.vex/openaether-infra.openvex.json`. `docs/supply-chain.md`
      says what the inventory covers and what it does not.
      For 0.4.5 the line above is NOT met, and that is known before the tag: the Flux pin is that of 0.4.3 and 0.4.4 (2.10.0),
      and `flux-image-digests.lock` names kustomize-controller v1.10.1 for the scan (`python3 scripts/dev/gen-sbom.py --images`
      lists it) while `.vex/openaether-infra.openvex.json` holds no statement, so that scan has nothing to hide behind. The
      `SBOM` run of the 0.4.4 tag concluded `success` (run 42588131306, 2026-11-09), but the scheduled run of 2026-11-10 (run
      42824218453, `main`, the 0.4.4 code) concluded `failure` on that very image: CVE-2026-123158 (OpenSSH, CRITICAL with a
      fix in the Alpine package, 10.3_p1-r2), and no fixed Flux image exists upstream on 2026-11-12. This release moves no image,
      so the run of the 0.4.5 tag is expected RED on `kustomize-controller:v1.10.1` and green on the nine other images; read it
      (`gh run view`), do not assume it. A red scan is a finding for the lead, not a waiver: tagging with it needs its own
      recorded owner decision (hold for a fixed image, or accept the red with an issue open for it: #455, which carries the exposure read: no `sshd`
      in the image), and `CHANGELOG.md` `[0.4.5]` "Known open" says so first.
- [ ] no retest marker is left, in either repository or in the notes. `git grep -n 'RETEST-PENDIN[G]'` prints nothing
      here (`CHANGELOG.md` `[0.4.5]` carries no marker, its cloud results are written; the bracket keeps
      this line from matching itself), prints nothing in OpenAether-apps either
      (`git -C ../OpenAether-apps grep -n 'RETEST-PENDIN[G]'`: its `CHANGELOG.md` `[0.4.5]` is held to the same rule, and apps is
      tagged first, so run it before the apps tag), and `grep -n 'RETEST-PENDIN[G]' notes.md` prints nothing. The date on
      the `[0.4.5]` heading is the day of the tag: re-confirm it then, because the cut was written before the tag day.
- [ ] the examples and the default pin the apps tag, and it exists. OpenAether-apps
      is tagged and released first (`git ls-remote --tags
      https://github.com/dis-bzh/OpenAether-apps refs/tags/0.2.0` prints it).
      The check is written down twice, because a tag is a snapshot and the skills
      are shared byte for byte. Against a checkout of **that tag** (what infra
      pins): `python3 scripts/ops/check-cilium-parity.py` here, `pick.py --validate`
      and `--check` there. Against **apps `main`** (the process in force): the whole
      of `task apps-validate`, skill parity included; run on the tag it is red on
      the skills whenever they changed after the tag, by design. Then
      `grep -h git_ref infrastructure/opentofu/cluster/envs/*.example | sort -u`
      prints one line, `refs/tags/0.2.0`, and so does the `default` of `git_ref` in
      `variables.tf`. The two `feint-*` examples carry none.

## 9. Before communicating

- [ ] clone the repo **as a stranger would** — no local state, no `.env.sh` — and
      do §1 and §2 one more time, from a clone of the release commit in a bare
      container, **before the tag**. It holds the licence, the changelog and no
      real `*.tfvars`, only the `.example` files (`git ls-files | grep -E
      'envs/[^/]*\.tfvars$|\.env\.sh$'` prints nothing).
- [ ] read `README.md` top to bottom as someone who has never seen it: the
      disclaimers (Proxmox never applied on hardware, the undeletable Outscale
      Net, the emulator proving nothing about a real deploy, no applications above
      Cilium) are why a knowledgeable reader will trust the rest. Add what §7 says
      is not recorded. Do not soften any of it. Read flattened text: sentences
      wrap across lines, and a first pass on raw lines matched nothing.
- [ ] decide what the announcement claims, and check each claim against the
      matrix and `docs/status.md`, with its rung: "real cloud, once by hand, on
      Scaleway, OVH and Outscale" holds; "validated on three providers" does not.
- [ ] `task evidence-check` exits 0, or the announcement names each provider whose
      newest row predates the pin, is older than its limit (45 days) or records a
      failure. It dates the table and reads no verdict but a ❌ or ⚠: a row that
      re-ran only the upgrade counts, and a typed row looks measured. The newest
      rows are dated 2026-10-10 and 11, so it is red from 2026-11-25 (the 46th day) unless a newer row
      at the pin is added.

---

## Quarterly security review

Every quarter, and before each release, by the maintainer, in this order. It reads and runs; it changes nothing by itself. Each item is a command or a comparison;
record the review as one row of `audit-register.md`. None of it has been run as a routine yet: the first review is the test of this list.

**Keys and secrets** (`key-management.md`)

- [ ] every row of the key inventory still true: a new generated key, bucket or credential has a row; none is past its proposed period without a reason written in the row
- [ ] the state and artifact passphrases (K5, K6) open from their escrow copies, held in two places: `task restore-artifacts PROVIDER=<p> FROM=replica` into a scratch directory succeeds, and a second person can open the vault entry
- [ ] the OpenBao seal-key escrow is attested and younger than 400 days (`OA_ESCROW_ANNOTATION_CHECK=1 ENVIRONMENT=prod task cluster-security`, check 4.7: it also fails when the attestation is of another key than the live one) and names at least two custodians; each custodian ran `task escrow -- verify --from <their copy>` this quarter
- [ ] S3 keys (K7) and provider keys (K8): list them at each provider, match each to a use, revoke what has none; the CI `sandbox` keys are younger than 90 days

**Accounts and access** (`security-architecture.md`, section 3)

- [ ] compare the privileged-accounts table with reality: provider console members and IAM, GitHub collaborators, tokens and the `sandbox` environment reviewers, the bastion's keys (`scripts/ops/bastion-fingerprints.sh`), the PGP keys of the recovery-share holders
- [ ] `task rbac-review` against last quarter's file: every new line explained
- [ ] anyone who left since the last review is gone from each of the above (`incident-response.md`, section 7, last rows)

**Exposure** (`network.md`)

- [ ] `task cluster-exposure PROVIDER=<p> FROM=denied` from an address outside `admin_ip`, `task cluster-netcheck PROVIDER=<p>`, `task cluster-security PROVIDER=<p> ENVIRONMENT=prod`
- [ ] `scripts/dev/test-flow-matrix.sh` is green and the known gaps of `network.md` section 6 are re-read: closed, unchanged, or worse
- [ ] `admin_ip` still lists only addresses in use

**Backups and recovery** (`backup-policy.md`, `disaster-recovery.md`)

- [ ] newest and oldest object on both stores for the state (`task backup-state PROVIDER=<p> -- --list`), the artifacts, the etcd snapshots (younger than 24 h if the cron is meant to run) and the bastion logs; a gap is an incident
- [ ] the application backup alerts and restore-test jobs are green (apps), and `task check-alerts` shows no rule blind
- [ ] the dead-man's switch reached its receiver this week
- [ ] yearly: the disaster-recovery drill (`disaster-recovery.md`, section 5) and the incident drill (a mock S1 timed against `incident-response.md`), with their rows filled

**Patching and components** (`patching.md`, `hardening.md` section 4, `component-selection.md`)

- [ ] no advisory issue older than 30 days without a fix or a waiver that has not expired; the CERT-FR and GitHub-advisory reading of the quarter was done
- [ ] the end-of-support date of each infrastructure pin (Talos, Kubernetes, Cilium, Flux, OpenTofu) read at the upstream page; any within six months is a row in the audit register
- [ ] Cléa's last report is green or its reds are explained; Renovate is not silent (Cléa detects it); the VEX register and triage table still match the scans

**Delivery chain** (`threat-model.md`)

- [ ] `repo-settings.yml` is green on the live rulesets; the `sandbox` environment exists with its reviewers; no new token, secret, environment or workflow trigger since the last review that the threat model does not know
- [ ] the `git_ref` of every running cluster is a tag, not a branch

**Close the review**: add a row to `audit-register.md` (section 2), change the status of the actions it moved (section 3), and correct whichever page above turned out to be wrong.

---

## What this checklist will not tell you

Proxmox. `PMX-*` is code-complete, unit-tested, and has **never touched real
hardware** (#48) — no amount of cloud testing changes that, and the README says so
where it lists the providers. Keep it saying so. Nor does it tell you the failover
on a provider pair it did not run (#57), whether an upgrade can be rolled back
(#270), or anything above Cilium.
