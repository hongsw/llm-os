defmodule LlmOs.Router do
  @moduledoc """
  The machine's only interface:

      GET  /                       built-in chat page
      GET  /healthz                liveness (200 as soon as the server is up)
      GET  /v1/models              OpenAI-compatible model list
      POST /v1/chat/completions    OpenAI-compatible chat, SSE when "stream": true
      GET  /v1/llmos/status        model, memory and last-generation numbers
      GET  /v1/llmos/tools         the built-in tools a request can name

  Chat replies follow the language the person writes in (`LlmOs.Lang`): the
  detected language comes back in the `x-llmos-lang` response header.

  Built-in tools (`LlmOs.Tools`) are read-only and run inside the BEAM: a
  request lists them by name in `tools` and gets the final answer, with what
  ran in `llmos.tool_calls`. Client tools come back as `tool_calls`.

  The `/v1` routes are served by the built-in engine or, in gateway mode, by
  an upstream server: see `LlmOs.Upstream` for the boot settings.
  """
  use Plug.Router

  @external_resource Path.expand("../../priv/index.html", __DIR__)
  # The page's labels come from the one string table in LlmOs.Lang.
  @index Path.expand("../../priv/index.html", __DIR__)
         |> File.read!()
         |> String.replace("__LLMOS_STRINGS__", JSON.encode!(LlmOs.Lang.strings()))
  @max_body 1_000_000
  @idle_timeout 600_000

  plug(:match)
  plug(:api_key)
  plug(:dispatch)

  get "/" do
    conn |> put_resp_content_type("text/html") |> send_resp(200, @index)
  end

  get "/healthz" do
    send_resp(conn, 200, "ok\n")
  end

  get "/v1/models" do
    if gateway?(), do: LlmOs.Gateway.models(conn), else: builtin_models(conn)
  end

  get "/v1/llmos/status" do
    st = if gateway?(), do: LlmOs.Gateway.status(), else: LlmOs.Engine.status()

    json(conn, 200, %{
      engine: st,
      nif: if(LlmOs.Native.loaded?(), do: Map.new(LlmOs.Native.info()), else: nil),
      uptime_s: LlmOs.System.uptime(),
      memory: %{
        rss_kb: LlmOs.System.rss_kb(),
        peak_rss_kb: LlmOs.System.peak_rss_kb(),
        erlang_total_kb: div(:erlang.memory(:total), 1024),
        meminfo_kb: LlmOs.System.meminfo()
      },
      schedulers: System.schedulers_online()
    })
  end

  get "/v1/llmos/tools" do
    json(conn, 200, %{object: "list", data: LlmOs.Tools.definitions()})
  end

  post "/v1/chat/completions" do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = req} <- decode(body) do
      # The reply follows the person's language (LlmOs.Lang, docs/UX.md).
      {messages, lang} = LlmOs.Lang.apply_hints(req["messages"])
      req = if is_list(messages), do: Map.put(req, "messages", messages), else: req
      conn = put_resp_header(conn, "x-llmos-lang", lang)

      if gateway?(), do: LlmOs.Gateway.chat(conn, req), else: builtin_chat(conn, req)
    else
      {:ok, _not_a_map} ->
        error(conn, 400, "request body must be a JSON object", "invalid_request_error")

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  match _ do
    error(conn, 404, "no such route", "not_found")
  end

  # A bad llmos.backend= counts as gateway: its config error is then what every
  # request reports, rather than a missing model nobody asked for.
  defp gateway?, do: LlmOs.Upstream.backend() != :builtin

  # ------------------------------------------------------- built-in engine

  defp builtin_models(conn) do
    st = LlmOs.Engine.status()

    data =
      if st.status == "ready",
        do: [%{id: model_id(st), object: "model", created: 0, owned_by: "llm-os"}],
        else: []

    json(conn, 200, %{object: "list", data: data})
  end

  defp builtin_chat(conn, req) do
    with {:ok, mode} <- tool_mode(req),
         {:ok, prompt} <- LlmOs.ChatTemplate.render(req["messages"], mode_tools(mode)),
         {:ok, opts} <- gen_opts(req) do
      st = LlmOs.Engine.status()

      case {st.status, mode} do
        {"ready", :plain} -> chat(conn, req, prompt, opts, model_id(st))
        {"ready", {:tools, b, c}} -> tool_chat(conn, req, b, c, opts, model_id(st))
        {"loading", _} -> error(conn, 503, "model is still loading", "model_loading")
        _ -> error(conn, 503, "model unavailable: #{st.error}", "model_unavailable")
      end
    else
      {:error, msg} -> error(conn, 400, msg, "invalid_request_error")
    end
  end

  # :plain, or {:tools, builtin_names, client_tools}.
  defp tool_mode(req) do
    with {:ok, builtin, client} <- LlmOs.Tools.split(req["tools"]) do
      case {builtin ++ client, req["tool_choice"]} do
        {[], _} -> {:ok, :plain}
        {_, "none"} -> {:ok, :plain}
        {_, c} when c in [nil, "auto"] -> {:ok, {:tools, builtin, client}}
        _ -> {:error, "the built-in engine supports tool_choice \"auto\" and \"none\" only"}
      end
    end
  end

  defp mode_tools(:plain), do: []
  defp mode_tools({:tools, b, c}), do: LlmOs.Tools.definitions(b) ++ c

  # One generation per round, not streamed: whether the text is a tool call
  # is known only at its end.
  defp tool_chat(conn, req, builtin, client, opts, model) do
    backend = fn messages, tools ->
      with {:ok, prompt} <- LlmOs.ChatTemplate.render(messages, tools) do
        case LlmOs.Engine.generate(prompt, opts) do
          {:ok, ref, _queue} ->
            case collect(ref, []) do
              {:ok, text, reason, stats} ->
                {content, calls} = LlmOs.ChatTemplate.parse_tool_calls(text)

                {:ok,
                 %{
                   content: content,
                   calls: for({n, a} <- calls, do: {LlmOs.ToolLoop.call_id(), n, a}),
                   finish: if(reason == :length, do: "length"),
                   usage: Map.take(stats, ["prompt_tokens", "completion_tokens"]),
                   extra: %{"stats" => stats}
                 }}

              {:error, msg} ->
                {:error, 500, msg, "server_error"}
            end

          {:error, {:queue_full, limit}} ->
            {:error, 429, "generation queue is full (limit #{limit})", "rate_limit_error"}

          {:error, reason} ->
            {:error, 503, "engine: #{inspect(reason)}", "model_unavailable"}
        end
      else
        {:error, msg} -> {:error, 400, msg, "invalid_request_error"}
      end
    end

    case LlmOs.ToolLoop.run(req["messages"], builtin, client, backend) do
      {:ok, result} -> tool_reply(conn, req, result, model, result.extra["stats"] || %{})
      {:error, status, msg, type} -> error(conn, status, msg, type)
    end
  end

  @doc false
  # The answer of a tool loop, as JSON or as SSE. `llmos` carries `extra`
  # (engine stats) plus what the machine ran.
  def tool_reply(conn, req, result, model, extra) do
    id = "chatcmpl-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    base = %{id: id, created: System.os_time(:second), model: model}
    llmos = Map.merge(extra, %{"tool_calls" => result.executed})

    usage =
      Map.merge(
        %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0},
        result.usage
      )

    if req["stream"] == true do
      tool_stream(conn, req, result, base, llmos, usage)
    else
      json(
        conn,
        200,
        Map.merge(base, %{
          object: "chat.completion",
          choices: [%{index: 0, message: result.message, finish_reason: result.finish_reason}],
          usage: usage,
          llmos: llmos
        })
      )
    end
  end

  defp tool_stream(conn, req, result, base, llmos, usage) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    chunk0 = Map.put(base, :object, "chat.completion.chunk")

    delta = fn d, finish ->
      Map.put(chunk0, :choices, [%{index: 0, delta: d, finish_reason: finish}])
    end

    msg = result.message

    calls =
      for {c, i} <- Enum.with_index(msg["tool_calls"] || []), do: Map.put(c, "index", i)

    events =
      [delta.(%{role: "assistant", content: ""}, nil)] ++
        if(msg["content"] in [nil, ""], do: [], else: [delta.(%{content: msg["content"]}, nil)]) ++
        if(calls == [], do: [], else: [delta.(%{tool_calls: calls}, nil)]) ++
        [Map.put(delta.(%{}, result.finish_reason), :llmos, llmos)] ++
        if(get_in(req, ["stream_options", "include_usage"]) == true,
          do: [Map.merge(chunk0, %{choices: [], usage: usage})],
          else: []
        )

    Enum.reduce_while(events, conn, fn e, conn ->
      case sse(conn, e) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
    |> then(fn conn ->
      case Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
        {:ok, conn} -> conn
        _ -> conn
      end
    end)
  end

  defp chat(conn, req, prompt, opts, model) do
    case LlmOs.Engine.generate(prompt, opts) do
      {:ok, ref, queue} ->
        id = "chatcmpl-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        created = System.os_time(:second)
        base = %{id: id, created: created, model: model}
        conn = queue_headers(conn, queue)

        if req["stream"] == true do
          stream(conn, ref, base, get_in(req, ["stream_options", "include_usage"]) == true)
        else
          complete(conn, ref, base)
        end

      {:error, {:queue_full, limit}} ->
        conn
        |> put_resp_header("retry-after", "30")
        |> error(429, "generation queue is full (limit #{limit})", "rate_limit_error")

      {:error, reason} ->
        error(conn, 503, "engine: #{inspect(reason)}", "model_unavailable")
    end
  end

  defp complete(conn, ref, base) do
    case collect(ref, []) do
      {:ok, text, reason, stats} ->
        json(
          conn,
          200,
          Map.merge(base, %{
            object: "chat.completion",
            choices: [
              %{
                index: 0,
                message: %{role: "assistant", content: text},
                finish_reason: finish(reason)
              }
            ],
            usage: usage(stats),
            llmos: stats
          })
        )

      {:error, msg} ->
        error(conn, 500, msg, "server_error")
    end
  end

  defp collect(ref, acc) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        collect(ref, [t | acc])

      {:llmos, ^ref, {:done, reason, stats}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), reason, stats}

      {:llmos, ^ref, {:error, msg}} ->
        {:error, msg}
    after
      @idle_timeout ->
        LlmOs.Engine.cancel(ref)
        {:error, "generation timed out"}
    end
  end

  defp stream(conn, ref, base, include_usage?) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    chunk0 = Map.merge(base, %{object: "chat.completion.chunk"})

    case sse(
           conn,
           Map.put(chunk0, :choices, [
             %{index: 0, delta: %{role: "assistant", content: ""}, finish_reason: nil}
           ])
         ) do
      {:ok, conn} -> stream_loop(conn, ref, chunk0, include_usage?)
      {:error, _} -> abandon(conn, ref)
    end
  end

  defp stream_loop(conn, ref, chunk0, include_usage?) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        case sse(
               conn,
               Map.put(chunk0, :choices, [%{index: 0, delta: %{content: t}, finish_reason: nil}])
             ) do
          {:ok, conn} -> stream_loop(conn, ref, chunk0, include_usage?)
          {:error, _} -> abandon(conn, ref)
        end

      {:llmos, ^ref, {:done, reason, stats}} ->
        last =
          Map.merge(chunk0, %{
            choices: [%{index: 0, delta: %{}, finish_reason: finish(reason)}],
            llmos: stats
          })

        with {:ok, conn} <- sse(conn, last),
             {:ok, conn} <- maybe_usage(conn, chunk0, stats, include_usage?),
             {:ok, conn} <- Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
          conn
        else
          _ -> conn
        end

      {:llmos, ^ref, {:error, msg}} ->
        _ = sse(conn, %{error: %{message: msg, type: "server_error"}})
        conn
    after
      @idle_timeout -> abandon(conn, ref)
    end
  end

  defp maybe_usage(conn, _chunk0, _stats, false), do: {:ok, conn}

  defp maybe_usage(conn, chunk0, stats, true),
    do: sse(conn, Map.merge(chunk0, %{choices: [], usage: usage(stats)}))

  # The client went away: stop burning CPU on its answer.
  defp abandon(conn, ref) do
    LlmOs.Engine.cancel(ref)
    conn
  end

  defp sse(conn, payload), do: Plug.Conn.chunk(conn, ["data: ", JSON.encode!(payload), "\n\n"])

  # ---------------------------------------------------------------- helpers

  # `llmos.api_key=` wins over a file on the data volume.  The image ships
  # without either, so local QEMU use remains open by default.  A one-line
  # `/data/llmos/api_key` file is convenient when the cmdline is visible in
  # QEMU logs or process listings.
  defp api_key(conn, _opts) do
    case {String.starts_with?(conn.request_path, "/v1/"), configured_api_key()} do
      {true, key} when is_binary(key) ->
        if bearer_key?(Plug.Conn.get_req_header(conn, "authorization"), key) do
          conn
        else
          conn
          |> put_resp_header("www-authenticate", "Bearer")
          |> error(401, "missing or invalid bearer token", "authentication_error")
          |> halt()
        end

      _ ->
        conn
    end
  end

  defp configured_api_key do
    case LlmOs.Cmdline.get("llmos.api_key") do
      key when is_binary(key) and byte_size(key) > 0 ->
        key

      _ ->
        path = LlmOs.Cmdline.get("llmos.api_key_file", "/data/llmos/api_key")

        case File.read(path) do
          {:ok, key} ->
            key = String.trim(key)
            if key == "", do: nil, else: key

          _ ->
            nil
        end
    end
  end

  defp bearer_key?(["Bearer " <> supplied], expected)
       when byte_size(supplied) == byte_size(expected),
       do: Plug.Crypto.secure_compare(supplied, expected)

  defp bearer_key?(_, _), do: false

  defp queue_headers(conn, queue) do
    conn
    |> put_resp_header("x-llmos-queue-position", Integer.to_string(queue.position))
    |> put_resp_header("x-llmos-estimated-wait-ms", Integer.to_string(queue.estimated_wait_ms))
  end

  defp read_all(conn, acc \\ []) do
    case Plug.Conn.read_body(conn, length: @max_body) do
      {:ok, body, conn} -> {:ok, IO.iodata_to_binary([acc, body]), conn}
      {:more, _partial, _conn} -> {:error, "request body larger than #{@max_body} bytes"}
      {:error, _} -> {:error, "could not read request body"}
    end
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, v} -> {:ok, v}
      {:error, _} -> {:error, "request body is not valid JSON"}
    end
  end

  defp gen_opts(req) do
    max = req["max_completion_tokens"] || req["max_tokens"]

    opts =
      %{}
      |> put_num(:max_tokens, max, &(is_integer(&1) and &1 > 0))
      |> put_num(:temperature, req["temperature"], &(is_number(&1) and &1 >= 0))
      |> put_num(:top_p, req["top_p"], &(is_number(&1) and &1 > 0 and &1 <= 1))
      |> put_num(:top_k, req["top_k"], &(is_integer(&1) and &1 >= 0))
      |> put_num(:seed, req["seed"], &(is_integer(&1) and &1 >= 0))
      |> put_num(:repeat_penalty, req["repeat_penalty"], &(is_number(&1) and &1 > 0))

    case opts do
      {:error, _} = e -> e
      opts -> {:ok, opts}
    end
  end

  defp put_num({:error, _} = e, _k, _v, _ok?), do: e
  defp put_num(opts, _k, nil, _ok?), do: opts

  defp put_num(opts, k, v, ok?),
    do: if(ok?.(v), do: Map.put(opts, k, v), else: {:error, "invalid value for #{k}"})

  defp usage(s) do
    p = trunc(s["prompt_tokens"])
    c = trunc(s["completion_tokens"])
    %{prompt_tokens: p, completion_tokens: c, total_tokens: p + c}
  end

  defp finish(:stop), do: "stop"
  defp finish(:length), do: "length"
  defp finish(:cancelled), do: "stop"

  defp model_id(st) do
    case st.model["name"] do
      n when is_binary(n) and n != "" -> n |> String.downcase() |> String.replace(" ", "-")
      _ -> "llmos-model"
    end
  end

  @doc false
  def json(conn, status, payload) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(payload))
  end

  @doc false
  def error(conn, status, message, type),
    do: json(conn, status, %{error: %{message: message, type: type}})
end
