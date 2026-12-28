defmodule LlmOs.ApiKey do
  @moduledoc """
  The key of the network API (`:8080`, `/v1/*` and `/apps/*`), and the one a
  machine makes for itself (docs/first-boot-key.ko.md).

  The first of these that is there counts:

    1. `llmos.api_key=` on the kernel command line;
    2. `/data/llmos/api_key` (or `llmos.api_key_file=`), if not empty;
    3. a key made at random by `settle/0`.

  Only `llmos.api_key_auto=0` leaves 3 out: a machine with neither of the
  first two is then open to its whole network, and says so at boot. There
  nothing is decided ahead: the command line and the file are read for every
  request.

  Otherwise `settle/0` decides once per boot, before the network port opens,
  and from then on the answer is in memory: a part of the machine that
  starts again does not change it, only `replace/0` does (`/key new` at the
  machine). A made key is kept on the data disk when there is one; if not,
  or when the disk cannot be read or written, for this boot only.
  Should there be no randomness to trust there is no key, and the network
  API stays shut (`:unavailable`).

  The key itself goes to the machine's own screen only (`LlmOs.KeyScreen`,
  `LlmOs.Display`): never to stdout (the serial port), a log, HTTP or the
  audit log. `info/0` is what the rest may say about it.
  """

  alias LlmOs.{Cmdline, Control, Setup, Store}

  @state {__MODULE__, :state}
  # 32 letters and digits: 5 bits each. No 0/o and 1/l, no upper case.
  @alphabet ~c"abcdefghijkmnpqrstuvwxyz23456789" |> List.to_tuple()
  @hwrng_timeout 5_000

  @doc "Does this machine make its own key when it was given none?"
  # Yes, unless the command line says no in so many words. The application
  # setting is for `mix test`, where most tests have no key.
  def auto? do
    default = Application.get_env(:llmos, :api_key_auto, "1")
    Cmdline.get("llmos.api_key_auto", default) not in ["0", "off"]
  end

  @doc "What a network request must bring: `{:key, key}`, `:open`, or `:unavailable` (refuse all)."
  def required do
    if auto?() do
      case state() do
        %{key: key} when is_binary(key) -> {:key, key}
        # Also before `settle/0`, or should it fail: shut, not open.
        _ -> :unavailable
      end
    else
      case given() do
        {_, key} when is_binary(key) -> {:key, key}
        _ -> :open
      end
    end
  end

  @doc """
  About the settled key, without the key: `%{source, kept, reason}`.
  `source` is `:cmdline`, `:file`, `:made` or `:unavailable`, `kept` is
  `"disk"`, `"memory"` or nil. Nil with `llmos.api_key_auto=0`.
  """
  def info do
    if auto?(), do: Map.delete(state() || unavailable(:not_settled), :key)
  end

  @doc "The settled key, for the machine's own screen only. Nil if there is none."
  def reveal, do: if(auto?(), do: (state() || %{})[:key])

  @doc "Is the key (or why there is none) shown on this boot without being asked for?"
  def show_at_boot? do
    case info() do
      nil -> false
      %{source: s} when s in [:made, :unavailable] -> true
      _ -> Cmdline.get("llmos.api_key_show") == "1"
    end
  end

  # ------------------------------------------------------------------ boot

  @doc """
  As a child of the application's supervisor, between the audit log and the
  network port: settles the key and leaves no process behind.
  """
  def child_spec(_),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}, restart: :temporary}

  def start_link do
    settle()
    :ignore
  end

  @doc """
  Decides the key of this boot, once. With `llmos.api_key_auto=0` it only
  says so when there is no key at all.
  """
  def settle do
    cond do
      not auto?() ->
        if required() == :open, do: LlmOs.System.say("api_key", describe(:open, false))

      state() == nil ->
        :persistent_term.put(@state, decide())
        say()

      true ->
        :ok
    end

    :ok
  end

  @doc false
  def forget, do: :persistent_term.erase(@state)

  defp state, do: :persistent_term.get(@state, nil)

  defp unavailable(reason), do: %{source: :unavailable, key: nil, kept: nil, reason: reason}

  # Whatever goes wrong ends with a key in memory or a shut API. The error is
  # not printed: it could have the key in it.
  defp decide do
    case given() do
      {:cmdline, key} -> %{source: :cmdline, key: key, kept: nil, reason: nil}
      {:file, key} -> %{source: :file, key: key, kept: "disk", reason: nil}
      {:none, disk} -> make(disk)
    end
  rescue
    _ -> unavailable(:failed)
  catch
    _, _ -> unavailable(:failed)
  end

  # `disk`: nil when a key may be written, else why not.
  defp make(disk) do
    case random_key() do
      {:ok, key} ->
        {kept, reason} = keep_new(key, disk)
        %{source: :made, key: key, kept: kept, reason: reason}

      {:error, reason} ->
        unavailable(reason)
    end
  end

  # Written beside its place, recorded, then moved there: the file and the
  # entry say the same, and a disk that cannot take the key is found out
  # before the entry is written.
  defp keep_new(key, nil) do
    with :ok <- writable(),
         :ok <- write_new(key) do
      with :ok <- note("created", "disk"),
           :ok <- move_new() do
        {"disk", nil}
      else
        {:error, :persistence_degraded} ->
          File.rm(new_path())
          {"memory", :not_recorded}

        {:error, reason} ->
          File.rm(new_path())
          note("created", "memory")
          {"memory", reason}
      end
    else
      {:error, reason} ->
        File.rm(new_path())
        keep_new(key, reason)
    end
  end

  defp keep_new(_key, reason) do
    case note("created", "memory") do
      :ok -> {"memory", reason}
      {:error, _} -> {"memory", :not_recorded}
    end
  end

  defp say do
    LlmOs.System.say("api_key", describe(info(), LlmOs.KeyScreen.available?()))
  end

  @doc false
  # The boot line: that there is a key and where to see it, not the key.
  def describe(%{source: :cmdline}, _), do: ["set by the kernel command line"]

  def describe(%{source: :file}, screen?),
    do: ["read from the disk", if(screen?, do: "(type /key at the machine to see it)")]

  def describe(%{source: :made, kept: kept, reason: reason}, screen?) do
    [
      "made at boot",
      {"kept", kept},
      if(reason not in [nil, :no_data_volume], do: {"not_on_disk", reason}),
      if(screen?,
        do: "(shown on the screen only)",
        else: "NO SCREEN to show it on: " <> no_screen(kept)
      )
    ]
  end

  def describe(:open, _),
    do: [
      "NONE",
      "WARNING: llmos.api_key_auto=0 leaves the network API open",
      "everyone who reaches this machine can use it"
    ]

  def describe(%{source: :unavailable, reason: reason}, _),
    do: [
      "NONE",
      {"reason", reason},
      "the network API is shut",
      "make the image with API_KEY= (mkusb.sh) or put a key in /data/llmos/api_key"
    ]

  defp no_screen("disk"),
    do: "read it from llmos/api_key on the data disk, or start with llmos.api_key="

  defp no_screen(_),
    do: "start with llmos.api_key=, or put a key in llmos/api_key on a data disk"

  # --------------------------------------------------------------- replace

  @doc """
  Makes a new key; the old one is refused from then on. For the person at
  the machine (`/key new`), not reachable over HTTP. The audit entry comes
  first (docs/first-boot-key.ko.md 5절): if it cannot be written, or the disk
  does not take the key after it, the old key stays.

  `:ok` or `{:error, reason}`: `:not_auto`, `:cmdline`, `:persistence_degraded`,
  `:no_randomness` or what the disk said.
  """
  def replace do
    :global.trans({__MODULE__, self()}, &do_replace/0, [node()])
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  defp do_replace do
    case info() do
      nil ->
        {:error, :not_auto}

      %{source: :cmdline} ->
        {:error, :cmdline}

      _ ->
        kept = if writable() == :ok, do: "disk", else: "memory"

        with {:ok, key} <- random_key(),
             :ok <- note("replaced", kept),
             :ok <- if(kept == "disk", do: store(key), else: :ok) do
          :persistent_term.put(@state, %{source: :made, key: key, kept: kept, reason: nil})
          :ok
        end
    end
  end

  defp store(key) do
    with :ok <- write_new(key), :ok <- move_new() do
      :ok
    else
      {:error, _} = e ->
        File.rm(new_path())
        e
    end
  end

  defp note(event, kept) do
    case Control.note_api_key(event, kept) do
      {:ok, _seq} -> :ok
      {:error, _} = e -> e
    end
  catch
    :exit, _ -> {:error, :persistence_degraded}
  end

  # ------------------------------------------------------------------ files

  # `{:cmdline | :file, key}` or `{:none, nil | reason}`; the reason why the
  # file must be left alone (it is there and cannot be read).
  defp given do
    case Cmdline.get("llmos.api_key") do
      key when is_binary(key) and key != "" ->
        {:cmdline, key}

      _ ->
        case File.read(path()) do
          {:ok, text} ->
            key = String.trim(text)
            if key == "", do: {:none, nil}, else: {:file, key}

          {:error, reason} when reason in [:enoent, :enotdir] ->
            {:none, nil}

          {:error, reason} ->
            {:none, reason}
        end
    end
  end

  defp path do
    Cmdline.get("llmos.api_key_file") ||
      Path.join([Setup.data_dir() || "/data", "llmos", "api_key"])
  end

  defp new_path, do: path() <> ".new"

  # Only on the data disk: anywhere else is memory too, whatever it looks like.
  defp writable do
    dir = Setup.data_dir()

    cond do
      dir == nil -> {:error, :no_data_volume}
      not String.starts_with?(path(), String.trim_trailing(dir, "/") <> "/") -> {:error, :no_data_volume}
      Store.status().mode == :degraded -> {:error, :persistence_degraded}
      true -> :ok
    end
  catch
    :exit, _ -> {:error, :persistence_degraded}
  end

  # Mode 0600 before the key is in it, and synced before it takes its name.
  defp write_new(key) do
    p = new_path()

    with :ok <- File.mkdir_p(Path.dirname(p)),
         :ok <- File.write(p, ""),
         :ok <- File.chmod(p, 0o600) do
      synced(p, [:write], &:file.write(&1, key <> "\n"))
    end
  end

  defp move_new do
    with :ok <- File.rename(new_path(), path()) do
      # The new name has to reach the disk as well: the directory's sync on
      # Linux, any file's on Asterinas (kernel patch 9013).
      synced(Path.dirname(path()), [:read, :directory], fn _ -> :ok end)
      synced(path(), [:read, :write], fn _ -> :ok end)
      :ok
    end
  end

  defp synced(path, modes, fun) do
    with {:ok, fd} <- :file.open(path, [:raw, :binary | modes]) do
      result = with :ok <- fun.(fd), do: :file.sync(fd)
      :file.close(fd)
      result
    end
  end

  # ------------------------------------------------------------- randomness

  @doc """
  A new key, `k7mq-3xwd-9rta-hn5e`: 80 bits as 16 letters and digits.

  `{:error, :no_randomness}` on a machine whose kernel had nothing but a
  clock to start its random numbers from: Asterinas then takes the TSC, and
  `getrandom` neither blocks nor fails, so it has to be asked for here.
  A CPU with `RDRAND` seeds the kernel well; without one, 32 bytes from
  `/dev/hwrng` (virtio-rng) are mixed in.
  """
  def random_key do
    cond do
      rdrand?() ->
        {:ok, encode(:crypto.strong_rand_bytes(10))}

      seed = hwrng() ->
        <<bits::binary-size(10), _::binary>> =
          :crypto.hash(:sha256, [seed, :crypto.strong_rand_bytes(32)])

        {:ok, encode(bits)}

      true ->
        {:error, :no_randomness}
    end
  end

  @doc false
  def encode(<<bits::binary-size(10)>>) do
    for(<<n::5 <- bits>>, do: elem(@alphabet, n))
    |> Enum.chunk_every(4)
    |> Enum.join("-")
  end

  defp rdrand? do
    case File.read(source(:cpuinfo, "/proc/cpuinfo")) do
      {:ok, text} -> Regex.match?(~r/^flags\s*:.*\brdrand\b/m, text)
      _ -> false
    end
  end

  # 32 bytes or nil. The device may block or be there without anything
  # behind it, so another process reads it.
  defp hwrng do
    path = source(:hwrng, "/dev/hwrng")

    task =
      Task.async(fn ->
        with {:ok, fd} <- :file.open(path, [:read, :raw, :binary, :device]) do
          data = read_full(fd, "")
          :file.close(fd)
          data
        end
      end)

    case Task.yield(task, @hwrng_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, <<_::binary-size(32)>> = seed} -> if constant?(seed), do: nil, else: seed
      _ -> nil
    end
  end

  defp read_full(_fd, acc) when byte_size(acc) == 32, do: acc

  defp read_full(fd, acc) do
    case :file.read(fd, 32 - byte_size(acc)) do
      {:ok, more} when more != "" -> read_full(fd, acc <> more)
      _ -> nil
    end
  end

  # A device that answers with one repeated byte is not a source.
  defp constant?(<<first, rest::binary>>), do: rest == :binary.copy(<<first>>, byte_size(rest))

  defp source(name, default),
    do: Application.get_env(:llmos, :random_sources, []) |> Keyword.get(name, default)
end
