defmodule LlmOs.PersistenceTest do
  @moduledoc """
  Tasks and the audit log on the data disk (docs/persistence.ko.md,
  `LlmOs.Store`). A reboot is played by stopping `LlmOs.Task`,
  `LlmOs.Control` and `LlmOs.Store` and starting them again on the same
  directory, as the application does at boot: what was on disk must come
  back, what was only in memory (the setting, waiting approvals) must not.
  """
  # The three servers are global, hence no async.
  use ExUnit.Case

  alias LlmOs.{Control, Store, Task}

  @example Path.expand("../../specs/task/examples/a-lower-temperature.llmos-task.json", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "llmos-state-#{System.unique_integer([:positive])}")
    Application.put_env(:llmos, :state_dir, dir)
    reboot()

    on_exit(fn ->
      Application.delete_env(:llmos, :state_dir)
      Application.delete_env(:llmos, :audit_segment_bytes)
      Application.delete_env(:llmos, :tasks_file_bytes)
      File.chmod(dir, 0o755)
      File.rm_rf!(dir)
      reboot()
    end)

    %{dir: dir}
  end

  defp reboot do
    for m <- [Task, Control, Store], Process.whereis(m), do: :ok = GenServer.stop(m)
    {:ok, _} = GenServer.start(Store, [], name: Store)
    {:ok, _} = GenServer.start(Control, [], name: Control)
    {:ok, _} = GenServer.start(Task, [], name: Task)
    :ok
  end

  defp submit(id) do
    i = @example |> File.read!() |> JSON.decode!() |> Map.put("id", id)
    {:ok, view} = Task.submit(i)
    view
  end

  defp entries, do: Control.audit().entries
  defp boot_entries, do: Enum.filter(entries(), &(&1["change"] == "boot"))

  test "the audit log and its numbers go on across a reboot; the setting does not" do
    assert Store.status().mode == :disk
    [boot1] = boot_entries()
    assert boot1["seq"] == 1

    {:ok, _, _, seq} = Control.set(%{"temperature" => 0.2}, %{"tool" => "t"})
    assert seq == 2
    reboot()

    assert Control.overrides()["temperature"] == nil
    [_, boot2] = boot_entries()
    assert boot2["seq"] == 3
    assert boot2["before"]["temperature"] == 0.2
    assert boot2["after"]["temperature"] == nil
    assert boot2["restored"]["audit_entries"] == 2
    assert boot2["restored"]["integrity"] == %{"audit" => "ok", "tasks" => "ok"}
    assert Enum.find(entries(), &(&1["seq"] == 2))["after"]["temperature"] == 0.2

    {:ok, _, _, seq} = Control.set(%{"max_tokens" => 64})
    assert seq == 4
    assert Store.status().integrity["audit"] == "ok"
  end

  test "a task comes back where it was; a waiting approval does not" do
    submit("p.wait")
    :ok = Task.begin_chat("p.wait")
    Task.account("p.wait", 1, 120)
    Task.parked("p.wait", "apr_before")
    assert Task.view_of("p.wait")["phase"] == "await"
    sha = Task.view_of("p.wait")["contract_sha256"]

    reboot()

    v = Task.view_of("p.wait")
    assert v["phase"] == "run"
    assert v["restore"] == ["approval_lost"]
    assert v["attempts"] == 1
    assert v["spent"]["tool_calls"] == 1
    assert v["spent"]["tokens"] == 120
    assert v["approvals"] == ["apr_before"]
    assert v["contract_sha256"] == sha
    assert List.last(boot_entries())["restored"]["approvals_lost"] == 1
    assert List.last(boot_entries())["restored"]["tasks"] == 1
    # The parked answer was in memory only.
    assert Control.take("apr_before") == :error

    # It goes on from there, with its budget as spent (4 tool calls).
    for _ <- 1..3, do: Task.account("p.wait", 1, 0)
    reboot()
    assert Task.view_of("p.wait")["spent"]["tool_calls"] == 4
    assert Task.view_of("p.wait")["phase"] == "run"
  end

  test "an applied change counted by the task stays counted, once" do
    submit("p.change")
    :ok = Task.begin_chat("p.change")
    Task.parked("p.change", "apr_1")
    :ok = Task.approved("p.change")

    {:ok, _, _, seq} =
      Control.set(%{"temperature" => 0.2}, %{"task_id" => "p.change", "approval" => "apr_1"})

    Task.changed("p.change", true)

    reboot()

    t = Task.get("p.change")
    assert t.machine.changes == 1 and t.machine.grants == 1
    assert t.last_change_seq == seq
    assert t.restore == []
    assert Task.view_of("p.change")["audit_seq"] == [seq]
  end

  test "a change in the audit log the task had not counted yet is counted at boot" do
    submit("p.gap")
    :ok = Task.begin_chat("p.gap")
    Task.parked("p.gap", "apr_2")
    :ok = Task.approved("p.gap")
    # The power goes after the audit line, before the task's.
    {:ok, _, _, seq} =
      Control.set(%{"temperature" => 0.2}, %{"task_id" => "p.gap", "approval" => "apr_2"})

    reboot()

    t = Task.get("p.gap")
    assert t.machine.changes == 1 and t.machine.spent == 1 and not t.machine.approved
    assert t.last_change_seq == seq
    assert t.restore == ["change_reconciled"]
    assert Enum.all?(LlmOs.Task.Machine.invariants(t.machine), fn {_, ok} -> ok end)
  end

  test "a task the judge was checking is checked again after the boot" do
    submit("p.check")
    :ok = Task.begin_chat("p.check")
    # The power goes between the hand in and the judge's result.
    :sys.replace_state(Task, fn s ->
      update_in(s.tasks["p.check"].machine, &%{&1 | phase: :check})
    end)

    Task.account("p.check", 0, 1)
    reboot()
    assert Task.view_of("p.check")["phase"] == "check"

    :ok = Task.recheck_all()
    v = Task.view_of("p.check")
    # temperature is the default after the boot: not done, another round.
    assert v["phase"] == "plan"
    assert v["restore"] == ["rechecked"]
  end

  test "a line cut short by a power loss is dropped", %{dir: dir} do
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.2})
    File.write!(Path.join(dir, "audit.jsonl"), ~s({"llmos_state":1,"kind":"audit","pr), [:append])

    reboot()

    boot = List.last(boot_entries())
    assert boot["restored"]["truncated_tail"] == ["audit"]
    assert boot["restored"]["integrity"]["audit"] == "ok"
    assert File.read!(Path.join(dir, "audit.jsonl")) |> String.ends_with?("\n")
    assert Store.status().integrity["audit"] == "ok"
  end

  test "an edited audit line breaks the chain and is reported, not hidden", %{dir: dir} do
    {:ok, _, _, s1} = Control.set(%{"temperature" => 0.2})
    {:ok, _, _, s2} = Control.set(%{"temperature" => 0.3})
    path = Path.join(dir, "audit.jsonl")
    body = File.read!(path)

    File.write!(
      path,
      String.replace(body, ~s("temperature":0.2), ~s("temperature":0.9), global: false)
    )

    reboot()

    st = Store.status()
    assert st.integrity["audit"] == "broken"
    assert st.integrity["audit_broken_at"] == s2
    # Still served, and the log goes on.
    assert Enum.any?(entries(), &(&1["seq"] == s1))
    assert List.last(boot_entries())["restored"]["integrity"]["audit"] == "broken"
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.4})
  end

  test "a damaged task record ends the task as failed", %{dir: dir} do
    submit("p.one")
    submit("p.two")
    path = Path.join(dir, "tasks.jsonl")
    [l1, l2] = path |> File.read!() |> String.split("\n", trim: true)
    # The first record is edited: the second one's prev no longer matches.
    File.write!(path, String.replace(l1, ~s("tokens":0), ~s("tokens":1)) <> "\n" <> l2 <> "\n")

    reboot()

    assert Store.status().integrity["tasks"] == "broken"

    for id <- ["p.one", "p.two"] do
      v = Task.view_of(id)
      assert v["phase"] == "failed" and v["verdict"] == "failed"
      assert v["restore"] == ["corrupt_record"]
    end
  end

  test "an instruction that no longer matches its contract hash is not trusted", %{dir: dir} do
    submit("p.sealed")
    path = Path.join(dir, "tasks.jsonl")
    File.write!(path, path |> File.read!() |> String.replace("0.2로 낮추고", "0.9로 올리고"))

    reboot()

    assert Task.view_of("p.sealed")["restore"] == ["corrupt_record"]
    assert Task.view_of("p.sealed")["phase"] == "failed"
  end

  test "a data disk that cannot be written: nothing that must be recorded happens", %{dir: dir} do
    submit("p.ro")
    File.chmod!(dir, 0o500)

    reboot()

    st = Store.status()
    assert st.mode == :degraded
    assert is_binary(st.reason)
    # What was there is still read back.
    assert Task.view_of("p.ro")["phase"] == "plan"
    assert {:error, :persistence_degraded} = Control.set(%{"temperature" => 0.2})
    assert Control.overrides()["temperature"] == nil

    assert {:error, :persistence_degraded} =
             Task.submit(@example |> File.read!() |> JSON.decode!() |> Map.put("id", "p.new"))

    assert {:error, 503, _} = Task.begin_chat("p.ro")
    assert Task.view_of("p.ro")["phase"] == "plan"

    assert {:error, msg} =
             LlmOs.Tools.apply_change("llmos_set_generation", %{"temperature" => 0.2})

    assert msg =~ "audit log cannot be written"

    # (status needs the engine; the audit route shows the same persistence)
    conn = LlmOs.Router.call(Plug.Test.conn(:get, "/v1/llmos/audit"), LlmOs.Router.init([]))
    assert JSON.decode!(conn.resp_body)["persistence"]["mode"] == "degraded"
  end

  test "the audit API shows the chain head and where it is kept" do
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.2})
    conn = LlmOs.Router.call(Plug.Test.conn(:get, "/v1/llmos/audit"), LlmOs.Router.init([]))
    body = JSON.decode!(conn.resp_body)
    assert body["head"] =~ ~r/^[0-9a-f]{64}$/
    assert body["head"] == Store.status().head
    assert body["persistence"]["mode"] == "disk"
    assert body["integrity"] == %{"audit" => "ok", "tasks" => "ok"}
    assert body["dropped"] == 0
  end

  test "segments rotate and the task file is rewritten; the chain holds across both", %{dir: dir} do
    Application.put_env(:llmos, :audit_segment_bytes, 1500)
    Application.put_env(:llmos, :tasks_file_bytes, 20_000)
    submit("p.long")
    :ok = Task.begin_chat("p.long")

    for n <- 1..20 do
      {:ok, _, _, _} = Control.set(%{"max_tokens" => 100 + n})
      Task.account("p.long", 0, 10)
    end

    assert File.exists?(Path.join(dir, "audit.1.jsonl"))
    lines = dir |> Path.join("tasks.jsonl") |> File.read!() |> String.split("\n", trim: true)
    assert length(lines) < 22

    reboot()

    st = Store.status()
    assert st.integrity == %{"audit" => "ok", "tasks" => "ok"}
    assert Task.view_of("p.long")["spent"]["tokens"] == 200
    seqs = Enum.map(entries(), & &1["seq"])
    assert seqs == Enum.sort(seqs)
    # boot 1, twenty sets, boot 2
    assert List.last(seqs) == 22
  end

  test "lines on disk pass the llmos-state schema", %{dir: dir} do
    submit("p.schema")
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.2}, %{"task_id" => "p.schema"})

    schema =
      LlmOs.Schema.load!(Path.expand("../priv/schemas/llmos-state.v1.schema.json", __DIR__))

    for f <- ["audit.jsonl", "tasks.jsonl"],
        line <- dir |> Path.join(f) |> File.read!() |> String.split("\n", trim: true) do
      assert LlmOs.Schema.validate(schema, JSON.decode!(line)) == :ok, "#{f}: #{line}"
    end
  end

  test "without a data disk nothing is written and no boot entry appears" do
    Application.delete_env(:llmos, :state_dir)
    reboot()
    assert Store.status().mode == :memory
    assert boot_entries() == []
    {:ok, _, _, 1} = Control.set(%{"temperature" => 0.2})
  end
end
