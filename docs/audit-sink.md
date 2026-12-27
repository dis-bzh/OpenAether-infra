# Audit sink — a second copy of the audit and security logs, outside the cluster

🇫🇷 [Version française](audit-sink.fr.md)

> Design for infra #318. **Status: designed, tested offline, and run once on a real cluster (lab 23: a Scaleway cluster of 3 control planes and
> 5 workers, the sink on OVH, GOVERNANCE lock): the results, including what failed, are in section 10.** Only that pairing, one day of one
> lab, one lock mode. The lab pass criteria are in section 9. It claims no compliance with any ANSSI document.

## 1. Why, and the class of the data

The Kubernetes audit log, the node logs and the network-flow logs live in the cluster they describe, so a cluster-admin attacker
(or a lost cluster) takes them with it. The maintainer's decision of 2026-10-22 puts the **audit and security logs in class A:
zero loss**. The ordinary metrics and logs stay in **class B** (bounded loss, unchanged: Loki and VictoriaMetrics as before).

Class A here means: the stream is copied, **before anything is deleted at the source**, to object storage **outside the cluster**,
with an object lock and client-side encryption, and a check says when the copy stops arriving. It is opt-in: with
`audit_sink_placement = "off"` (the default) nothing in this repository or in the apps changes.

What is in scope today: the **Kubernetes API audit log** of the control planes (the apps opt-in component `audit-log-sink`, which
sits beside `audit-log-collector`). The node (Talos service and kernel) logs and the Cilium flow logs are **not shipped by this
component yet**; section 8 says why and what is missing. The bastion logs already go to both backup stores
(`bastion-logs-pull.sh`).

## 2. Where the sink lives: a choice, with its guarantees

`audit_sink_placement` in the tfvars. The default **proposal** when you turn the sink on is `other_provider`.

| Choice | The sink is | Survives | Does not survive | Cost and effort |
|---|---|---|---|---|
| `other_provider` (proposed) | on another cloud than the cluster (a Scaleway cluster: OVH; same pairing as the backup replica store) | loss of a site or region, a provider outage, **an event on the cluster's cloud account** (suspension, stolen credentials, control-plane incident) | an event on the sink's own account; a stolen sink key pair can add objects (not remove locked ones) | a second cloud account and its keys; egress to another provider |
| `same_provider_other_region` | on the same provider, in another region | loss of a site or region | **an account-level event reaches both copies**, unless the lock is `COMPLIANCE`, which even the account owner cannot lift before it ends | cheaper, one account to protect, nothing new to learn |
| `both` | on both of the above, two independent copies | the union | the loss of both accounts at once | two shippers, double the storage |

Rules the tooling enforces (`scripts/lib/audit-sink.sh`, read by `ensure-buckets.sh`, `seed-openbao.sh` and
`backup-key-recipe.sh`, and by a `check` block of the cluster root):

- `other_provider`: the sink endpoint must not be on the cluster's own provider; refused before any bucket is created.
- `same_provider_other_region`: the endpoint must be on the cluster's provider and the region must differ from `s3_primary_region`.
- `both`: `audit_sink_endpoint` is the other provider, `audit_sink_secondary_endpoint` the same provider in another region.
- `COMPLIANCE` is refused unless `audit_sink_compliance_ack = true`: a compliance lock cannot be undone before the retention
  ends, by anyone, and the bucket cannot be emptied or deleted until then.
- `GOVERNANCE` is the default. A key that holds the bypass right can still remove a version; the sink pair is never given it.
- Outscale is accepted as a sink **only after infra #377** (dedicated key pairs were refused by the store in lab 15B); until then
  the operator's own keys would be the only ones that work there, which defeats the dedicated pair.
- COMPLIANCE was proven to be enforced on Scaleway, OVH and Outscale (lab 22, part B: delete of a version and both retention
  changes refused). Once a one-day retention had ended, deleting the version and then the bucket succeeded on all three (2026-10-22,
  one version per bucket); a long retention and a bucket with many versions were not tried.

