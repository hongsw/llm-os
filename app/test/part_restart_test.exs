defmodule LlmOs.PartRestartTest do
  @moduledoc """
  One of `LlmOs.Store`, `LlmOs.Control` and `LlmOs.Task` crashes and its
  supervisor starts it again while the machine stays up
  (docs/persistence.ko.md 14절): no audit number comes twice, no `boot`
  entry is written for a boot that did not happen, and what the log says is
  still what the machine has.
  """
  # The three servers are global, hence no async.
  use ExUnit.Case

  @moduletag :capture_log

  alias LlmOs.{Control, Store, Task}

  @example Path.expand("../../specs/task/examples/a-lower-temperature.llmos-task.json", __DIR__)

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "llmos-part-#{System.pid()}-#{System.unique_integer([:positive])}")
    unless ctx[:memory], do: Application.put_env(:llmos, :state_dir, dir)
    stop()
    # As LlmOs.Application does; the table goes with this test's process.
    LlmOs.State.keep()
    {:ok, sup} = LlmOs.State.start_link()
    Process.unlink(sup)

    on_exit(fn ->
      if Process.alive?(sup), do: Supervisor.stop(sup)
      Application.delete_env(:llmos, :state_dir)
      File.chmod(dir, 0o755)
      File.rm_rf!(dir)
      for m <- [Store, Control, Task], do: {:ok, _} = GenServer.start(m, [], name: m)
    end)

    %{dir: dir}
  end

  defp stop, do: for(m <- [Task, Control, Store], Process.whereis(m), do: :ok = GenServer.stop(m))

  # Kills one of the three and waits until its supervisor has all of them up.
  defp crash(m) do
    pid = Process.whereis(m)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    wait(m, pid)
  end

  defp wait(m, old, n \\ 200) do
    up? = Process.whereis(m) not in [nil, old] and Enum.all?([Store, Control, Task], &answers?/1)

    cond do
      up? -> :ok
      n == 0 -> flunk("#{inspect(m)} did not come back")
      true -> Process.sleep(5) && wait(m, old, n - 1)
    end
  end

  defp answers?(m) do
    :sys.get_state(m)
    true
  catch
    :exit, _ -> false
  end

  defp disk(dir),
    do: for(l <- File.stream!(Path.join(dir, "audit.jsonl")), do: JSON.decode!(l)["entry"])

  defp submit(id) do
    i = @example |> File.read!() |> JSON.decode!() |> Map.put("id", id)
    Task.submit(i)
  end

  test "Control alone: numbers go on, one boot entry, the setting is what the log says", %{dir: dir} do
    {:ok, _, _, 2} = Control.set(%{"temperature" => 0.2})
    {:ok, _, _, 3} = Control.set(%{"temperature" => 0.4})
    crash(Control)

    assert Enum.map(disk(dir), & &1["seq"]) == [1, 2, 3]
    assert Enum.count(disk(dir), &(&1["change"] == "boot")) == 1
    assert Control.overrides()["temperature"] == 0.4
    assert Control.undo_depth() == 2
    assert Enum.map(Control.audit().entries, & &1["seq"]) == [1, 2, 3]

    assert {:ok, _, _, 4} = Control.revert()
    assert Control.overrides()["temperature"] == 0.2
    seqs = Enum.map(disk(dir), & &1["seq"])
    assert seqs == Enum.uniq(seqs)
  end

  test "Task alone: the tasks and what they spent are still there" do
    {:ok, _} = submit("r.task")
    :ok = Task.begin_chat("r.task")
    Task.account("r.task", 2, 50)
    before = Task.view_of("r.task")
    crash(Task)

    assert %{"phase" => "run", "attempts" => 1} = v = Task.view_of("r.task")
    assert v["spent"]["tool_calls"] == before["spent"]["tool_calls"]
    assert {:error, [_]} = submit("r.task")
  end

  for m <- [Store, Control, Task], mode <- [:disk, :memory] do
    @tag m: m
    if mode == :memory, do: @tag(:memory)

    test "#{inspect(m)} crashes (#{mode}): log, numbers, setting and tasks go on", %{m: m} do
      {:ok, _} = submit("r.all")
      :ok = Task.begin_chat("r.all")
      Task.account("r.all", 2, 50)
      {:ok, _, _, a} = Control.set(%{"temperature" => 0.2})
      {:ok, _, _, b} = Control.set(%{"max_tokens" => 64})
      entries = Control.audit()

      for _ <- 1..3 do
        crash(m)
        assert Control.audit() == entries
        assert Control.overrides() == %{"temperature" => 0.2, "max_tokens" => 64}
        assert %{"changes_applied" => 2, "undo_depth" => 2} = Control.status()
        v = Task.view_of("r.all")
        assert v["phase"] == "run" and v["spent"]["tool_calls"] == 2 and v["spent"]["tokens"] == 50
        refute v["restore"]
      end

      assert {:ok, _, _, c} = Control.revert()
      assert [a, b, c] == Enum.to_list(a..(a + 2))
      assert Control.overrides()["max_tokens"] == nil
    end
  end

  test "Control: a waiting approval is gone, and so is the task's wait for it" do
    {:ok, _} = submit("r.wait")
    :ok = Task.begin_chat("r.wait")
    id = Control.park(%{x: 1})
    Task.parked("r.wait", id)
    crash(Control)

    assert Control.take(id) == :error
    assert %{"phase" => "run", "restore" => ["approval_lost"]} = Task.view_of("r.wait")
  end

  test "Task alone: a waiting approval stays good" do
    {:ok, _} = submit("r.keep")
    :ok = Task.begin_chat("r.keep")
    id = Control.park(%{x: 1})
    Task.parked("r.keep", id)
    crash(Task)
    assert Task.view_of("r.keep")["phase"] == "await"
    {:ok, e} = Control.take(id)
    :ok = Task.approved("r.keep")
    crash(Task)

    {:ok, _, _, seq} =
      Control.set(%{"temperature" => 0.2}, %{"task_id" => "r.keep", "control" => e.control})

    Task.changed("r.keep", true)
    t = Task.get("r.keep")
    assert t.machine.changes == 1 and t.last_change_seq == seq and t.restore == []
    refute Map.has_key?(List.last(Control.audit().entries), "control")
  end

  test "a change approved through a Control that crashed since is refused" do
    {:ok, _} = submit("r.fence")
    :ok = Task.begin_chat("r.fence")
    id = Control.park(%{x: 1})
    Task.parked("r.fence", id)
    {:ok, e} = Control.take(id)
    :ok = Task.approved("r.fence")
    crash(Control)

    meta = %{"task_id" => "r.fence", "approval" => id, "control" => e.control}
    assert {:error, msg} = LlmOs.Tools.apply_change("llmos_set_generation", %{"temperature" => 0.2}, meta)
    assert msg =~ "Nothing was changed"
    assert Control.overrides()["temperature"] == nil
    assert length(Control.audit().entries) == 1
    t = Task.get("r.fence")
    refute t.machine.approved
    assert t.machine.changes == 0 and t.restore == ["approval_lost"]
  end

  for m <- [Task, Control] do
    @tag m: m
    test "#{inspect(m)} crashes between a change and its count: counted, once", %{m: m} do
      {:ok, _} = submit("r.gap")
      :ok = Task.begin_chat("r.gap")
      Task.parked("r.gap", "apr_1")
      :ok = Task.approved("r.gap")
      {:ok, _, _, seq} = Control.set(%{"temperature" => 0.2}, %{"task_id" => "r.gap"})
      crash(m)
      until(fn -> Task.get("r.gap").last_change_seq == seq end)
      # The request that made the change is still alive and counts it too.
      Task.changed("r.gap", true)

      t = Task.get("r.gap")
      assert t.machine.changes == 1 and t.machine.spent == 1 and not t.machine.approved
      assert t.restore == ["change_reconciled"]
    end
  end

  test "degraded stays degraded, and no boot entry comes late", %{dir: dir} do
    {:ok, _, _, 2} = Control.set(%{"temperature" => 0.2})
    # The disk stops taking writes, then works again.
    :sys.replace_state(Store, fn s -> :file.close(s.audit_fd) && s end)
    assert {:error, :persistence_degraded} = Control.set(%{"temperature" => 0.4})

    for m <- [Store, Control] do
      crash(m)
      assert Store.status().mode == :degraded
      assert {:error, :persistence_degraded} = Control.set(%{"temperature" => 0.4})
      assert Control.overrides()["temperature"] == 0.2
      assert Enum.map(disk(dir), & &1["seq"]) == [1, 2]
    end
  end

  test "Store crashes after the disk line, before it noted it: the change ran", %{dir: dir} do
    {:ok, _, _, 2} = Control.set(%{"temperature" => 0.2})
    old = LlmOs.State.get(:now)
    {:ok, _, _, 3} = Control.set(%{"temperature" => 0.4})
    LlmOs.State.put(:now, old)
    crash(Store)
    assert Control.overrides()["temperature"] == 0.4 and Control.undo_depth() == 2
    {:ok, _, _, 4} = Control.revert()
    assert Enum.map(disk(dir), & &1["seq"]) == [1, 2, 3, 4]
  end

  test "a broken invariant is still seen when the count comes after a restart" do
    i =
      @example
      |> File.read!()
      |> JSON.decode!()
      |> Map.put("id", "r.inv")
      |> Map.put("invariants", [
        %{
          "id" => "cap",
          "desc" => "max_tokens stays the default",
          "check" => "setting",
          "key" => "max_tokens",
          "op" => "ne",
          "value" => 64,
          "at" => ["after_each_change"]
        }
      ])

    {:ok, _} = Task.submit(i)
    :ok = Task.begin_chat("r.inv")
    Task.parked("r.inv", "apr_1")
    :ok = Task.approved("r.inv")
    {:ok, _, _, _} = Control.set(%{"max_tokens" => 64}, %{"task_id" => "r.inv"})
    crash(Control)
    until(fn -> Task.view_of("r.inv")["phase"] == "failed" end)
    assert %{"verdict" => "invariant_broken", "rollback_required" => true} = Task.view_of("r.inv")
  end

  test "two changes of one turn with Task crashing between them: one step, both seen" do
    {:ok, _} = submit("r.turn")
    :ok = Task.begin_chat("r.turn")
    Task.parked("r.turn", "apr_1")
    :ok = Task.approved("r.turn")
    {:ok, _, _, a} = Control.set(%{"temperature" => 0.2}, %{"task_id" => "r.turn"})
    crash(Task)
    until(fn -> Task.get("r.turn").last_change_seq == a end)
    {:ok, _, _, b} = Control.set(%{"max_tokens" => 64}, %{"task_id" => "r.turn"})
    Task.changed("r.turn", true)
    t = Task.get("r.turn")
    assert t.last_change_seq == b and t.machine.changes == 1 and t.machine.spent == 1
  end

  test "the approval vanished before the task began to wait for it" do
    {:ok, _} = submit("r.gone")
    :ok = Task.begin_chat("r.gone")
    id = Control.park(%{x: 1})
    crash(Control)
    Task.parked("r.gone", id)
    assert Control.peek(id) == :error
    Task.approval_gone("r.gone")
    assert %{"phase" => "run", "restore" => ["approval_lost"]} = Task.view_of("r.gone")
  end

  test "a task being checked is checked again" do
    {:ok, _} = submit("r.check")
    :ok = Task.begin_chat("r.check")
    # The judge's process dies with its verdict: the record says `check`.
    :sys.replace_state(Task, fn s -> put_in(s.tasks["r.check"].machine.phase, :check) end)
    t = Task.get("r.check")
    line = %{"id" => "r.check"} |> Map.merge(record_of("r.check")) |> put_in(["machine", "phase"], "check")
    :ok = Store.append_task(line)
    assert t.machine.phase == :check
    crash(Task)
    until(fn -> Task.view_of("r.check")["phase"] != "check" end)
    assert "rechecked" in Task.view_of("r.check")["restore"]
  end

  test "a corrupt record is said to be corrupt once", %{dir: dir} do
    {:ok, _} = submit("r.bad")
    crash(Store)
    f = Path.join(dir, "tasks.jsonl")
    line = f |> File.read!() |> JSON.decode!() |> put_in(["task", "instruction", "goal"], "another goal")
    File.write!(f, JSON.encode!(line) <> "\n")
    for m <- [Store, Task, Control, Store], do: crash(m)
    [v] = Task.list()
    assert %{"phase" => "failed", "restore" => ["corrupt_record"]} = v
  end

  # RestartTask and RestartControl of specs/tla/Task.tla on the servers: a
  # task runs a random sequence and any of the three crashes between steps.
  # The model beside it: phase, spent, changes, approved, and whether a live
  # request holds an approval that a crash took from the task (`late`).
  for mode <- [:disk, :memory] do
    if mode == :memory, do: @tag(:memory)

    test "random steps and crashes: the task keeps what the model keeps (#{mode})" do
      :rand.seed(:exsss, {ExUnit.configuration()[:seed], 3, 5})

      for run <- 1..25 do
        id = "r.rand.#{run}"

        i =
          @example |> File.read!() |> JSON.decode!() |> Map.put("id", id)
          |> put_in(["budget", "tool_calls"], 1000)
          |> Map.put("invariants", [])

        {:ok, _} = Task.submit(i)
        :ok = Task.begin_chat(id)
        m = %{phase: :run, spent: 0, changes: 0, approved: false, apr: nil, held: nil}

        Enum.reduce(1..20, {m, []}, fn _, {m, trace} ->
          a = Enum.random(actions(m))
          m = act(id, m, a)
          t = Task.get(id)
          trace = [a | trace]

          got = %{phase: t.machine.phase, spent: t.machine.spent, changes: t.machine.changes, approved: t.machine.approved}
          assert got == Map.take(m, Map.keys(got)), "run #{run}: #{inspect(Enum.reverse(trace))}"

          # AwaitCanBeAnswered; and every change in the log is counted.
          if m.phase == :await, do: assert({:ok, _} = Control.peek(List.last(t.approvals)))
          assert length(Control.task_changes(id)) == m.changes
          seqs = Enum.map(Control.audit().entries, & &1["seq"])
          assert seqs == Enum.uniq(Enum.sort(seqs))
          {m, trace}
        end)
      end
    end
  end

  defp actions(m) do
    crashes = [{:crash, Task}, {:crash, Control}, {:crash, Store}]

    crashes ++
      case m do
        %{phase: :await} -> [:approve, :approve, :approve]
        %{held: h} when h != nil -> [:change, :change, :change]
        _ -> [:read, :ask, :ask]
      end
  end

  defp act(id, m, :read) do
    Task.account(id, 1, 0)
    %{m | spent: m.spent + 1}
  end

  defp act(id, m, :ask) do
    apr = Control.park(%{x: 1})
    Task.parked(id, apr)
    %{m | phase: :await, apr: apr}
  end

  defp act(id, m, :approve) do
    {:ok, e} = Control.take(m.apr)
    :ok = Task.approved(id)
    %{m | phase: :run, approved: true, held: e.control}
  end

  # The request that holds the approval, as Router.decide/3: refused when
  # the task dropped it (FenceApprovals), counted when it ran (StepsCounted).
  defp act(id, m, :change) do
    case Control.set(%{"temperature" => :rand.uniform()}, %{"task_id" => id, "control" => m.held}) do
      {:ok, _, _, _} ->
        assert m.approved
        Task.changed(id, true)
        %{m | approved: false, held: nil, spent: m.spent + 1, changes: m.changes + 1}

      {:error, :approval_lost} ->
        refute m.approved
        Task.changed(id, false)
        %{m | held: nil}
    end
  end

  defp act(_id, m, {:crash, Task}) do
    crash(Task)
    m
  end

  defp act(_id, m, {:crash, s}) do
    crash(s)
    %{m | phase: :run, approved: false}
  end

  defp record_of(id), do: JSON.decode!(:sys.get_state(Store).latest[id])["task"]

  defp until(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("did not happen")
      true -> Process.sleep(5) && until(f, n - 1)
    end
  end
end
