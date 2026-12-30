defmodule LlmOs.Devices.Http do
  @moduledoc """
  The devices over HTTP (specs/openapi/llmos.v1.yaml, tag `devices`;
  docs/device-connections.ko.md). What is allowed is decided by
  `LlmOs.Devices`; this is the request's side of it.

  A use is one request, served by the connection's own process: it writes a
  microphone's sound, or reads a speaker's, until its client goes or it is
  told that the use is over (`{:use_ended, ...}`). It listens to the socket
  while it waits (`LlmOs.Disconnect`), so an app that dies is noticed at once.
  """
  import Plug.Conn

  alias LlmOs.{Devices, Disconnect}
  alias LlmOs.Apps.Access
  alias LlmOs.Devices.Driver

  @mic_rate 16_000
  # Sound read from the client at a time: 20 ms at 16 kHz.
  @read 640
  # A speaker is held by silence no longer than this.
  @idle_ms 30_000
  @max_body 4_096
  @comment_ms 15_000
  # Sound that may wait in the kernel for a slow reader of a microphone.
  @send_buffer 8_192

  # ------------------------------------------------------------- the lists

  def list(conn), do: json(conn, 200, %{object: "list", data: Devices.list()})
  def grants(conn), do: json(conn, 200, %{object: "list", data: Devices.grants()})

  @doc "`admin`: `fn -> {:ok, info} | {:error, status, msg, type, code} end`, the router's check for scope `devices`."
  def set_grant(conn, admin) do
    with {:ok, %{"app" => app, "permission" => p, "granted" => granted} = b, conn} <- body(conn),
         true <- map_size(b) == 3 and is_binary(app) and p in Devices.permissions() and is_boolean(granted),
         :ok <- if(granted and p == "unconfined", do: console_only(), else: :ok),
         {:ok, by} <- by(conn, app, granted, admin) do
      case Devices.set_grant(app, p, granted, by) do
        {:ok, grant} ->
          json(conn, 200, grant)

        {:error, :not_found} ->
          error(conn, 404, "no such app, or its manifest does not ask for #{p}", "not_found")

        {:error, :persistence_degraded} ->
          msg =
            if granted,
              do: "the permission was not given: it cannot be written to the audit log",
              else: "stopped, and not allowed until the next restart; but this cannot be written to the disk, which still says allowed"

          error(conn, 503, msg, "persistence_degraded")
      end
    else
      {:error, status, msg, type, code} ->
        error(conn, status, msg, type, code)

      _ ->
        error(conn, 400, ~s(the body must be {"app": id, "permission": "audio.input", "audio.output" or "unconfined", "granted": true or false}), "invalid_request_error")
    end
  end

  # An administrator's token is not enough for this: with it the app reaches
  # everything, the microphone, the keys and what is said.
  defp console_only do
    {:error, 403, "only a person at the machine may let an app run unconfined", "permission_error", "console_only"}
  end

  # Taking back needs no authority, as denying an approval; but an app may
  # give up its own permission only.
  defp by(conn, app, granted, admin) do
    if not granted and Access.app(conn) in [nil, app],
      do: {:ok, {"none", nil}},
      else: with({:ok, info} <- admin.(), do: {:ok, {"admin", info}})
  end

  defp body(conn) do
    with {:ok, body, conn} <- read_body(conn, length: @max_body), {:ok, %{} = b} <- JSON.decode(body), do: {:ok, b, conn}
  end

  def stop(conn, id) do
    case Devices.stop(id, Access.app(conn)) do
      {:ok, device} -> json(conn, 200, device)
      {:error, :not_yours} -> Access.refuse(conn, "another app is using this device")
      {:error, :not_found} -> no_device(conn)
    end
  end

  # ------------------------------------------------------------ the events

  def events(conn) do
    case Devices.subscribe() do
      :ok ->
        Disconnect.track(conn)

        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache, no-transform")
          |> put_resp_header("connection", "close")
          |> send_chunked(200)

        # Something to read, so that the client knows it is listening.
        next_event(conn, chunk(conn, ": ok\n\n"), Disconnect.listen())

      {:error, :too_many} ->
        error(conn, 429, "too many clients listen to the device events", "rate_limit_error")
    end
  end

  defp next_event(conn, {:error, _}, _sock), do: conn

  defp next_event(_conn, {:ok, conn}, sock) do
    receive do
      {:device_event, e} -> next_event(conn, chunk(conn, ["data: ", JSON.encode!(e), "\n\n"]), sock)
      {:tcp_closed, ^sock} -> conn
    after
      @comment_ms -> next_event(conn, chunk(conn, ": \n\n"), sock)
    end
  end

  # Ends the use from this side: the client is gone, or all was heard.
  defp finish(%{ref: ref} = use) do
    Devices.done(use)

    receive do
      {:use_ended, ^ref, _reason, played} ->
        Devices.ended(use)
        played
    end
  end

  # ------------------------------------------------------------ microphone

  def listen(conn, id) do
    with {:ok, app} <- app(conn), {:ok, sock} <- socket(conn), {:ok, use} <- Devices.begin(app, id, "audio.input", @mic_rate, sock) do
      _ = :inet.setopts(sock, sndbuf: @send_buffer)

      conn =
        conn
        |> put_resp_header("content-type", "audio/L16;rate=#{@mic_rate};channels=1")
        |> put_resp_header("cache-control", "no-store, no-transform")
        |> put_resp_header("connection", "close")
        |> send_chunked(200)

      _ = Disconnect.listen()
      send_sound(conn, use, sock)
    else
      e -> refused(conn, e)
    end
  end

  defp send_sound(conn, %{ref: ref} = use, sock) do
    receive do
      {:use_ended, ^ref, _reason, _played} ->
        Devices.ended(use)
        conn

      {:tcp_closed, ^sock} ->
        finish(use)
        conn

      {:sound, ^ref, data} ->
        Driver.taken(use, data)

        # Asked right before the write: what is written after the end of the
        # use would reach the app after the answer to a stop.
        case if(Devices.on?(use), do: chunk(conn, data), else: {:ok, conn}) do
          {:ok, conn} ->
            send_sound(conn, use, sock)

          {:error, _} ->
            finish(use)
            conn
        end
    end
  end

  # --------------------------------------------------------------- speaker

  def speak(conn, id) do
    with {:ok, app} <- app(conn),
         {:ok, rate} <- rate(conn),
         {:ok, sock} <- socket(conn),
         {:ok, use} <- Devices.begin(app, id, "audio.output", rate, sock) do
      # `LlmOs.Devices` may cut the reading; the answer still has to go out.
      _ = :inet.setopts(sock, exit_on_close: false)

      conn
      |> put_resp_header("connection", "close")
      |> continue()
      |> read_sound(use, sock, Driver.window(rate), "")
    else
      e ->
        answered = refused(conn, e)
        with {:ok, sock} <- socket(conn), do: linger(sock)
        answered
    end
  end

  # Before the first wait: a client that asked first (curl does) sends
  # nothing until it is told to. Bandit would say it at the first read.
  defp continue(conn), do: if(get_req_header(conn, "expect") != [], do: inform(conn, 100), else: conn)

  # `room`: bytes the driver still takes. `half`: the first byte of a sample
  # whose second one has not come yet.
  defp read_sound(conn, %{ref: ref} = use, sock, room, half) when room < @read do
    receive do
      {:room, ^ref, n} -> read_sound(conn, use, sock, room + n, half)
      {:use_ended, ^ref, reason, played} -> cut_off(conn, use, sock, reason, played)
    end
  end

  defp read_sound(conn, use, sock, room, half) do
    case readable(conn, use, sock) do
      {:room, n} -> read_sound(conn, use, sock, room + n, half)
      {:use_ended, reason, played} -> cut_off(conn, use, sock, reason, played)
      :gone -> broken(conn, use)
      :silent -> silent(conn, use)
      :ready -> take(read(conn), conn, use, sock, room, half)
    end
  end

  # The answer finds nobody, which ends the request as any other whose client
  # went away.
  defp broken(conn, use), do: json(conn, 200, %{played_ms: finish(use), stopped: nil})

  defp silent(conn, use) do
    finish(use)
    error(conn, 408, "no sound came for #{div(@idle_ms, 1000)} s", "request_timeout")
  end

  defp take({:error, e, stack}, conn, %{ref: ref} = use, sock, _room, _half) do
    # Cut by `LlmOs.Devices`, or by the client.
    receive do
      {:use_ended, ^ref, reason, played} -> cut_off(conn, use, sock, reason, played)
    after
      0 ->
        finish(use)
        reraise e, stack
    end
  end

  defp take({more, data, conn}, _conn, use, sock, room, half) do
    data = half <> data
    whole = byte_size(data) - rem(byte_size(data), 2)
    <<sound::binary-size(^whole), half::binary>> = data
    if sound != "", do: send(use.driver, {:play, sound})

    if more == :more do
      read_sound(conn, use, sock, room - whole, half)
    else
      send(use.driver, :finish)
      _ = Disconnect.listen()
      hear_the_end(conn, use, sock)
    end
  end

  defp hear_the_end(conn, %{ref: ref} = use, sock) do
    receive do
      {:room, ^ref, _} ->
        hear_the_end(conn, use, sock)

      {:tcp_closed, ^sock} ->
        broken(conn, use)

      # Also when a stop comes just now: all of it was heard.
      {:drained, ^ref, played} ->
        finish(use)
        json(conn, 200, %{played_ms: played, stopped: nil})

      {:use_ended, ^ref, reason, played} ->
        cut_off(conn, use, sock, reason, played)
    end
  end

  # The body may still be coming, as after a refusal. It is thrown away for a moment after the
  # answer: closing with unread data would reset the connection, and the
  # client could lose the answer (RFC 9112 section 9.6).
  defp cut_off(conn, use, sock, reason, played) do
    Devices.ended(use)
    conn = json(conn, 200, %{played_ms: played, stopped: reason})
    linger(sock)
    conn
  end

  defp linger(sock) do
    _ = :gen_tcp.shutdown(sock, :write)
    _ = :inet.setopts(sock, active: false)
    throw_away(sock, System.monotonic_time(:millisecond) + 500)
  end

  defp throw_away(sock, until) do
    left = until - System.monotonic_time(:millisecond)

    with true <- left > 0, {:ok, _} <- :gen_tcp.recv(sock, 0, left), do: throw_away(sock, until)
    :ok
  end

  # Waits until there is something of the body to read, without being stuck
  # in the read.
  defp readable(conn, %{ref: ref}, sock) do
    if buffered?(conn) do
      receive do
        {:use_ended, ^ref, reason, played} -> {:use_ended, reason, played}
      after
        0 -> :ready
      end
    else
      _ = :inet.setopts(sock, active: :once)

      got =
        receive do
          {:tcp, ^sock, data} ->
            _ = :gen_tcp.unrecv(sock, data)
            :ready

          {:tcp_closed, ^sock} ->
            :gone

          {:room, ^ref, n} ->
            {:room, n}

          {:use_ended, ^ref, reason, played} ->
            {:use_ended, reason, played}
        after
          @idle_ms -> :silent
        end

      Disconnect.release(sock)
      got
    end
  end

  # What Bandit has read from the socket already (as `LlmOs.Disconnect`, this
  # looks inside; test/devices_http_test.exs fails if an update changes it).
  defp buffered?(%{adapter: {_, %{transport: %{buffer: b}}}}), do: IO.iodata_length(b) > 0

  defp read(conn) do
    read_body(conn, length: @read, read_length: @read, read_timeout: @idle_ms)
  rescue
    e -> {:error, e, __STACKTRACE__}
  end

  # --------------------------------------------------------------- refusals

  # Only what runs on this machine, known by its token (`LlmOs.Display.Local`).
  defp app(conn) do
    if id = Access.caller(conn), do: {:ok, id}, else: {:error, :local_only}
  end

  # The socket is watched while the request waits. Over HTTP/2 there is none
  # to watch.
  defp socket(conn) do
    Disconnect.track(conn)
    if sock = Disconnect.socket(), do: {:ok, sock}, else: {:error, :http2}
  end

  defp rate(conn) do
    with [type] <- get_req_header(conn, "content-type"),
         {:ok, "audio", sub, %{"rate" => rate} = p} <- Plug.Conn.Utils.media_type(type),
         true <- String.downcase(sub) == "l16" and rate in ["16000", "24000"] and Map.get(p, "channels", "1") == "1" do
      {:ok, String.to_integer(rate)}
    else
      _ -> {:error, :format}
    end
  end

  defp refused(conn, {:error, reason}) do
    conn = put_resp_header(conn, "connection", "close")

    case reason do
      :local_only ->
        error(conn, 403, "only an app on this machine may use its devices", "permission_error", "local_only")

      :http2 ->
        error(conn, 400, "a device is used over HTTP/1.1", "invalid_request_error")

      :format ->
        error(conn, 400, "the content type must be audio/L16 with rate=16000 or rate=24000 and channels=1", "invalid_request_error")

      :not_found ->
        no_device(conn)

      :not_granted ->
        error(conn, 403, "nobody has allowed this app to use this device", "permission_error", "device_not_granted")

      :indicator_unavailable ->
        error(conn, 403, "this machine cannot show that the microphone is on, so it stays off", "permission_error", "indicator_unavailable")

      :busy ->
        error(conn, 409, "the device is in use", "device_busy", "device_busy")

      :failed ->
        error(conn, 503, "the device did not open", "device_unavailable", "device_failed")
    end
  end

  defp no_device(conn), do: error(conn, 404, "no such device", "not_found")

  defp json(conn, status, body), do: LlmOs.Router.json(conn, status, body)
  defp error(conn, status, msg, type), do: LlmOs.Router.error(conn, status, msg, type)
  defp error(conn, status, msg, type, code), do: LlmOs.Router.error(conn, status, msg, type, code)
end
