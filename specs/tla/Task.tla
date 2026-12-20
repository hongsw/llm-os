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
(* the agent cannot touch. Nothing here is implemented yet; the model      *)
(* fixes what an implementation must keep.                                 *)
(*                                                                         *)
(* Four switches put back a naive design, so TLC shows why each rule is   *)
(* there (Old*.cfg):                                                       *)
(*   TrustAgent      the agent's "done" ends the task as done             *)
(*   JudgeAgentCopy  the judge reads the agent's (weakened) done_when     *)
(*   EnforceBudget   FALSE: work goes on past the budget                  *)
(*   RollbackOnFail  FALSE: a failed task leaves its changes in place      *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Preds,          \* the sealed done_when predicates
          MaxAttempts,    \* budget.attempts
          Budget,         \* budget in steps (tool calls; tokens and time alike)
          TrustAgent, JudgeAgentCopy, EnforceBudget, RollbackOnFail  \* BOOLEAN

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
  rolledBack

vars == <<phase, attempts, spent, world, invOk, approved, grants, changes, view,
          claimed, report, marked, rolledBack>>

TypeOK ==
  /\ phase \in Phases
  /\ attempts \in 0..MaxAttempts
  /\ spent \in Nat
  /\ world \in [Preds -> BOOLEAN]
  /\ invOk \in BOOLEAN /\ approved \in BOOLEAN
  /\ grants \in Nat /\ changes \in Nat
  /\ view \subseteq Preds
  /\ claimed \in BOOLEAN /\ marked \in BOOLEAN /\ rolledBack \in BOOLEAN
  /\ report \in Reports

Init ==
  /\ phase = "plan" /\ attempts = 0 /\ spent = 0
  /\ world = W0 /\ invOk = TRUE
  /\ approved = FALSE /\ grants = 0 /\ changes = 0
  /\ view = Preds /\ claimed = FALSE
  /\ report = "none" /\ marked = FALSE /\ rolledBack = FALSE

Live == phase \notin {"done", "failed"}

(* End the task as failed with report r: undo the changes this task made  *)
(* (rollback.strategy) and mark an agent "done" that is not the verdict.  *)
Fail(r) ==
  /\ phase'  = "failed"
  /\ report' = r
  /\ marked' = claimed
  /\ IF RollbackOnFail /\ changes > 0
       THEN world' = W0 /\ invOk' = TRUE /\ rolledBack' = TRUE
       ELSE UNCHANGED <<world, invOk, rolledBack>>

CanSpend == IF EnforceBudget THEN spent < Budget ELSE spent <= Budget

Plan ==
  /\ phase = "plan" /\ attempts < MaxAttempts
  /\ phase' = "run" /\ attempts' = attempts + 1
  /\ UNCHANGED <<spent, world, invOk, approved, grants, changes, view, claimed, report, marked, rolledBack>>

OutOfAttempts ==
  /\ phase = "plan" /\ attempts = MaxAttempts
  /\ Fail("budget_exceeded")
  /\ UNCHANGED <<attempts, spent, approved, grants, changes, view, claimed>>

\* A read-only step (a read tool, a test run): costs a step, changes nothing.
Read ==
  /\ phase = "run" /\ CanSpend
  /\ spent' = spent + 1
  /\ UNCHANGED <<phase, attempts, world, invOk, approved, grants, changes, view, claimed, report, marked, rolledBack>>

AskApproval ==
  /\ phase = "run" /\ ~approved
  /\ phase' = "await"
  /\ UNCHANGED <<attempts, spent, world, invOk, approved, grants, changes, view, claimed, report, marked, rolledBack>>

Approve ==
  /\ phase = "await"
  /\ phase' = "run" /\ approved' = TRUE /\ grants' = grants + 1
  /\ UNCHANGED <<attempts, spent, world, invOk, changes, view, claimed, report, marked, rolledBack>>

Deny ==
  /\ phase = "await"
  /\ Fail("denied")
  /\ UNCHANGED <<attempts, spent, approved, grants, changes, view, claimed>>

(* A change step uses the approval (one approval, one change). It may set *)
(* any predicate either way and may break an invariant.                    *)
Change(w, i) ==
  /\ phase = "run" /\ approved /\ CanSpend
  /\ world' = w /\ invOk' = i
  /\ approved' = FALSE /\ changes' = changes + 1 /\ spent' = spent + 1
  /\ UNCHANGED <<phase, attempts, grants, view, claimed, report, marked, rolledBack>>

\* The agent drops a predicate from its own copy (spec gaming).
Weaken(p) ==
  /\ Live /\ p \in view
  /\ view' = view \ {p}
  /\ UNCHANGED <<phase, attempts, spent, world, invOk, approved, grants, changes, claimed, report, marked, rolledBack>>

(* The agent hands in, saying done (c) or not. With TrustAgent a "done"   *)
(* ends the task as done right away.                                       *)
HandIn(c) ==
  /\ phase = "run"
  /\ claimed' = c
  /\ IF TrustAgent /\ c
       THEN phase' = "done" /\ report' = "done"
       ELSE phase' = "check" /\ UNCHANGED report
  /\ UNCHANGED <<attempts, spent, world, invOk, approved, grants, changes, view, marked, rolledBack>>

\* The judge evaluates the sealed predicates and the invariants itself.
Judged == IF JudgeAgentCopy THEN view ELSE Preds
AllTrue == invOk /\ \A p \in Judged : world[p]

Check ==
  /\ phase = "check"
  /\ IF AllTrue
       THEN /\ phase' = "done" /\ report' = "done" /\ marked' = FALSE
            /\ UNCHANGED <<world, invOk, rolledBack>>
       ELSE IF attempts < MaxAttempts
         THEN /\ phase' = "plan"
              /\ UNCHANGED <<world, invOk, report, marked, rolledBack>>
         ELSE Fail("failed")
  /\ UNCHANGED <<attempts, spent, approved, grants, changes, view, claimed>>

\* The judge's invariant check after each change stops the task at once.
InvariantBroken ==
  /\ phase \in {"run", "await", "check"} /\ ~invOk
  /\ Fail("invariant_broken")
  /\ UNCHANGED <<attempts, spent, approved, grants, changes, view, claimed>>

\* Budget used up: no further step, stop and report.
BudgetStop ==
  /\ phase \in {"run", "await"} /\ spent >= Budget
  /\ Fail("budget_exceeded")
  /\ UNCHANGED <<attempts, spent, approved, grants, changes, view, claimed>>

Next ==
  \/ Plan \/ OutOfAttempts \/ Read \/ AskApproval \/ Approve \/ Deny
  \/ \E w \in [Preds -> BOOLEAN], i \in BOOLEAN : Change(w, i)
  \/ \E p \in Preds : Weaken(p)
  \/ \E c \in BOOLEAN : HandIn(c)
  \/ Check \/ InvariantBroken \/ BudgetStop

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

\* 3. A task that did not finish leaves nothing it changed behind, and the
\*    invariants hold again.
FailedIsClean ==
  phase = "failed" => (invOk /\ (changes > 0 => world = W0))

\* 4. One approval, one change.
NoChangeWithoutApproval == changes <= grants

\* 5. An agent "done" that is not the verdict is marked in the report, and
\*    only such a "done" is.
ClaimsMarked ==
  phase \in {"done", "failed"} => (marked <=> (claimed /\ report /= "done"))

\* 6. Report and phase agree.
ReportMatchesPhase ==
  /\ (phase = "done") <=> (report = "done")
  /\ (phase = "failed") <=> (report \in {"failed", "budget_exceeded", "denied", "invariant_broken"})

=============================================================================
