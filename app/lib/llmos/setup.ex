defmodule LlmOs.Setup do
  @moduledoc """
  The backend the person chose on the console's first screen, kept on the
  data disk so that the next boot goes straight to the chat.

  Stored as JSON in `<data>/llmos/setup.json` (`<data>` is `UNIAPP_DATA`,
  `/data` when `/init` mounted a data volume):

      {"backend": "gateway", "upstream": "https://host/v1", "model": "name", "lang": "ko", "tz": "Asia/Seoul"}
      {"backend": "builtin", "model": "/data/models/x.gguf", "lang": "en"}
      {"tz": "Europe/Berlin"}
      {"lang": "ko"}

  `tz` is the time zone of the first screen (`LlmOs.TimeZone`,
  docs/timezone.ko.md): only for showing local time and telling the model
  the current time. `lang` is the language the person chose for the
  machine's screens (docs/language.ko.md); the language a conversation
  switches to is never written here. A file with only these and no backend
  (the command line chose it, or it is not chosen yet) keeps them;
  `current/0` is nil for it.

  The API key is not in it. It goes to `<data>/llmos/upstream_api_key`
  (mode 0600), the file `LlmOs.Upstream` already reads.

  The kernel command line wins over this file: `llmos.backend=` or
  `llmos.upstream=` there means the boot is configured and the saved choice
  is ignored. `llmos.setup=1` shows the first screen again; so does `/setup`
  in the console chat, and so does deleting the file. While the command line
  names a backend, neither does: there is nothing to choose.

  A change of where conversations go (backend, upstream address, upstream
  key) is made by `change/3` only: authorised, written to the audit log
  first, and then carried out in an order that never leaves a key beside an
  address it was not entered for (docs/setup-approval.ko.md).
  """

  alias LlmOs.{Control, Upstream}

  @key {__MODULE__, :current}

  @doc "Directory of the data volume, or nil when there is none."
  def data_dir do
    case System.get_env("UNIAPP_DATA") do
      nil -> nil
      "" -> nil
      dir -> dir
    end
  end

  @doc """
  Before anything is read from or written to `<data>/llmos` (keys, settings,
  the audit log, tasks): root's and closed to everybody else, also where an
  earlier version, or the tool that made the volume, left it open. Nothing
  happens without a data volume.
  """
  def close_dir do
    if data = data_dir() do
      dir = Path.join(data, "llmos")

      with :ok <- File.mkdir_p(dir), :ok <- own(dir), :ok <- File.chmod(dir, 0o700) do
        :ok
      else
        {:error, reason} ->
          LlmOs.System.say("data_error", ["#{dir} stays readable by others", reason: reason])
          {:error, reason}
      end
    else
      :ok
    end
  end

  # beam.smp is root in the image; on a host (`mix test`) the directory is
  # the user's own.
  defp own(dir) do
    case {File.stat("/proc/self"), File.stat(dir)} do
      {{:ok, %{uid: 0}}, {:ok, %{uid: uid, gid: gid}}} when uid != 0 or gid != 0 ->
        with :ok <- File.chown(dir, 0), do: File.chgrp(dir, 0)

      _ ->
        :ok
    end
  end

  def path, do: data_dir() && Path.join([data_dir(), "llmos", "setup.json"])
  def key_path, do: data_dir() && Path.join([data_dir(), "llmos", "upstream_api_key"])

  @doc "The saved backend choice as a map with string keys (with `tz` and `lang` if set), or nil."
  def current do
    case file() do
      %{"backend" => b} = m when b in ["builtin", "gateway"] -> m
      _ -> nil
    end
  end

  @doc "The chosen time zone id (one of `LlmOs.TimeZone.all/0`), or nil when none was chosen."
  def tz do
    case file() do
      %{"tz" => tz} -> if LlmOs.TimeZone.valid?(tz), do: tz
      _ -> nil
    end
  end

  @doc """
  The language chosen for the machine's screens, `"ko"` or `"en"`, or nil
  when none was. An older console also saved the language it heard in the
  chat; one that no screen has counts as none.
  """
  def lang do
    case file() do
      %{"lang" => l} when l in ["ko", "en"] -> l
      _ -> nil
    end
  end

  # The whole file (or what this boot set without a data disk), or nil.
  defp file do
    case :persistent_term.get(@key, :unread) do
      :unread ->
        value = read()
        :persistent_term.put(@key, value)
        value

      value ->
        value
    end
  end

  @doc "Re-reads the file (tests, or after it changed underneath)."
  def reload do
    :persistent_term.erase(@key)
    current()
  end

  @doc "Does the command line choose the backend itself?"
  def cmdline_configured? do
    LlmOs.Cmdline.get("llmos.backend") != nil or LlmOs.Cmdline.get("llmos.upstream") != nil
  end

  @doc "Should the console show the first screen?"
  def needed? do
    not cmdline_configured?() and
      (LlmOs.Cmdline.get("llmos.setup") == "1" or current() == nil)
  end

  @doc """
  Saves a choice and makes it the running one (the caller then calls
  `LlmOs.Application.apply_backend/0`). `api_key` (gateway only): a new key,
  `""` to delete the saved one, `nil` to keep it. It is kept only while the
  upstream address stays the same. A saved `tz` or `lang` stays unless
  `choice` brings one.

  When the destination changes (`preview/2`), `authorize` is called with the
  change and answers `{:ok, authorized_by, admin | nil}` or `{:error,
  reason}`. Then the `setup` audit entry is written, and only then does
  anything change.

  Returns

    * `{:ok, :ok}`: saved.
    * `{:ok, {:error, reason}}`: applies to this boot, but was not (all)
      saved; `:no_data_volume` when there is no disk.
    * `{:error, reason}`: nothing changed. `:persistence_degraded` (no audit
      entry could be written, or the old key could not be removed),
      `:configured_by_cmdline`, `{:upstream, message}`, or what `authorize`
      said.
  """
  def change(choice, api_key, authorize) when is_map(choice) and is_function(authorize, 1) do
    locked(fn ->
      with {:ok, plan} <- plan(choice, api_key),
           {:ok, by} <- authorized(plan.change, authorize) do
        run(plan, by)
      end
    end)
  end

  @doc """
  The change of the destination that `change/3` would make now, as the
  `setup` object of the audit entry without `authorized_by`, or nil when
  conversations would go on as before (only model, language or time zone).
  The key is only ever `"set"` or `"unset"` in it.
  """
  def preview(choice, api_key) do
    case plan(choice, api_key) do
      {:ok, %{change: c}} -> c
      {:error, _} -> nil
    end
  end

  @doc """
  Saves the time zone (`"tz"`), the screens' language (`"lang"`) or both,
  keeping the backend choice (or its absence). `:ok` or `{:error, reason}`;
  it applies to this boot either way.
  """
  def put(%{} = settings) when map_size(settings) > 0 do
    settings = Map.take(settings, ["tz", "lang"])
    locked(fn -> write_choice(Map.merge(file() || %{}, settings)) end)
  end

  # One writer at a time: two changes, or a change and a time zone, must not
  # mix their reads and writes of the file.
  defp locked(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  defp authorized(nil, _), do: {:ok, nil}

  defp authorized(change, authorize) do
    case authorize.(change) do
      {:ok, by, admin} when is_binary(by) -> {:ok, {by, admin}}
      {:error, _} = e -> e
    end
  end

  @doc false
  # `%{choice, key, moved?, change}`; `change` is nil when the destination
  # stays. A new key always counts as a change, also when it equals the saved
  # one: saying otherwise would tell a caller without a token whether it
  # guessed the key.
  def plan(choice, api_key) do
    choice = for {k, v} <- choice, v != nil, into: %{}, do: {to_string(k), v}
    kept = for {k, v} when v != nil <- [{"tz", tz()}, {"lang", lang()}], into: %{}, do: {k, v}
    choice = Map.merge(kept, choice)
    before = Upstream.destination()

    with false <- cmdline_configured?(),
         {:ok, target} <- target(choice, api_key, before) do
      new_key? = target["backend"] == "gateway" and api_key not in [nil, ""] and key_path() != nil

      change =
        if before != target or new_key?,
          do: %{"before" => before, "after" => target, "key_replaced" => new_key?}

      {:ok,
       %{
         choice: choice,
         key: api_key,
         moved?: before["upstream"] != target["upstream"],
         change: change
       }}
    else
      true -> {:error, :configured_by_cmdline}
      {:error, _} = e -> e
    end
  end

  defp target(%{"backend" => "builtin"}, _key, _before), do: {:ok, Upstream.builtin()}

  defp target(%{"backend" => "gateway"} = choice, key, before) do
    case Upstream.parse_url(choice["upstream"] || "") do
      {:ok, %{url: url}} ->
        {:ok, %{"backend" => "gateway", "upstream" => url, "api_key" => key_after(key, url, before)}}

      {:error, reason} ->
        {:error, {:upstream, reason}}
    end
  end

  defp key_after(key, url, before) do
    case Upstream.fixed_key() do
      # The command line names the key: what is saved here does not matter.
      {:fixed, k} -> if k, do: "set", else: "unset"
      :stored when key == "" -> "unset"
      :stored when is_binary(key) -> if key_path(), do: "set", else: "unset"
      :stored -> if before["upstream"] == url, do: before["api_key"], else: "unset"
    end
  end

  @doc false
  # The steps of a change, in the order of docs/setup-approval.ko.md 4. The
  # power may go after any of them: a key is never on the disk beside an
  # address it was not entered for, and the audit log is never behind.
  def steps(plan, by) do
    [
      audit: fn -> note(plan.change, by) end,
      drop_key: fn -> drop_old_key(plan) end,
      address: fn -> write_choice(plan.choice) end,
      key: fn -> write_key(plan.key) end
    ]
  end

  defp run(plan, by) do
    failed =
      Enum.find_value(steps(plan, by), fn {name, step} ->
        case step.() do
          :ok -> nil
          {:error, reason} -> {name, reason}
        end
      end)

    case failed do
      nil ->
        {:ok, :ok}

      {:audit, _} ->
        {:error, :persistence_degraded}

      {step, reason} ->
        correct(plan.change, by)
        if step == :drop_key, do: {:error, :persistence_degraded}, else: {:ok, {:error, reason}}
    end
  end

  defp note(nil, _by), do: :ok

  defp note(change, {authorized_by, admin}) do
    case Control.note_setup(Map.put(change, "authorized_by", authorized_by), admin) do
      {:ok, _seq} -> :ok
      {:error, _} = e -> e
    end
  end

  # A disk that failed after the entry was written: the last entry must say
  # what is in effect, so one more says how it ended.
  defp correct(nil, _by), do: :ok

  defp correct(%{"after" => recorded}, by) do
    actual = Upstream.destination()

    if actual != recorded,
      do: note(%{"before" => recorded, "after" => actual, "key_replaced" => false}, by),
      else: :ok
  end

  defp drop_old_key(%{moved?: false}), do: :ok

  # The built-in engine sends no key anywhere, so a file that cannot be
  # removed does not stop the way back to it; the next gateway address does
  # not get past this step while the file is there.
  defp drop_old_key(%{choice: %{"backend" => "builtin"}}) do
    delete_key()
    :ok
  end

  defp drop_old_key(_plan), do: delete_key()

  defp write_choice(choice) do
    :persistent_term.put(@key, choice)

    with path when is_binary(path) <- path() || {:error, :no_data_volume},
         :ok <- File.mkdir_p(Path.dirname(path)),
         json = JSON.encode!(choice),
         :ok <- write_synced(spare(path), json) do
      write_synced(path, json)
    end
  end

  # Writing a file empties it first, so a power cut in the middle leaves it
  # empty or cut short, and the choice saved before is gone too. The spare is
  # complete on the disk before the file itself is touched, and `read/0` takes
  # it when the file is there but broken. Not a rename: ext2 has no journal,
  # and a rename cut in the middle can leave neither name.
  defp spare(path), do: path <> ".new"

  @doc "Forgets the saved choice and deletes the file (the time zone and the language too)."
  def clear do
    :persistent_term.put(@key, nil)
    if p = path(), do: Enum.each([spare(p), p], &File.rm/1)
    :ok
  end

  # Emptied and synced before it is removed: the removal alone may still be
  # in the cache when the power goes, and the key would be back.
  defp delete_key do
    p = key_path()

    if p && File.exists?(p) do
      with :ok <- write_synced(p, "") do
        File.rm(p)
        :ok
      end
    else
      :ok
    end
  end

  defp write_key(nil), do: :ok
  defp write_key(""), do: delete_key()

  # Mode 0600 before the key is in it.
  defp write_key(key) when is_binary(key) do
    p = key_path()

    with :ok <- File.write(p, ""),
         :ok <- File.chmod(p, 0o600) do
      write_synced(p, key <> "\n")
    end
  end

  # fsync before returning: the machine may be switched off at any moment
  # (there is no shutdown command to flush the page cache), and a choice
  # that is only in the cache is lost with it.
  defp write_synced(path, data) do
    with {:ok, fd} <- :file.open(path, [:write, :binary, :raw]) do
      result =
        with :ok <- :file.write(fd, data),
             do: :file.sync(fd)

      :file.close(fd)
      result
    end
  end

  # No file: nothing was chosen (deleting it asks again), whatever the spare
  # says.
  defp read do
    p = path()
    if p && File.exists?(p), do: decode(p) || decode(spare(p))
  end

  defp decode(file) do
    with {:ok, body} <- File.read(file),
         {:ok, %{} = m} <- JSON.decode(body),
         true <- Enum.any?(["backend", "tz", "lang"], &Map.has_key?(m, &1)) do
      m
    else
      _ -> nil
    end
  end
end
