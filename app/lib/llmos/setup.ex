defmodule LlmOs.Setup do
  @moduledoc """
  The backend the person chose on the console's first screen, kept on the
  data disk so that the next boot goes straight to the chat.

  Stored as JSON in `<data>/llmos/setup.json` (`<data>` is `UNIAPP_DATA`,
  `/data` when `/init` mounted a data volume):

      {"backend": "gateway", "upstream": "https://host/v1", "model": "name", "lang": "ko"}
      {"backend": "builtin", "model": "/data/models/x.gguf", "lang": "en"}

  The API key is not in it. It goes to `<data>/llmos/upstream_api_key`
  (mode 0600), the file `LlmOs.Upstream` already reads.

  The kernel command line wins over this file: `llmos.backend=` or
  `llmos.upstream=` there means the boot is configured and the saved choice
  is ignored. `llmos.setup=1` shows the first screen again; so does `/setup`
  in the console chat, and so does deleting the file.
  """

  @key {__MODULE__, :current}

  @doc "Directory of the data volume, or nil when there is none."
  def data_dir do
    case System.get_env("UNIAPP_DATA") do
      nil -> nil
      "" -> nil
      dir -> dir
    end
  end

  def path, do: data_dir() && Path.join([data_dir(), "llmos", "setup.json"])
  def key_path, do: data_dir() && Path.join([data_dir(), "llmos", "upstream_api_key"])

  @doc "The saved choice as a map with string keys, or nil."
  def current do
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
    LlmOs.Cmdline.get("llmos.setup") == "1" or
      (not cmdline_configured?() and current() == nil)
  end

  @doc """
  Saves a choice and makes it the running one. `api_key` (gateway only) is
  written to its own file; `nil` keeps the file as it is, `""` removes it.
  Returns `:ok` or `{:error, reason}`; without a data volume the choice still
  applies to this boot and the error says it was not saved.
  """
  def save(choice, api_key \\ nil) when is_map(choice) do
    choice = for {k, v} <- choice, v != nil, into: %{}, do: {to_string(k), v}
    :persistent_term.put(@key, choice)

    with path when is_binary(path) <- path() || {:error, :no_data_volume},
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- write_key(api_key),
         :ok <- write_synced(path, JSON.encode!(choice)) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Forgets the saved choice and deletes the file."
  def clear do
    :persistent_term.put(@key, nil)
    if p = path(), do: File.rm(p)
    :ok
  end

  @doc "Merges `lang` into the saved choice, if there is one."
  def put_lang(lang) do
    case current() do
      %{"lang" => ^lang} -> :ok
      %{} = c -> save(Map.put(c, "lang", lang))
      nil -> :ok
    end
  end

  defp write_key(nil), do: :ok

  defp write_key("") do
    case key_path() && File.rm(key_path()) do
      {:error, :enoent} -> :ok
      _ -> :ok
    end
  end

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

  defp read do
    with p when is_binary(p) <- path(),
         {:ok, body} <- File.read(p),
         {:ok, %{"backend" => b} = m} when b in ["builtin", "gateway"] <- JSON.decode(body) do
      m
    else
      _ -> nil
    end
  end
end
