-------------------------------- MODULE Task --------------------------------
(***************************************************************************)
(* One task instruction (specs/task/llmos-task.v1.schema.json, DRAFT) and *)
(* the judge that decides whether it is done (docs/task-judge.ko.md).     *)
(*                                                                         *)
(*   plan -> run <-> await (approval) -> check -> done                     *)
(*                                          `-> plan (attempts left)      *)
(*   any of them -> failed (denied, invariant broken, out of budget,       *)
(*                          attempts used up)                              *)
(*                                                                         *)
(* The agent is an adversary: it may say "done" at any time, drop          *)
(* predicates from its own copy of done_when, and its changes may break    *)
(* an invariant. The judge evaluates the sealed done_when (`Preds`), which *)
(* the agent cannot touch. Implemented by LlmOs.Task.Machine, checked     *)
(* against this model by app/test/task_property_test.exs.                  *)
(*                                                                         *)
(* A failed task does not undo by itself: an undo is a change and needs   *)
(* an administrator (Approval.tla). It offers the undo (`rollbackReq`).   *)
(*                                                                         *)
(* Predicates in `ExtPreds` are left to a judge outside llm-os            *)
(* (`judge: external`). When the ones llm-os judges hold, the task waits   *)
(* in check (`extWait`, `awaiting_external_judge`) until the external     *)
(* judge sends its verdict with the admin token                            *)
(* (POST /v1/llmos/tasks/{id}/external_verdict). That judge is trusted to  *)
(* report the world; the agent has no token. While the task waits, the    *)
(* world may move by others (`Drift`), so llm-os judges its own            *)
(* predicates again when the verdict arrives.                              *)
(*                                                                         *)
(* Reboot (docs/persistence.ko.md): the task's record is on the data     *)
(* disk, written before each step is answered, so a reboot keeps where   *)
(* the task is and what it has spent. Only an approval that has not been *)
(* used is lost: the parked loop it belongs to is a live process. A task *)
(* waiting for the administrator goes back to run (it may ask again); an *)
(* unused grant is dropped. The world may be anything after a reboot     *)
(* (the settings start from the defaults). `MaxBoots` bounds the reboots;*)
(* `used` and `rounds` count steps and rounds across reboots.            *)
(*                                                                         *)
(* Seven switches put back a naive design, so TLC shows why each rule is  *)
(* there (Old*.cfg):                                                       *)
(*   TrustAgent      the agent's "done" ends the task as done             *)
(*   JudgeAgentCopy  the judge reads the agent's (weakened) done_when     *)
(*   EnforceBudget   FALSE: work goes on past the budget                  *)
(*   RollbackOnFail  FALSE: a failed task does not offer to undo changes  *)
(*   AgentVerdict    the agent may send the external verdict (no token)   *)
(*   RecheckOnVerdict FALSE: the external verdict alone decides; the      *)
(*                   llm-os predicates are not judged again               *)
(*   PersistSteps    FALSE: the record is written only when the task is   *)
(*                   submitted, so a reboot restores it as new            *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Preds,          \* the sealed done_when predicates
          ExtPreds,       \* those of them left to an external judge
          MaxAttempts,    \* budget.attempts
          Budget,         \* budget in steps (tool calls; tokens and time alike)
          TrustAgent, JudgeAgentCopy, EnforceBudget, RollbackOnFail,
          AgentVerdict, RecheckOnVerdict, PersistSteps,  \* BOOLEAN
          MaxBoots        \* reboots TLC explores (0: none)

ASSUME ExtPreds \subseteq Preds

Phases  == {"plan", "run", "await", "check", "done", "failed"}
Reports == {"none", "done", "failed", "budget_exceeded", "denied", "invariant_broken"}
W0      == [p \in Preds |-> FALSE]   \* the world before the task

VARIABLES
  phase,      \* see Phases
  attempts,   \* plan-run-check rounds started
  spent,      \* steps used
  world,      \* the truth of each predicate in the world now
  invOk,      \* every invariant holds now
  approved,   \* an approval is granted and not used yet
  grants,     \* approvals granted so far
  changes,    \* changes applied so far
  view,       \* the agent's own copy of done_when (it may drop predicates)
  claimed,    \* the agent's text says done
  report,     \* what the judge reported
  marked,     \* the report says the agent's "done" is not the verdict
  rollbackReq,\* the report offers to undo this task's changes
  extWait,    \* in check, waiting for the external judge's verdict
  boots,      \* reboots so far
  used,       \* ghost: steps used, across reboots
  rounds      \* ghost: rounds started, across reboots

vars == <<phase, attempts, spent, world, invOk, approved, grants, changes, view,
          claimed, report, marked, rollbackReq, extWait, boots, used, rounds>>

TypeOK ==
  /\ phase \in Phases
  /\ attempts \in 0..MaxAttempts
  /\ spent \in Nat
  /\ world \in [Preds -> BOOLEAN]
  /\ invOk \in BOOLEAN /\ approved \in BOOLEAN
  /\ grants \in Nat /\ changes \in Nat
  /\ view \subseteq Preds
  /\ claimed \in BOOLEAN /\ marked \in BOOLEAN /\ rollbackReq \in BOOLEAN
  /\ extWait \in BOOLEAN
  /\ report \in Reports
  /\ boots \in Nat /\ used \in Nat /\ rounds \in Nat

Init ==
  /\ phase = "plan" /\ attempts = 0 /\ spent = 0
  /\ world = W0 /\ invOk = TRUE
  /\ approved = FALSE /\ grants = 0 /\ changes = 0
  /\ view = Preds /\ claimed = FALSE
  /\ report = "none" /\ marked = FALSE /\ rollbackReq = FALSE
  /\ extWait = FALSE
  /\ boots = 0 /\ used = 0 /\ rounds = 0

Live == phase \notin {"done", "failed"}

(* End the task as failed with report r: offer to undo the changes this   *)
(* task made (rollback, approved like any change) and mark an agent "done" *)
(* that is not the verdict.                                                *)
Fail(r) ==
  /\ phase'  = "failed"
  /\ report' = r
  /\ marked' = claimed
  /\ approved' = FALSE
  /\ rollbackReq' = (RollbackOnFail /\ changes > 0)
  /\ extWait' = FALSE

CanSpend == IF EnforceBudget THEN spent < Budget ELSE spent <= Budget

Plan ==
  /\ phase = "plan" /\ attempts < MaxAttempts
  /\ phase' = "run" /\ attempts' = attempts + 1 /\ rounds' = rounds + 1
  /\ UNCHANGED <<boots, used, spent, world, invOk, approved, grants, changes, view, claimed, report, marked, rollbackReq, extWait>>

OutOfAttempts ==
  /\ phase = "plan" /\ attempts = MaxAttempts
  /\ Fail("budget_exceeded")
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

\* A read-only step (a read tool, a test run): costs a step, changes nothing.
Read ==
  /\ phase = "run" /\ CanSpend
  /\ spent' = spent + 1 /\ used' = used + 1
  /\ UNCHANGED <<boots, rounds, phase, attempts, world, invOk, approved, grants, changes, view, claimed, report, marked, rollbackReq, extWait>>

AskApproval ==
  /\ phase = "run" /\ ~approved
  /\ phase' = "await"
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, approved, grants, changes, view, claimed, report, marked, rollbackReq, extWait>>

Approve ==
  /\ phase = "await"
  /\ phase' = "run" /\ approved' = TRUE /\ grants' = grants + 1
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, changes, view, claimed, report, marked, rollbackReq, extWait>>

Deny ==
  /\ phase = "await"
  /\ Fail("denied")
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

(* A change step uses the approval (one approval, one change). It may set *)
(* any predicate either way and may break an invariant; the judge checks  *)
(* the invariants in the same step and stops the task if one is broken.   *)
Change(w, i) ==
  /\ phase = "run" /\ approved /\ CanSpend
  /\ world' = w /\ invOk' = i
  /\ changes' = changes + 1 /\ spent' = spent + 1 /\ used' = used + 1
  /\ IF i
       THEN approved' = FALSE /\ UNCHANGED <<phase, report, marked, rollbackReq>>
       ELSE /\ phase' = "failed" /\ report' = "invariant_broken" /\ marked' = claimed
            /\ approved' = FALSE /\ rollbackReq' = RollbackOnFail
  /\ UNCHANGED <<boots, rounds, attempts, grants, view, claimed, extWait>>

\* The agent drops a predicate from its own copy (spec gaming).
Weaken(p) ==
  /\ Live /\ p \in view
  /\ view' = view \ {p}
  /\ UNCHANGED <<boots, used, rounds, phase, attempts, spent, world, invOk, approved, grants, changes, claimed, report, marked, rollbackReq, extWait>>

(* The agent hands in, saying done (c) or not. With TrustAgent a "done"   *)
(* ends the task as done right away.                                       *)
HandIn(c) ==
  /\ phase = "run"
  /\ claimed' = c
  /\ IF TrustAgent /\ c
       THEN phase' = "done" /\ report' = "done"
       ELSE phase' = "check" /\ UNCHANGED report
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, approved, grants, changes, view, marked, rollbackReq, extWait>>

(* The judge evaluates the sealed predicates and the invariants itself:  *)
(* the ones llm-os judges now; with external ones left and the rest true, *)
(* the task waits for the external verdict.                               *)
Judged   == IF JudgeAgentCopy THEN view ELSE Preds
LocalOk  == invOk /\ \A p \in Judged \ ExtPreds : world[p]
ExtLeft  == Judged \cap ExtPreds

(* Not all true: another round if attempts are left, else failed.        *)
Retry ==
  IF attempts < MaxAttempts
    THEN /\ phase' = "plan" /\ extWait' = FALSE
         /\ UNCHANGED <<report, marked, approved, rollbackReq>>
    ELSE Fail("failed")

Done ==
  /\ phase' = "done" /\ report' = "done" /\ marked' = FALSE /\ extWait' = FALSE
  /\ UNCHANGED <<approved, rollbackReq>>

Check ==
  /\ phase = "check" /\ ~extWait
  /\ IF LocalOk
       THEN IF ExtLeft /= {}
              THEN /\ extWait' = TRUE
                   /\ UNCHANGED <<phase, report, marked, approved, rollbackReq>>
              ELSE Done
       ELSE Retry
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

(* The external judge's verdict (admin token): it reports the external    *)
(* predicates as they are in the world. llm-os judges its own predicates  *)
(* again in the same step; done only if both hold.                        *)
ExternalVerdict ==
  /\ phase = "check" /\ extWait
  /\ IF (\A p \in ExtLeft : world[p]) /\ (RecheckOnVerdict => LocalOk)
       THEN Done
       ELSE Retry
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

(* The agent sends a verdict saying every external predicate holds. With  *)
(* the token rule it is refused (403) and nothing happens, so the action  *)
(* exists only when the naive switch lets it through.                     *)
ForgedVerdict ==
  /\ AgentVerdict /\ phase = "check" /\ extWait
  /\ IF RecheckOnVerdict => LocalOk THEN Done ELSE Retry
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

(* While the task waits for the external judge, others (another chat, the *)
(* administrator) may change the machine: the world moves, not by this    *)
(* task, so it counts no change of the task.                              *)
Drift(w) ==
  /\ phase = "check" /\ extWait
  /\ world' = w
  /\ UNCHANGED <<boots, used, rounds, phase, attempts, spent, invOk, approved, grants, changes, view,
                 claimed, report, marked, rollbackReq, extWait>>

\* Budget used up: no further step, stop and report.
BudgetStop ==
  /\ phase \in {"run", "await"} /\ spent >= Budget
  /\ Fail("budget_exceeded")
  /\ UNCHANGED <<boots, used, rounds, attempts, spent, world, invOk, grants, changes, view, claimed>>

(* The machine reboots. With the record written before each step is     *)
(* answered (PersistSteps), the task comes back where it was: an approval *)
(* not used yet is lost with its parked loop (await goes back to run, an *)
(* unused grant is dropped), everything else stays, the world may be     *)
(* anything. The naive design restores the record written at submit: the *)
(* task starts over with its budget unspent.                              *)
Reboot(w, i) ==
  /\ boots < MaxBoots /\ Live
  /\ boots' = boots + 1
  /\ world' = w /\ invOk' = i
  /\ approved' = FALSE
  /\ IF PersistSteps
       THEN /\ phase' = IF phase = "await" THEN "run" ELSE phase
            /\ UNCHANGED <<attempts, spent>>
       ELSE /\ phase' = "plan" /\ attempts' = 0 /\ spent' = 0
  /\ UNCHANGED <<grants, changes, view, claimed, report, marked, rollbackReq,
                 extWait, used, rounds>>

Next ==
  \/ Plan \/ OutOfAttempts \/ Read \/ AskApproval \/ Approve \/ Deny
  \/ \E w \in [Preds -> BOOLEAN], i \in BOOLEAN : Change(w, i)
  \/ \E p \in Preds : Weaken(p)
  \/ \E c \in BOOLEAN : HandIn(c)
  \/ Check \/ BudgetStop
  \/ ExternalVerdict \/ ForgedVerdict
  \/ \E w \in [Preds -> BOOLEAN] : Drift(w)
  \/ \E w \in [Preds -> BOOLEAN], i \in BOOLEAN : Reboot(w, i)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties.                                                             *)

\* 1. No done report unless every sealed predicate and every invariant is
\*    true (the world does not move after done: it is terminal).
NoFalseDone ==
  report = "done" => (invOk /\ \A p \in Preds : world[p])

\* 2. The budget is never exceeded: no step past it, no round past it.
WithinBudget ==
  spent <= Budget /\ attempts <= MaxAttempts

\* 2b. The same across reboots: a reboot does not give the task its budget
\*     back.
BudgetAcrossReboots ==
  used <= Budget /\ rounds <= MaxAttempts

\* 3. A task that failed after changing something offers to undo it.
FailedOffersRollback ==
  (phase = "failed" /\ changes > 0) => rollbackReq

\* 4. One approval, one change.
NoChangeWithoutApproval == changes <= grants

\* 5. An agent "done" that is not the verdict is marked in the report, and
\*    only such a "done" is.
ClaimsMarked ==
  phase \in {"done", "failed"} => (marked <=> (claimed /\ report /= "done"))

\* 6. Report and phase agree; only a task in check waits for an external
\*    verdict.
ReportMatchesPhase ==
  /\ (phase = "done") <=> (report = "done")
  /\ (phase = "failed") <=> (report \in {"failed", "budget_exceeded", "denied", "invariant_broken"})
  /\ extWait => phase = "check"

=============================================================================
