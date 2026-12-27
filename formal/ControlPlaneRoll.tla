-------------------------- MODULE ControlPlaneRoll --------------------------
(* scripts/ops/rolling-replace.sh, replacement of the control planes one at a time, with the gates of scripts/lib/roll-gates.sh,
   next to etcd membership, the API load balancer's own view of its backends, and faults of the OTHER control planes.
   docs/formal-models.md says what this covers and what it cannot say. No clock: an outage is a state that exists, not a duration. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  CP,            \* the control planes
  MaxFaults,     \* crashes of a control plane the script is not working on (it may come back)
  CreateMayFail, \* the provider refuses the new machine, or its configuration fails
  ApiGate,       \* infra #42: every apiserver serves before a control plane is touched, and the new one before the next
  LeaderLast,    \* infra #42: followers first, leadership handed over before the leader goes
  LbCatchesUp    \* the balancer sees a rebuilt backend again before the NEXT replacement ends

VARIABLES
  pc,        \* step of the script
  target,    \* control plane being replaced, or Nobody
  todo,      \* control planes not replaced yet
  up,        \* machines that run with their configuration
  crashed,   \* machines down by a fault
  voters, learners,   \* etcd membership
  leader,    \* etcd leader, or Nobody
  api,       \* kube-apiservers whose process is ready to serve once etcd answers
  lb,        \* backends the balancer keeps in rotation (its TCP check lags in both directions)
  faults,
  hint       \* how the script told the operator to go on after a stop: "none" | "rerun"

vars == <<pc, target, todo, up, crashed, voters, learners, leader, api, lb, faults, hint>>
Nobody == "nobody"
N == Cardinality(CP)

Alive(S)   == {c \in S : c \in up /\ c \notin crashed}
Quorum     == 2 * Cardinality(Alive(voters)) > Cardinality(voters)
Serving(c) == c \in api /\ c \in Alive(voters) /\ Quorum
HealthyPeer(c) == \E p \in CP \ {c} : p \in Alive(voters) /\ Quorum
EtcdWhole  == Quorum /\ Cardinality(voters \cup learners) = N      \* wait_etcd_healthy: N rows, ONE member healthy

Init ==
  /\ pc = "pick" /\ target = Nobody /\ todo = CP
  /\ up = CP /\ crashed = {} /\ voters = CP /\ learners = {} /\ leader \in CP
  /\ api = CP /\ lb = CP /\ faults = 0 /\ hint = "none"

(* ---- the script ---------------------------------------------------------------------------------------------------- *)
Pick(c) ==
  /\ pc = "pick" /\ c \in todo /\ EtcdWhole
  /\ ApiGate => \A k \in CP : Serving(k)
  /\ LeaderLast /\ c = leader => todo = {c}
  /\ LbCatchesUp => (CP \ {c}) \subseteq lb
  /\ target' = c /\ pc' = "stop"
  /\ leader' = IF LeaderLast /\ c = leader THEN CHOOSE p \in Alive(voters) : p # c ELSE leader
  /\ UNCHANGED <<todo, up, crashed, voters, learners, api, lb, faults, hint>>

Elect(lost, S) == IF leader \in lost THEN Nobody ELSE leader

(* stop_cp_gracefully: skipped, never fatal, unless every control plane reports a healthy etcd. *)
Stop ==
  /\ pc = "stop" /\ pc' = "evict"
  /\ \/ /\ Alive(CP) = CP /\ up' = up \ {target} /\ api' = api \ {target} /\ leader' = Elect({target}, voters)
     \/ /\ Alive(CP) # CP /\ UNCHANGED <<up, api, leader>>
  /\ UNCHANGED <<target, todo, crashed, voters, learners, lb, faults, hint>>

(* etcd_remove_member through a healthy peer. etcd itself refuses a removal its reachable voters could not survive. *)
Evict ==
  LET rest == voters \ {target} IN
  /\ pc = "evict"
  /\ IF HealthyPeer(target) /\ 2 * Cardinality(Alive(rest)) > Cardinality(rest)
     THEN pc' = "destroy" /\ voters' = rest
     ELSE pc' = "stopped" /\ UNCHANGED voters
  /\ UNCHANGED <<target, todo, up, crashed, learners, leader, api, lb, faults, hint>>

Destroy ==
  /\ pc = "destroy" /\ up' = up \ {target} /\ api' = api \ {target} /\ crashed' = crashed \ {target}
  /\ leader' = Elect({target}, voters) /\ pc' = "create"
  /\ UNCHANGED <<target, todo, voters, learners, lb, faults, hint>>

Create ==   \* both applies: the machine, then its configuration; Talos joins etcd as a learner
  /\ pc = "create"
  /\ \/ /\ Quorum /\ up' = up \cup {target} /\ learners' = learners \cup {target} /\ pc' = "waitetcd" /\ UNCHANGED hint
     \/ /\ CreateMayFail /\ pc' = "stopped" /\ hint' = "rerun" /\ UNCHANGED <<up, learners>>
  /\ UNCHANGED <<target, todo, crashed, voters, leader, api, lb, faults>>

WaitEtcd ==
  /\ pc = "waitetcd" /\ EtcdWhole /\ (ApiGate => Serving(target))
  /\ pc' = IF todo = {target} THEN "done" ELSE "pick"
  /\ todo' = todo \ {target} /\ target' = Nobody
  /\ UNCHANGED <<up, crashed, voters, learners, leader, api, lb, faults, hint>>

(* ---- the cluster and the provider ---------------------------------------------------------------------------------- *)
Promote(c) ==
  /\ c \in learners /\ c \in Alive(CP) /\ Quorum
  /\ learners' = learners \ {c} /\ voters' = voters \cup {c}
  /\ UNCHANGED <<pc, target, todo, up, crashed, leader, api, lb, faults, hint>>
ApiStarts(c) ==
  /\ c \in Alive(voters) /\ c \notin api /\ Quorum /\ api' = api \cup {c}
  /\ UNCHANGED <<pc, target, todo, up, crashed, voters, learners, leader, lb, faults, hint>>
Election(c) ==
  /\ leader = Nobody /\ Quorum /\ c \in Alive(voters) /\ leader' = c
  /\ UNCHANGED <<pc, target, todo, up, crashed, voters, learners, api, lb, faults, hint>>
LbDrops(c) ==
  /\ c \in lb /\ c \notin Alive(CP) /\ lb' = lb \ {c}
  /\ UNCHANGED <<pc, target, todo, up, crashed, voters, learners, leader, api, faults, hint>>
LbAdds(c) ==
  /\ c \notin lb /\ c \in Alive(api) /\ lb' = lb \cup {c}
  /\ UNCHANGED <<pc, target, todo, up, crashed, voters, learners, leader, api, faults, hint>>
Crash(c) ==
  /\ faults < MaxFaults /\ c # target /\ c \in Alive(CP)
  /\ crashed' = crashed \cup {c} /\ faults' = faults + 1 /\ leader' = Elect({c}, voters)
  /\ UNCHANGED <<pc, target, todo, up, voters, learners, api, lb, hint>>
Return(c) ==
  /\ c \in crashed /\ crashed' = crashed \ {c}
  /\ UNCHANGED <<pc, target, todo, up, voters, learners, leader, api, lb, faults, hint>>

Next == \/ Stop \/ Evict \/ Destroy \/ Create \/ WaitEtcd
        \/ \E c \in CP : \/ Pick(c) \/ Promote(c) \/ ApiStarts(c) \/ Election(c)
                         \/ LbDrops(c) \/ LbAdds(c) \/ Crash(c) \/ Return(c)
Spec == Init /\ [][Next]_vars

(* ---- what must hold ------------------------------------------------------------------------------------------------- *)
QuorumHolds     == Quorum                                        \* etcd can commit
ApiReachable    == \E c \in lb : Serving(c)                      \* a backend in rotation serves
NoForcedElection == leader # Nobody                              \* the script never takes the etcd leader down
OneOutAtATime   == Cardinality(CP \ up) <= 1                     \* the script never has two control planes out
(* Bring every crashed machine back, change nothing else: etcd has its quorum again. No snapshot restore is needed. *)
NoRestoreNeeded == 2 * Cardinality(voters \cap up) > Cardinality(voters)
HintIsAccepted  == hint = "rerun" => EtcdWhole                   \* the printed way out passes the script's own pre-flight
FirstReplacementReachable == todo = CP => ApiReachable
=============================================================================
