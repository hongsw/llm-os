------------------------------ MODULE Pressure ------------------------------
(***************************************************************************)
(* The tool-turn rule and the audit rule of the memory pressure contract  *)
(* (app/priv/schemas/llmos-pressure.v1.schema.json, DRAFT;               *)
(* docs/memory-pressure.ko.md).                                           *)
(*                                                                         *)
(* The Manager sends directives at any time; they arrive while the Engine *)
(* is in some turn and are applied later, at the Engine's next safe point *)
(* (between two decode steps). Meanwhile the turn may change: the model   *)
(* emits a tool call (chat -> tool), the call waits for the administrator *)
(* (tool -> await), the administrator answers (await -> tool), the model  *)
(* answers in words (tool -> chat), or a new turn starts.                 *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   - KV is compressed only on a chat turn; on a tool turn or a turn     *)
(*     awaiting approval the directive is refused (reason tool_turn). The *)
(*     Engine checks the turn when it applies, not when the directive     *)
(*     arrives.                                                            *)
(*   - Every compression writes a kv_compressed audit entry first. If the *)
(*     entry cannot be written (persistence degraded) the directive is    *)
(*     refused (audit_unavailable).                                       *)
(*   - Every directive gets exactly one response.                          *)
(*                                                                         *)
(* Two switches put back a naive design (Old*.cfg):                       *)
(*   CheckAtApply FALSE: the turn is checked when the directive arrives,  *)
(*                 so a directive accepted on a chat turn is applied on   *)
(*                 the tool turn that followed                             *)
(*   AuditFirst   FALSE: the KV is dropped and the entry written after;   *)
(*                 when the write fails the compression stays unrecorded  *)
(* The hysteresis of the Manager (enter/exit thresholds) is not modelled  *)
(* here; it decides when directives are sent, and this model already lets *)
(* them be sent at any time.                                              *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS MaxDirectives,   \* directives TLC explores
          CheckAtApply, AuditFirst  \* BOOLEAN

Turns == {"chat", "tool", "await"}

VARIABLES turn,        \* the turn the Engine is generating for
          inbox,       \* "none" or "accepted": a directive waiting for the safe point
          sent,        \* directives the Manager sent
          responses,   \* responses the Engine gave
          compressed,  \* the turn kind of every compression, in order
          audit,       \* kv_compressed audit entries written
          diskOk       \* the audit log can be written (FALSE: degraded)

vars == <<turn, inbox, sent, responses, compressed, audit, diskOk>>

TypeOK ==
  /\ turn \in Turns
  /\ inbox \in {"none", "accepted"}
  /\ sent \in 0..MaxDirectives
  /\ responses \in 0..MaxDirectives
  /\ compressed \in Seq(Turns)
  /\ audit \in Nat
  /\ diskOk \in BOOLEAN

Init ==
  /\ turn = "chat"
  /\ inbox = "none"
  /\ sent = 0
  /\ responses = 0
  /\ compressed = <<>>
  /\ audit = 0
  /\ diskOk \in BOOLEAN

\* The conversation moves on (M4: Approval.tla has the details of await).
Move ==
  /\ turn' \in CASE turn = "chat"  -> {"chat", "tool"}
               []   turn = "tool"  -> {"chat", "await"}
               []   turn = "await" -> {"tool", "chat"}
  /\ UNCHANGED <<inbox, sent, responses, compressed, audit, diskOk>>

\* The disk may fail at any time (persistence degraded until the next boot).
DiskFails ==
  /\ diskOk
  /\ diskOk' = FALSE
  /\ UNCHANGED <<turn, inbox, sent, responses, compressed, audit>>

\* A directive arrives. With the naive check it is refused at once on a
\* tool turn and accepted otherwise; with the real one it is always parked
\* for the safe point.
Arrive ==
  /\ inbox = "none"
  /\ sent < MaxDirectives
  /\ sent' = sent + 1
  /\ IF ~CheckAtApply /\ turn # "chat"
       THEN /\ responses' = responses + 1      \* refused: tool_turn
            /\ inbox' = "none"
       ELSE /\ inbox' = "accepted"
            /\ UNCHANGED responses
  /\ UNCHANGED <<turn, compressed, audit, diskOk>>

\* The safe point: refuse on a tool turn (when checked here).
RefuseToolTurn ==
  /\ inbox = "accepted"
  /\ CheckAtApply
  /\ turn # "chat"
  /\ inbox' = "none"
  /\ responses' = responses + 1
  /\ UNCHANGED <<turn, sent, compressed, audit, diskOk>>

CanApply == inbox = "accepted" /\ (CheckAtApply => turn = "chat")

\* The safe point: compress. Audit first: no entry, no compression.
Apply ==
  /\ CanApply
  /\ inbox' = "none"
  /\ responses' = responses + 1
  /\ IF AuditFirst
       THEN IF diskOk
              THEN /\ audit' = audit + 1
                   /\ compressed' = Append(compressed, turn)
              ELSE UNCHANGED <<audit, compressed>>    \* refused: audit_unavailable
       ELSE /\ compressed' = Append(compressed, turn)
            /\ audit' = IF diskOk THEN audit + 1 ELSE audit
  /\ UNCHANGED <<turn, sent, diskOk>>

Next == Move \/ DiskFails \/ Arrive \/ RefuseToolTurn \/ Apply

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* No KV is compressed on a tool turn or a turn awaiting approval.
NoCompressOnToolTurn ==
  \A i \in 1..Len(compressed) : compressed[i] = "chat"

\* "Remembers only what was said" is never broken silently: every
\* compression has its audit entry.
EveryCompressionAudited == audit = Len(compressed)

\* Every directive is answered once (parked ones are answered later).
OneResponsePerDirective ==
  responses + (IF inbox = "accepted" THEN 1 ELSE 0) = sent
=============================================================================
