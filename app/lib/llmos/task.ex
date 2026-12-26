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

  With a data disk every step is written there (`LlmOs.Store`) before it
  is answered, and a reboot brings each task back where it was
  (docs/persistence.ko.md): an approval not used yet is lost
  (`restore: approval_lost`), a change the audit log has but the record
  does not is counted (`change_reconciled`), a task the judge was checking
  is checked again (`rechecked`, `recheck_all/0`), a record that fails its
  check ends the task as failed (`corrupt_record`). A step that cannot be
  written does not happen (`{:error, :persistence_degraded}`). Without a
  data disk tasks are in memory only. The newest #{256} are kept.

  When this server crashes and starts again while the machine stays up
  (docs/persistence.ko.md 14절), it takes the records back as they are: the
  approvals are still in `LlmOs.Control`. If Control started again too, they
  are gone and the same is dropped as at a reboot. A change not counted yet
  is counted then with its invariants (`settle/0`), since the setting stayed.
  """
  use GenServer
  require Logger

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
        agent_fields: nil,
        last_change_seq: 0,
        restore: [],
        wall_floor: 0
      }

      case GenServer.call(__MODULE__, {:put, task}) do
        :ok -> {:ok, view(task)}
        {:error, :persistence_degraded} = e -> e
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
      {:error, :persistence_degraded} -> {:error, 503, persistence_msg()}
      {:error, {s, msg}} -> {:error, s, msg}
      {:error, _} -> {:error, 409, "task #{id} cannot run now"}
    end
  end

  @doc false
  def persistence_msg,
    do:
      "the machine cannot write its state to the data disk (GET /v1/llmos/status, persistence); " <>
        "nothing that must be recorded happens until the next boot"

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

  @doc "The approval the task waits for is not in `LlmOs.Control`: back to `run` (`approval_lost`)."
  def approval_gone(id) do
    step(id, fn m -> if m.phase == :await, do: Machine.reboot(m), else: {:error, :not_enabled} end, 0, fn t ->
      note(t, "approval_lost")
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
  def changed(id, applied?, note \\ nil) do
    with %{sealed: s} = t <- get(id) do
      if applied? do
        due = for p <- s.instruction["invariants"] || [], "after_each_change" in p["at"], do: p
        {results, ok, _} = Judge.evaluate_all(s, due)
        last = LlmOs.Control.task_changes(id) |> Enum.max(fn -> 0 end)
        new? = last > t.last_change_seq

        count = fn m ->
          with {:error, _} = e <- Machine.change(m, ok),
               do: if(new?, do: Machine.same_turn(m, ok), else: e)
        end

        step(id, count, 0, fn t ->
          t = t |> add_results(results) |> Map.put(:last_change_seq, last)
          if note, do: note(t, note), else: t
        end)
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

          {:error, :persistence_degraded} ->
            {:error, 503, persistence_msg()}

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
  is written to the audit log in the same step, with `admin` (how the
  router's token check authorized it: `%{"method", "kid", "jti"}`) when given.

  `{:ok, view}`, `{:error, 404, msg}`, `{:error, 400, [msg]}` or
  `{:error, 409, type, msg}`.
  """
  def external_verdict(id, body, admin \\ nil) do
    with true <- LlmOs.Store.writable?() || {:error, 503, "persistence_degraded", persistence_msg()},
         %{} = t <- get(id) || {:error, 404, "no task #{id}"},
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

      # The audit line first, then the task's (docs/persistence.ko.md 4.1).
      record = fn t ->
        case LlmOs.Control.note_verdict(%{
               "task_id" => s.id,
               "judge" => body["judge"],
               "results" => Enum.map(body["results"], &Map.take(&1, ["id", "ok", "evidence"])),
               "contract_sha256" => s.sha256,
               "verdict" => phase_name(t.machine, t.machine.phase),
               "admin" => admin
             }
             |> Map.reject(fn {_, v} -> is_nil(v) end)) do
          {:ok, _} -> t |> add_results(local ++ external) |> Map.put(:external, [])
          {:error, :persistence_degraded} -> throw(:persistence_degraded)
        end
      end

      case step(id, &Machine.external_verdict(&1, all_ok), 0, record) do
        {:ok, t} ->
          {:ok, view(t)}

        {:error, :not_found} ->
          {:error, 404, "no task #{id}"}

        {:error, :persistence_degraded} ->
          {:error, 503, "persistence_degraded", persistence_msg()}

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
        "wall_s" => trunc(elapsed(t))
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
    |> put_if(t.restore != [], "restore", t.restore)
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
  def init(_) do
    {how, records} = LlmOs.Store.take_loaded(:tasks)
    restored = Enum.map(records, fn {r, _} = l -> {restore(l, how), r} end)

    # The same rule as when full: oldest finished out first.
    {tasks, order} =
      Enum.reduce(restored, {%{}, []}, fn {t, _}, {tasks, order} ->
        evict(Map.put(tasks, t.sealed.id, t), order ++ [t.sealed.id])
      end)

    # What the reboot changed goes to disk before anything else happens.
    for {t, r} <- restored,
        is_map_key(tasks, t.sealed.id),
        t.restore != (r["restore"] || []) or record(t)["machine"] != r["machine"],
        do: LlmOs.Store.append_task(record(t))

    :ok = LlmOs.Store.tasks_ready()
    # At boot LlmOs.Application does it, once the API listens.
    if how != :boot do
      Logger.warning("tasks restarted (after #{how}): #{length(order)} read back")
      spawn(&settle/0)
    end

    {:ok, %{tasks: tasks, order: order}}
  end

  defp evict(tasks, order) do
    if length(order) > @max_tasks do
      old = Enum.find(order, &(not Machine.live?(tasks[&1].machine))) || hd(order)
      LlmOs.Store.drop_task(old)
      {Map.delete(tasks, old), List.delete(order, old)}
    else
      {tasks, order}
    end
  end

  @impl true
  def handle_call({:put, t}, _from, s) do
    id = t.sealed.id

    cond do
      Map.has_key?(s.tasks, id) ->
        {:reply, {:error, ["a task with id #{id} exists"]}, s}

      (e = LlmOs.Store.append_task(record(t))) != :ok ->
        {:reply, e, s}

      true ->
        {tasks, order} = evict(Map.put(s.tasks, id, t), s.order ++ [id])
        {:reply, :ok, %{s | tasks: tasks, order: order}}
    end
  end

  def handle_call({:get, id}, _from, s), do: {:reply, s.tasks[id], s}
  def handle_call(:list, _from, s), do: {:reply, Enum.map(s.order, &s.tasks[&1]), s}
  def handle_call(:reset, _from, _s), do: {:reply, :ok, %{tasks: %{}, order: []}}

  def handle_call({:step, id, fun, tokens, update}, _from, s) do
    case s.tasks[id] do
      nil ->
        {:reply, {:error, :not_found}, s}

      t0 ->
        t = %{t0 | tokens: t0.tokens + tokens}
        m = over_budget(t)

        result =
          if m.phase in [:failed, :done] and t.machine.phase not in [:failed, :done],
            do: {:ok, m},
            else: fun.(m)

        {reply, t} =
          case result do
            {:ok, m} ->
              try do
                t = update.(%{t | machine: m})
                {{:ok, t}, t}
              catch
                :persistence_degraded -> {{:error, :persistence_degraded}, t0}
              end

            {:error, why} ->
              {{:error, why}, %{t | machine: m}}
          end

        # On disk before it is answered; a step that cannot be written does
        # not happen (docs/persistence.ko.md 4.1).
        cond do
          t == t0 ->
            {:reply, reply, s}

          LlmOs.Store.append_task(record(t)) == :ok ->
            {:reply, reply, %{s | tasks: Map.put(s.tasks, id, t)}}

          true ->
            {:reply, {:error, :persistence_degraded}, s}
        end
    end
  end

  # Seconds since the task was sealed, by the machine's clock: time while the
  # machine was off counts, and it never goes below what was on disk.
  defp elapsed(t),
    do: max(System.os_time(:millisecond) / 1000 - t.sealed.started_at, t.wall_floor)

  # Time and tokens: once over, the task stops (Machine.budget_stop/1).
  defp over_budget(%{machine: m, sealed: s, tokens: used} = t) do
    b = s.instruction["budget"] || %{}
    elapsed = elapsed(t)

    over =
      (is_number(b["wall_s"]) and elapsed > b["wall_s"]) or
        (is_integer(b["tokens"]) and used > b["tokens"])

    case over and Machine.budget_stop(m) do
      {:ok, m} -> m
      _ -> m
    end
  end

  # ------------------------------------------------------- disk records

  @machine_fields ~w(phase attempts spent approved grants changes claimed report marked rollback_required external max_attempts budget)a

  # A task as one line of tasks.jsonl (llmos-state v1, taskRecord).
  defp record(t) do
    s = t.sealed

    %{
      "id" => s.id,
      "at" => System.os_time(:second),
      "origin" => t.origin,
      "instruction" => s.instruction,
      "contract_sha256" => s.sha256,
      "started_at" => s.started_at,
      "wall_s" => trunc(elapsed(t)),
      "audit_start" => s.audit_start.seq,
      "baseline" => s.baseline,
      "machine" =>
        for(f <- @machine_fields, into: %{}, do: {Atom.to_string(f), field(Map.fetch!(t.machine, f))}),
      "results" => t.results,
      "external_pending" => t.external,
      "approvals" => t.approvals,
      "tokens" => t.tokens,
      "last_change_seq" => t.last_change_seq
    }
    |> put_if(is_binary(t.summary), "summary", t.summary)
    |> put_if(is_map(t.agent_fields), "agent_fields", t.agent_fields)
    |> put_if(t.restore != [], "restore", t.restore)
  end

  defp field(v) when is_atom(v) and v not in [true, false, nil], do: Atom.to_string(v)
  defp field(v), do: v

  # A record read back, with what the reboot (or the restart) changed.
  defp restore({r, chain_ok}, how) do
    m = r["machine"]

    machine =
      struct(
        Machine,
        for f <- @machine_fields, into: %{} do
          v = m[Atom.to_string(f)]
          {f, if(f in [:phase, :report], do: String.to_existing_atom(v), else: v)}
        end
      )

    t = %{
      sealed: %{
        id: r["id"],
        instruction: r["instruction"],
        sha256: r["contract_sha256"],
        baseline: r["baseline"] || %{},
        # Dropped entries are judged by seq at boot (Judge's audit check).
        audit_start: %{seq: r["audit_start"], dropped: 0},
        started_ms: System.monotonic_time(:millisecond),
        started_at: r["started_at"]
      },
      origin: r["origin"],
      machine: machine,
      results: r["results"] || [],
      external: r["external_pending"] || [],
      approvals: r["approvals"] || [],
      tokens: r["tokens"] || 0,
      summary: r["summary"],
      agent_fields: r["agent_fields"],
      last_change_seq: r["last_change_seq"] || 0,
      restore: r["restore"] || [],
      wall_floor: r["wall_s"] || 0
    }

    if chain_ok and Judge.contract_sha256(r["instruction"]) == r["contract_sha256"],
      do: took_over(t, how),
      else: corrupt(t)
  rescue
    _ ->
      # A record this code cannot read at all: keep what identifies it.
      %{
        sealed: %{
          id: r["id"],
          instruction: r["instruction"] || %{},
          sha256: r["contract_sha256"],
          baseline: %{},
          audit_start: %{seq: 0, dropped: 0},
          started_ms: System.monotonic_time(:millisecond),
          started_at: r["started_at"] || 0
        },
        origin: r["origin"] || "submitted",
        machine: Machine.corrupt(Machine.new(1, 1)),
        results: [],
        external: [],
        approvals: [],
        tokens: 0,
        summary: nil,
        agent_fields: nil,
        last_change_seq: 0,
        restore: ["corrupt_record"],
        wall_floor: 0
      }
  end

  defp note(t, what), do: %{t | restore: t.restore ++ [what]}

  # Already failed for this when it was read before: nothing to say again.
  defp corrupt(t) do
    if "corrupt_record" in t.restore and t.machine.phase == :failed,
      do: t,
      else: note(%{t | machine: Machine.corrupt(t.machine)}, "corrupt_record")
  end

  defp took_over(t, :boot), do: t |> reconcile() |> reboot()
  defp took_over(t, :task), do: t
  # A change that ran used the approval: settle/0 counts it.
  defp took_over(t, :control), do: if(uncounted(t) == [], do: reboot(t), else: t)

  defp uncounted(t),
    do: for(seq <- LlmOs.Control.task_changes(t.sealed.id), seq > t.last_change_seq, do: seq)

  # A change of this task in the audit log that its record has not counted
  # (the power went between the two lines): counted now, as the change step.
  defp reconcile(t) do
    Enum.reduce(uncounted(t), t, fn seq, t ->
      case Machine.change(t.machine, true) do
        {:ok, m} -> note(%{t | machine: m, last_change_seq: seq}, "change_reconciled")
        _ -> %{t | last_change_seq: seq}
      end
    end)
  end

  defp reboot(t) do
    m = t.machine
    lost? = Machine.live?(m) and (m.phase == :await or m.approved)
    {:ok, m2} = if Machine.live?(m), do: Machine.reboot(m), else: {:ok, m}
    t = %{t | machine: m2}
    if lost?, do: note(t, "approval_lost"), else: t
  end

  @doc """
  After a restart of this server alone or with Control: changes in the audit
  log that a task has not counted are counted, with the invariants due after
  each change, and tasks in `check` are checked again. The request that made
  the change may still be alive and count it first; it is counted once.
  """
  def settle do
    for %{sealed: s, machine: %{phase: :run, approved: true}} = t <- GenServer.call(__MODULE__, :list),
        uncounted(t) != [],
        do: changed(s.id, true, "change_reconciled")

    recheck_all()
  end

  @doc """
  After a boot, once the API listens: the tasks the judge was checking when
  the machine went down (in `check`, not waiting for an external judge) are
  checked again, with the predicates as they are now.
  """
  def recheck_all do
    for %{sealed: s, machine: %{phase: :check, external: false}} <- GenServer.call(__MODULE__, :list) do
      i = s.instruction

      due =
        for p <- i["invariants"] || [], Enum.any?(p["at"], &(&1 in ["before_report", "end"])), do: p

      {results, ok, ext} = Judge.evaluate_all(s, i["done_when"] ++ due)

      step(s.id, &Machine.check(&1, ok, ext != []), 0, fn t ->
        t |> add_results(results) |> Map.put(:external, ext) |> note("rechecked")
      end)
    end

    :ok
  end
end
