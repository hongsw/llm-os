defmodule LlmOs.Devices.Grants do
  @moduledoc """
  Which app may use which kind of device, across reboots
  (docs/persistence.ko.md section 15).

  The audit log is the record: a grant or a revoke is a `device_grant` entry,
  synced to the disk before it counts. But the log is cut at its limit, and a
  permission must outlive that, so what is granted is also kept in
  `<data>/llmos/state/device_grants.json` with the number of the entry it goes
  up to; at boot the entries after that number are applied to it.

  When the file cannot be written after a revoke was logged, the revoke is
  answered as not recorded: the entry would be cut off one day and the old
  file would speak again. `LlmOs.Devices` calls this from a process that does
  nothing else.
  """
  require Logger

  alias LlmOs.{Control, State, Store}

  @file_name "device_grants.json"
  # The names of llmos-state v1 `deviceGrant`. `LlmOs.Devices` gives the two of
  # sound; the others belong to docs/security-layers.ko.md and are only kept.
  @permissions ["audio.input", "audio.output", "network", "unconfined"]

  # granted: {app, permission} that work now. unrecorded: changes the disk may
  # not know; asking again tries to write them again.
  defstruct granted: MapSet.new(), unrecorded: MapSet.new(), seq: 0

  def granted?(g, key), do: MapSet.member?(g.granted, key)

  @doc "Is it already so, in effect and on the disk?"
  def settled?(g, key, granted), do: granted?(g, key) == granted and not MapSet.member?(g.unrecorded, key)

  @doc "What was granted: after a crash of `LlmOs.Devices` as it was, at boot from the disk."
  def load, do: State.get(:device_grants) || keep(read())

  @doc "For a restart of `LlmOs.Devices`; a revoke the disk does not know must not be lost."
  def keep(g) do
    State.put(:device_grants, g)
    g
  end

  @doc false
  def unrecorded(g, key),
    do: %{g | granted: MapSet.delete(g.granted, key), unrecorded: MapSet.put(g.unrecorded, key)}

  @doc "Writes a change. `{:ok, grants}` or `{:error, :persistence_degraded, grants}`."
  def record(g, {app, permission} = key, granted, {authorized_by, admin}) do
    entry = %{
      "event" => if(granted, do: "granted", else: "revoked"),
      "app" => app,
      "permission" => permission,
      "authorized_by" => authorized_by
    }

    with {:ok, seq} <- Control.note_device_grant(entry, admin) do
      new = %{put(g, key, granted) | seq: seq, unrecorded: MapSet.delete(g.unrecorded, key)}

      case save(new) do
        :ok ->
          {:ok, new}

        # The log has it, and that is what the next boot reads.
        {:error, _} when granted ->
          {:ok, new}

        {:error, _} ->
          {:error, :persistence_degraded, unrecorded(new, key)}
      end
    else
      {:error, _} when granted -> {:error, :persistence_degraded, g}
      {:error, _} -> {:error, :persistence_degraded, unrecorded(g, key)}
    end
  end

  defp put(g, key, true), do: %{g | granted: MapSet.put(g.granted, key)}
  defp put(g, key, false), do: %{g | granted: MapSet.delete(g.granted, key)}

  # ------------------------------------------------------------- the disk

  defp path do
    case Store.status() do
      %{dir: dir} when is_binary(dir) -> Path.join(dir, @file_name)
      _ -> nil
    end
  end

  defp read do
    case path() do
      nil ->
        %__MODULE__{}

      p ->
        {seq, granted} = decode(p) || decode(p <> ".new") || {0, []}
        saved = %__MODULE__{granted: MapSet.new(granted), seq: seq}

        g =
          for %{"change" => "device_grant", "seq" => n, "device_grant" => e} <- Control.audit().entries,
              n > seq,
              reduce: saved do
            g -> %{put(g, {e["app"], e["permission"]}, e["event"] == "granted") | seq: n}
          end

        if g != saved, do: save(g)
        g
    end
  end

  defp decode(p) do
    with {:ok, body} <- File.read(p),
         {:ok, %{"llmos_device_grants" => 1, "seq" => seq, "granted" => list}}
         when is_integer(seq) and is_list(list) <- JSON.decode(body) do
      {seq, for(%{"app" => a, "permission" => k} when is_binary(a) and k in @permissions <- list, do: {a, k})}
    else
      _ -> nil
    end
  end

  # The spare is complete on the disk before the file itself is touched, as in
  # LlmOs.Setup: a power cut in the middle leaves one of the two.
  defp save(g) do
    case path() do
      nil ->
        :ok

      p ->
        json =
          JSON.encode!(%{
            "llmos_device_grants" => 1,
            "seq" => g.seq,
            "granted" => for({a, k} <- Enum.sort(g.granted), do: %{"app" => a, "permission" => k})
          })

        with :ok <- write_synced(p <> ".new", json), :ok <- write_synced(p, json) do
          :ok
        else
          {:error, reason} = e ->
            Logger.error("devices: #{@file_name} cannot be written: #{inspect(reason)}")
            e
        end
    end
  end

  defp write_synced(path, data) do
    with {:ok, fd} <- :file.open(path, [:write, :binary, :raw]) do
      r = with :ok <- :file.write(fd, data), do: :file.sync(fd)
      :file.close(fd)
      r
    end
  end
end
