defmodule LlmOs.KnowledgeDiskTest do
  use ExUnit.Case, async: true
  alias LlmOs.KnowledgeDisk, as: Disk

  setup do
    dir = Path.join(System.tmp_dir!(), "knowledge-disk-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp change,
    do: %{"operation" => "put", "id" => "source", "previous_revision" => nil, "revision" => "r1"}

  defp entry, do: %{"change" => "knowledge_source", "knowledge_source" => change(), "seq" => 7}

  test "commit persists sources separately from body-free audit", %{dir: dir} do
    source = %{"source" => %{"text" => "합성 English private body", "revision" => "r1"}}

    audit = fn change, _ ->
      refute JSON.encode!(change) =~ "private body"
      {:ok, 7}
    end

    assert {:ok, 7} = Disk.commit(dir, source, change(), %{}, audit: audit)
    assert {:ok, ^source} = Disk.load(dir, %{}, [])
    assert Bitwise.band(File.stat!(Path.join(dir, "sources.json")).mode, 0o777) == 0o600
  end

  test "crash boundaries require audit before activation", %{dir: dir} do
    source = %{"source" => %{"text" => "synthetic", "revision" => "r1"}}

    assert {:error, :crash} =
             Disk.commit(dir, source, change(), %{}, hook: fn :prepared -> {:error, :crash} end)

    assert {:error, :recovery_required} = Disk.load(dir, %{}, [])
    assert {:ok, ^source} = Disk.load(dir, %{}, [entry()])
  end

  test "audit failure cannot activate prepared content", %{dir: dir} do
    assert {:error, :disk_full} =
             Disk.commit(dir, %{"source" => %{}}, change(), %{},
               audit: fn _, _ -> {:error, :disk_full} end
             )

    refute File.exists?(Path.join(dir, "sources.json"))
    assert {:error, :recovery_required} = Disk.load(dir, %{}, [])
  end

  test "crash after audit recovers and crash after activation remains committed", %{dir: dir} do
    for stage <- [:audited, :activated] do
      sub = Path.join(dir, Atom.to_string(stage))
      File.mkdir_p!(sub)
      sources = %{"source" => %{"revision" => "r1"}}

      assert {:error, :crash} =
               Disk.commit(sub, sources, change(), %{},
                 audit: fn _, _ -> {:ok, 7} end,
                 hook: fn current -> if current == stage, do: {:error, :crash}, else: :ok end
               )

      assert {:ok, ^sources} = Disk.load(sub, %{}, [entry()])
    end
  end
end
