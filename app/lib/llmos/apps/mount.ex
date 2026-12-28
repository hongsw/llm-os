defmodule LlmOs.Apps.Mount do
  @moduledoc """
  Serves `/apps/<id>/...` from the app with that id (docs/apps/README.md):
  an `otp` app's Plug is called in place (with `/apps/<id>` moved to
  `script_name`), an `exec` app gets the request forwarded to its Unix socket
  and its answer streamed back as it comes (SSE works).

  From the network port (anything not marked local, see
  `LlmOs.Display.Local`) an app answers only when its manifest says
  `"expose": true`, and then behind `llmos.api_key` like `/v1`.

  What a caller sends to authenticate to llm-os is not handed to the app
  (`own_headers/1`), whichever kind it is.
  """
  import Plug.Conn

  @max_body 8_000_000
  @timeout 600_000
  @hop ~w(connection keep-alive proxy-connection transfer-encoding upgrade te trailer content-length)

  def call(conn, id) do
    case LlmOs.Apps.get(id) do
      nil ->
        not_found(conn)

      %{state: st} = m ->
        cond do
          not local?(conn) and not m.expose -> not_found(conn)
          st != :running -> LlmOs.Router.error(conn, 503, "app #{id} is #{st}", "app_unavailable")
          true -> conn |> own_headers() |> serve(m)
        end
    end
  end

  defp local?(conn), do: conn.private[:llmos_local] == true

  defp not_found(conn), do: LlmOs.Router.error(conn, 404, "no such route", "not_found")

  # The app's own headers: the request's without the admin token and the
  # machine's API key. With a key, the router let a network request in by its
  # Authorization, so that header is llm-os's. The local listeners do not look
  # at it, so there (and on a machine without a key) it is the app's, unless
  # the key is in it. llm-os sets no cookies: all of them are the app's.
  # Before the otp/exec split, so a WebSocket upgrade by a Plug has it too.
  defp own_headers(conn) do
    llmos_auth? =
      case LlmOs.ApiKey.required() do
        {:key, key} -> fn value -> not local?(conn) or String.contains?(value, key) end
        _ -> fn _ -> false end
      end

    headers =
      Enum.reject(conn.req_headers, fn {name, value} ->
        case String.downcase(name, :ascii) do
          "x-llmos-admin-token" -> true
          "authorization" -> llmos_auth?.(value)
          _ -> false
        end
      end)

    %{conn | req_headers: headers}
  end

  defp serve(conn, %{kind: :otp, otp: %{plug: plug}} = m) when plug != nil do
    {base, rest} = Enum.split(conn.path_info, 2)
    conn = %{conn | script_name: conn.script_name ++ base, path_info: rest}
    conn |> put_private(:llmos_app, m.id) |> plug.call(plug.init([]))
  end

  defp serve(conn, %{kind: :exec} = m), do: proxy(conn, LlmOs.Apps.socket(m.id))
  defp serve(conn, _), do: not_found(conn)

  # ------------------------------------------------------------ exec proxy

  @doc false
  def proxy(conn, socket) do
    {_, rest} = Enum.split(conn.path_info, 2)

    path =
      "/" <>
        Enum.join(rest, "/") <>
        if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

    with {:ok, body, conn} <- read_all(conn, ""),
         {:ok, http} <-
           Mint.HTTP.connect(:http, {:local, socket}, 0, hostname: "localhost", mode: :passive),
         headers = forward_headers(conn),
         {:ok, http, ref} <- Mint.HTTP.request(http, conn.method, path, headers, body) do
      relay(conn, http, ref, nil)
    else
      {:error, :too_large} ->
        LlmOs.Router.error(conn, 413, "request body too large", "invalid_request_error")

      {:error, _http, _reason} ->
        LlmOs.Router.error(conn, 502, "the app did not take the request", "app_unavailable")

      {:error, _reason} ->
        LlmOs.Router.error(conn, 502, "the app is not listening", "app_unavailable")
    end
  end

  defp read_all(conn, acc) do
    case read_body(conn, length: @max_body) do
      {:ok, data, conn} when byte_size(acc) + byte_size(data) <= @max_body ->
        {:ok, acc <> data, conn}

      {:more, data, conn} when byte_size(acc) + byte_size(data) <= @max_body ->
        read_all(conn, acc <> data)

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :too_large}
    end
  end

  defp forward_headers(conn) do
    conn.req_headers
    |> Enum.reject(fn {k, _} -> k in @hop or k in ["host", "x-llmos-local"] end)
    |> Kernel.++([{"x-llmos-local", if(local?(conn), do: "1", else: "0")}])
  end

  # conn is a Plug.Conn not yet sent (nil status seen) or chunked.
  defp relay(conn, http, ref, sent) do
    case Mint.HTTP.recv(http, 0, @timeout) do
      {:ok, http, responses} ->
        {conn, sent, done?} = Enum.reduce(responses, {conn, sent, false}, &response(&1, &2, ref))

        if done?,
          do:
            (
              Mint.HTTP.close(http)
              conn
            ),
          else: relay(conn, http, ref, sent)

      {:error, _http, _reason, _} ->
        if sent == :chunked,
          do: conn,
          else: LlmOs.Router.error(conn, 502, "the app closed the connection", "app_unavailable")
    end
  end

  defp response({:status, ref, status}, {conn, _, d}, ref),
    do: {put_private(conn, :app_status, status), :status, d}

  defp response({:headers, ref, headers}, {conn, :status, d}, ref) do
    conn =
      Enum.reduce(headers, conn, fn {k, v}, c ->
        if k in @hop, do: c, else: put_resp_header(c, k, v)
      end)

    {send_chunked(conn, conn.private.app_status), :chunked, d}
  end

  defp response({:data, ref, data}, {conn, :chunked, d}, ref) do
    case chunk(conn, data) do
      {:ok, conn} -> {conn, :chunked, d}
      {:error, _} -> {conn, :chunked, true}
    end
  end

  defp response({:done, ref}, {conn, sent, _}, ref), do: {conn, sent, true}
  defp response(_, acc, _), do: acc
end
