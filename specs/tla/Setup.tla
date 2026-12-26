------------------------------- MODULE Setup -------------------------------
(***************************************************************************)
(* Where conversations are answered: changing it (docs/setup-approval.ko.md,*)
(* contract draft).                                                        *)
(*                                                                         *)
(* The destination is the backend, the upstream address and the upstream  *)
(* key. `dest.addr` is Builtin or an address; `dest.key` is NoKey or the   *)
(* address the key was entered for (the machine never logs the key, only  *)
(* set or unset). A change asks for authority, is written to the audit log,*)
(* and only then goes to the disk, in this order: old key off, address,   *)
(* new key on. The power can go at any step.                               *)
(*                                                                         *)
(*   Ask      the console's first screen and /setup (a person at the       *)
(*            keyboard confirms the change shown), or POST /v1/llmos/setup *)
(*            from the local listeners or the network, with a token        *)
(*   Step     one durable step of the accepted change                      *)
(*   Reboot   power cut or restart; `Edit` is what somebody changed on the *)
(*            disk or the kernel command line while the machine was off    *)
(*                                                                         *)
(* Four switches turn one rule off each, so TLC shows what it is for:      *)
(*   CheckToken   over HTTP a new address or key needs a valid token,      *)
(*                on the local listeners too                               *)
(*   AuditFirst   the audit entry is written before the first change       *)
(*   DropKey      a key does not follow the machine to another address     *)
(*   KeyLast      the new key is written after the new address             *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Addrs, Builtin, NoKey, CheckToken, AuditFirst, DropKey, KeyLast,
          MaxChanges, MaxBoots

VARIABLES dest,   \* on the disk and in effect
          saved,  \* a person has chosen before
          job,    \* the accepted change being applied, or NoJob
          log,    \* audit entries [addr, key: set?, by]
          changes, boots

vars == <<dest, saved, job, log, changes, boots>>

NoJob   == [steps |-> <<>>, addr |-> Builtin, key |-> NoKey, by |-> "default"]
Sources == {"console", "local", "network"}
By      == {"default", "first_setup", "console", "admin", "local", "boot_config", "nobody"}

Entry(a, k, by) == [addr |-> a, key |-> k /= NoKey, by |-> by]
Last(s)         == s[Len(s)]
Shows(e, d)     == e.addr = d.addr /\ e.key = (d.key /= NoKey)

Init ==
  /\ dest = [addr |-> Builtin, key |-> NoKey]
  /\ saved = FALSE
  /\ job = NoJob
  /\ log = <<Entry(Builtin, NoKey, "default")>>
  /\ changes = 0 /\ boots = 0

(* Who allowed it. The first setup is at the console and needs no token:  *)
(* the machine may have no administrator yet. Going back to the built-in  *)
(* engine sends nothing anywhere, so a local screen may do it alone.      *)
Authority(src, token, a) ==
  CASE token               -> "admin"
    [] ~token /\ src = "console" -> IF saved THEN "console" ELSE "first_setup"
    [] ~token /\ src = "local"   -> IF a = Builtin THEN "local" ELSE "nobody"
    [] OTHER               -> "nobody"

NewKey(a, k) ==
  CASE a = Builtin           -> NoKey
    [] a /= Builtin /\ k = "new"   -> a
    [] a /= Builtin /\ k = "unset" -> NoKey
    [] OTHER                 -> IF a = dest.addr \/ ~DropKey THEN dest.key ELSE NoKey

Steps(a, k) ==
  LET drop  == IF DropKey /\ a /= dest.addr THEN <<"drop">> ELSE <<>>
      write == IF KeyLast THEN <<"addr", "key">> ELSE <<"key", "addr">>
  IN IF AuditFirst THEN <<"audit">> \o drop \o write ELSE drop \o write \o <<"audit">>

Ask(src, token, a, k) ==
  /\ job = NoJob /\ changes < MaxChanges
  /\ src = "console" => ~token
  /\ LET key == NewKey(a, k)
         by  == Authority(src, token, a)
     IN /\ a /= dest.addr \/ key /= dest.key \/ k = "new"
        /\ by /= "nobody" \/ (~CheckToken /\ src = "local")
        /\ job' = [steps |-> Steps(a, key), addr |-> a, key |-> key, by |-> by]
  /\ changes' = changes + 1
  /\ UNCHANGED <<dest, saved, log, boots>>

Step ==
  /\ job.steps /= <<>>
  /\ LET s == Head(job.steps) IN
     /\ log'   = IF s = "audit" THEN Append(log, Entry(job.addr, job.key, job.by)) ELSE log
     /\ saved' = (saved \/ s = "addr")
     /\ dest'  = CASE s = "drop" -> [dest EXCEPT !.key = NoKey]
                   [] s = "addr" -> [dest EXCEPT !.addr = job.addr]
                   [] s = "key"  -> [dest EXCEPT !.key = job.key]
                   [] OTHER      -> dest
  /\ job' = IF Len(job.steps) = 1 THEN NoJob ELSE [job EXCEPT !.steps = Tail(@)]
  /\ UNCHANGED <<changes, boots>>

(* At boot the machine compares what it finds with the last entry and     *)
(* writes one of its own when they differ: it cannot know who did it.     *)
Boot(d) ==
  /\ boots < MaxBoots
  /\ boots' = boots + 1
  /\ dest' = d
  /\ job' = NoJob
  /\ log' = IF Shows(Last(log), d) THEN log
            ELSE Append(log, Entry(d.addr, d.key, "boot_config"))
  /\ UNCHANGED <<saved, changes>>

Reboot == Boot(dest)
Edit   == \E a \in Addrs, withkey \in BOOLEAN :
            Boot([addr |-> a, key |-> IF withkey THEN a ELSE NoKey])

Next ==
  \/ \E src \in Sources, token \in BOOLEAN, a \in Addrs \cup {Builtin},
        k \in {"absent", "unset", "new"} : Ask(src, token, a, k)
  \/ Step \/ Reboot \/ Edit

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
  /\ dest.addr \in Addrs \cup {Builtin} /\ dest.key \in Addrs \cup {NoKey}
  /\ saved \in BOOLEAN
  /\ \A i \in 1..Len(log) : log[i].by \in By

\* 1. Every accepted change was allowed by somebody the rules name.
Authorized == job.by /= "nobody" /\ \A i \in 1..Len(log) : log[i].by /= "nobody"

\* 2. The machine never answers from a place the audit log does not show.
NeverAheadOfAudit == \E i \in 1..Len(log) : log[i].addr = dest.addr

\* 3. When nothing is being applied, the last entry is what is in effect.
AuditMatches == job = NoJob => Shows(Last(log), dest)

\* 4. A key is only ever paired with the address it was entered for.
KeyStaysHome == dest.key \in {NoKey, dest.addr}

=============================================================================
