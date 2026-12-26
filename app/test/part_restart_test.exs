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

  alias LlmOs.{Control, Store, Task}

  @example Path.expand("../../specs/task/examples/a-lower-temperature.llmos-task.json", __DIR__)

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "llmos-part-#{System.unique_integer([:positive])}")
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

  for m <- [Store, Control], mode <- [:disk, :memory] do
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

  defp until(f, n \\ 200) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("did not happen")
      true -> Process.sleep(5) && until(f, n - 1)
    end
  end
end
