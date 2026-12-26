#!/bin/sh
# Model-checks Approval.tla (docs/formal/approval.md), Task.tla (the task
# instruction draft, docs/task-judge.ko.md), Pressure.tla (the memory
# pressure draft, docs/memory-pressure.ko.md) and Setup.tla (the backend
# choice draft, docs/setup-approval.ko.md; its four naive designs must fail)
# with TLC.
#   specs/tla/check.sh          the code now (2 and 3 conversations, one
#                               reboot), the old behaviours and the token
#                               checks turned off one at a time, which must
#                               fail, one part restarting alone
#                               (ApprovalRestart, three OldRestart*), the task
#                               model with its eleven naive designs, which must
#                               fail (four of them OldRestart*), and the pressure
#                               model with its two naive designs, which must fail
#   specs/tla/check.sh --full   also 3 conversations with two kinds of claim (~3 min)
# Needs java (11 or later). JAVA=/path/to/java to pick one.
set -eu
cd "$(dirname "$0")"
jar=$(./fetch-tla2tools.sh)
java=${JAVA:-java}
meta=$(mktemp -d)
trap 'rm -rf "$meta"' EXIT

# run CONFIG EXPECT [MODULE]: EXPECT is "ok" or the invariant that must be
# violated; MODULE defaults to Approval.
run() {
  out=$meta/$1.out
  "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -noGenerateSpecTE \
    -config "$1.cfg" -metadir "$meta/$1" "${3:-Approval}.tla" >"$out" 2>&1 || true
  states=$(grep -Eo '[0-9]+ distinct states found' "$out" | tail -1 || true)
  if [ "$2" = ok ]; then
    if grep -q 'Model checking completed. No error has been found.' "$out"; then
      echo "ok    $1: $states"; return 0
    fi
  elif grep -q "Error: Invariant $2 is violated." "$out"; then
    echo "ok    $1: $2 violated as expected ($states)"; return 0
  fi
  echo "FAIL  $1 (expected $2):"; tail -40 "$out"; return 1
}

status=0
run Approval ok || status=1
run Approval3 ok || status=1
run OldRevert RanWhatWasShown || status=1
run OldError NoLostRecord || status=1
run OldClaim ClaimsChecked || status=1
run OldNoExpiry ApprovedOnlyByAdmin || status=1
run OldNoScope ApprovedOnlyByAdmin || status=1
run OldNoTarget ApprovedOnlyByAdmin || status=1
run OldMemoryAudit AuditKeepsEverything || status=1
run ApprovalRestart ok || status=1
run OldRestartNumbers NumbersNeverRepeat || status=1
run OldRestartBoot OneBootEntryPerBoot || status=1
run OldRestartSetting LogMatchesState || status=1
run Task ok Task || status=1
run OldTrustAgent NoFalseDone Task || status=1
run OldAgentCopy NoFalseDone Task || status=1
run OldNoBudget WithinBudget Task || status=1
run OldNoRollback FailedOffersRollback Task || status=1
run OldAgentVerdict NoFalseDone Task || status=1
run OldNoRecheck NoFalseDone Task || status=1
run OldNoPersist BudgetAcrossReboots Task || status=1
run OldRestartForgets BudgetAcrossReboots Task || status=1
run OldRestartDropsGrant StepsCounted Task || status=1
run OldRestartAwait AwaitCanBeAnswered Task || status=1
run OldRestartNoFence StepsCounted Task || status=1
run Pressure ok Pressure || status=1
run OldCheckAtReceipt NoCompressOnToolTurn Pressure || status=1
run OldSilentCompress EveryCompressionAudited Pressure || status=1
run Setup ok Setup || status=1
run OldSetupNoToken Authorized Setup || status=1
run OldSetupAuditLater NeverAheadOfAudit Setup || status=1
run OldSetupKeepKey KeyStaysHome Setup || status=1
run OldSetupKeyFirst KeyStaysHome Setup || status=1
if [ "${1:-}" = --full ]; then run ApprovalFull ok || status=1; fi
exit $status
