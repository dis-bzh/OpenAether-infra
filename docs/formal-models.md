# Formal models of the two risky sequences

> English version. Version française : [formal-models.fr.md](formal-models.fr.md).

Two sequences can lose data or the API if their steps meet in the wrong order: the rebuild from a backup, and the replacement of the
control planes. Each has a TLA+ model in [`formal/`](../formal/), and TLC explores **every** order of the steps, the CronJobs, Flux,
the faults and the operator's restarts that the model allows. `scripts/dev/test-formal-models.sh` runs them (about 10 s, part of
`task test-scripts`, so blocking in CI); `TRACE=1` prints the step-by-step counterexamples.

## What a green result says

- **The model** has no bad order. The model was written by reading the scripts; nothing translates one into the other. The harness
  checks that the lines a model relies on still exist, in order, and goes red when they move: correct the model, then the anchor.
- **The known defects are found again.** Put back, each of these makes TLC fail: archiving under the dead cluster's name (apps #153), the
  parent Kustomization resumed early (#426), a second raft restore (#436), a roll without the apiserver gate and one in index order (#42).

## What it cannot say

- **No duration.** An outage is a state that exists or not. 13 s, 55 s, an RTO: only a lab measures them.
- **Nothing about a component's inside**: why an OpenBao pod stays sealed (#436), whether a cloud answers, whether PostgreSQL, barman,
  etcd or restic behave as assumed. Those are assumptions, written as comments next to each action.
- **Bounds**: 3 rebuilds, 3 control planes (5 for one row), 2 faults. Workers, Longhorn, the etcd snapshot scenario, `--dead` and a
  rebuild on another provider are not modelled.

## Rebuild from a backup (`DisasterRecovery.tla`)

With the shipped chain, for `--db-source pitr` and `dump`, abandoned and restarted at any step: "chain complete" is never said of a
database without the data, the dead cluster's archive is untouched, and the newest dump is never an empty database. This assumes the
operator gives the right `--source-generation`, and does not hand-resume `backup-databases` on a rebuild given up.

Two orders broke this and are fixed. Rung: mocked, plus the canary check run by hand on a real PostgreSQL 18; **no lab**.

| Order | What happened | Fix |
|---|---|---|
| A rebuild is given up before or during `dbs`, a second one starts | The second one recovered from the archive of the first: an empty or half-loaded database, with a canary chain of its own, reported as restored | `generation` stops and asks for `--source-generation` |
| `cnpg-dump` (02:47) runs between `resume` and `dbs --db-source dump` | `latest` became a dump of the empty database, and passed the canary check | `backup-databases` is held until the databases are loaded |

`dbs` also refuses a database that holds no table but the canary. The older archives and dumps were never overwritten: a wrong restore could be redone.

One known way to a second raft restore is left (#436): `kubectl exec` fails although OpenBao applied the snapshot, and the chain
resumes at `openbao`. Before resuming, look at the pods; if the snapshot is in, resume with `--from-step shares`.

## Replacement of the control planes (`ControlPlaneRoll.tla`)

- **Without a fault**, etcd keeps its quorum, its leader is never taken down, and only one control plane is out at a time.
- **With up to two faults and a refused machine**, the script never takes a second control plane out, and etcd has its quorum again as
  soon as the crashed machines return: no snapshot restore.
- **Limit: with 3 control planes, one more fault during a replacement stops the API** until that machine returns. With 5, it does not.
- **Limit: the script does not ask the load balancer.** If two rebuilt nodes were still out of rotation when the third goes, no backend
  would serve. That needs a health check slower than a whole replacement (minutes against tens of seconds): possible in order, not seen.
- **The 55 s of #42 is not explained by the order of the script.** They came at the FIRST replacement, where a serving backend stays in
  rotation in every state of the model, however late the balancer is. The cause is in what the model leaves out: the balancer itself,
  the network, etcd's reaction time, or the probe.
- **Fixed**: a roll that stopped after the destroy said "re-run to resume", which its own pre-flight refuses (a member is missing). It
  now prints the `task cluster-replace-node` command that is accepted.
