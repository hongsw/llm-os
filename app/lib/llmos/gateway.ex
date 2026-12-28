defmodule LlmOs.Gateway do
  @moduledoc """
  Gateway mode: the `/v1` routes answered by an upstream server
  (`LlmOs.Upstream`) instead of the built-in engine.

  Bodies pass through untouched, so whatever the upstream supports (tools,
  images, `usage`) works; the only edits are filling in a missing `model`,
  the `temperature`/`max_tokens` defaults an administrator approved
  (`LlmOs.Control`, only when the request has none) and, for requests
  without a system message, the reply-language hint of `LlmOs.Lang` (both
  added by the router). SSE is forwarded as it arrives. Requests run concurrently: queueing is the
  upstream's business.
  """
  import Plug.Conn
  alias LlmOs.{Router, Upstream}

  @max_response 16_000_000

  @doc "Same shape as `LlmOs.Engine.status/0` where the fields make sense."
  def status do
    case Upstream.config() do
      {:ok, cfg} ->
        # "ready" means configured. Reachability shows in the requests.
        %{
          status: "ready",
          error: nil,
          model: %{"name" => cfg.model, "engine" => "gateway", "upstream" => cfg.url}
        }

      {:error, reason} ->
        %{status: "error", error: reason, model: %{"engine" => "gateway"}}
    end
  end

  def models(conn) do
    with_config(conn, &proxy(conn, &1, "GET", "/models", nil))
  end

  def chat(conn, req) do
    with_config(conn, fn cfg ->
      case put_model(req, cfg.model) do
        {:ok, req} ->
          case {LlmOs.Tools.split(req["tools"]), is_list(req["messages"])} do
            {{:ok, [_ | _] = builtin, client}, true} ->
              tool_chat(conn, cfg, req, builtin, client)

            {{:ok, [_ | _], _}, false} ->
              Router.error(conn, 400, "messages must be an array", "invalid_request_error")

            _ ->
              proxy(conn, cfg, "POST", "/chat/completions", JSON.encode!(req))
          end

        :error ->
          Router.error(
            conn,
            400,
            "model is required (this gateway has no llmos.upstream_model)",
            "invalid_request_error"
          )
      end
    end)
  end

  # ------------------------------------------------------ built-in tools

  # The request names a built-in tool: the BEAM runs the tool loop and asks
  # the upstream one round at a time, without streaming. A streaming client
  # gets the final answer as SSE once the loop is over.
  defp tool_chat(conn, cfg, req, builtin, client) do
    backend = fn messages, tools ->
      body =
        req
        |> Map.drop(["stream", "stream_options"])
        |> Map.merge(%{"messages" => messages, "tools" => tools})
        |> offered()

      upstream_round(cfg, body)
    end

    reply = fn conn, req, result, more ->
      Router.tool_reply(conn, req, result, result.extra["model"] || req["model"], more)
    end

    outcome =
      LlmOs.ToolLoop.run(req["messages"], builtin, client, backend, %{model: req["model"]})

    Router.tool_outcome(conn, req, outcome, reply)
  end

  # The loop stops offering a change tool once the person's words did not
  # ask for its call (`LlmOs.ToolLoop`). OpenAI servers refuse an empty
  # `tools`, and a `tool_choice` that names a tool not in it.
  defp offered(%{"tools" => []} = body), do: Map.drop(body, ["tools", "tool_choice"])

  defp offered(%{"tool_choice" => %{"function" => %{"name" => n}}} = body) do
    if Enum.any?(body["tools"], &match?(%{"function" => %{"name" => ^n}}, &1)),
      do: body,
      else: Map.delete(body, "tool_choice")
  end

  defp offered(body), do: body

  defp upstream_round(cfg, body) do
    acc = %{status: nil, buffer: [], size: 0}

    fun = fn
      {:status, s}, a ->
        {:cont, %{a | status: s}}

      {:data, d}, a ->
        size = a.size + byte_size(d)

        if size > @max_response,
          do: {:halt, %{a | size: size}},
          else: {:cont, %{a | buffer: [a.buffer, d], size: size}}

      _, a ->
        {:cont, a}
    end

    case Upstream.request(cfg, "POST", "/chat/completions", JSON.encode!(body), acc, fun) do
      {:ok, %{size: size}} when size > @max_response ->
        {:error, 502, "upstream response is too large", "upstream_error"}

      {:ok, %{status: s} = a} when s in 200..299 ->
        decode_round(IO.iodata_to_binary(a.buffer))

      {:ok, %{status: s}} when s in [401, 403] ->
        {:error, 502, "upstream rejected this gateway's credentials (HTTP #{s})",
         "upstream_error"}

      {:ok, %{status: s} = a} ->
        {:error, 502, "upstream HTTP #{s}: #{upstream_message(a.buffer)}", "upstream_error"}

      {:error, :timeout, _} ->
        {:error, 504, "upstream timed out", "upstream_timeout"}

      {:error, reason, _} ->
        {:error, 502, "upstream: #{reason}", "upstream_error"}
    end
  end

  defp decode_round(body) do
    with {:ok, %{"choices" => [%{"message" => %{} = m} = choice | _]} = resp} <- JSON.decode(body) do
      calls =
        for c <- m["tool_calls"] || [] do
          f = c["function"] || %{}

          args =
            if is_binary(f["arguments"]),
              do: f["arguments"],
              else: JSON.encode!(f["arguments"] || %{})

          {c["id"] || LlmOs.ToolLoop.call_id(), f["name"], args}
        end

      {:ok,
       %{
         content: if(is_binary(m["content"]), do: m["content"], else: ""),
         calls: calls,
         finish: if(choice["finish_reason"] == "length", do: "length", else: nil),
         usage: resp["usage"],
         extra: %{"model" => resp["model"]}
       }}
    else
      _ -> {:error, 502, "upstream returned an unexpected chat completion", "upstream_error"}
    end
  end

  defp upstream_message(buffer) do
    body = IO.iodata_to_binary(buffer)

    case JSON.decode(body) do
      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
      {:ok, %{"error" => m}} when is_binary(m) -> m
      _ -> String.slice(body, 0, 200)
    end
  end

  defp with_config(conn, fun) do
    case Upstream.config() do
      {:ok, cfg} -> fun.(cfg)
      {:error, reason} -> Router.error(conn, 503, "gateway: #{reason}", "model_unavailable")
    end
  end

  defp put_model(%{"model" => m} = req, _default) when m not in [nil, ""], do: {:ok, req}
  defp put_model(_req, nil), do: :error
  defp put_model(req, default), do: {:ok, Map.put(req, "model", default)}

  # ------------------------------------------------------------------ proxy

  defp proxy(conn, cfg, method, path, body) do
    acc = %{conn: conn, status: nil, headers: [], mode: :buffer, buffer: [], size: 0}

    case Upstream.request(cfg, method, path, body, acc, &on_event/2) do
      {:ok, %{mode: :stream} = acc} ->
        acc.conn

      {:ok, %{mode: :too_large} = acc} ->
        Router.error(acc.conn, 502, "upstream response is too large", "upstream_error")

      {:ok, acc} ->
        reply(acc)

      {:error, reason, %{mode: :stream} = acc} ->
        stream_failed(acc.conn, reason)

      {:error, :timeout, acc} ->
        Router.error(acc.conn, 504, "upstream timed out", "upstream_timeout")

      {:error, reason, acc} ->
        Router.error(acc.conn, 502, "upstream: #{reason}", "upstream_error")
    end
  end

  defp on_event({:status, status}, acc), do: {:cont, %{acc | status: status}}

  # A second :headers event would be trailers.
  defp on_event({:headers, headers}, %{headers: []} = acc) do
    acc = %{acc | headers: headers}

    if acc.status in 200..299 and String.starts_with?(content_type(acc), "text/event-stream") do
      conn =
        acc.conn
        |> put_resp_header("content-type", content_type(acc))
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("x-accel-buffering", "no")
        |> send_chunked(200)

      {:cont, %{acc | conn: conn, mode: :stream}}
    else
      {:cont, acc}
    end
  end

  defp on_event({:headers, _trailers}, acc), do: {:cont, acc}

  defp on_event({:data, ""}, acc), do: {:cont, acc}

  defp on_event({:data, data}, %{mode: :stream} = acc) do
    case chunk(acc.conn, data) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      # The client went away; dropping the connection stops the upstream.
      {:error, _} -> {:halt, acc}
    end
  end

  defp on_event({:data, data}, acc) do
    size = acc.size + byte_size(data)

    if size > @max_response,
      do: {:halt, %{acc | mode: :too_large}},
      else: {:cont, %{acc | buffer: [acc.buffer, data], size: size}}
  end

  # A 401 here would tell the client its own key is wrong, so say whose it is.
  defp reply(%{status: s} = acc) when s in [401, 403],
    do:
      Router.error(
        acc.conn,
        502,
        "upstream rejected this gateway's credentials (HTTP #{s})",
        "upstream_error"
      )

  defp reply(%{status: s} = acc) when s in 200..299 or s in 400..599 do
    acc.conn
    |> copy_header(acc.headers, "retry-after")
    |> put_resp_header("content-type", content_type(acc))
    |> send_resp(s, acc.buffer)
  end

  defp reply(acc),
    do: Router.error(acc.conn, 502, "unexpected upstream status #{acc.status}", "upstream_error")

  # The 200 is already out: report in-band and end without [DONE]. The leading
  # blank line closes an event the upstream may have left half-written.
  defp stream_failed(conn, reason) do
    payload = JSON.encode!(%{error: %{message: "upstream: #{reason}", type: "upstream_error"}})

    case chunk(conn, ["\n\ndata: ", payload, "\n\n"]) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp content_type(acc), do: header(acc.headers, "content-type") || "application/json"

  defp copy_header(conn, headers, name) do
    case header(headers, name) do
      nil -> conn
      value -> put_resp_header(conn, name, value)
    end
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)
end
