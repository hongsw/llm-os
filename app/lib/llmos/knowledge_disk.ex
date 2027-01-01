defmodule LlmOs.KnowledgeDisk do
  @moduledoc "Prepared source state, durable body-free audit, then atomic activation."
  # A pending operation is never served. Recovery requires its exact audit metadata.
  def load(dir, initial, audit) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, state} <- read(Path.join(dir, "sources.json"), initial),
         {:ok, pending} <- read(Path.join(dir, "pending.json"), nil) do
      case pending do
        nil ->
          {:ok, state}

        %{"sources" => sources, "change" => change} ->
          case Enum.find(
                 audit,
                 &(&1["change"] == "knowledge_source" and &1["knowledge_source"] == change)
               ) do
            nil ->
              {:error, :recovery_required}

            entry ->
              with :ok <- activate(dir, sources, entry["seq"]), do: {:ok, sources}
          end

        _ ->
          {:error, :recovery_required}
      end
    end
  end

  def commit(dir, sources, change, admin, opts \\ []) do
    hook = Keyword.get(opts, :hook, fn _ -> :ok end)
    audit = Keyword.get(opts, :audit, &LlmOs.Control.note_knowledge_source/2)

    with :ok <-
           write(Path.join(dir, "pending.json"), %{"sources" => sources, "change" => change}),
         :ok <- hook.(:prepared),
         {:ok, seq} <- audit.(change, admin),
         :ok <- hook.(:audited),
         :ok <- activate(dir, sources, seq),
         :ok <- hook.(:activated) do
      {:ok, seq}
    end
  end

  defp activate(dir, sources, seq) do
    with :ok <-
           write(Path.join(dir, "sources.json"), %{"sources" => sources, "audit_seq" => seq}),
         :ok <- File.rm(Path.join(dir, "pending.json")),
         :ok <- sync_dir(dir),
         do: :ok
  end

  defp read(path, default) do
    case File.read(path) do
      {:error, :enoent} ->
        {:ok, default}

      {:ok, bytes} when byte_size(bytes) <= 16_000_000 ->
        case JSON.decode(bytes) do
          {:ok, %{"sources" => s} = data} when is_map(s) ->
            {:ok, if(String.ends_with?(path, "pending.json"), do: data, else: s)}

          _ ->
            {:error, :recovery_required}
        end

      _ ->
        {:error, :recovery_required}
    end
  end

  def write(path, data) do
    tmp = path <> ".new"

    with {:ok, fd} <- :file.open(tmp, [:write, :binary, :raw]) do
      result =
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- :file.write(fd, JSON.encode!(data)),
             do: :file.sync(fd)

      :file.close(fd)
      with :ok <- result, :ok <- File.rename(tmp, path), do: sync_dir(Path.dirname(path))
    end
  end

  defp sync_dir(dir) do
    with {:ok, fd} <- :file.open(String.to_charlist(dir), [:read, :raw, :directory]) do
      result = :file.sync(fd)
      :file.close(fd)
      result
    end
  end
end
