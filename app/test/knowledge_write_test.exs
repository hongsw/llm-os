defmodule LlmOs.KnowledgeWriteTest do
  use ExUnit.Case, async: false
  alias LlmOs.{KnowledgeRead, Control, Store}

  setup do
    dir = Path.join(System.tmp_dir!(), "knowledge-write-#{System.unique_integer([:positive])}")
    for m <- [Control, Store], Process.whereis(m), do: GenServer.stop(m)
    {:ok, _} = GenServer.start(Store, [dir: Path.join(dir, "audit")], name: Store)
    {:ok, _} = GenServer.start(Control, [], name: Control)

    generator = fn id, source ->
      {:ok,
       %{
         "markdown" => source["text"],
         "model" => "fixture",
         "source_revision" => source["revision"],
         "id" => id
       }}
    end

    start_supervised!({KnowledgeRead, dir: Path.join(dir, "sources"), generator: generator})

    on_exit(fn ->
      for m <- [Control, Store], Process.whereis(m), do: GenServer.stop(m)
      {:ok, _} = GenServer.start(Store, [], name: Store)
      {:ok, _} = GenServer.start(Control, [], name: Control)
      File.rm_rf!(dir)
    end)

    :ok
  end

  defp put(revision, text),
    do:
      KnowledgeRead.mutate(
        "put",
        "source",
        %{"title" => "합성 Synthetic", "text" => text, "expected_revision" => revision},
        %{"method" => "secret"}
      )

  test "concurrent CAS has one winner; delete records active revision; recreation never reuses revision" do
    assert {:ok, original} = put(nil, "합성 원문 English original")

    results =
      1..2
      |> Enum.map(fn n -> Task.async(fn -> put(original, "합성 revision #{n}") end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :revision_conflict})) == 1
    {:ok, active} = Enum.find(results, &match?({:ok, _}, &1))
    assert {:ok, nil} = KnowledgeRead.mutate("delete", "source", %{}, %{"method" => "secret"})

    deleted =
      Control.audit().entries |> Enum.find(&(&1["knowledge_source"]["operation"] == "delete"))

    assert deleted["knowledge_source"]["previous_revision"] == active
    assert {:ok, recreated} = put(nil, "다시 만든 합성 English recreated")
    refute recreated in [original, active]
    refute JSON.encode!(Control.audit().entries) =~ "English"
  end

  test "restart preserves committed originals" do
    assert {:ok, revision} = put(nil, "한영 Synthetic")
    supervisor = elem(ExUnit.fetch_test_supervisor(), 1)
    Supervisor.terminate_child(supervisor, KnowledgeRead)
    Supervisor.restart_child(supervisor, KnowledgeRead)
    assert {:ok, sources} = GenServer.call(KnowledgeRead, :snapshot)
    assert sources["source"]["revision"] == revision
    assert sources["source"]["text"] == "한영 Synthetic"
  end

  test "late wiki cannot revive a deleted and recreated source" do
    owner = self()

    :sys.replace_state(KnowledgeRead, fn state ->
      %{
        state
        | generator: fn _, source ->
            send(owner, {:generating, self(), source["revision"]})

            receive do
              :continue -> :ok
            end

            {:ok,
             %{
               "markdown" => source["text"],
               "model" => "fixture",
               "source_revision" => source["revision"]
             }}
          end
      }
    end)

    {:ok, old} = put(nil, "old synthetic")
    assert_receive {:generating, worker, ^old}
    assert {:ok, nil} = KnowledgeRead.mutate("delete", "source", %{}, %{"method" => "secret"})
    {:ok, new} = put(nil, "new synthetic")
    send(worker, :continue)
    assert_receive {:generating, next, ^new}
    {:ok, sources} = GenServer.call(KnowledgeRead, :snapshot)
    refute Map.has_key?(sources["source"], "wiki")
    send(next, :continue)
    :sys.get_state(KnowledgeRead)
  end
end
