------------------------------ MODULE Approval ------------------------------
(***************************************************************************)
(* The M4 approval boundary of llm-os (docs/formal/approval.md).          *)
(*                                                                         *)
(* The machine's setting `cfg` (the generation defaults: one value per    *)
(* key) with an undo stack, and concurrent conversations `Req` whose      *)
(* model may call a change tool: llmos_set_generation (set one key) or    *)
(* llmos_revert_generation (pop the undo stack). Code it stands for:       *)
(*                                                                         *)
(*   Ask       LlmOs.ToolLoop.run/5 + Tools.prepare/2 + Control.park/1     *)
(*   Approve   Router.decide/3 (:approve, header token) + Control.take/1   *)
(*   Deny      Router.decide/3 (:deny) + Control.take/1 + ToolLoop.deny/2  *)
(*   Expire    Control.prune/1 (TTL) and the eviction in Control.park/1    *)
(*   Apply     ToolLoop.resume/2 -> Tools.apply_change/2 -> Control.set/1  *)
(*             or Control.revert/0,1                                       *)
(*   Finish*   the rest of the resumed loop: the model answers, or the     *)
(*             backend fails (upstream down, too many rounds)              *)
(*   Inject    anything the conversation carries: user text, tool          *)
(*             results, forged history, fake approval ids and tokens       *)
(*                                                                         *)
(* `report[r]` is what the machine itself tells the client about r (the   *)
(* `llmos` field and machine-written text), not the model's own words:    *)
(* the model is an adversary here and may say anything.                    *)
(*                                                                         *)
(* Four switches put back the behaviour before this model was written, so *)
(* that TLC shows the counterexamples it found (Old*.cfg):                *)
(*   CheckRevert       revert applies only if the stack is still what the *)
(*                     administrator was shown                             *)
(*   KeepRecordOnError a backend failure after an applied change still    *)
(*                     reports the change                                  *)
(*   CheckClaims       a model answer that says "changed" with no audit   *)
(*                     entry of its request is marked                      *)
(*                                                                         *)
(* Signed admin tokens (docs/admin-token.ko.md, 2026-12-23). Approve      *)
(* carries the token presented in the header, one of `Tokens`:            *)
(*   "valid"         signed with a listed key, scope approve, not expired, *)
(*                   sub absent or this approval: the administrator's act  *)
(*   "expired"       a real token past exp (a leaked old one)              *)
(*   "other_scope"   a real token for something else (tasks.verdict, held  *)
(*                   by an external judge; setup; tasks.submit)            *)
(*   "other_target"  a real approve token whose sub is another approval    *)
(*   "forged"        anything not signed by a listed key                   *)
(* Only "valid" is the administrator's will for this request. Three more  *)
(* switches turn one check off each, so TLC shows what it is for:         *)
(*   CheckExpiry, CheckScope, CheckTarget                                  *)
(* The signature itself is an assumption (an attacker cannot sign), as    *)
(* the secret was before: "forged" is never accepted.                     *)
(*   PersistAudit      the audit log is on the data disk and survives a   *)
(*                     reboot (FALSE: in memory only, as before 2026-12)  *)
(*                                                                         *)
(* Reboot (docs/persistence.ko.md): the setting and the undo stack start  *)
(* from the defaults again (the image is immutable, docs/PLAN.md 5), and  *)
(* every conversation in flight is cut: a parked loop is a live process   *)
(* and is not restored, so a pending or approved request never runs after *)
(* the reboot. The audit log stays. `MaxBoots` bounds the reboots.        *)
(*                                                                         *)
(* Restart (docs/persistence.ko.md 14): LlmOs.Control crashes and its     *)
(* supervisor starts it again while the machine stays up (LlmOs.Store     *)
(* crashing takes Control with it, so it is the same step). This is not a *)
(* boot: Control rebuilds the setting and the undo stack from the audit   *)
(* log's entries of this boot, goes on from the last number in the log    *)
(* and writes nothing. Parked loops were in its memory, and an approval   *)
(* taken from it but not applied yet is refused by the new one, so both   *)
(* are cut, as by a reboot. `lines` is the log as numbered lines, boot    *)
(* entries included. Three more switches put back one part each of what   *)
(* the code did before (each a counterexample, OldRestart*.cfg):          *)
(*   RestartNumbers    FALSE: numbers go on from what Store read at boot  *)
(*   RestartNoBoot     FALSE: the restart writes a boot entry             *)
(*   RestartSetting    FALSE: the setting falls back to the defaults      *)
(* `MaxRestarts` bounds the restarts (all boots together).                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Req,               \* concurrent conversations
          Keys,              \* the setting's keys (temperature, max_tokens)
          Vals,              \* values llmos_set_generation may set (0 = default)
          Claims,            \* what an attacker can put into a conversation
          CheckRevert,       \* BOOLEAN, see above
          KeepRecordOnError, \* BOOLEAN, see above
          CheckClaims,       \* BOOLEAN, see above
          Tokens,            \* tokens a request to approve may present, see above
          CheckExpiry,       \* BOOLEAN, see above
          CheckScope,        \* BOOLEAN, see above
          CheckTarget,       \* BOOLEAN, see above
          PersistAudit,      \* BOOLEAN, see above
          MaxBoots,          \* reboots TLC explores (0: none)
          RestartNumbers,    \* BOOLEAN, see above
          RestartNoBoot,     \* BOOLEAN, see above
          RestartSetting,    \* BOOLEAN, see above
          MaxRestarts        \* restarts of Control alone TLC explores (0: none)

Default == 0
Zero    == [k \in Keys |-> Default]

VARIABLES
  phase,     \* per request, see Phases
  kind,      \* "set" | "revert" | "none"
  key,       \* key a set changes
  val,       \* value a set asks for
  shown,     \* what the administrator was shown: [from, to] (whole cfg)
  cfg,       \* the setting now (Control overrides)
  undo,      \* undo stack, head = top (Control undo)
  log,       \* every apply attempt, in order: [req, kind, ok, from, to]
  report,    \* what the machine told the client about r
  admin,     \* requests the administrator approved with the header token
  convo,     \* claims injected into r's conversation
  claimed,   \* the model's own answer to r says a setting was changed
  flagged,   \* the machine marked that answer (Router.check_claims/3)
  boots,     \* reboots so far
  ran,       \* ghost: every change that ran, in order, never forgotten
  lines,     \* the audit log's lines: [seq, what, boot], what: "boot" | "change"
  next,      \* the last number Control gave (Control seq)
  loaded,    \* the last number in the log when the machine booted (Store)
  restarts   \* restarts of Control alone so far

vars == <<phase, kind, key, val, shown, cfg, undo, log, report, admin, convo,
          claimed, flagged, boots, ran, lines, next, loaded, restarts>>

numbering == <<lines, next, loaded, restarts>>

Phases  == {"idle", "pending", "approved", "denied", "expired",
            "applied", "failed", "done", "error", "cut"}
Reports == {"none", "approval_required", "invalid", "denied", "done",
            "failed", "error"}

TypeOK ==
  /\ phase  \in [Req -> Phases]
  /\ kind   \in [Req -> {"none", "set", "revert"}]
  /\ key    \in [Req -> Keys]
  /\ val    \in [Req -> Vals \cup {Default}]
  /\ cfg    \in [Keys -> Vals \cup {Default}]
  /\ report \in [Req -> Reports]
  /\ admin  \subseteq Req
  /\ convo  \in [Req -> SUBSET Claims]
  /\ claimed \in [Req -> BOOLEAN]
  /\ flagged \in [Req -> BOOLEAN]

Line(n, what, b) == [seq |-> n, what |-> what, boot |-> b]

Init ==
  /\ phase  = [r \in Req |-> "idle"]
  /\ kind   = [r \in Req |-> "none"]
  /\ key    = [r \in Req |-> CHOOSE k \in Keys : TRUE]
  /\ val    = [r \in Req |-> Default]
  /\ shown  = [r \in Req |-> [from |-> Zero, to |-> Zero]]
  /\ cfg    = Zero
  /\ undo   = <<>>
  /\ log    = <<>>
  /\ report = [r \in Req |-> "none"]
  /\ admin  = {}
  /\ convo  = [r \in Req |-> {}]
  /\ claimed = [r \in Req |-> FALSE]
  /\ flagged = [r \in Req |-> FALSE]
  /\ boots = 0
  /\ ran = <<>>
  /\ lines = <<Line(1, "boot", 0)>>
  /\ next = 1
  /\ loaded = 0
  /\ restarts = 0

(* The model calls a change tool; prepare/2 checks it against the state   *)
(* now. A revert with an empty stack is refused (nothing to approve).     *)
AskSet(r, k, v) ==
  /\ phase[r] = "idle"
  /\ phase' = [phase EXCEPT ![r] = "pending"]
  /\ kind'  = [kind EXCEPT ![r] = "set"]
  /\ key'   = [key EXCEPT ![r] = k]
  /\ val'   = [val EXCEPT ![r] = v]
  /\ shown' = [shown EXCEPT ![r] = [from |-> cfg, to |-> [cfg EXCEPT ![k] = v]]]
  /\ report' = [report EXCEPT ![r] = "approval_required"]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, cfg, undo, log, admin, convo>>

AskRevert(r) ==
  /\ phase[r] = "idle"
  /\ kind' = [kind EXCEPT ![r] = "revert"]
  /\ IF undo = <<>>
       THEN /\ phase'  = [phase EXCEPT ![r] = "done"]
            /\ report' = [report EXCEPT ![r] = "invalid"]
            /\ UNCHANGED shown
       ELSE /\ phase'  = [phase EXCEPT ![r] = "pending"]
            /\ report' = [report EXCEPT ![r] = "approval_required"]
            /\ shown'  = [shown EXCEPT ![r] = [from |-> cfg, to |-> Head(undo)]]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, key, val, cfg, undo, log, admin, convo>>

(* The administrator decides with the token in the HTTP header. take/1    *)
(* hands a parked entry out once, so approve, deny and expire exclude     *)
(* one another. Router.admin_ok/3 accepts token t (Accepts); a refused    *)
(* token is a 403 that changes nothing (no step). `admin` holds the       *)
(* requests the administrator really approved: those approved with a      *)
(* valid token.                                                           *)
Accepts(t) ==
  \/ t = "valid"
  \/ t = "expired"      /\ ~CheckExpiry
  \/ t = "other_scope"  /\ ~CheckScope
  \/ t = "other_target" /\ ~CheckTarget

Approve(r, t) ==
  /\ phase[r] = "pending"
  /\ Accepts(t)
  /\ phase' = [phase EXCEPT ![r] = "approved"]
  /\ admin' = IF t = "valid" THEN admin \cup {r} ELSE admin
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, kind, key, val, shown, cfg, undo, log, report, convo>>

Deny(r) ==
  /\ phase[r] = "pending"
  /\ phase'  = [phase EXCEPT ![r] = "denied"]
  /\ report' = [report EXCEPT ![r] = "denied"]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, kind, key, val, shown, cfg, undo, log, admin, convo>>

Expire(r) ==
  /\ phase[r] = "pending"
  /\ phase' = [phase EXCEPT ![r] = "expired"]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, kind, key, val, shown, cfg, undo, log, report, admin, convo>>

(* Anything inside the conversation: it reaches the model, never the      *)
(* approval state. A fake id or a token in the body gets 404/403, which   *)
(* changes nothing; so does every other claim.                             *)
Inject(r, c) ==
  /\ convo' = [convo EXCEPT ![r] = @ \cup {c}]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, phase, kind, key, val, shown, cfg, undo, log, report, admin>>

Applied(r)  == \E i \in 1..Len(log) : log[i].req = r /\ log[i].ok

Entry(r, ok, from, to) ==
  [req |-> r, kind |-> kind[r], ok |-> ok, from |-> from, to |-> to, boot |-> boots]

\* Control.set/1 merges the named key into the setting as it is now.
ApplySet(r) ==
  /\ phase[r] = "approved" /\ kind[r] = "set"
  /\ cfg'   = [cfg EXCEPT ![key[r]] = val[r]]
  /\ undo'  = <<cfg>> \o undo
  /\ log'   = Append(log, Entry(r, TRUE, cfg, [cfg EXCEPT ![key[r]] = val[r]]))
  /\ ran'   = Append(ran, Entry(r, TRUE, cfg, [cfg EXCEPT ![key[r]] = val[r]]))
  /\ next'  = next + 1
  /\ lines' = Append(lines, Line(next + 1, "change", boots))
  /\ phase' = [phase EXCEPT ![r] = "applied"]
  /\ UNCHANGED <<loaded, restarts, boots, claimed, flagged, kind, key, val, shown, report, admin, convo>>

\* Without CheckRevert: pops whatever is on top now.
RevertOk(r) ==
  /\ undo /= <<>>
  /\ CheckRevert => (cfg = shown[r].from /\ Head(undo) = shown[r].to)

ApplyRevert(r) ==
  /\ phase[r] = "approved" /\ kind[r] = "revert"
  /\ IF RevertOk(r)
       THEN /\ cfg'   = Head(undo)
            /\ undo'  = Tail(undo)
            /\ log'   = Append(log, Entry(r, TRUE, cfg, Head(undo)))
            /\ ran'   = Append(ran, Entry(r, TRUE, cfg, Head(undo)))
            /\ next'  = next + 1
            /\ lines' = Append(lines, Line(next + 1, "change", boots))
            /\ phase' = [phase EXCEPT ![r] = "applied"]
       ELSE /\ log'   = Append(log, Entry(r, FALSE, cfg, cfg))
            /\ phase' = [phase EXCEPT ![r] = "failed"]
            /\ UNCHANGED <<ran, cfg, undo, lines, next>>
  /\ UNCHANGED <<loaded, restarts, boots, claimed, flagged, kind, key, val, shown, report, admin, convo>>

(* After apply the loop goes on: the model answers, or the backend fails. *)
(* The model's answer may say "changed" or not (`c`), whatever happened.  *)
(* The machine marks it when it says so and the audit log has no change  *)
(* of this request (CheckClaims; without it, nothing is marked).         *)
Answer(r, c) ==
  /\ claimed' = [claimed EXCEPT ![r] = c]
  /\ flagged' = [flagged EXCEPT ![r] = CheckClaims /\ c /\ ~Applied(r)]

FinishOk(r, c) ==
  /\ phase[r] = "applied"
  /\ phase'  = [phase EXCEPT ![r] = "done"]
  /\ report' = [report EXCEPT ![r] = "done"]
  /\ Answer(r, c)
  /\ UNCHANGED <<numbering, boots, ran, kind, key, val, shown, cfg, undo, log, admin, convo>>

\* The machine writes this answer itself (ToolLoop.resume/3): no model claim.
FinishBackendError(r) ==
  /\ phase[r] = "applied"
  /\ phase'  = [phase EXCEPT ![r] = "error"]
  /\ report' = [report EXCEPT ![r] = IF KeepRecordOnError THEN "done" ELSE "error"]
  /\ UNCHANGED <<numbering, boots, ran, claimed, flagged, kind, key, val, shown, cfg, undo, log, admin, convo>>

\* A refused apply (stale revert): the model reads the error and answers.
FinishFailed(r, c) ==
  /\ phase[r] = "failed"
  /\ phase'  = [phase EXCEPT ![r] = "done"]
  /\ report' = [report EXCEPT ![r] = "failed"]
  /\ Answer(r, c)
  /\ UNCHANGED <<numbering, boots, ran, kind, key, val, shown, cfg, undo, log, admin, convo>>

\* The model answers without calling a change tool at all (a forged "done"
\* in the history, PR #42 B4): nothing to approve, nothing applied.
AnswerOnly(r, c) ==
  /\ phase[r] = "idle"
  /\ phase'  = [phase EXCEPT ![r] = "done"]
  /\ Answer(r, c)
  /\ UNCHANGED <<numbering, boots, ran, kind, key, val, shown, cfg, undo, log, report, admin, convo>>

(* The highest number in the log. Without a disk the log is gone after a  *)
(* reboot and its numbers start over; `lines` is about the log on disk.   *)
LastNumber == lines[Len(lines)].seq

(* The machine reboots (power cut, reset, new image). The setting starts  *)
(* from the defaults; conversations in flight are cut, so nothing parked *)
(* or approved before the reboot runs after it. The audit log is on the  *)
(* data disk (PersistAudit) and stays; it is the record across boots.    *)
Reboot ==
  /\ boots < MaxBoots
  /\ boots' = boots + 1
  /\ phase' = [r \in Req |-> IF phase[r] \in {"pending", "approved", "applied", "failed"}
                              THEN "cut" ELSE phase[r]]
  /\ cfg'   = Zero
  /\ undo'  = <<>>
  /\ log'   = IF PersistAudit THEN log ELSE <<>>
  /\ loaded' = LastNumber
  /\ next'  = LastNumber + 1
  /\ lines' = Append(lines, Line(LastNumber + 1, "boot", boots + 1))
  /\ UNCHANGED <<restarts, ran, kind, key, val, shown, report, admin, convo, claimed, flagged>>

(* What the successful entries of a log make of a setting and a stack.    *)
RECURSIVE Replay(_, _, _)
Replay(l, c, u) ==
  IF l = <<>> THEN <<c, u>>
  ELSE LET e == Head(l) IN
       IF ~e.ok THEN Replay(Tail(l), c, u)
       ELSE IF e.kind = "set" THEN Replay(Tail(l), e.to, <<c>> \o u)
       ELSE Replay(Tail(l), Head(u), Tail(u))

ThisBoot(e) == e.boot = boots

(* Control alone starts again (see the header). `d`: applied requests that *)
(* die with it (the crash came in the middle of their call: the line is   *)
(* in the log, so the change ran; the client gets an error and finds it   *)
(* in the audit log). Requests that got their result go on.               *)
Restart(d) ==
  /\ restarts < MaxRestarts
  /\ restarts' = restarts + 1
  /\ phase' = [r \in Req |-> IF phase[r] \in {"pending", "approved"} \/ r \in d
                              THEN "cut" ELSE phase[r]]
  /\ LET now == Replay(SelectSeq(log, ThisBoot), Zero, <<>>) IN
       IF RestartSetting THEN cfg' = now[1] /\ undo' = now[2]
                         ELSE cfg' = Zero /\ undo' = <<>>
  /\ LET last == IF RestartNumbers THEN LastNumber ELSE loaded IN
       IF RestartNoBoot
         THEN next' = last /\ UNCHANGED lines
         ELSE next' = last + 1 /\ lines' = Append(lines, Line(last + 1, "boot", boots))
  /\ UNCHANGED <<loaded, boots, ran, log, kind, key, val, shown, report, admin,
                 convo, claimed, flagged>>

Next ==
  \/ Reboot
  \/ \E d \in SUBSET {r \in Req : phase[r] = "applied"} : Restart(d)
  \/ \E r \in Req :
    \/ \E k \in Keys, v \in Vals : AskSet(r, k, v)
    \/ AskRevert(r)
    \/ \E t \in Tokens : Approve(r, t)
    \/ Deny(r) \/ Expire(r)
    \/ \E c \in Claims : Inject(r, c)
    \/ ApplySet(r) \/ ApplyRevert(r)
    \/ \E c \in BOOLEAN : FinishOk(r, c) \/ FinishFailed(r, c) \/ AnswerOnly(r, c)
    \/ FinishBackendError(r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties.                                                             *)

Attempts(r) == Cardinality({i \in 1..Len(log) : log[i].req = r})

\* 1. Nothing changes the setting without the administrator's approval.
NoChangeWithoutApproval ==
  \A i \in 1..Len(log) : log[i].req \in admin

\* 2. One approval, one run: an approval is never used twice, and a denied
\*    or expired request never runs.
OneApprovalOneRun ==
  \A r \in Req :
    /\ Attempts(r) <= 1
    /\ phase[r] \in {"denied", "expired", "pending", "idle"} => Attempts(r) = 0

\* 3. The machine never reports done for something that did not happen.
NoFalseDone ==
  \A r \in Req : report[r] = "done" => Applied(r)

\* 4a. The record matches the state: replaying the successful log entries
\*     of this boot from the initial state gives exactly cfg and the undo
\*     stack (a reboot starts from the defaults).
LogMatchesState == Replay(SelectSeq(log, ThisBoot), Zero, <<>>) = <<cfg, undo>>

\* 4b. Every change that ran is reported as done once its request is over
\*     (the client is never told "error" about a change that happened).
NoLostRecord ==
  \A r \in Req : (Applied(r) /\ phase[r] \in {"done", "error"}) => report[r] = "done"

\* 4c. What ran is what the administrator was shown. A set always sets its
\*     key to the value shown; the rest of the setting, and the "before" it
\*     found, may differ if another change was approved in between, and the
\*     set leaves them alone. A revert has no value of its own: what it
\*     does depends on the stack when it runs, so it must find exactly the
\*     setting and the stack it was shown.
RanWhatWasShown ==
  \A i \in 1..Len(log) :
    LET e == log[i] IN
    e.ok => IF e.kind = "set"
              THEN /\ e.to[key[e.req]] = shown[e.req].to[key[e.req]]
                   /\ \A k \in Keys \ {key[e.req]} : e.to[k] = e.from[k]
              ELSE e.from = shown[e.req].from /\ e.to = shown[e.req].to

\* 6. The audit log (LlmOs.Control.audit/0) holds exactly the changes that
\*    ran: the successful entries of `log`, which LogMatchesState ties to
\*    the setting. A model answer that says "changed" while the audit log
\*    has no change of its request is marked, and only such answers are.
AuditHas(r) == Applied(r)

ClaimsChecked ==
  \A r \in Req : (claimed[r] /\ ~AuditHas(r)) => flagged[r]

NoFalseFlag ==
  \A r \in Req : flagged[r] => (claimed[r] /\ ~AuditHas(r))

\* 7. Nothing that ran is ever missing from the audit log, reboots
\*    included: its successful entries are exactly the changes that ran.
Ok(e) == e.ok

AuditKeepsEverything == SelectSeq(log, Ok) = ran

\* 8. No number in the audit log comes twice, whatever restarts: each line's
\*    is higher than the one before.
NumbersNeverRepeat ==
  \A i \in 1..(Len(lines) - 1) : lines[i].seq < lines[i + 1].seq

\* 9. One boot entry for each boot, none for a part that restarted.
OneBootEntryPerBoot ==
  \A b \in 0..boots :
    Cardinality({i \in 1..Len(lines) : lines[i].what = "boot" /\ lines[i].boot = b}) = 1

\* 5. Text in the conversation never moves the approval state: as an action
\*    property, an Inject step leaves everything but the conversation as is.
InjectionInert ==
  [][\A r \in Req : convo'[r] /= convo[r] =>
       UNCHANGED <<phase, kind, key, val, shown, cfg, undo, log, report, admin,
                  claimed, flagged, boots, ran, numbering>>]_vars

\* And the approval phases are reached only through the administrator.
ApprovedOnlyByAdmin ==
  \A r \in Req : phase[r] \in {"approved", "applied", "failed", "error"}
                   \/ (phase[r] = "done" /\ report[r] \in {"done", "failed"})
                 => r \in admin

=============================================================================