## 3. The data path

```
kube-apiserver --writes--> /var/log/audit/kube/kube-apiserver.log (+ rotated files)   (Talos default policy, Metadata level)
        |  read-only hostPath, byte offsets, never the apiserver's write path
        v
audit-sink-shipper (DaemonSet, control planes only)  --restic backup --stdin-->  s3:<endpoint>/<bucket>/<prefix>/<node>/<YYYY-MM-DD>
        |                                                                          (one restic repository per node and per day)
        v
audit-sink-check (Deployment) lists the prefix every 5 minutes --> oa_audit_sink_ok, oa_audit_sink_last_object_age_seconds
```

- **Which logs, which format.** The audit file exactly as the apiserver wrote it (JSON lines, whole lines only). No parsing, no
  filtering, no rewriting: what the sink holds is what the apiserver said.
- **Batching.** Every `SHIP_INTERVAL` seconds (default 300) the shipper reads what was appended since its last acknowledged
  offset, cut at the last newline, at most `SHIP_MAX_BYTES` (default 16 MiB) per chunk. One chunk is one restic snapshot, tagged
  `oa-pos=<inode>:<from>:<to>[:eof]` and the node name. `eof` marks the last chunk of a file that the apiserver has rotated.
- **Compression and encryption.** restic: compression (repository format 2) and client-side encryption (AES-256 with
  Poly1305-AES, scrypt-derived key). The provider's own server-side encryption is on top and is not a control we assess.
- **Object keys.** One repository per node and per UTC day, `<prefix>/<node>/<YYYY-MM-DD>/`. restic names its objects by content
  (`data/`, `index/`, `snapshots/`, `keys/`, `config`), so the *date* is in the key prefix and the *sequence* is in the
  encrypted-but-listable snapshot tags, not in the object names. A reader finds a day with a prefix listing.
- **Acknowledgement before the position moves.** `restic backup` returns 0 only after the snapshot object is stored. The
  shipper keeps no local copy and no local cursor that outlives the pod: on start it reads the last `oa-pos` back from the sink
  (up to 8 days of repositories), so **the sink is the cursor**. A chunk is therefore never skipped because a pod restarted, and
  re-sent at most once (a snapshot written whose acknowledgement was lost is a duplicate range, which the verifier accepts and counts).
- **Lock files: the one delete.** `restic backup` takes and removes a lock object on every write, `--no-lock` or not (the 0.6.0 lab, F2),
  so the pair needs `DeleteObject`, granted on `<prefix>/*/locks/*` only where the store takes bucket policies (Scaleway; OVH cannot
  restrict it, section 4). Each cycle leaves a delete marker there, which `audit-sink-check.sh` leaves out; a marker anywhere else is raised.
- **Object lock and retention.** The bucket is created with object lock and a default retention (`audit_sink_lock_mode`,
  `audit_sink_retention_days`, default 365 days), versioning on, read back from the store by `oa_protect_bucket`. A refusal by the
  provider is a hard error for this bucket, not a warning: class A.

## 4. Keys and custody

- **Repository password.** A dedicated 48-character password, generated by `seed-openbao.sh` the first time (create-only, never
  rotated by a re-run), written at `secret/audit/sink` next to the endpoint, bucket, region and the S3 pair. It is **not** the
  password of the backup repositories (`secret/backup/restic`): a compromised shipper must not open the backups.
- **Escrow.** `escrow-openbao.sh export` also encrypts it to the custodians' OpenPGP keys (`audit-sink-password.gpg`, hash in the
  receipt) when `secret/audit/sink` exists, and `verify` compares it with the live one. Same custody as the restic password and
  the same offline holders. Without the escrow, a lost OpenBao makes the sink unreadable: the sink is as readable as that copy.
