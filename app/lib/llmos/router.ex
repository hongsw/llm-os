defmodule LlmOs.Router do
  @moduledoc """
  The machine's only interface:

      GET  /                       built-in chat page
      GET  /healthz                liveness (200 as soon as the server is up)
      GET  /v1/models              OpenAI-compatible model list
      POST /v1/chat/completions    OpenAI-compatible chat, SSE when "stream": true
      GET  /v1/llmos/status        model, memory and last-generation numbers
      GET  /v1/llmos/tools         the built-in tools a request can name
      POST /v1/llmos/approvals/:id approve or deny a change a tool asked for
      GET  /v1/llmos/audit         the changes this machine made since boot
      GET  /v1/llmos/tasks         tasks and their verdicts (LlmOs.Task)
      POST /v1/llmos/tasks         submit a task; local socket or admin token
      GET  /v1/llmos/tasks/:id     one task, its results and report
      POST /v1/llmos/tasks/:id/hand_in  the agent asks the judge to check
      POST /v1/llmos/tasks/:id/external_verdict  an external judge's results; admin token, local too
      GET  /v1/llmos/setup         the backend choice (LlmOs.SetupApi)
      POST /v1/llmos/setup         change it; admin token (not on the local
                                   socket, unless a new address or key)
      GET  /v1/llmos/apps          the apps on this machine (LlmOs.Apps)
      POST /v1/llmos/apps/:id/open show an app's screen (home screen only)
      POST /v1/llmos/screen/home   back to the home screen (the same)
      GET  /v1/llmos/devices       microphones and speakers (LlmOs.Devices)
      GET  /v1/llmos/devices/events  their changes, as they happen
      GET  /v1/llmos/devices/grants  which app may use which kind
      POST /v1/llmos/devices/grants  allow it (admin token, local too) or take it back
      GET  /v1/llmos/devices/:id/stream  listen (an app's token, local only)
      POST /v1/llmos/devices/:id/stream  speak (the same)
      POST /v1/llmos/devices/:id/stop    stop its use now
      *    /apps/:id/...           served by that app (LlmOs.Apps.Mount)

  Chat replies follow the language the person writes in (`LlmOs.Lang`): the
  detected language comes back in the `x-llmos-lang` response header.

  Built-in tools (`LlmOs.Tools`) run inside the BEAM: a request lists them
  by name in `tools` and gets the final answer, with what ran in
  `llmos.tool_calls`. Client tools come back as `tool_calls`. A tool that
  changes the machine stops the answer with `finish_reason:
  "approval_required"` and an `llmos.approval` id; nothing changes until
  `POST /v1/llmos/approvals/:id` with `{"decision": "approve"}` and the
  admin token (`x-llmos-admin-token`), which also gets the rest of the
  answer. `{"decision": "deny"}` needs no token.

  Requests that leave out `temperature` or `max_tokens` get the machine's
  current defaults (`LlmOs.Control`).

  Tasks (`LlmOs.Task`, docs/task-judge.ko.md): a chat request may name a
  task (`"llmos": {"task_id": ...}`); its built-in tools are then limited to
  what the task allows, its changes are written to the audit log with the
  task's id, and the judge decides when the agent hands in. An approved
  turn of change tools without a task gets one the machine writes from the
  tool table, and the answer carries its verdict (`llmos.task`).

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
  plug(:own_pages)
  plug(:dispatch)

  get "/" do
    conn |> put_resp_content_type("text/html") |> send_resp(200, @index)
  end

  get "/healthz" do
    send_resp(conn, 200, "ok\n")
  end

  get "/v1/llmos/knowledge/sources/:id" do
    LlmOs.KnowledgeRead.get(conn, id, :source)
  end

  get "/v1/llmos/knowledge/wiki/:id" do
    LlmOs.KnowledgeRead.get(conn, id, :wiki)
  end

  post "/v1/llmos/knowledge/graph/query" do
    LlmOs.KnowledgeRead.graph(conn)
  end

  put "/v1/llmos/knowledge/sources/:id" do
    knowledge_mutation(conn, "put", id)
  end

  delete "/v1/llmos/knowledge/sources/:id" do
    knowledge_mutation(conn, "delete", id)
  end

  post "/v1/embeddings" do
    LlmOs.Providers.Api.handle(conn, "embed")
  end

  post "/v1/rerank" do
    LlmOs.Providers.Api.handle(conn, "rerank")
  end

  post "/v1/llmos/speech/transcribe" do
    LlmOs.Providers.Api.handle(conn, "stt")
  end

  post "/v1/llmos/speech/synthesize" do
    LlmOs.Providers.Api.handle(conn, "tts")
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
      schedulers: System.schedulers_online(),
      settings: LlmOs.Control.status(),
      persistence: persistence()
    })
  end

  get "/v1/llmos/tools" do
    data =
      for d <- LlmOs.Tools.definitions() do
        Map.put(d, "llmos", %{
          "changes_state" => LlmOs.Tools.changes_state?(d["function"]["name"])
        })
      end

    json(conn, 200, %{object: "list", data: data})
  end

  get "/v1/llmos/audit" do
    %{entries: e, dropped: d} = LlmOs.Control.audit()
    st = LlmOs.Store.status()

    json(conn, 200, %{
      object: "list",
      data: e,
      dropped: d,
      head: st.head,
      integrity: st.integrity,
      persistence: persistence(st)
    })
  end

  # Where tasks and the audit log are kept (docs/persistence.ko.md).
  defp persistence(st \\ LlmOs.Store.status()) do
    %{"mode" => Atom.to_string(st.mode), "integrity" => st.integrity}
    |> then(&if(st.dir, do: Map.put(&1, "dir", st.dir), else: &1))
    |> then(&if(st.reason, do: Map.put(&1, "reason", st.reason), else: &1))
  end

  get "/v1/llmos/tasks" do
    json(conn, 200, %{object: "list", data: LlmOs.Task.list()})
  end

  # The issuer's act: the machine's own screen, or the administrator.
  post "/v1/llmos/tasks" do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = i} <- decode(body),
         {:ok, _} <- if(local?(conn), do: {:ok, nil}, else: admin_ok(conn, "tasks.submit", nil)) do
      case LlmOs.Task.submit(i) do
        {:ok, view} ->
          json(conn, 201, view)

        {:error, :persistence_degraded} ->
          error(conn, 503, LlmOs.Task.persistence_msg(), "persistence_degraded")

        {:error, errs} ->
          json(conn, 400, %{
            error: %{
              message: "invalid task instruction: " <> Enum.join(errs, "; "),
              type: "invalid_request_error",
              details: errs
            }
          })
      end
    else
      {:ok, _not_a_map} ->
        error(conn, 400, "request body must be a JSON object", "invalid_request_error")

      {:error, status, msg, type, code} ->
        error(conn, status, msg, type, code)

      {:error, status, msg, type} ->
        error(conn, status, msg, type)

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  get "/v1/llmos/tasks/:id" do
    case LlmOs.Task.view_of(id) do
      nil -> error(conn, 404, "no task #{id}", "not_found")
      view -> json(conn, 200, view)
    end
  end

  # The agent asks for the verdict. Its summary decides nothing.
  post "/v1/llmos/tasks/:id/hand_in" do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = b} <- decode(if(body == "", do: "{}", else: body)),
         {:ok, view} <- LlmOs.Task.hand_in(id, str(b["summary"]), map(b["agent_fields"])) do
      json(conn, 200, view)
    else
      {:ok, _not_a_map} ->
        error(conn, 400, "request body must be a JSON object", "invalid_request_error")

      {:error, 404, msg} ->
        error(conn, 404, msg, "not_found")

      {:error, 409, msg} ->
        error(conn, 409, msg, "task_state")

      {:error, 503, msg} ->
        error(conn, 503, msg, "persistence_degraded")

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  # The external judge's results (docs/task-judge.ko.md section 7). The admin
  # token is needed on the local listeners too: they include the apps'
  # loopback port, and nobody but the administrator may report a task done.
  post "/v1/llmos/tasks/:id/external_verdict" do
    with {:ok, admin} <- admin_ok(conn, "tasks.verdict", id),
         {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = b} <- decode(body),
         {:ok, view} <- LlmOs.Task.external_verdict(id, b, admin) do
      json(conn, 200, view)
    else
      {:ok, _not_a_map} ->
        error(conn, 400, "request body must be a JSON object", "invalid_request_error")

      {:error, 400, errs} when is_list(errs) ->
        json(conn, 400, %{
          error: %{
            message: "invalid external verdict: " <> Enum.join(errs, "; "),
            type: "invalid_request_error",
            details: errs
          }
        })

      {:error, 404, msg} ->
        error(conn, 404, msg, "not_found")

      {:error, 409, type, msg} ->
        error(conn, 409, msg, type)

      {:error, 503, type, msg} ->
        error(conn, 503, msg, type)

      {:error, status, msg, type, code} ->
        error(conn, status, msg, type, code)

      {:error, status, msg, type} ->
        error(conn, status, msg, type)

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  post "/v1/llmos/approvals/:id" do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = b} <- decode(if(body == "", do: "{}", else: body)),
         {:ok, decision} <- decision(b["decision"]) do
      decide(conn, id, decision)
    else
      {:ok, _not_a_map} ->
        error(conn, 400, "request body must be a JSON object", "invalid_request_error")

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  get "/v1/llmos/setup" do
    LlmOs.SetupApi.get(conn)
  end

  post "/v1/llmos/setup" do
    case read_all(conn) do
      {:ok, body, conn} ->
        case decode(body) do
          {:ok, req} -> LlmOs.SetupApi.post(conn, req, admin_ok(conn, "setup", nil))
          {:error, msg} -> error(conn, 400, msg, "invalid_request_error")
        end

      {:error, msg} ->
        error(conn, 400, msg, "invalid_request_error")
    end
  end

  get "/v1/llmos/apps" do
    json(conn, 200, %{object: "list", data: LlmOs.Apps.list()})
  end

  # Switching the screen is for the home screen, not for the network or an
  # app. An app's screen goes back by ending.
  post "/v1/llmos/apps/:id/open" do
    with true <- local?(conn) || :forbidden,
         %{screen: %{}} = app <- LlmOs.Apps.get(id) || :not_found,
         :ok <- if(app.state == :running, do: :ok, else: {:error, "the app is #{app.state}"}),
         :ok <- LlmOs.Display.open(app) do
      json(conn, 200, %{ok: true, screen: id})
    else
      :forbidden ->
        error(
          conn,
          403,
          "only the machine's own home screen may switch the screen",
          "permission_error"
        )

      :not_found ->
        error(conn, 404, "no app #{id}", "not_found")

      %{} ->
        error(conn, 409, "app #{id} has no screen", "invalid_request_error")

      {:error, why} ->
        error(conn, 409, "cannot show the screen: #{why}", "screen_unavailable")
    end
  end

  post "/v1/llmos/screen/home" do
    with true <- local?(conn) || :forbidden,
         :ok <- LlmOs.Display.home() do
      json(conn, 200, %{ok: true, screen: "home"})
    else
      :forbidden ->
        error(
          conn,
          403,
          "only the machine's own home screen may switch the screen",
          "permission_error"
        )

      {:error, why} ->
        error(conn, 409, "cannot show the home screen: #{why}", "screen_unavailable")
    end
  end

  get "/v1/llmos/devices" do
    LlmOs.Devices.Http.list(conn)
  end

  get "/v1/llmos/devices/events" do
    LlmOs.Devices.Http.events(conn)
  end

  get "/v1/llmos/devices/grants" do
    LlmOs.Devices.Http.grants(conn)
  end

  # Allowing needs the admin token on the local listeners too: apps are there.
  post "/v1/llmos/devices/grants" do
    LlmOs.Devices.Http.set_grant(conn, fn -> admin_ok(conn, "devices", nil) end)
  end

  get "/v1/llmos/devices/:id/stream" do
    LlmOs.Devices.Http.listen(conn, id)
  end

  post "/v1/llmos/devices/:id/stream" do
    LlmOs.Devices.Http.speak(conn, id)
  end

  post "/v1/llmos/devices/:id/stop" do
    LlmOs.Devices.Http.stop(conn, id)
  end

  match "/apps/:id/*_rest" do
    LlmOs.Apps.Mount.call(conn, id)
  end

  post "/v1/chat/completions" do
    with {:ok, body, conn} <- read_all(conn),
         {:ok, %{} = req} <- decode(body) do
      # The reply follows the person's language (LlmOs.Lang, docs/UX.md).
      {messages, lang} = language_hint(req)
      conn = put_resp_header(conn, "x-llmos-lang", lang)
      # As the client sent them, for `LlmOs.RevertQuestion`.
      conn = put_private(conn, :llmos_messages, req["messages"])

      case readable(req) do
        :ok ->
          {conn, messages} = if gateway?(), do: {conn, messages}, else: unread(conn, messages)
          req = if is_list(messages), do: Map.put(req, "messages", messages), else: req
          chat_request(conn, LlmOs.Control.fill(req))

        {:error, msg} ->
          error(conn, 400, msg, "invalid_request_error")

        {:error, msg, param, code} ->
          json(conn, 400, %{
            error: %{message: msg, type: "invalid_request_error", param: param, code: code}
          })
      end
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

  # The built-in engine reads text only. Before everything else about the
  # request: no task round starts for one that can never be answered, and
  # "try again later" (503) would be the wrong answer to it.
  defp readable(req),
    do: if(gateway?(), do: :ok, else: LlmOs.ContentParts.check(req["messages"]))

  # What the model reads of parts it cannot read, and of the machine's line
  # about them in earlier answers. The kinds are kept for this answer's line.
  defp unread(conn, messages) do
    conn = put_private(conn, :llmos_unread, LlmOs.ContentParts.kinds(messages))
    {conn, messages |> LlmOs.ContentParts.unline() |> LlmOs.ContentParts.note()}
  end

  # The `llmos` field about them, with the line only when the answer gets one.
  defp unread_field(conn, line? \\ false) do
    case conn.private[:llmos_unread] || [] do
      [] ->
        %{}

      kinds when line? ->
        lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"
        %{"unread_parts" => %{"kinds" => kinds, "line" => LlmOs.ContentParts.line(kinds, lang)}}

      kinds ->
        %{"unread_parts" => %{"kinds" => kinds}}
    end
  end

  # What the machine adds to the answer's text, "" if nothing.
  defp unread_text(%{"unread_parts" => %{"line" => line}}), do: LlmOs.ContentParts.gap() <> line
  defp unread_text(_), do: ""

  defp chat_request(conn, req) do
    task = task_id(req)
    # llmos-pressure: the turn kind is read before `llmos` is taken off.
    conn = put_private(conn, :llmos_turn_kind, turn_kind(req))

    case if(task, do: LlmOs.Task.begin_chat(task), else: :ok) do
      :ok ->
        if not gateway?() and LlmOs.Pressure.refuse_new_sessions?() and
             LlmOs.Pressure.new_session?(req) do
          memory_pressure(conn)
        else
          req = req |> restrict_tools(task) |> Map.delete("llmos")
          conn = put_private(conn, :llmos_task, task)
          if gateway?(), do: LlmOs.Gateway.chat(conn, req), else: builtin_chat(conn, req)
        end

      {:error, 404, msg} ->
        error(conn, 404, msg, "not_found")

      {:error, 503, msg} ->
        error(conn, 503, msg, "persistence_degraded")

      {:error, status, msg} ->
        error(conn, status, msg, "task_state")
    end
  end

  # At `critical` a chat request that would start a new conversation is
  # refused (docs/memory-pressure.ko.md 9절): 503, `memory_pressure`, and a
  # Retry-After. Conversations already going on are served.
  defp memory_pressure(conn) do
    conn
    |> put_resp_header("retry-after", "30")
    |> put_resp_header("x-llmos-pressure", "critical")
    |> error(
      503,
      "memory is low (pressure level critical): no new conversation until it recovers; conversations already going on are served",
      "memory_pressure"
    )
  end

  defp turn_kind(req) do
    pending =
      try do
        LlmOs.Control.status()["pending_approvals"] || 0
      catch
        :exit, _ -> 0
      end

    LlmOs.Pressure.turn_kind(req, pending)
  end

  defp task_id(%{"llmos" => %{"task_id" => id}}) when is_binary(id), do: id
  defp task_id(_), do: nil

  # A task's request offers only the built-in tools the task allows.
  defp restrict_tools(req, nil), do: req

  defp restrict_tools(%{"tools" => tools} = req, task) when is_list(tools) do
    allowed = LlmOs.Task.allowed_tools(task)

    Map.put(
      req,
      "tools",
      Enum.reject(tools, fn
        %{"function" => %{"name" => n}} -> LlmOs.Tools.builtin?(n) and n not in allowed
        _ -> false
      end)
    )
  end

  defp restrict_tools(req, _), do: req

  defp str(s) when is_binary(s), do: s
  defp str(_), do: nil
  defp map(%{} = m), do: m
  defp map(_), do: nil

  # With tools the hint goes into a system message (LlmOs.Lang.apply_tool_hint/2):
  # in the user turn it kept the models from calling them. The built-in
  # engine keeps its default system prompt in front of it; an upstream gets
  # the hint alone, as its own default is not ours to know.
  defp language_hint(req) do
    {messages, _} = language_hint_only(req)
    # What the answer's header says: a conversation that shows no language
    # keeps the one chosen for the screens (docs/language.ko.md 4절).
    lang = LlmOs.Lang.of_messages(req["messages"], LlmOs.Setup.lang())
    base = if gateway?(), do: "", else: LlmOs.ChatTemplate.default_system() <> " "
    {LlmOs.Lang.apply_time(req["messages"], messages, base), lang}
  end

  defp language_hint_only(req) do
    tools? = match?([_ | _], req["tools"]) and req["tool_choice"] != "none"

    cond do
      not tools? ->
        LlmOs.Lang.apply_hints(req["messages"])

      gateway?() ->
        LlmOs.Lang.apply_tool_hint(req["messages"], "")

      true ->
        LlmOs.Lang.apply_tool_hint(req["messages"], LlmOs.ChatTemplate.default_system() <> " ")
    end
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
    LlmOs.Disconnect.track(conn)

    with {:ok, mode} <- tool_mode(req),
         {:ok, prompt} <- LlmOs.ChatTemplate.render(req["messages"], mode_tools(mode)),
         {:ok, opts} <- gen_opts(req) do
      st = LlmOs.Engine.status()

      # llmos-pressure: what the Engine needs at the safe point of this turn.
      # A chat turn's id is its completion id, so a chat page can find the
      # kv_compressed entry of the answer it shows.
      id =
        if mode == :plain,
          do: "chatcmpl-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
          else: LlmOs.Pressure.turn_id()

      kind = conn.private[:llmos_turn_kind] || LlmOs.Pressure.turn_kind(req)
      kind = if mode == :plain, do: kind, else: if(kind == "chat", do: "tool", else: kind)

      opts =
        Map.put(opts, :turn, %{
          id: id,
          kind: kind,
          messages: req["messages"],
          tools: mode_tools(mode)
        })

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
            case collect(ref) do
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

    reply = fn conn, req, result, more ->
      tool_reply(conn, req, result, model, Map.merge(result.extra["stats"] || %{}, more))
    end

    run_tools(conn, req, builtin, client, backend, reply, %{})
  end

  @doc false
  # One request through the tool loop, for the built-in engine and the
  # gateway. A bare yes to a question this machine asked is answered before
  # the model is (`LlmOs.RevertQuestion`): with the approval card, or, if the
  # question cannot be verified, with how to ask for it.
  def run_tools(conn, req, builtin, client, backend, reply, ctx) do
    messages = LlmOs.RevertQuestion.unline(req["messages"])
    offered? = "llmos_revert_generation" in builtin and req["tool_choice"] != "none"
    conn = put_private(conn, :llmos_revert_offered, offered?)

    yes = if offered?, do: LlmOs.RevertQuestion.answer(conn.private[:llmos_messages], caller(conn)), else: :pass

    outcome =
      case yes do
        {:verified, revert} -> LlmOs.ToolLoop.verified_revert(messages, builtin, client, backend, ctx, revert)
        :unverified -> {:ok, revert_guide(conn)}
        :pass -> LlmOs.ToolLoop.run(messages, builtin, client, backend, ctx)
      end

    tool_outcome(conn, req, outcome, reply)
  end

  defp caller(conn), do: {LlmOs.Apps.Access.caller(conn), local?(conn)}

  defp revert_guide(conn) do
    key = if match?({:ok, _, _, _}, LlmOs.Control.revert_preview()), do: "revert_guide", else: "revert_nothing"
    lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"

    %{
      message: %{"role" => "assistant", "content" => LlmOs.Lang.strings(lang)[key]},
      finish_reason: "stop",
      usage: %{},
      executed: [],
      extra: %{},
      by: :machine
    }
  end

  # The line under an answer that asks whether to undo the last change, once
  # the question is on record. Only under the model's own finished words,
  # with no other line of the machine, in a request that tried no change.
  defp add_question(conn, %{message: %{"content" => text}} = result, text, lang) when is_binary(text) do
    with true <- conn.private[:llmos_revert_offered] == true,
         true <- Map.get(result, :by) != :machine and result.finish_reason == "stop",
         true <- result.message["tool_calls"] in [nil, []],
         false <- Enum.any?(result.executed, &LlmOs.Tools.changes_state?(&1.name)),
         {:ok, line} <- LlmOs.RevertQuestion.issue(conn.private[:llmos_messages], text, caller(conn), lang) do
      put_in(result.message["content"], text <> LlmOs.RevertQuestion.gap() <> line)
    else
      _ -> result
    end
  end

  defp add_question(_, result, _, _), do: result

  @doc false
  # What a tool loop ended with, for the client. `reply.(conn, req, result,
  # extra_llmos)` writes a finished answer; a parked loop is stored with it
  # so that the approval request can answer the same way.
  def tool_outcome(conn, req, outcome, reply) do
    task = conn.private[:llmos_task]
    derived? = conn.private[:llmos_task_derived] == true

    case outcome do
      {:ok, result} ->
        lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"
        own = result.message["content"]
        view = task && finish_turn(conn, task, derived?, result)
        {result, extra} = check_claims(req, result, lang, if(derived?, do: view))
        extra = if view, do: Map.put(extra, "task", brief(view)), else: extra
        {result, extra} = add_unread(conn, result, extra)
        reply.(conn, req, add_question(conn, result, own, lang), extra)

      {:approval, parked} ->
        # A derived task covers one approved turn: hand it in before the next.
        if task && derived?, do: LlmOs.Task.hand_in(task)

        task_now = if derived?, do: nil, else: task
        explicit_reads(conn, task_now, LlmOs.ToolLoop.executed(parked))

        case task_now && refused(task_now, parked) do
          reason when is_binary(reason) ->
            LlmOs.Task.account(task_now, 1, 0)
            lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"
            note = LlmOs.Lang.strings(lang)["task_refused"] <> " (" <> reason <> ")"
            outcome = LlmOs.ToolLoop.deny(parked, note, {"refused", "not run: " <> reason})
            conn = put_private(conn, :llmos_reads, reads(LlmOs.ToolLoop.executed(parked)))
            tool_outcome(conn, req, outcome, reply)

          _ ->
            park(conn, req, parked, reply, task_now)
        end

      # A change call nobody asked for: the machine answers, with the values
      # it has, instead of a model that would say it changed them.
      {:refused, result, note} ->
        lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"
        text = settings_note(LlmOs.Lang.strings(lang), note, LlmOs.Control.effective())
        result = put_in(result.message["content"], text)
        tool_outcome(conn, req, {:ok, result}, reply)

      {:error, status, msg, type} ->
        error(conn, status, msg, type)
    end
  end

  defp park(conn, req, parked, reply, task) do
    asks = LlmOs.ToolLoop.asks(parked)
    lang = conn |> get_resp_header("x-llmos-lang") |> List.first() || "en"

    # No task named: the machine writes one from the tool table.
    {task, derived?} =
      case task do
        nil ->
          case LlmOs.Task.derive(LlmOs.ToolLoop.changes(parked), goal(req)) do
            {:ok, id} ->
              :ok = LlmOs.Task.begin_chat(id)
              {id, true}

            # A data disk that refuses writes gives an atom, not a list
            # (this crashed the request with a 500 before).
            {:error, errs} ->
              require Logger
              why = if is_list(errs), do: Enum.join(errs, "; "), else: inspect(errs)
              Logger.warning("no task for this change: #{why}")
              {nil, false}
          end

        id ->
          {id, false}
      end

    id =
      LlmOs.Control.park(%{
        parked: parked,
        req: req,
        reply: reply,
        lang: lang,
        unread: conn.private[:llmos_unread],
        task: task,
        derived: derived?,
        reads: reads(LlmOs.ToolLoop.executed(parked)),
        tokens: LlmOs.ToolLoop.usage(parked)["total_tokens"] || 0
      })

    if task do
      LlmOs.Task.parked(task, id)
      # Control restarted in between: nobody can answer this one any more.
      if LlmOs.Control.peek(id) == :error, do: LlmOs.Task.approval_gone(task)
    end

    executed = LlmOs.ToolLoop.executed(parked)

    # After an approved change in the same request, "nothing has changed
    # yet" would be false: say that the earlier change was made.
    text =
      if Enum.any?(executed, &(&1[:approval] == "approved" and &1.ok)),
        do: LlmOs.Lang.strings(lang)["approval_needed_more"],
        else: LlmOs.Lang.strings(lang)["approval_needed"]

    text = text <> "\n" <> Enum.map_join(asks, "\n", &("- " <> &1.summary))

    result = %{
      message: %{"role" => "assistant", "content" => text},
      finish_reason: "approval_required",
      usage: LlmOs.ToolLoop.usage(parked),
      executed: executed,
      extra: %{}
    }

    reply.(
      conn,
      req,
      result,
      %{
        "approval" => %{
          "id" => id,
          "calls" => asks,
          "expires_in_s" => div(LlmOs.Control.ttl_ms(), 1000),
          "decide" => "POST /v1/llmos/approvals/#{id}"
        }
      }
      |> then(&if(task, do: Map.put(&1, "task", brief(LlmOs.Task.view_of(task))), else: &1))
      |> Map.merge(unread_field(conn))
    )
  end

  # Whether the task's contract refuses one of the parked change calls.
  defp refused(task, parked) do
    case LlmOs.Task.sealed(task) do
      nil ->
        nil

      sealed ->
        Enum.find_value(LlmOs.ToolLoop.changes(parked), fn {name, a} ->
          args = if Map.has_key?(a, :expect), do: %{}, else: a
          LlmOs.Task.Judge.forbidden(sealed, name, args)
        end)
    end
  end

  # Steps and tokens of this request that the task has not counted yet;
  # a derived task is handed in by the machine once its turn is over.
  defp finish_turn(conn, task, derived?, result) do
    if not derived? do
      explicit_reads(conn, task, result.executed)
      used = (result.usage["total_tokens"] || 0) - (conn.private[:llmos_tokens] || 0)
      LlmOs.Task.account(task, 0, max(used, 0))
    end

    if derived? and match?(%{"phase" => "run"}, LlmOs.Task.view_of(task)) do
      text = if Map.get(result, :by) == :machine, do: nil, else: result.message["content"]
      LlmOs.Task.hand_in(task, text)
    end

    LlmOs.Task.view_of(task)
  end

  defp explicit_reads(_conn, nil, _executed), do: :ok

  defp explicit_reads(conn, task, executed) do
    n = reads(executed) - (conn.private[:llmos_reads] || 0)
    if n > 0, do: LlmOs.Task.account(task, n, 0)
    :ok
  end

  defp reads(executed), do: Enum.count(executed, &(&1.ok and not Map.has_key?(&1, :approval)))

  defp brief(nil), do: nil

  defp brief(view),
    do:
      Map.take(
        view,
        ~w(id origin phase verdict results external_pending audit_seq rollback_required claim_check contract_sha256)
      )

  # The person's words for a derived task's goal: the last user message.
  defp goal(req) do
    text =
      (req["messages"] || [])
      |> Enum.filter(&(is_map(&1) and &1["role"] == "user" and is_binary(&1["content"])))
      |> List.last()
      |> then(&(&1 && &1["content"]))

    case text do
      t when is_binary(t) and t != "" -> String.slice(t, 0, 500)
      _ -> "approved change"
    end
  end

  # The model's answer against the audit log (docs/formal/approval.md, 8):
  # if it says a setting was changed, or gives a value of one, and this
  # request changed nothing in `LlmOs.Control.audit/0` (or the value is not
  # the machine's), the machine adds a line saying so and the `llmos`
  # field gets `claim_check`. Only for requests that offered a change tool,
  # and never for the machine's own text. It marks, it does not block.
  defp check_claims(req, result, lang, task_view) do
    content = result.message["content"]

    with false <- Map.get(result, :by) == :machine,
         true <- is_binary(content) and content != "",
         true <- offers_change_tool?(req),
         cur = LlmOs.Control.effective(),
         [_ | _] = claims <- LlmOs.ClaimCheck.claims(content, cur) do
      logged = MapSet.new(LlmOs.Control.audit().entries, & &1["seq"])

      seqs =
        for %{approval: "approved", ok: true, audit_seq: n} <- result.executed,
            MapSet.member?(logged, n),
            do: n

      kinds = claims |> Enum.map(&Atom.to_string(&1.kind)) |> Enum.uniq()
      # A derived task is this turn's completion condition: a "done" that
      # its verdict does not back is not credited either.
      task_ok = is_nil(task_view) or task_view["verdict"] == "done"
      ok? = seqs != [] and kinds == ["done"] and task_ok

      check = %{
        "verdict" => if(ok?, do: "matches_audit", else: "unverified"),
        "claims" => kinds,
        "audit" => seqs,
        "settings" => Map.take(cur, LlmOs.Control.keys())
      }

      check =
        if task_view,
          do: Map.put(check, "task", Map.take(task_view, ["id", "verdict", "phase"])),
          else: check

      result =
        if ok?,
          do: result,
          else: put_in(result.message["content"], content <> "\n\n" <> note(lang, seqs, cur))

      {result, %{"claim_check" => check}}
    else
      _ -> {result, %{}}
    end
  end

  # The machine's line that an earlier part was not read, last in the answer:
  # only after text of the model that ends the turn (not next to `tool_calls`
  # for the client, not after the machine's own words).
  defp add_unread(conn, result, extra) do
    text = result.message["content"]

    line? =
      Map.get(result, :by) != :machine and result.finish_reason in ["stop", "length"] and
        is_binary(text) and text != ""

    field = unread_field(conn, line?)

    result =
      if line?, do: put_in(result.message["content"], text <> unread_text(field)), else: result

    {result, Map.merge(extra, field)}
  end

  defp offers_change_tool?(req) do
    case LlmOs.Tools.split(req["tools"]) do
      {:ok, builtin, _} -> Enum.any?(builtin, &LlmOs.Tools.changes_state?/1)
      _ -> false
    end
  end

  defp note(lang, seqs, cur) do
    t = LlmOs.Lang.strings(lang)
    done = if seqs == [], do: t["none"], else: Enum.map_join(seqs, ", ", &"##{&1}")
    t |> settings_note("claim_unverified", cur) |> String.replace("{done}", done)
  end

  defp settings_note(t, key, cur) do
    show = fn
      nil -> t["upstream_default"]
      v -> to_string(v)
    end

    t[key]
    |> String.replace("{t}", show.(cur["temperature"]))
    |> String.replace("{m}", show.(cur["max_tokens"]))
  end

  defp decision("approve"), do: {:ok, :approve}
  defp decision("deny"), do: {:ok, :deny}
  defp decision(_), do: {:error, "decision must be \"approve\" or \"deny\""}

  # A wrong or missing token leaves the change parked: the administrator can
  # still approve it. Denying needs no token: it changes nothing. An app
  # on this machine decides neither (docs/security-layers.ko.md 3.3).
  defp decide(conn, id, decision) do
    # After an approval the tool loop goes on here, for this client.
    LlmOs.Disconnect.track(conn)

    with {:ok, _} <- peek(id),
         {:ok, admin} <-
           if(decision == :approve or LlmOs.Apps.Access.app(conn),
             do: admin_ok(conn, "approve", id),
             else: {:ok, nil}
           ),
         {:ok, entry} <- take(id) do
      # The answer to an approval is JSON even if the question was streamed,
      # in the language of the question.
      req = Map.drop(entry.req, ["stream", "stream_options"])
      lang = entry[:lang] || "en"
      conn = put_resp_header(conn, "x-llmos-lang", lang)

      task = entry[:task]

      conn =
        conn
        |> put_private(:llmos_unread, entry[:unread])
        |> put_private(:llmos_task, task)
        |> put_private(:llmos_task_derived, entry[:derived] == true)
        |> put_private(:llmos_reads, entry[:reads] || 0)
        |> put_private(:llmos_tokens, entry[:tokens] || 0)

      outcome =
        case {decision, task && LlmOs.Task.approved_or_denied(task, decision)} do
          # The task may not change anything now (out of budget, ended).
          {:approve, {:stop, view}} ->
            note = LlmOs.Lang.strings(lang)["task_stopped"] <> " (#{view["verdict"]})"

            LlmOs.ToolLoop.deny(
              entry.parked,
              note,
              {"refused", "not run: the task is over (#{view["verdict"]})"}
            )

          {:approve, _} ->
            before = task_audit(task)

            parked =
              entry.parked
              |> put_in([:loop, :ctx, :approval], id)
              |> put_in([:loop, :ctx, :task_id], task)
              |> put_in([:loop, :ctx, :admin], admin)
              |> put_in([:loop, :ctx, :control], entry[:control])

            outcome =
              LlmOs.ToolLoop.resume(
                parked,
                :approve,
                LlmOs.Lang.strings(lang)["approval_applied_error"]
              )

            if task, do: LlmOs.Task.changed(task, task_audit(task) > before)
            outcome

          # The machine says it was denied, not the model (it had said
          # "changed" after a denial: docs/gates/m4-injection.md).
          {:deny, _} ->
            LlmOs.ToolLoop.deny(entry.parked, LlmOs.Lang.strings(lang)["approval_denied"])
        end

      tool_outcome(conn, req, outcome, entry.reply)
    else
      {:error, status, msg, type, code} -> error(conn, status, msg, type, code)
      {:error, status, msg, type} -> error(conn, status, msg, type)
    end
  end

  defp task_audit(nil), do: 0

  defp task_audit(task),
    do:
      Enum.count(
        LlmOs.Control.audit().entries,
        &(&1["task_id"] == task and LlmOs.Control.change_entry?(&1))
      )

  defp peek(id) do
    case LlmOs.Control.peek(id) do
      {:ok, e} ->
        {:ok, e}

      :error ->
        {:error, 404, "no such approval (unknown, already decided or expired)", "not_found"}
    end
  end

  defp take(id) do
    case LlmOs.Control.take(id) do
      {:ok, e} ->
        {:ok, e}

      :error ->
        {:error, 404, "no such approval (unknown, already decided or expired)", "not_found"}
    end
  end

  # The administrator's authority for `scope` on the route's `id`
  # (LlmOs.AdminToken, docs/admin-token.ko.md): `{:ok, info}` (info goes into
  # the audit entry) or `{:error, 403, msg, "permission_error", code}`.
  # Denying an approval needs no token and does not come here.
  defp knowledge_mutation(conn, operation, id) do
    with {:ok, admin} <- admin_ok(conn, "knowledge.write", id),
         {:ok, body, conn} <- read_body(conn, length: 1_048_576),
         {:ok, input} <- if(operation == "delete", do: {:ok, %{}}, else: JSON.decode(body)),
         {:ok, revision} <- LlmOs.KnowledgeRead.mutate(operation, id, input, admin) do
      if operation == "delete",
        do: send_resp(conn, 204, ""),
        else: json(conn, 200, %{id: id, revision: revision, indexing: "pending"})
    else
      {:error, 403, _, _, _} ->
        error(
          conn,
          403,
          "Source write approval required",
          "approval_required",
          "approval_required"
        )

      {:error, reason} when is_atom(reason) ->
        status =
          case reason do
            :not_found -> 404
            :revision_conflict -> 409
            :invalid_request -> 400
            :ontology_violation -> 400
            _ -> 503
          end

        error(
          conn,
          status,
          Atom.to_string(reason),
          Atom.to_string(reason),
          Atom.to_string(reason)
        )

      {:more, _, conn} ->
        error(conn, 413, "Input too large", "input_too_large", "input_too_large")

      _ ->
        error(conn, 400, "Invalid source", "invalid_request", "invalid_request")
    end
  catch
    :exit, _ ->
      error(conn, 503, "Knowledge unavailable", "index_unavailable", "index_unavailable")
  end

  defp admin_ok(conn, scope, id) do
    secret = secret("llmos.admin_token", "llmos.admin_token_file", "/data/llmos/admin_token")
    supplied = get_req_header(conn, "x-llmos-admin-token")

    case LlmOs.AdminToken.check(supplied, scope, id, LlmOs.AdminToken.config(secret)) do
      {:ok, info} -> {:ok, info}
      {:error, code, msg} -> {:error, 403, msg, "permission_error", Atom.to_string(code)}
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
        id =
          get_in(opts, [:turn, :id]) ||
            "chatcmpl-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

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
    case collect(ref) do
      {:ok, text, reason, stats} ->
        unread = unread_field(conn, text != "")

        json(
          conn,
          200,
          Map.merge(base, %{
            object: "chat.completion",
            choices: [
              %{
                index: 0,
                message: %{role: "assistant", content: text <> unread_text(unread)},
                finish_reason: finish(reason)
              }
            ],
            usage: usage(stats),
            llmos: Map.merge(stats, unread)
          })
        )

      {:error, msg} ->
        error(conn, 500, msg, "server_error")
    end
  end

  defp collect(ref) do
    sock = LlmOs.Disconnect.listen()
    result = collect(ref, sock, [])
    LlmOs.Disconnect.release(sock)
    result
  end

  defp collect(ref, sock, acc) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        collect(ref, sock, [t | acc])

      {:llmos, ^ref, {:done, reason, stats}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), reason, stats}

      {:llmos, ^ref, {:error, msg}} ->
        {:error, msg}

      # Nobody reads this error: it ends the request, or the tool loop.
      {:tcp_closed, ^sock} ->
        LlmOs.Disconnect.gone(sock)
        LlmOs.Engine.cancel(ref)
        {:error, "the client closed the connection"}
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
      {:ok, conn} ->
        sock = LlmOs.Disconnect.listen()
        conn = stream_loop(conn, ref, sock, chunk0, include_usage?, false)
        LlmOs.Disconnect.release(sock)
        conn

      {:error, _} ->
        abandon(conn, ref)
    end
  end

  # `text?`: the model has said something, so the machine may add its line.
  defp stream_loop(conn, ref, sock, chunk0, include_usage?, text?) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        case content(conn, chunk0, t) do
          {:ok, conn} -> stream_loop(conn, ref, sock, chunk0, include_usage?, text? or t != "")
          {:error, _} -> abandon(conn, ref)
        end

      {:llmos, ^ref, {:done, reason, stats}} ->
        unread = unread_field(conn, text?)
        line = unread_text(unread)

        last =
          Map.merge(chunk0, %{
            choices: [%{index: 0, delta: %{}, finish_reason: finish(reason)}],
            llmos: Map.merge(stats, unread)
          })

        with {:ok, conn} <- if(line == "", do: {:ok, conn}, else: content(conn, chunk0, line)),
             {:ok, conn} <- sse(conn, last),
             {:ok, conn} <- maybe_usage(conn, chunk0, stats, include_usage?),
             {:ok, conn} <- Plug.Conn.chunk(conn, "data: [DONE]\n\n") do
          conn
        else
          _ -> conn
        end

      {:llmos, ^ref, {:error, msg}} ->
        case sse(conn, %{error: %{message: msg, type: "server_error"}}) do
          {:ok, conn} -> conn
          {:error, _} -> conn
        end

      # While the request is queued or its prompt is processed there is no
      # write that could fail.
      {:tcp_closed, ^sock} ->
        LlmOs.Disconnect.gone(sock)
        abandon(conn, ref)
    after
      @idle_timeout -> abandon(conn, ref)
    end
  end

  defp content(conn, chunk0, text),
    do:
      sse(
        conn,
        Map.put(chunk0, :choices, [%{index: 0, delta: %{content: text}, finish_reason: nil}])
      )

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

  # Which key, and whether there is one: LlmOs.ApiKey. A machine that
  # was given none makes its own; llmos.api_key_auto=0 leaves it open.
  # The local listeners are not the network: who asks there is known by its
  # own token (LlmOs.Display.Local). `llmos_local` alone is the machine itself
  # (LlmOs.Task.Judge).
  defp api_key(%{private: %{llmos_caller: _}} = conn, _opts), do: conn
  defp api_key(%{private: %{llmos_local: true}} = conn, _opts), do: conn

  defp api_key(conn, _opts) do
    guarded? =
      String.starts_with?(conn.request_path, "/v1/") or
        String.starts_with?(conn.request_path, "/apps/")

    required = if guarded?, do: LlmOs.ApiKey.required(), else: :open
    refused = put_resp_header(conn, "www-authenticate", "Bearer")

    case required do
      {:key, key} ->
        if bearer_key?(Plug.Conn.get_req_header(conn, "authorization"), key),
          do: conn,
          else:
            refused
            |> error(401, "missing or invalid bearer token", "authentication_error")
            |> halt()

      :unavailable ->
        refused
        |> error(
          401,
          "this machine could not make its API key; see its own screen",
          "authentication_error",
          "api_key_unavailable"
        )
        |> halt()

      :open ->
        conn
    end
  end

  # On a machine without a key, a page of another site open in somebody's
  # browser is no reason to act. With a key it cannot send the key, so
  # nothing is looked at: behind a proxy the Host is not always the page's.
  # Programs that are not browsers send neither header.
  # Only the network port: who asks on the local listeners has shown a token.
  defp own_pages(%{private: %{llmos_caller: _}} = conn, _opts), do: conn
  defp own_pages(%{private: %{llmos_local: true}} = conn, _opts), do: conn
  defp own_pages(%{method: m} = conn, _opts) when m in ["GET", "HEAD", "OPTIONS"], do: conn

  defp own_pages(%{request_path: "/v1/" <> _} = conn, _opts) do
    if LlmOs.ApiKey.required() == :open and other_site?(conn) do
      conn
      |> error(
        403,
        "requests from the pages of other sites are not taken",
        "permission_error",
        "cross_origin"
      )
      |> halt()
    else
      conn
    end
  end

  defp own_pages(conn, _opts), do: conn

  # Browsers send Sec-Fetch-Site only over HTTPS and to localhost.
  defp other_site?(conn) do
    case {get_req_header(conn, "sec-fetch-site"), get_req_header(conn, "origin")} do
      {[site], _} -> site not in ["same-origin", "none"]
      {_, []} -> false
      {_, [origin]} -> String.downcase(origin) not in own_origins(conn)
      _ -> true
    end
  end

  defp own_origins(conn) do
    for host <- get_req_header(conn, "host"),
        scheme <- ["http://", "https://"],
        do: scheme <> String.downcase(host)
  end

  defp local?(conn), do: conn.private[:llmos_local] == true

  # A secret from the command line, else from a one-line file.
  defp secret(param, file_param, default_path) do
    case LlmOs.Cmdline.get(param) do
      key when is_binary(key) and byte_size(key) > 0 ->
        key

      _ ->
        path = LlmOs.Cmdline.get(file_param, default_path)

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

  @doc false
  # With `error.code` (a refused admin token, OpenAPI `AdminToken`).
  def error(conn, status, message, type, code),
    do: json(conn, status, %{error: %{message: message, type: type, code: code}})
end
