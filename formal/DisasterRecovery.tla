-------------------------- MODULE DisasterRecovery --------------------------
(* The rebuild chain of scripts/ops/dr-restore-plan.sh, interleaved with what keeps running next to it: the backup and
   canary CronJobs of the rebuilt cluster, Flux, and an operator who may give a rebuild up and start another one.
   docs/formal-models.md says what this covers and what it cannot say. No clock: "before" and "after" only, never "how long". *)
EXTENDS Naturals

CONSTANTS
  MaxRebuilds,      \* rebuilds started, the abandoned ones included
  DbSource,         \* "pitr" | "dump": --db-source
  NewGeneration,    \* apps #153: a rebuilt cluster archives under a new serverName
  ParentLast,       \* infra #426: the parent Kustomization is resumed after the databases are loaded
  HoldBackups,      \* backup-databases (cnpg-dump, canary) is held until the databases are loaded
  ExplicitSource,   \* with an earlier rebuild in the stores, the operator names the generation to recover
  ResumeAtShares,   \* infra #436: a stop after the raft restore resumes at the NEXT step
  ExecMayLie        \* fault: kubectl exec fails although the raft snapshot was restored

VARIABLES
  pc,          \* step of the chain
  rebuild,     \* number of the current rebuild
  running,     \* bricks Flux runs, among Bricks
  live,        \* what the live database holds: "none" | "empty" | "partial" | "full"
  canary,      \* the live database holds an unbroken canary chain
  schema,      \* Grafana/Zitadel created their schema in a database that was not loaded yet
  archive,     \* generation -> what a recovery from it yields
  gen, src,    \* ConfigMap cnpg-archive-generation: archived under, recovered from
  archiving,   \* barman accepted the archive path
  dump,        \* what `restic restore latest --host cnpg` yields
  taken,       \* the copy step dbs reads: fixed when the step starts
  good,        \* highest generation whose rebuild passed verify (what the operator knows from its report)
  restores     \* raft restores done on this cluster

vars == <<pc, rebuild, running, live, canary, schema, archive, gen, src, archiving, dump, taken, good, restores>>

Bricks == {"cnpg", "backups", "late"}
Gens   == 1..(MaxRebuilds + 1)
None   == [data |-> "none", canary |-> FALSE]
Full   == [data |-> "full", canary |-> TRUE]
Live   == [data |-> live, canary |-> canary]
Highest == CHOOSE g \in Gens : archive[g] # None /\ \A h \in Gens : archive[h] # None => h <= g

Init ==
  /\ pc = "generation" /\ rebuild = 1 /\ running = {}
  /\ live = "none" /\ canary = FALSE /\ schema = FALSE
  /\ archive = [g \in Gens |-> IF g = 1 THEN Full ELSE None]
  /\ gen = 0 /\ src = 0 /\ archiving = TRUE
  /\ dump = Full /\ taken = None /\ good = 1 /\ restores = 0

(* ---- the chain ---------------------------------------------------------------------------------------------------- *)
Generation ==
  /\ pc = "generation" /\ pc' = "openbao"
  /\ gen' = IF NewGeneration THEN Highest + 1 ELSE 1
  /\ src' = IF ExplicitSource THEN good ELSE Highest
  /\ UNCHANGED <<rebuild, running, live, canary, schema, archive, archiving, dump, taken, good, restores>>

