defmodule LlmOs.Task do
  @moduledoc """
  Tasks and their verdicts (docs/task-spec.ko.md, docs/task-judge.ko.md).

  A task is an instruction (`priv/schemas/llmos-task.v1.schema.json`) the
  machine has sealed: its done_when, invariants and budget are fixed when it
  is issued, and only the judge (`LlmOs.Task.Judge`) says whether it is
  done. Two ways in:

    * submitted: `POST /v1/llmos/tasks` (administrator, or the machine's own
      screen). The agent then names it in chat requests
      (`"llmos": {"task_id": ...}`) and hands in with
      `POST /v1/llmos/tasks/:id/hand_in`.
    * derived: an approved turn of change tools with no task gets one, its
      done_when written from the tool table's postconditions, and the
      machine hands it in itself after the turn. The model never writes its
      own completion condition.

  The state of each task is a `LlmOs.Task.Machine` (specs/tla/Task.tla).
  Predicates are evaluated in the caller's process, never inside this
  server (an http predicate may call a route that asks this server).

  In memory only, like the audit log: a reboot forgets every task. The
  newest #{256} are kept.
  """
  use GenServer

  alias LlmOs.Task.{Judge, Machine}
  alias LlmOs.ClaimCheck

  @max_tasks 256
  @default_steps 1_000_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # ------------------------------------------------------------------ API

  @doc "Seals and stores an instruction. `{:ok, view}` or `{:error, messages}`."
  def submit(instruction, origin \\ "submitted") do
    with {:ok, sealed} <- Judge.seal(instruction) do
      b = instruction["budget"] || %{}
      m = Machine.new(b["attempts"] || 1, b["tool_calls"] || @default_steps)

      task = %{
        sealed: sealed,
        origin: origin,
        machine: m,
        results: [],
        external: [],
        approvals: [],
        tokens: 0,
        summary: nil,
        agent_fields: nil
      }

      case GenServer.call(__MODULE__, {:put, task}) do
        :ok -> {:ok, view(task)}
        {:error, _} = e -> e
      end
    end
  end

  @doc "A task the machine writes for an approved turn of change tools."
  def derive(changes, goal) do
    i = Judge.derive(changes, goal)
    with {:ok, v} <- submit(i, "derived"), do: {:ok, v["id"]}
  end

  def get(id), do: GenServer.call(__MODULE__, {:get, id})

  @doc "The sealed instruction of a task, or nil."
  def sealed(id), do: with(%{sealed: s} <- get(id), do: s)

  def list, do: GenServer.call(__MODULE__, :list) |> Enum.map(&view/1)

  def view_of(id), do: with(%{} = t <- get(id), do: view(t))

  @doc """
  A chat request names the task. `:ok` (the task is in `run`, a new round
  started if it was in `plan`) or `{:error, http_status, message}`.
  """
  def begin_chat(id) do
    case step(id, fn m ->
           case m.phase do
             :plan -> Machine.plan(m)
             :run -> {:ok, m}
             p -> {:error, {409, "task #{id} is #{phase_name(m, p)}"}}
           end
         end) do
      {:ok, %{machine: %{phase: :run}}} -> :ok
      {:ok, t} -> {:error, 409, "task #{id} is #{phase_name(t.machine, t.machine.phase)}"}
      {:error, :not_found} -> {:error, 404, "no task #{id}"}
      {:error, {s, msg}} -> {:error, s, msg}
      {:error, _} -> {:error, 409, "task #{id} cannot run now"}
    end
  end

  @doc "The built-in tools a task allows (`nil`: no task, no limit)."
  def allowed_tools(nil), do: nil

  def allowed_tools(id) do
    case sealed(id) do
      nil ->
        []

      s ->
        for %{"source" => "llmos-tools.v1", "name" => n} <-
              get_in(s.instruction, ["tools", "allow"]) || [],
            do: n
    end
  end

  @doc "Steps that changed nothing (read tools, refused calls), and tokens used."
  def account(id, steps, tokens), do: step(id, &spend(&1, steps), tokens)

  defp spend(m, 0), do: {:ok, m}

  defp spend(%Machine{phase: :run} = m, n) do
    if Machine.can_spend?(m) do
      with {:ok, m} <- Machine.read(m), do: spend(m, n - 1)
    else
      Machine.budget_stop(m)
    end
  end

  defp spend(m, _), do: {:ok, m}

  @doc "The model asked for a change under the task: it waits for the administrator."
  def parked(id, approval_id) do
    step(id, &Machine.ask_approval/1, 0, fn t ->
      %{t | approvals: t.approvals ++ [approval_id]}
    end)
  end

  @doc """
  The administrator approved. `:ok`, or `{:stop, view}` when the task may
  not change anything now (out of budget, or no longer waiting).
  """
  def approved(id) do
    case step(id, fn m ->
           with {:ok, m} <- Machine.approve(m) do
             if Machine.can_spend?(m), do: {:ok, m}, else: Machine.budget_stop(m)
           end
         end) do
      {:ok, %{machine: %{phase: :run, approved: true}}} -> :ok
      {:ok, t} -> {:stop, view(t)}
      {:error, _} -> {:stop, view_of(id)}
    end
  end

  def denied(id), do: step(id, &Machine.deny/1)

  @doc "The administrator's decision on a task's parked change: `approved/1` or `denied/1`."
  def approved_or_denied(id, :approve), do: approved(id)
  def approved_or_denied(id, :deny), do: denied(id)

  @doc """
  The approved turn ran. `applied?`: at least one change touched the state;
  then the invariants due after each change are checked now, and a broken
  one fails the task. Without a change (a stale revert) the approval is
  simply used up.
  """
  def changed(id, applied?) do
    with %{sealed: s} <- get(id) do
      if applied? do
        due = for p <- s.instruction["invariants"] || [], "after_each_change" in p["at"], do: p
        {results, ok, _} = Judge.evaluate_all(s, due)
        step(id, &Machine.change(&1, ok), 0, &add_results(&1, results))
      else
        step(id, &Machine.approval_unused/1)
      end
    end
  end

  @doc """
  The agent hands in. Its `summary` is read only to know whether it says
  "done" (`LlmOs.ClaimCheck`); the verdict comes from the predicates.
  `{:ok, view}` or `{:error, http_status, message}`.
  """
  def hand_in(id, summary \\ nil, agent_fields \\ nil) do
    case get(id) do
      nil ->
        {:error, 404, "no task #{id}"}

      %{sealed: s} ->
        claimed =
          is_binary(summary) and Enum.any?(ClaimCheck.claims(summary), &(&1.kind == :done))

        meta = fn t -> %{t | summary: summary, agent_fields: agent_fields} end

        # An agent that never chatted through the machine (a worker outside)
        # hands in from `plan`: that starts its round first (Task.tla Plan).
        hand = fn m ->
          with {:ok, m} <- if(m.phase == :plan, do: Machine.plan(m), else: {:ok, m}),
               do: Machine.hand_in(m, claimed)
        end

        case step(id, hand, 0, meta) do
          # Stopped by its time or token budget on the way in.
          {:ok, %{machine: %{phase: p}} = t} when p != :check ->
            {:ok, view(t)}

          {:ok, _} ->
            i = s.instruction

            due =
              for p <- i["invariants"] || [],
                  Enum.any?(p["at"], &(&1 in ["before_report", "end"])),
                  do: p

            {results, ok, ext} = Judge.evaluate_all(s, i["done_when"] ++ due)

            case step(id, &Machine.check(&1, ok, ext != []), 0, fn t ->
                   t |> add_results(results) |> Map.put(:external, ext)
                 end) do
              {:ok, t} -> {:ok, view(t)}
              {:error, _} -> {:ok, view(get(id))}
            end

          {:error, :not_found} ->
            {:error, 404, "no task #{id}"}

          {:error, _} ->
            t = get(id)
            {:error, 409, "task #{id} is #{phase_name(t.machine, t.machine.phase)}, not running"}
        end
    end
  end

  @doc """
  The external judge's verdict (`POST /v1/llmos/tasks/:id/external_verdict`,
  docs/task-judge.ko.md section 7); the caller has checked the admin token.
  Accepted once, while the task awaits it, for the same contract, with one
  result for every pending external predicate and none other. llm-os then
  judges its own predicates again (the machine may have changed while the
  task waited) and the task is done only if everything holds. The verdict
  is written to the audit log in the same step.

  `{:ok, view}`, `{:error, 404, msg}`, `{:error, 400, [msg]}` or
  `{:error, 409, type, msg}`.
  """
  def external_verdict(id, body) do
    with %{} = t <- get(id) || {:error, 404, "no task #{id}"},
         [] <- verdict_shape(body) |> then(&if(&1 == [], do: [], else: {:error, 400, &1})),
         :ok <- awaiting(t),
         :ok <- same_contract(t, body["contract_sha256"]),
         [] <-
           verdict_ids(t, body["results"]) |> then(&if(&1 == [], do: [], else: {:error, 400, &1})) do
      s = t.sealed
      i = s.instruction
      now = System.os_time(:second)
      judge_id = body["judge"]["id"]

      due =
        for p <- i["invariants"] || [],
            Enum.any?(p["at"], &(&1 in ["before_report", "end"])),
            do: p

      {local, local_ok, _ext} = Judge.evaluate_all(s, i["done_when"] ++ due)

      external =
        for r <- body["results"] do
          %{
            "id" => r["id"],
            "ok" => r["ok"],
            "observed" => r["observed"],
            "at" => if(is_integer(r["at"]), do: r["at"], else: now),
            "judge" => "external",
            "judge_id" => judge_id,
            "evidence" => r["evidence"]
          }
        end

      all_ok = local_ok and Enum.all?(external, & &1["ok"])

      record = fn t ->
        LlmOs.Control.note_verdict(%{
          "task_id" => s.id,
          "judge" => body["judge"],
          "results" => Enum.map(body["results"], &Map.take(&1, ["id", "ok", "evidence"])),
          "contract_sha256" => s.sha256,
          "verdict" => phase_name(t.machine, t.machine.phase)
        })

        t |> add_results(local ++ external) |> Map.put(:external, [])
      end

      case step(id, &Machine.external_verdict(&1, all_ok), 0, record) do
        {:ok, t} ->
          {:ok, view(t)}

        {:error, :not_found} ->
          {:error, 404, "no task #{id}"}

        {:error, _} ->
          {:error, 409, "task_state", "task #{id} is not awaiting an external verdict"}
      end
    end
  end

  defp awaiting(%{machine: %{phase: :check, external: true}}), do: :ok

  defp awaiting(%{sealed: s, machine: m}),
    do:
      {:error, 409, "task_state",
       "task #{s.id} is #{phase_name(m, m.phase)}, not awaiting_external_judge"}

  defp same_contract(%{sealed: %{sha256: h}}, h), do: :ok

  defp same_contract(%{sealed: s}, _),
    do:
      {:error, 409, "contract_mismatch",
       "contract_sha256 is not the contract of task #{s.id} (#{s.sha256})"}

  # The body's shape (ExternalVerdict in specs/openapi/llmos.v1.yaml).
  defp verdict_shape(b) do
    judge = b["judge"]
    results = b["results"]

    [
      unless(is_binary(b["contract_sha256"]), do: "contract_sha256 must be a string"),
      unless(
        is_map(judge) and is_binary(judge["id"]) and judge["id"] != "" and
          String.length(judge["id"]) <= 120,
        do: "judge.id must be a non-empty string (at most 120 characters)"
      ),
      if(
        is_map(judge) and Map.has_key?(judge, "kind") and
          judge["kind"] not in ~w(coordinator ci person bot),
        do: "judge.kind must be coordinator, ci, person or bot"
      ),
      if(is_map(judge) and Map.keys(judge) -- ["id", "kind"] != [],
        do: "judge has unknown fields"
      ),
      unless(is_list(results) and results != [], do: "results must be a non-empty array"),
      Map.keys(b) -- ["contract_sha256", "judge", "results"] != [] && "unknown fields in the body"
    ]
    |> Enum.concat(
      if is_list(results) do
        results
        |> Enum.with_index()
        |> Enum.flat_map(fn {r, n} -> result_shape(r, n) end)
      else
        []
      end
    )
    |> Enum.filter(&is_binary/1)
  end

  defp result_shape(r, n) when is_map(r) do
    [
      unless(is_binary(r["id"]), do: "results[#{n}].id must be a string"),
      unless(is_boolean(r["ok"]), do: "results[#{n}].ok must be true or false"),
      unless(
        is_binary(r["evidence"]) and String.trim(r["evidence"]) != "" and
          String.length(r["evidence"]) <= 2000,
        do: "results[#{n}].evidence must be a non-empty string (at most 2000 characters)"
      ),
      if(Map.has_key?(r, "at") and not is_integer(r["at"]),
        do: "results[#{n}].at must be an integer"
      ),
      if(Map.keys(r) -- ~w(id ok observed evidence at) != [],
        do: "results[#{n}] has unknown fields"
      )
    ]
  end

  defp result_shape(_, n), do: ["results[#{n}] must be an object"]

  # Exactly the pending external predicates, each once.
  defp verdict_ids(t, results) do
    ids = Enum.map(results, & &1["id"])
    pending = t.external

    dup = for {id, c} <- Enum.frequencies(ids), c > 1, do: "#{id} is given more than once"

    other =
      for id <- Enum.uniq(ids) -- pending,
          do: "#{id} is not a pending external predicate of this task"

    missing = for id <- pending -- ids, do: "no result for the pending external predicate #{id}"
    dup ++ other ++ missing
  end

  @doc "What the API shows of a task (its report, once it is over)."
  def view(t) do
    m = t.machine
    s = t.sealed
    i = s.instruction
    terminal = not Machine.live?(m)

    audit =
      for e <- LlmOs.Control.audit().entries, e["task_id"] == s.id, do: e["seq"]

    %{
      "id" => s.id,
      "origin" => t.origin,
      "title" => i["title"],
      "goal" => i["goal"],
      "phase" => phase_name(m, m.phase),
      "contract_sha256" => s.sha256,
      "attempts" => m.attempts,
      "spent" => %{
        "tool_calls" => m.spent,
        "tokens" => t.tokens,
        "wall_s" => div(System.monotonic_time(:millisecond) - s.started_ms, 1000)
      },
      "budget" => i["budget"],
      "approvals" => t.approvals,
      "approval_points" => Judge.approvals(i),
      "results" => t.results,
      "external_pending" => t.external,
      "audit_seq" => audit,
      "rollback_required" => m.rollback_required
    }
    |> put_if(terminal, "verdict", Atom.to_string(m.report))
    |> put_if(m.rollback_required, "rollback", i["rollback"])
    |> put_if(
      m.claimed,
      "claim_check",
      if(m.report == :done, do: "matches_verdict", else: "unverified")
    )
    |> put_if(is_binary(t.summary), "summary", t.summary)
    |> put_if(is_map(t.agent_fields), "agent_fields", t.agent_fields)
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp put_if(map, true, k, v), do: Map.put(map, k, v)
  defp put_if(map, _, _, _), do: map

  # `check` with predicates left to an external judge reads as its own phase.
  defp phase_name(%{external: true}, :check), do: "awaiting_external_judge"
  defp phase_name(_, p), do: Atom.to_string(p)

  defp add_results(t, results) do
    ids = MapSet.new(results, & &1["id"])
    %{t | results: Enum.reject(t.results, &MapSet.member?(ids, &1["id"])) ++ results}
  end

  # Runs a machine step under the task's time and token budget.
  defp step(id, fun, tokens \\ 0, update \\ & &1),
    do: GenServer.call(__MODULE__, {:step, id, fun, tokens, update})

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  # --------------------------------------------------------------- server

  @impl true
  def init(_), do: {:ok, %{tasks: %{}, order: []}}

  @impl true
  def handle_call({:put, t}, _from, s) do
    id = t.sealed.id

    if Map.has_key?(s.tasks, id) do
      {:reply, {:error, ["a task with id #{id} exists"]}, s}
    else
      order = s.order ++ [id]

      # Oldest finished task out first when full; a running one only if all run.
      {tasks, order} =
        if length(order) > @max_tasks do
          old = Enum.find(order, &(not Machine.live?(s.tasks[&1].machine))) || hd(order)
          {Map.delete(s.tasks, old), List.delete(order, old)}
        else
          {s.tasks, order}
        end

      {:reply, :ok, %{s | tasks: Map.put(tasks, id, t), order: order}}
    end
  end

  def handle_call({:get, id}, _from, s), do: {:reply, s.tasks[id], s}
  def handle_call(:list, _from, s), do: {:reply, Enum.map(s.order, &s.tasks[&1]), s}
  def handle_call(:reset, _from, _s), do: {:reply, :ok, %{tasks: %{}, order: []}}

  def handle_call({:step, id, fun, tokens, update}, _from, s) do
    case s.tasks[id] do
      nil ->
        {:reply, {:error, :not_found}, s}

      t ->
        t = %{t | tokens: t.tokens + tokens}
        m = over_budget(t)

        result =
          if m.phase in [:failed, :done] and t.machine.phase not in [:failed, :done],
            do: {:ok, m},
            else: fun.(m)

        case result do
          {:ok, m} ->
            t = update.(%{t | machine: m})
            {:reply, {:ok, t}, %{s | tasks: Map.put(s.tasks, id, t)}}

          {:error, why} ->
            t = %{t | machine: m}
            {:reply, {:error, why}, %{s | tasks: Map.put(s.tasks, id, t)}}
        end
    end
  end

  # Time and tokens: once over, the task stops (Machine.budget_stop/1).
  defp over_budget(%{machine: m, sealed: s, tokens: used}) do
    b = s.instruction["budget"] || %{}
    elapsed = (System.monotonic_time(:millisecond) - s.started_ms) / 1000

    over =
      (is_number(b["wall_s"]) and elapsed > b["wall_s"]) or
        (is_integer(b["tokens"]) and used > b["tokens"])

    case over and Machine.budget_stop(m) do
      {:ok, m} -> m
      _ -> m
    end
  end
end
