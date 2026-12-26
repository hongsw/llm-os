defmodule LlmOs.Upstream do
  @moduledoc """
  Client for the OpenAI-compatible server behind gateway mode.

  Configuration comes from the kernel command line, like everything else:

    * `llmos.backend=builtin|gateway` - who answers `/v1/*`. Unset: `gateway`
      when `llmos.upstream=` is given, `builtin` otherwise.
    * `llmos.upstream=http://10.0.2.2:11434/v1` - base URL. `/v1` is assumed
      when the URL has no path.
    * `llmos.upstream_model=` - model for requests that do not name one.
    * `llmos.upstream_api_key=`, or one line in the file named by
      `llmos.upstream_api_key_file=` (default `/data/llmos/upstream_api_key`).
    * `llmos.upstream_timeout_ms=` - longest silence tolerated while waiting
      for the upstream (default 600000).

  Without these, the choice saved from the console's first screen applies
  (`LlmOs.Setup`: URL and model in `/data/llmos/setup.json`, the key in
  `/data/llmos/upstream_api_key`). A saved key goes only to the address it
  was entered for (docs/setup-approval.ko.md): with `llmos.upstream=` it is
  used when no backend was saved (a volume with just the key file) or the
  saved address is the same one.

  Mint is plain Elixir over `:gen_tcp`/`:ssl`, so nothing has to be linked into
  `beam.smp`. The connection belongs to the calling process and is read in
  passive mode: a slow client slows the upstream down, and a request process
  that dies takes its upstream connection with it.
  """
  alias LlmOs.Cmdline

  @connect_timeout 10_000

  @doc """
  Which backend serves `/v1` now: `:builtin | :gateway | {:error, reason}`.

  The command line decides when it names one; otherwise the choice saved
  from the console's first screen (`LlmOs.Setup`); otherwise `:builtin`.
  """
  def backend do
    case {Cmdline.get("llmos.backend"), Cmdline.get("llmos.upstream"), LlmOs.Setup.current()} do
      {nil, nil, %{"backend" => "gateway"}} -> :gateway
      {nil, nil, _} -> :builtin
      {nil, _url, _} -> :gateway
      {"builtin", _, _} -> :builtin
      {"gateway", _, _} -> :gateway
      {other, _, _} -> {:error, "llmos.backend=#{other}: expected builtin or gateway"}
    end
  end

  @doc "`{:ok, config} | {:error, reason}`. The API key is not part of it."
  def config do
    saved = if LlmOs.Setup.cmdline_configured?(), do: %{}, else: LlmOs.Setup.current() || %{}

    with :gateway <- backend(),
         url when is_binary(url) <-
           Cmdline.get("llmos.upstream") || saved["upstream"] || :missing,
         {:ok, cfg} <- parse_url(url) do
      model = Cmdline.get("llmos.upstream_model") || saved["model"]
      {:ok, Map.put(cfg, :model, presence(model))}
    else
      :missing -> {:error, "gateway mode needs llmos.upstream=http(s)://host[:port]/v1"}
      :builtin -> {:error, "not in gateway mode"}
      {:error, _} = e -> e
    end
  end

  @doc "Is an upstream API key configured? (For the boot log; never the key.)"
  def api_key?, do: api_key() != nil

  @doc """
  Where conversations are answered now, as the audit log records it
  (`destination` in `priv/schemas/llmos-state.v1.schema.json`). A gateway
  without a usable address sends nothing anywhere and counts as built-in.
  """
  def destination do
    case config() do
      {:ok, cfg} ->
        %{
          "backend" => "gateway",
          "upstream" => cfg.url,
          "api_key" => if(api_key?(), do: "set", else: "unset")
        }

      {:error, _} ->
        builtin()
    end
  end

  @doc false
  def builtin, do: %{"backend" => "builtin", "api_key" => "unset"}

  @doc """
  Can this key be sent in a header? Printable ASCII only: the HTTP client
  refuses anything else, and by then the key would be in its error text.
  """
  def valid_key?(key), do: key =~ ~r/\A[\x20-\x7e]*\z/

  @doc """
  Sends one request and folds `fun` over the response as it arrives:
  `{:status, n}`, `{:headers, list}`, then any number of `{:data, binary}`.
  `fun` returns `{:cont, acc}`, or `{:halt, acc}` to drop the connection.

  Returns `{:ok, acc}` after a complete or halted response, else
  `{:error, reason, acc}` with `reason` `:timeout` or a printable string.
  """
  def request(cfg, method, path, body, acc, fun) do
    timeout = Cmdline.int("llmos.upstream_timeout_ms", 600_000)

    with {:ok, tls} <- tls_opts(cfg),
         opts = [
           mode: :passive,
           protocols: [:http1],
           transport_opts: [timeout: @connect_timeout] ++ tls
         ],
         {:ok, conn} <- Mint.HTTP.connect(cfg.scheme, cfg.host, cfg.port, opts) do
      case Mint.HTTP.request(conn, method, cfg.path <> path, headers(cfg, body), body) do
        {:ok, conn, ref} ->
          receive_loop(conn, ref, timeout, acc, fun)

        {:error, conn, reason} ->
          Mint.HTTP.close(conn)
          {:error, describe(reason), acc}
      end
    else
      {:error, reason} -> {:error, describe(reason), acc}
    end
  end

  defp receive_loop(conn, ref, timeout, acc, fun) do
    {conn, responses, failure} =
      case Mint.HTTP.recv(conn, 0, timeout) do
        {:ok, conn, responses} -> {conn, responses, nil}
        {:error, conn, reason, responses} -> {conn, responses, describe(reason)}
      end

    case fold(responses, ref, acc, fun) do
      {:cont, acc} when failure == nil ->
        receive_loop(conn, ref, timeout, acc, fun)

      {:cont, acc} ->
        Mint.HTTP.close(conn)
        {:error, failure, acc}

      {:stop, acc} ->
        Mint.HTTP.close(conn)
        {:ok, acc}
    end
  end

  defp fold([], _ref, acc, _fun), do: {:cont, acc}
  defp fold([{:done, ref} | _], ref, acc, _fun), do: {:stop, acc}

  defp fold([{kind, ref, value} | rest], ref, acc, fun) do
    case fun.({kind, value}, acc) do
      {:cont, acc} -> fold(rest, ref, acc, fun)
      {:halt, acc} -> {:stop, acc}
    end
  end

  defp tls_opts(%{scheme: :http}), do: {:ok, []}

  # Raises when config/runtime.exs names a bundle that is not there.
  defp tls_opts(%{scheme: :https}) do
    {:ok, [cacerts: :public_key.cacerts_get()]}
  rescue
    e in ErlangError -> {:error, "no CA certificates: #{inspect(e.original)}"}
  end

  # The client's own Authorization header is for this machine and is never
  # forwarded.
  defp headers(cfg, body) do
    auth = if key = key_for(cfg), do: [{"authorization", "Bearer " <> key}], else: []
    type = if body, do: [{"content-type", "application/json"}], else: []

    [
      {"accept", "application/json, text/event-stream"},
      {"user-agent", "llm-os"},
      {"connection", "close"}
    ] ++
      type ++ auth
  end

  # The settings may have changed since the caller read `cfg`. The key is read
  # first and the address compared after it: a new key is saved only once the
  # new address is in effect, so a key never goes to the address before it.
  defp key_for(%{url: url}) do
    key = api_key()
    if key && match?({:ok, %{url: ^url}}, config()), do: key
  end

  defp api_key do
    case fixed_key() do
      {:fixed, key} -> key
      :stored -> if stored_key_fits?(), do: read_key(LlmOs.Setup.key_path())
    end
  end

  @doc false
  # `{:fixed, key | nil}` when the key does not come from the file that
  # `LlmOs.Setup` writes, else `:stored`.
  def fixed_key do
    saved = LlmOs.Setup.key_path()
    file = Cmdline.get("llmos.upstream_api_key_file", saved || "/data/llmos/upstream_api_key")

    cond do
      key = presence(Cmdline.get("llmos.upstream_api_key")) -> {:fixed, key}
      file != saved -> {:fixed, read_key(file)}
      true -> :stored
    end
  end

  defp stored_key_fits? do
    case {Cmdline.get("llmos.upstream"), LlmOs.Setup.current()} do
      {nil, _} -> true
      {_, nil} -> true
      {url, %{"upstream" => saved}} -> same_address?(url, saved)
      _ -> false
    end
  end

  defp same_address?(a, b) do
    with {:ok, %{url: u}} <- parse_url(a), {:ok, %{url: ^u}} <- parse_url(b), do: true, else: (_ -> false)
  end

  defp read_key(file) do
    case File.read(file) do
      {:ok, key} -> key |> String.trim() |> presence()
      _ -> nil
    end
  end

  @doc "Validates and normalises an upstream base URL: `{:ok, cfg} | {:error, reason}`."
  def parse_url(url) do
    case URI.new(url) do
      # Not echoed: a rejected URL may be one with credentials in it.
      {:ok, %URI{userinfo: u, query: q, fragment: f}} when u != nil or q != nil or f != nil ->
        {:error, "llmos.upstream must not contain credentials, a query or a fragment"}

      {:ok, %URI{scheme: s, host: h, port: port} = uri}
      when s in ["http", "https"] and h not in [nil, ""] ->
        path =
          case String.trim_trailing(uri.path || "", "/") do
            "" -> "/v1"
            p -> p
          end

        scheme = if s == "https", do: :https, else: :http

        {:ok,
         %{scheme: scheme, host: h, port: port, path: path, url: "#{s}://#{h}:#{port}#{path}"}}

      _ ->
        {:error, "llmos.upstream is not an http(s) URL"}
    end
  end

  defp presence(s) when s in [nil, ""], do: nil
  defp presence(s), do: s

  defp describe(%{reason: :timeout}), do: :timeout
  # Its message would quote the value, which is the key.
  defp describe(%{reason: {:invalid_header_value, name, _}}),
    do: "the value for the header #{name} is not printable ASCII"

  defp describe(s) when is_binary(s), do: s
  defp describe(e) when is_exception(e), do: Exception.message(e)
end