(* The raft restore. A pod may stay sealed or without a leader afterwards (#436, apps #184: observed, cause unknown): the
   check stops the chain and the operator resumes where it says. *)
OpenBao ==
  /\ pc = "openbao" /\ restores < 3
  /\ restores' = restores + 1
  /\ \/ pc' = "resume"                                              \* settled
     \/ pc' = IF ResumeAtShares THEN "resume" ELSE "openbao"        \* stopped, pod restarted by hand, resumed
     \/ ExecMayLie /\ pc' = "openbao"                               \* run_openbao failed: resumes at openbao itself
  /\ UNCHANGED <<rebuild, running, live, canary, schema, archive, gen, src, archiving, dump, taken, good>>

Resume ==
  /\ pc = "resume" /\ pc' = "dbs"
  /\ running' = {"cnpg"} \cup (IF HoldBackups THEN {} ELSE {"backups"})
  /\ live' = "empty" /\ canary' = FALSE
  /\ archiving' = (archive[gen] = None)                             \* barman: "Expected empty archive"
  /\ archive' = IF archive[gen] = None THEN [archive EXCEPT ![gen] = [data |-> "empty", canary |-> FALSE]] ELSE archive
  /\ UNCHANGED <<rebuild, schema, gen, src, dump, taken, good, restores>>

(* The parent re-applies its children without spec.suspend: resumed too early, it releases the late group. *)
ParentReleases ==
  /\ ~ParentLast /\ pc \in {"dbs", "loading"} /\ "late" \notin running
  /\ running' = running \cup {"late", "backups"}
  /\ UNCHANGED <<pc, rebuild, live, canary, schema, archive, gen, src, archiving, dump, taken, good, restores>>

Source == IF DbSource = "dump" THEN dump ELSE archive[src]

LoadStart ==
  /\ pc = "dbs" /\ ~schema /\ Source.data # "none"
  /\ pc' = "loading" /\ taken' = Source
  /\ live' = IF Source.data = "empty" THEN live ELSE "partial"
  /\ canary' \in {canary, Source.canary}                            \* the canary table may be loaded before the others
  /\ UNCHANGED <<rebuild, running, schema, archive, gen, src, archiving, dump, good, restores>>

LoadEnd ==
  /\ pc = "loading" /\ pc' = "checkdbs"
  /\ live' = taken.data /\ canary' = taken.canary                   \* pg_restore --clean replaces what was there
  /\ UNCHANGED <<rebuild, running, schema, archive, gen, src, archiving, dump, taken, good, restores>>

LoadFails ==    \* the step stops half-way; the operator resumes with --from-step dbs
  /\ pc = "loading" /\ pc' = "dbs"
  /\ UNCHANGED <<rebuild, running, live, canary, schema, archive, gen, src, archiving, dump, taken, good, restores>>

(* check_dbs reads the canary chain and nothing else. *)
CheckDbs ==
  /\ pc = "checkdbs" /\ canary /\ pc' = "verify"
  /\ running' = running \cup {"backups", "late"}
  /\ UNCHANGED <<rebuild, live, canary, schema, archive, gen, src, archiving, dump, taken, good, restores>>

Verify ==
  /\ pc = "verify" /\ archiving /\ pc' = "done"
  /\ archive' = [archive EXCEPT ![gen] = Live] /\ good' = gen
  /\ UNCHANGED <<rebuild, running, live, canary, schema, gen, src, archiving, dump, taken, restores>>

(* ---- what runs next to it ----------------------------------------------------------------------------------------- *)
CanaryTick ==   \* */5: CREATE TABLE IF NOT EXISTS, so an empty database gets a chain of its own
  /\ "backups" \in running /\ live = "empty" /\ canary' = TRUE
  /\ UNCHANGED <<pc, rebuild, running, live, schema, archive, gen, src, archiving, dump, taken, good, restores>>

DumpCron ==     \* 02:47: the same repository and host as the dead cluster's
  /\ "backups" \in running /\ dump' = Live
  /\ UNCHANGED <<pc, rebuild, running, live, canary, schema, archive, gen, src, archiving, taken, good, restores>>

WalArchive ==   \* the immediate base backup plus the WAL: a recovery yields what the database held
  /\ "cnpg" \in running /\ archiving /\ archive' = [archive EXCEPT ![gen] = Live]
  /\ UNCHANGED <<pc, rebuild, running, live, canary, schema, gen, src, archiving, dump, taken, good, restores>>

LateStarts ==   \* Grafana and Zitadel create their schema in whatever database they find
  /\ "late" \in running /\ live \in {"empty", "partial"} /\ pc \in {"dbs", "loading"} /\ schema' = TRUE
  /\ UNCHANGED <<pc, rebuild, running, live, canary, archive, gen, src, archiving, dump, taken, good, restores>>

(* The operator destroys the cluster at any step, or it is lost again after a complete rebuild. The stores stay. *)
StartOver ==
  /\ rebuild < MaxRebuilds /\ rebuild' = rebuild + 1
  /\ pc' = "generation" /\ running' = {} /\ live' = "none" /\ canary' = FALSE /\ schema' = FALSE
  /\ gen' = 0 /\ src' = 0 /\ archiving' = TRUE /\ restores' = 0 /\ taken' = None
  /\ UNCHANGED <<archive, dump, good>>

Next == \/ Generation \/ OpenBao \/ Resume \/ LoadStart \/ LoadEnd \/ LoadFails \/ CheckDbs \/ Verify
        \/ ParentReleases \/ CanaryTick \/ DumpCron \/ WalArchive \/ LateStarts \/ StartOver
Spec == Init /\ [][Next]_vars

(* ---- what must hold ----------------------------------------------------------------------------------------------- *)
CompleteMeansData  == pc = "done" => live = "full"            \* "chain complete" is never said of a database without the data
SourceUntouched    == archive[1] = Full                       \* the dead cluster's archive survives every rebuild
ArchiveStarts      == pc = "verify" => archiving              \* the rebuilt cluster can archive (apps #153)
LoadIntoPristine   == ~schema                                 \* no application before the data (#426)
LatestDumpIsUsable == dump = Full                             \* `restic latest` never becomes an empty or half-loaded database
OneRaftRestore     == restores <= 1                           \* one raft restore per cluster (#436)
=============================================================================
