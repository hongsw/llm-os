defmodule LlmOs.Task.Machine do
  @moduledoc """
  The state of one task, as in `specs/tla/Task.tla`: pure functions, one
  per action of the model, each `{:ok, machine}` or `{:error, :not_enabled}`
  when the model does not allow it from here.

      plan -> run <-> await -> check -> done
                                 `--> plan (attempts left)
      any of them -> failed (denied | invariant_broken | budget_exceeded | failed)

  What differs from the model, on purpose:

    * The world (whether each predicate holds) is not here: the judge
      (`LlmOs.Task.Judge`) evaluates the predicates and passes the outcome
      in (`change/2`, `check/2`).
    * A failed task does not undo its changes by itself: an undo is a
      change, and no change runs without an administrator
      (specs/tla/Approval.tla). The machine marks `rollback_required`
      instead; `FailedOffersRollback` in the model.
    * `check/3` with predicates left to an external judge keeps the task in
      `check` (`external`, the model's `extWait`) until the external judge's
      verdict (`external_verdict/2`, the model's `ExternalVerdict`); llm-os
      never reports such a task done before that. The model's `Drift` (the
      world moves while the task waits) changes nothing kept here.

  `budget` is the step budget (`budget.tool_calls` of the instruction):
  every tool call and every applied change is a step.
  """

  @enforce_keys [:max_attempts, :budget]
  defstruct phase: :plan,
            attempts: 0,
            spent: 0,
            approved: false,
            grants: 0,
            changes: 0,
            claimed: false,
            report: :none,
            marked: false,
            rollback_required: false,
            external: false,
            max_attempts: 1,
            budget: 1

  @type t :: %__MODULE__{}

  @terminal [:done, :failed]
  @failures [:failed, :budget_exceeded, :denied, :invariant_broken]

  def new(max_attempts, budget) when max_attempts >= 1 and budget >= 1,
    do: %__MODULE__{max_attempts: max_attempts, budget: budget}

  def failures, do: @failures
  def live?(%__MODULE__{phase: p}), do: p not in @terminal
  def can_spend?(%__MODULE__{spent: s, budget: b}), do: s < b

  @doc "Plan: a new round starts (`attempts + 1`), or the attempts are used up."
  def plan(%__MODULE__{phase: :plan} = m) do
    if m.attempts < m.max_attempts,
      do: {:ok, %{m | phase: :run, attempts: m.attempts + 1}},
      else: {:ok, fail(m, :budget_exceeded)}
  end

  def plan(_), do: {:error, :not_enabled}

  @doc "A step that changes nothing (a read tool, a refused call)."
  def read(%__MODULE__{phase: :run} = m) do
    if can_spend?(m), do: {:ok, %{m | spent: m.spent + 1}}, else: {:error, :not_enabled}
  end

  def read(_), do: {:error, :not_enabled}

  def ask_approval(%__MODULE__{phase: :run, approved: false} = m), do: {:ok, %{m | phase: :await}}
  def ask_approval(_), do: {:error, :not_enabled}

  def approve(%__MODULE__{phase: :await} = m),
    do: {:ok, %{m | phase: :run, approved: true, grants: m.grants + 1}}

  def approve(_), do: {:error, :not_enabled}

  def deny(%__MODULE__{phase: :await} = m), do: {:ok, fail(m, :denied)}
  def deny(_), do: {:error, :not_enabled}

  @doc """
  An approved change was applied: it uses the approval and a step.
  `invariants_ok` is the judge's check right after it; a broken invariant
  stops the task in the same step (`invariant_broken`).
  """
  def change(%__MODULE__{phase: :run, approved: true} = m, invariants_ok) do
    if can_spend?(m) do
      m = %{m | approved: false, changes: m.changes + 1, spent: m.spent + 1}
      if invariants_ok, do: {:ok, m}, else: {:ok, fail(m, :invariant_broken)}
    else
      {:error, :not_enabled}
    end
  end

  def change(_, _), do: {:error, :not_enabled}

  @doc """
  More changes of an approved turn whose step was counted already (this
  server restarted between two calls of the turn): no further step, only the
  invariants. For the model the turn is one `Change`.
  """
  def same_turn(%__MODULE__{phase: :run, approved: false} = m, invariants_ok),
    do: {:ok, if(invariants_ok, do: m, else: fail(m, :invariant_broken))}

  def same_turn(_, _), do: {:error, :not_enabled}

  @doc """
  An approved turn applied nothing (a stale revert): the approval is used
  up, nothing changed. A stutter for the model (no change, no step).
  """
  def approval_unused(%__MODULE__{phase: :run, approved: true} = m),
    do: {:ok, %{m | approved: false}}

  def approval_unused(_), do: {:error, :not_enabled}

  @doc "The agent hands in; `claimed`: its own text says it is done. Decides nothing."
  def hand_in(%__MODULE__{phase: :run} = m, claimed),
    do: {:ok, %{m | phase: :check, claimed: claimed}}

  def hand_in(_, _), do: {:error, :not_enabled}

  @doc """
  The judge's evaluation of the sealed done_when and the invariants due
  before the report. `external`: predicates left to a judge outside llm-os.
  """
  def check(m, all_true, external \\ false)

  def check(%__MODULE__{phase: :check, external: false} = m, all_true, external) do
    cond do
      all_true and external -> {:ok, %{m | external: true}}
      all_true -> {:ok, done(m)}
      true -> {:ok, retry(m)}
    end
  end

  def check(_, _, _), do: {:error, :not_enabled}

  @doc """
  The external judge's verdict arrived (with the admin token). `all_true`:
  every external result is true and llm-os judged its own predicates again
  and they hold. Done, or another round, or failed.
  """
  def external_verdict(%__MODULE__{phase: :check, external: true} = m, all_true),
    do: {:ok, if(all_true, do: done(m), else: retry(m))}

  def external_verdict(_, _), do: {:error, :not_enabled}

  defp done(m), do: %{m | phase: :done, report: :done, marked: false, external: false}

  defp retry(m) do
    if m.attempts < m.max_attempts,
      do: %{m | phase: :plan, external: false},
      else: fail(m, :failed)
  end

  @doc """
  The machine rebooted and the task's record was read back from the data
  disk (`Reboot` in the model, docs/persistence.ko.md): an approval that was
  not used yet is lost with its parked loop, so a task waiting for the
  administrator goes back to `run` and an unused grant is dropped. Nothing
  else changes; spent steps and rounds stay spent. Only a live task.
  """
  def reboot(%__MODULE__{phase: p} = m) when p not in @terminal,
    do: {:ok, %{m | phase: if(p == :await, do: :run, else: p), approved: false}}

  def reboot(_), do: {:error, :not_enabled}

  @doc """
  The task's record on disk failed its check at boot (hash chain, contract
  hash): it ends as failed and a verdict it had is not trusted. Not in the
  model (the model has no damaged disk); it keeps the model's invariants.
  """
  def corrupt(%__MODULE__{} = m), do: fail(m, :failed)

  @doc "Out of budget (steps, time or tokens): no further step."
  def budget_stop(%__MODULE__{phase: p} = m) when p in [:run, :await],
    do: {:ok, fail(m, :budget_exceeded)}

  def budget_stop(_), do: {:error, :not_enabled}

  defp fail(m, report) do
    %{
      m
      | phase: :failed,
        report: report,
        marked: m.claimed,
        approved: false,
        rollback_required: m.changes > 0,
        external: false
    }
  end

  @doc "The properties of the model, on one state (for tests)."
  def invariants(%__MODULE__{} = m) do
    [
      within_budget: m.spent <= m.budget and m.attempts <= m.max_attempts,
      no_change_without_approval: m.changes <= m.grants,
      failed_offers_rollback: m.phase != :failed or m.changes == 0 or m.rollback_required,
      claims_marked: m.phase not in @terminal or m.marked == (m.claimed and m.report != :done),
      report_matches_phase:
        m.phase == :done == (m.report == :done) and
          m.phase == :failed == m.report in @failures and
          (not m.external or m.phase == :check)
    ]
  end
end
