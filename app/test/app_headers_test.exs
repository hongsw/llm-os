defmodule LlmOs.AppHeadersTest do
  # What an app is handed of a request's headers (docs/apps/README.md,
  # "요청 헤더"). Every key and token here is made up.
  use ExUnit.Case, async: false
  import Plug.Test

  @key "fake-machine-key"
  @token "fake-admin-token"

  # Answers with the headers it got; `/ws` upgrades and sends them as the
  # first message. Used as the otp app's Plug and as the exec app's server.
  defmodule Show do
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      if List.last(conn.path_info) == "ws",
        do: upgrade_adapter(conn, :websocket, {__MODULE__.Socket, dump(conn), []}),
        else: send_resp(conn, 200, dump(conn))
    end

    defp dump(conn), do: JSON.encode!(Enum.map(conn.req_headers, &Tuple.to_list/1))

    defmodule Socket do
      @behaviour WebSock
      def init(text), do: {:push, {:text, text}, nil}
      def handle_in(_, s), do: {:ok, s}
      def handle_info(_, s), do: {:ok, s}
    end
  end

  defmodule LocalRouter do
    def init(o), do: LlmOs.Router.init(o)

    def call(conn, o),
      do: conn |> Plug.Conn.put_private(:llmos_local, true) |> LlmOs.Router.call(o)
  end

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "app-headers-#{n}")
    File.rm_rf!(root)
    System.put_env("LLMOS_APPS_ROOT", root)
    System.put_env("KERNEL_CMDLINE", "llmos.api_key=#{@key}")
    exec = "hx#{System.pid()}_#{n}"

    on_exit(fn ->
      System.delete_env("LLMOS_APPS_ROOT")
      System.delete_env("KERNEL_CMDLINE")
      File.rm_rf!(root)
      File.rm(LlmOs.Apps.socket(exec))
    end)

    # otp: an application without modules of its own, answering with Show.
    ebin = Path.join(root, "hotp/lib/t_headers-0.1.0/ebin")
    File.mkdir_p!(ebin)

    File.write!(
      Path.join(ebin, "t_headers.app"),
      ~s({application, t_headers, [{vsn, "0.1.0"}, {modules, []}, {registered, []}, {applications, [kernel, stdlib]}]}.\n)
    )

    manifest(root, "hotp", %{
      "kind" => "otp",
      "otp" => %{"app" => "t_headers", "plug" => inspect(Show)}
    })

    # exec: the process only waits for its stdin to close; Show listens on its socket.
    bin = Path.join(root, "#{exec}/bin/app")
    File.mkdir_p!(Path.dirname(bin))
    File.write!(bin, "#!/bin/sh\nexec cat > /dev/null\n")
    File.chmod!(bin, 0o755)
    manifest(root, exec, %{"kind" => "exec", "exec" => %{"path" => "bin/app"}})

    start_supervised!(LlmOs.Apps)
    assert Enum.all?(LlmOs.Apps.list(), &(&1.state == :running))

    start_supervised!(
      {Bandit, plug: Show, ip: {:local, LlmOs.Apps.socket(exec)}, port: 0, startup_log: false},
      id: :exec_app
    )

    {:ok, apps: ["hotp", exec]}
  end

  defp manifest(root, id, extra) do
    m = Map.merge(%{"llmos_app" => 1, "id" => id, "expose" => true}, extra)
    File.write!(Path.join([root, id, "llmos-app.json"]), JSON.encode!(m))
  end

  # The headers the app saw. Set as they are: put_req_header would refuse
  # upper case and replace duplicates.
  defp seen(id, headers, where) do
    conn = %{conn(:get, "/apps/#{id}/") | req_headers: headers}
    conn = if where == :local, do: Plug.Conn.put_private(conn, :llmos_local, true), else: conn
    conn = LlmOs.Router.call(conn, LlmOs.Router.init([]))
    assert conn.status == 200
    decode(conn.resp_body)
  end

  defp decode(text), do: for([k, v] <- JSON.decode!(text), do: {String.downcase(k), v})
  defp values(headers, name), do: for({^name, v} <- headers, do: v)

  defp assert_clean(headers) do
    assert values(headers, "authorization") == []
    assert values(headers, "x-llmos-admin-token") == []
    refute inspect(headers) =~ @key
    refute inspect(headers) =~ @token
  end

  test "from the network: neither the machine's key nor the admin token, the rest is kept",
       %{apps: apps} do
    for id <- apps do
      got =
        seen(
          id,
          [
            {"authorization", "Bearer #{@key}"},
            {"x-llmos-admin-token", @token},
            {"X-LLMOS-Admin-Token", @token},
            {"cookie", "app_session=1"},
            {"x-app-token", "the app's own"}
          ],
          :network
        )

      assert_clean(got)
      assert values(got, "cookie") == ["app_session=1"]
      assert values(got, "x-app-token") == ["the app's own"]
    end
  end

  test "locally: the machine's key is left out however it is written, the app's own Authorization is kept",
       %{apps: apps} do
    for id <- apps do
      got =
        seen(
          id,
          [
            {"authorization", "Bearer #{@key}"},
            {"Authorization", "bearer   #{@key} "},
            {"AUTHORIZATION", "Basic abc, Bearer #{@key}"},
            {"authorization", "Bearer the-apps-own"},
            {"X-Llmos-Admin-Token", @token},
            {"x-llmos-admin-token", @token}
          ],
          :local
        )

      assert values(got, "authorization") == ["Bearer the-apps-own"]
      assert_clean(List.keydelete(got, "authorization", 0))
    end
  end

  test "on a machine without a key an app's own Authorization is kept, the admin token is not",
       %{apps: apps} do
    # No key file either, whatever the host has.
    System.put_env("KERNEL_CMDLINE", "llmos.api_key_file=/nonexistent/key")

    for id <- apps, where <- [:network, :local] do
      got =
        seen(
          id,
          [{"authorization", "Basic YXBwOmFwcA=="}, {"x-llmos-admin-token", @token}],
          where
        )

      assert values(got, "authorization") == ["Basic YXBwOmFwcA=="]
      assert_clean(List.keydelete(got, "authorization", 0))
    end
  end

  test "a WebSocket upgrade over a real connection: the same" do
    for {plug, own} <- [{LlmOs.Router, []}, {LocalRouter, ["Bearer the-apps-own"]}] do
      pid =
        start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false},
          id: plug
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(pid)
      # The router takes one Authorization from the network, any number locally.
      extra = for v <- own, do: "AUTHORIZATION: #{v}\r\n"
      got = websocket(port, extra)
      assert values(got, "upgrade") == ["websocket"]
      assert values(got, "authorization") == own
      assert_clean(List.keydelete(got, "authorization", 0))
    end
  end

  # Opens /apps/hotp/ws and returns the headers in the server's first message.
  defp websocket(port, extra) do
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(s, [
        "GET /apps/hotp/ws HTTP/1.1\r\nHost: localhost\r\n",
        "Connection: Upgrade\r\nUpgrade: websocket\r\n",
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
        "AuthoriZation: Bearer #{@key}\r\n",
        extra,
        "X-LLMOS-Admin-Token: #{@token}\r\nx-llmos-admin-token: #{@token}\r\n\r\n"
      ])

    text = frame(s, "")
    :gen_tcp.close(s)
    decode(text)
  end

  # One unmasked text frame of 126 to 65535 bytes after the 101 answer.
  defp frame(s, acc) do
    with [head, <<0x81, 126, n::16, text::binary-size(n), _::binary>>] <-
           String.split(acc, "\r\n\r\n", parts: 2) do
      assert head =~ "101 Switching Protocols"
      text
    else
      _ ->
        {:ok, more} = :gen_tcp.recv(s, 0, 5_000)
        frame(s, acc <> more)
    end
  end
end