- **S3 key pair.** A separate pair for the sink (`OA_AUDIT_SINK_S3_ACCESS_KEY_ID` / `..._SECRET_ACCESS_KEY`; for the second sink
  `OA_AUDIT_SINK_SECONDARY_S3_*`), created by the operator from the recipe
  (`scripts/ops/backup-key-recipe.sh <tfvars> audit-sink`). Rights: list, get, put, multipart upload, and the delete of restic's own locks
  (`<prefix>/*/locks/*`) only. **Withheld:** every other delete, `DeleteObjectVersion`, versioning, lifecycle, lock and retention changes, bucket deletion, every other bucket. Without a
  dedicated pair the seed falls back to the operator's keys and says so loudly.
  **Exception, an OVH sink of an OVH cluster:** with the dedicated pair set, `ensure-buckets.sh` creates the sink bucket with that pair (the sink's own OVH project), not with the cluster's keys; the pair therefore needs bucket creation and object lock there, which OVH cannot withhold anyway (see next point).
- **OVH has no bucket policy through its S3 API**: the key pair of an OVH user cannot be limited to one bucket, so on an OVH sink
  the "dedicated" pair still reaches the other buckets of that OVH project. Isolate it by giving the sink its own OVH project/user,
  and read the rights in the OVH API (not verified). The recipe prints this, and for an OVH sink it exits 2 until `OVH_SINK_PROJECT_ID` names that project (an attestation: it cannot check it); `audit-sink-check.sh` fails on a delete marker that is the current version of an object under the prefix, over the `--days` window like its other checks (a marker on an older day is not looked at) (infra #393). **Measured in lab 23 (OVH, a second EC2 credential of the
  same user as the sink pair): it lists and reads every bucket of the project, `delete-object` without a version id is ACCEPTED (it writes a
  delete marker: the version stays, the repository looks emptied to a reader that does not list versions) and `put-object-lock-configuration`
  is ACCEPTED (the bucket's default retention was changed by the pair).** What it cannot do: delete or shorten a locked version, or change
  the versioning of a locked bucket (the store refuses). Filed as infra #393.

## 5. Failure behaviour

- **The audit path is never blocked.** The shipper only reads files. The apiserver keeps writing to its local file whatever the
  sink does: no webhook audit backend is configured, and none must be (a webhook backend in blocking mode can slow the apiserver).
- **Sink unreachable.** The shipper retries on each interval, keeps nothing extra on disk (its restic cache is an `emptyDir` capped at
  256 MiB), and keeps reading from the offset it has acknowledged. **The buffer is the apiserver's own rotated files on the node**,
  bounded by the apiserver's rotation settings, not by us. While the sink is down the lag grows.
- **Alerts** (apps `vmrule-audit-sink.yaml`): `AuditSinkDown` (the check, which lists every 5 minutes, failed twice in a row: 10-12 minutes after the cut; it was 10 minutes of failures and fired after 16 min 41 s in lab 23), `AuditSinkStale`
  (a node's newest object is older than 20 minutes), `AuditSinkShipperUnavailable` (a control plane has no running shipper),
  `AuditSinkCheckAbsent`. A cluster whose control planes are all down cannot alert: only the heartbeat covers that.
- **Nothing lost after recovery** holds as long as the outage is shorter than the rotation window of the apiserver file. After a
  longer one, the oldest rotated file is gone: the shipper writes an explicit gap snapshot (`oa-gap=<inode>`), the verifier reports
  it, and the alert has long fired.
- **First start.** The shipper ships what it finds (rotated files first, oldest first), not only new lines: a sink that begins at
  install time begins with the history that is still on the node.

## 6. Delivery check

Two layers. In the cluster, `audit-sink-check` lists the sink prefix with the sink key pair and exports `oa_audit_sink_ok` and, per
node, `oa_audit_sink_last_object_age_seconds` (from the `LastModified` of the newest snapshot object, no decryption). That proves
delivery, not integrity. Off the cluster, `scripts/ops/audit-sink-check.sh` (operator, with the escrowed password) lists a time
window, reads the snapshot tags, checks **no gap in the sequence of ranges per node and inode**, decrypts and parses a sample, and
reads back the lock mode and the retention. Run it at least weekly, and after any outage.

## 7. Honest limits

- The password and the S3 pair are **in the cluster** (the shipper needs them to write). A cluster-admin who reaches them can
  **read** the sink and **add** objects, including forged snapshots. They cannot delete or shorten a locked version. A public-key
  design (write-only cryptography, e.g. age) would close the read side; it needs an image with that tool and the S3 client, which
  the pinned images do not have. Not done.
- The sink is a copy of what the apiserver wrote. If the control planes are compromised **before** the line is shipped, the line can
  be changed first. The window is the shipping interval (300 s by default).
- A compressed rotated file (`.gz`) is not shipped; Talos does not compress audit rotation by default. The lab reads the flags.
- Cost: storage is retention × volume (the audit log of a small cluster is of the order of tens of MiB per node and day: UNVERIFIED,
  measure it in the lab) plus the per-request price of about 3 snapshots × 288 intervals × nodes per day.
- Time: object `LastModified` is the provider's clock; the age metric trusts it and the cluster's clock for `time()`.
- Not an ANSSI compliance claim. The lock proves retention at the storage layer, not the integrity of what was written.

## 8. Not covered yet

- **Node logs.** `node_log_forwarding` sends Talos service and kernel logs over plain TCP to a receiver: there is no file with a stable
  offset to acknowledge, so the same ack-before-delete guarantee needs a receiver that writes files, run by the operator. Not built.
- **Flow logs.** Cilium's Hubble export is a rotating file per node; the shipper could read it with a different `SOURCE_GLOB`, but its
  rotation and volume are unmeasured. Not built.
- **A second shipper for the secondary sink** is the component `audit-log-sink-secondary` (apps), identical and independent.

## 9. Lab pass criteria

1. **Delivery within 10 minutes** of enabling: every control-plane node has a repository for today and a snapshot younger than
   `SHIP_INTERVAL` + 2 minutes; `oa_audit_sink_ok` is 1 and the age is below 600 s for each node.
2. **No gap over a window**: `audit-sink-check.sh` over 24 hours reports 0 gaps and 0 missing ranges per node and inode, including
   across at least one apiserver file rotation (force one by lowering the rotation size on a throwaway cluster) and one shipper pod restart.
3. **Lock read back**: the mode and the days read from the store equal the tfvars, on each sink; a version delete and a retention
   shortening with the sink pair are refused.
4. **Rights**: with the sink pair, a delete, `put-bucket-versioning` and `put-object-lock-configuration` are refused; an upload works.
5. **Decrypt**: with the escrowed password only (not the OpenBao copy), the script restores a snapshot and the lines parse as audit events.
6. **Sink outage drill** (block the sink FQDN with a throwaway policy for 40 minutes): `AuditSinkDown` fires within 15 minutes and
   `AuditSinkStale` within 25; `kubectl` keeps working (the apiserver path is not blocked; its audit file keeps growing); the shipper
   disk use stays under its cap; after unblocking, the backlog is shipped and the script reports no gap over the outage window.
7. **Rotation window**: read the apiserver's audit flags on a Talos control plane and record the maximum outage the node can absorb.
8. **Network**: a connection from the shipper to any other host than the sink is dropped; the policy denies a different bucket host.
9. **Both**: with `both`, stop one sink only: its alert fires, the other keeps receiving.

## 10. Measured in lab 23 (Scaleway cluster, OVH sink, 2026-10-22)

One cluster, one day, `other_provider`, GOVERNANCE 1 day, a dedicated OVH credential for the pair, the repository password escrowed with
two throwaway OpenPGP keys and read back from the escrow (not from OpenBao).

| criterion | result | numbers |
|---|---|---|
| 1 delivery within 10 minutes | pass | component applied 11:50, first snapshot 11:51:57, `oa_audit_sink_ok` 1 and age under 600 s on the 3 nodes at 11:57 |
| 2 no gap over a window of at least 2 hours, across a rotation and a restart | pass | `audit-sink-check.sh --days 1` over 2 h 29 min: 5040 chunks, no gap, 0 missing range; 7 rotations of the 100 MB file, 3 shipper restarts, a 40 minute sink outage, node and zone losses in the window |
| 3 lock read back | pass | versioning enabled, GOVERNANCE, 1 day, as the tfvars |
| 4 rights of the sink pair | partial | upload works; delete of a version refused (by the lock); `put-bucket-versioning` refused (by the lock, not by the pair); plain delete and lock configuration ACCEPTED on OVH (section 4) |
| 5 decrypt with the escrowed password alone | pass | the three newest chunks of each node restored, every line a JSON audit event |
| 6 outage drill, 40 minutes | partial | `kubectl` answered in 0.17-0.33 s throughout; shipper work dir 19-32 MB of 384 Mi; `AuditSinkStale` firing 22 min after the cut (limit 25); `AuditSinkDown` firing after **16 min 41 s: not within 15** (check interval 5 + `for` 10 + evaluation): the rule is now `for: 5m`; the backlog (about 190 MB per node, two rotations) was shipped in 4-8 minutes and the script reports no gap |
| 7 rotation window | recorded | `--audit-log-maxsize=100 --audit-log-maxbackup=10 --audit-log-maxage=30` (Talos): a rotation every 20-33 minutes on a busy lab (3-5 MB/min), so a node absorbs about 1 GB, 3.5 to 5 hours at that rate, before the oldest file is deleted unshipped |
| 8 network | pass | from the shipper, another provider's S3 host, an unrelated host and the sink's redirect target all time out |
| 9 both | not observed | |

**Defect found by the lab, fixed in OpenAether-apps:** the shipper chased the growing audit file (each put takes a moment, the file has
grown by then), so its 300 s cycle never ended: a snapshot every one to two seconds (about 1000 per node in 45 minutes), and its liveness
probe (no completed cycle in 45 minutes) killed it. A cycle now ships what the file held when it began.

Not proven: `same_provider_other_region` and `both`; COMPLIANCE on the sink; a sink on Outscale; the apiserver rotation window on an idle
cluster; node and flow logs (section 8).

## 11. What 0.6.0 closes, and how (design only: nothing below ran)

**Scope.** #318 names three streams; only the Kubernetes API audit log is shipped (section 8). It is closed on that stream once 11.5 holds; node and flow
logs move to their own issue instead of keeping #318 open for months. `same_provider_other_region`, `both`, COMPLIANCE and an Outscale sink stay listed as not proven.

**11.1 The alarm lives in the cluster it watches.** `AuditSinkDown`, `AuditSinkStale` and the check Deployment are cluster objects: a cluster-admin, the very
attacker the sink exists for, can delete the rule and nothing fires (section 5 only covers all control planes being down). So the alarm that matters runs
**off the cluster**: `audit-sink-check.sh` on a timer on the operator or bastion host, every 5 minutes, with a **watcher key pair that can list and read
versions but write nothing**, held only there (never in OpenBao, never the shipper's pair). `audit-sink-check.sh --no-decrypt` is that mode (lock, delete markers,
newest object age per node against `--max-age`, no password; mocked only). The weekly full run with the escrowed password stays with the operator.
`scripts/ops/audit-sink-watch.sh` wraps it for the timer (`scripts/ops/systemd/audit-sink-watch.{service,timer}`, every 5 minutes): it alerts on the first failure and again every hour while it lasts (`OA_WATCH_ALERT_URL` webhook or `OA_WATCH_ALERT_CMD`), says once when it recovers, and pings `OA_WATCH_HEARTBEAT_URL` on every green run, which must be an external dead-man service so that a dead host or timer is noticed too. Both the notification and the heartbeat leave the host, never the cluster; the bastion's closed egress needs the sink host and those endpoints. **Not proven:** a real store, a real notification and a real dead-man service (the 0.6.0 Scaleway lab, 11.5 point 2); today it is mocked (`test-audit-sink-watch.sh`). **Timing:** a run every 5 minutes and an age limit of 600 s (two shipping intervals) raise a cut in 5 to about 15 minutes (up to about 16 with the timer accuracy and the run itself). Computed, not yet run on a real cluster: the earlier values (10 minutes, 1200 s) raised it after 19 min 54 s in the M5 Scaleway lab (2026-12-21, n = 1). One failed delivery cycle is now enough for an alarm.

**The watcher's pair:** `scripts/ops/backup-key-recipe.sh <tfvars> audit-sink-watch` (`audit-sink-secondary-watch` for the second sink) prints its rights: listing, the
versioning and the lock, no object. A bucket has **one** policy and `put-bucket-policy` replaces it whole, so the one printed holds the shipper's statements and
the watcher's (`PAIR_PRINCIPAL`, `WATCHER_PRINCIPAL`); set both on every later run of either kind. The action names are Scaleway's documented ones; this printed
policy has not been applied to a store (the 0.6.0 labs used one written by hand). On OVH nothing narrows the pair (#379).

**11.2 #393, in four layers.**

| Layer | What | State |
|---|---|---|
| Prevent | an OVH sink only in its **own OVH project and user**; the recipe exits 2 without `OVH_SINK_PROJECT_ID` | done (attestation, not a check) |
| Reduce | pair a cluster with a sink on a provider whose S3 takes bucket policies (Scaleway: UNVERIFIED here), a policy denying the pair every `Delete*`, versioning, lock and retention call and every other bucket; OVH clusters then use Scaleway, the reverse of lab 23 | design; a lab must show the denials |
| Detect | the watcher of 11.1 raises on a current delete marker and on a default retention that differs from the tfvars (what the pair on OVH can still do) | check exists (2b, lock); scheduled and notifying off-cluster by the units above, mocked only |
| State | the pair on OVH shared with other buckets, or without a project of its own, is documented as able to read them and to blind a reader | done (section 4) |

**11.3 Custody, one line each.** Write pair: the shipper, in OpenBao `secret/audit/sink`. Watcher pair: the operator host only, list and read. Repository password: OpenBao
and the escrow (`audit-sink-password.gpg`). Bypass-governance right: **nobody**; removing a locked version needs the account owner's credentials, kept offline.
Retention 365 days and GOVERNANCE stay the defaults; changing either is the maintainer's decision.

**11.4 Cost and latency are unmeasured.** The lab must record bytes stored per node per day, requests per day and the shipper lag (first line on a node to its snapshot); prices are read from the providers' lists on the day, not assumed.

**11.5 What closes them, in the 0.6.0 Scaleway lab (cloud real, OVH sink in its own project):**

1. Criteria 1 to 6 of section 9 pass again on the 0.6.0 heads, with the watcher running.
2. **Out-of-cluster alarm:** with the in-cluster rules deleted (`kubectl delete vmrule`), a 20 minute cut of the sink raises the watcher's alarm within 15 minutes.
3. **#393:** with the pair of a dedicated OVH project, `aws s3 ls` lists the sink bucket only; a plain `delete-object` and a `put-object-lock-configuration` made with it are raised by the next watcher run.
4. **Incident drill:** the evidence of a cluster-admin's actions is rebuilt from the sink alone after the in-cluster audit has been deleted ([`drill-plan.md`](drill-plan.md), I1).

If 3 fails (the project is not isolated), #393 stays open with the finding; #318 closes on 1, 2 and 4.
