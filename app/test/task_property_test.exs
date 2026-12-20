defmodule LlmOs.TaskPropertyTest do
  @moduledoc """
  The TLA+ model of a task (specs/tla/Task.tla) against `LlmOs.Task.Machine`,
  on random action sequences (docs/task-judge.ko.md).

  The model's actions are copied below as small Elixir functions (`tla/2`),
  one clause per action, with the same enabling conditions. Each step picks
  an action at random and runs it on both: they must agree on whether it is
  enabled and on every variable the machine keeps, and the model's
  invariants (`Machine.invariants/1`) must hold on the machine's state.

  The model's `world` and `invOk` are kept only on the model side: the
  machine is told the judge's evaluation (`AllTrue`) and whether the
  invariants held after a change, as `LlmOs.Task` does.

  Not in the model, so not drawn here: a check that leaves predicates to an
  external judge, and a stop on time or tokens (the model's budget is the
  step count). `approval_unused` (an approved turn that changed nothing) is
  drawn and copied: it uses the approval and nothing else.

  Sequences come from `:rand`, seeded from ExUnit's seed: `mix test --seed N`
  replays a failure, and a failing run prints its trace.
  """
  use ExUnit.Case, async: true

  alias LlmOs.Task.Machine

  @runs 1500
  @max_steps 30
  @preds [:p1, :p2]

  test "random action sequences: Machine and Task.tla agree, invariants hold" do
    seed = ExUnit.configuration()[:seed]
    :rand.seed(:exsss, {seed, 7, 11})

    for run <- 1..@runs do
      max_attempts = Enum.random(1..3)
      budget = Enum.random(1..4)
      m = Machine.new(max_attempts, budget)
      s = init(max_attempts, budget)
      walk(m, s, [], run, Enum.random(1..@max_steps))
    end
  end

  test "the stop states are the model's: done only from a full check, failed with a reason" do
    m = Machine.new(1, 2)
    {:ok, m} = Machine.plan(m)
    {:ok, m} = Machine.hand_in(m, true)
    {:ok, m} = Machine.check(m, false)
    assert m.phase == :failed and m.report == :failed and m.marked

    m = Machine.new(1, 2)
    {:ok, m} = Machine.plan(m)
    {:ok, m} = Machine.ask_approval(m)
    {:ok, m} = Machine.approve(m)
    {:ok, m} = Machine.change(m, false)
    assert m.phase == :failed and m.report == :invariant_broken and m.rollback_required
  end

  defp walk(_m, _s, _trace, _run, 0), do: :ok

  defp walk(m, s, trace, run, n) do
    action = pick(s)
    trace = [action | trace]
    code = run_code(m, s, action)
    model = tla(s, action)

    case {code, model} do
      {{:error, _}, :disabled} ->
        walk(m, s, trace, run, n - 1)

      {{:ok, m2}, %{} = s2} ->
        agree!(m2, s2, trace, run)

        for {name, ok} <- Machine.invariants(m2),
            do: assert(ok, "run #{run}: #{name} broken after #{inspect(Enum.reverse(trace))}")

        walk(m2, s2, trace, run, n - 1)

      _ ->
        flunk(
          "run #{run}: code #{inspect(code)} but model #{inspect(model)} for " <>
            inspect(Enum.reverse(trace))
        )
    end
  end

  # Actions are drawn from all of them, enabled or not: both sides must say
  # "not now" to the same ones.
  defp pick(_s) do
    Enum.random([
      :plan,
      :read,
      :ask_approval,
      :approve,
      :deny,
      {:change, Map.new(@preds, &{&1, Enum.random([true, false])}),
       Enum.random([true, true, false])},
      :approval_unused,
      {:hand_in, Enum.random([true, false])},
      :check,
      :budget_stop
    ])
  end

  defp run_code(m, s, action) do
    case action do
      :plan ->
        Machine.plan(m)

      :read ->
        Machine.read(m)

      :ask_approval ->
        Machine.ask_approval(m)

      :approve ->
        Machine.approve(m)

      :deny ->
        Machine.deny(m)

      {:change, _w, i} ->
        Machine.change(m, i)

      :approval_unused ->
        Machine.approval_unused(m)

      {:hand_in, c} ->
        Machine.hand_in(m, c)

      :check ->
        Machine.check(m, all_true(s))

      # The model's BudgetStop is enabled by the step count only.
      :budget_stop ->
        if s.spent >= s.budget, do: Machine.budget_stop(m), else: {:error, :not_enabled}
    end
  end

  defp agree!(m, s, trace, run) do
    code =
      Map.take(m, [
        :phase,
        :attempts,
        :spent,
        :approved,
        :grants,
        :changes,
        :claimed,
        :report,
        :marked
      ])

    code = Map.put(code, :rollback_req, m.rollback_required)

    model =
      Map.take(s, [
        :phase,
        :attempts,
        :spent,
        :approved,
        :grants,
        :changes,
        :claimed,
        :report,
        :marked,
        :rollback_req
      ])

    assert code == model,
           "run #{run}: code #{inspect(code)} != model #{inspect(model)} after #{inspect(Enum.reverse(trace))}"
  end

  # ------------------------------------------------- Task.tla, transcribed
  # RollbackOnFail, EnforceBudget: TRUE; TrustAgent, JudgeAgentCopy: FALSE
  # (the configuration of specs/tla/Task.cfg).

  defp init(max_attempts, budget),
    do: %{
      phase: :plan,
      attempts: 0,
      spent: 0,
      world: Map.new(@preds, &{&1, false}),
      inv_ok: true,
      approved: false,
      grants: 0,
      changes: 0,
      claimed: false,
      report: :none,
      marked: false,
      rollback_req: false,
      max_attempts: max_attempts,
      budget: budget
    }

  defp fail(s, r),
    do: %{
      s
      | phase: :failed,
        report: r,
        marked: s.claimed,
        approved: false,
        rollback_req: s.changes > 0
    }

  defp can_spend(s), do: s.spent < s.budget
  defp all_true(s), do: s.inv_ok and Enum.all?(@preds, &s.world[&1])

  defp tla(%{phase: :plan} = s, :plan) do
    cond do
      s.attempts < s.max_attempts -> %{s | phase: :run, attempts: s.attempts + 1}
      # OutOfAttempts
      s.attempts == s.max_attempts -> fail(s, :budget_exceeded)
    end
  end

  defp tla(%{phase: :run} = s, :read),
    do: if(can_spend(s), do: %{s | spent: s.spent + 1}, else: :disabled)

  defp tla(%{phase: :run, approved: false} = s, :ask_approval), do: %{s | phase: :await}

  defp tla(%{phase: :await} = s, :approve),
    do: %{s | phase: :run, approved: true, grants: s.grants + 1}

  defp tla(%{phase: :await} = s, :deny), do: fail(s, :denied)

  defp tla(%{phase: :run, approved: true} = s, {:change, w, i}) do
    if can_spend(s) do
      s = %{s | world: w, inv_ok: i, changes: s.changes + 1, spent: s.spent + 1}

      if i,
        do: %{s | approved: false},
        else: %{
          s
          | phase: :failed,
            report: :invariant_broken,
            marked: s.claimed,
            approved: false,
            rollback_req: true
        }
    else
      :disabled
    end
  end

  # Not in Task.tla (see the moduledoc): the approval is used, nothing else.
  defp tla(%{phase: :run, approved: true} = s, :approval_unused), do: %{s | approved: false}

  defp tla(%{phase: :run} = s, {:hand_in, c}), do: %{s | phase: :check, claimed: c}

  defp tla(%{phase: :check} = s, :check) do
    cond do
      all_true(s) -> %{s | phase: :done, report: :done, marked: false}
      s.attempts < s.max_attempts -> %{s | phase: :plan}
      true -> fail(s, :failed)
    end
  end

  defp tla(%{phase: p} = s, :budget_stop) when p in [:run, :await] and s.spent >= s.budget,
    do: fail(s, :budget_exceeded)

  defp tla(_s, _action), do: :disabled
end
