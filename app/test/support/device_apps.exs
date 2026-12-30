defmodule LlmOs.DeviceApps do
  @moduledoc """
  Apps with permissions, started by the real `LlmOs.Apps`, and the HTTP
  requests they make, over real sockets, for the tests of `LlmOs.Devices`.
  Each app is a shell script that writes the token it was given to a file.
  """
  import ExUnit.Callbacks
  alias LlmOs.{Apps, Devices, FakeSound}

  @admin "device-admin-token"

  @doc "`apps`: `[{id, permissions}]`. Starts them, the devices and both listeners."
  def start(apps, devices, opts \\ []) do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "llmos-dev-#{System.pid()}-#{n}")
    File.rm_rf!(root)
    old = System.get_env("KERNEL_CMDLINE")
    System.put_env("KERNEL_CMDLINE", "llmos.admin_token=#{@admin}")
    System.put_env("LLMOS_APPS_ROOT", root)

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
      System.delete_env("LLMOS_APPS_ROOT")
      File.rm_rf!(root)
    end)

    for {id, permissions} <- apps, do: package(root, id, permissions)
    FakeSound.setup(devices)
    indicator = Keyword.get(opts, :indicator, fn _, _ -> :ok end)
    start_supervised!({Devices, driver: FakeSound, indicator: indicator})
    start_supervised!(Apps)
    Apps.list()
    home_token()

    %{
      root: root,
      tokens: Map.new(apps, fn {id, _} -> {id, token(root, id)} end),
      local: {:home, serve(LlmOs.Display.Local)},
      network: serve(LlmOs.Router)
    }
  end

  defp package(root, id, permissions) do
    dir = Path.join(root, id)
    File.mkdir_p!(Path.join(dir, "bin"))
    bin = Path.join(dir, "bin/app")

    File.write!(bin, """
    #!/bin/sh
    printf %s "$LLMOS_APP_TOKEN" > "$LLMOS_APP_DIR/token.tmp"
    mv "$LLMOS_APP_DIR/token.tmp" "$LLMOS_APP_DIR/token"
    echo "my token is $LLMOS_APP_TOKEN"
    exec cat > /dev/null
    """)

    File.chmod!(bin, 0o755)

    m = %{"llmos_app" => 1, "id" => id, "kind" => "exec", "exec" => %{"path" => "bin/app"}, "permissions" => permissions}
    File.write!(Path.join(dir, "llmos-app.json"), JSON.encode!(m))
  end

  @doc "The token the app was started with, once it has written it down."
  def token(root, id, tries \\ 2000) do
    case File.read(Path.join([root, id, "token"])) do
      {:ok, t} when t != "" -> t
      _ when tries > 0 -> Process.sleep(5) && token(root, id, tries - 1)
    end
  end

  defp serve(plug) do
    spec = {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false, thousand_island_options: [shutdown_timeout: 50]}
    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  # --------------------------------------------------------------- requests

  @doc """
  Sends a request and leaves the connection open. `{:home, port}` is asked as
  the home screen, unless the headers say who asks.
  """
  def request(to, method, path, headers \\ [], body \\ nil)

  def request({:home, port}, method, path, headers, body) do
    home = if List.keymember?(headers, "authorization", 0), do: [], else: bearer(home_token())
    request(port, method, path, home ++ headers, body)
  end

  def request(port, method, path, headers, body) do
    {:ok, s} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    length = if body, do: ["content-length: ", to_string(byte_size(body)), "\r\n"], else: []
    head = for {k, v} <- headers, do: [k, ": ", v, "\r\n"]
    :ok = :gen_tcp.send(s, [method, " ", path, " HTTP/1.1\r\nhost: x\r\n", head, length, "\r\n", body || ""])
    s
  end

  @doc "`{status, headers}` and what has come of the body."
  def head(s, acc \\ "") do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        ["HTTP/1.1 " <> status | lines] = String.split(head, "\r\n")
        headers = Map.new(lines, fn l -> l |> String.split(": ", parts: 2) |> List.to_tuple() end)
        {status |> String.slice(0, 3) |> String.to_integer(), headers, rest}

      _ ->
        {:ok, more} = :gen_tcp.recv(s, 0, 2_000)
        head(s, acc <> more)
    end
  end

  @doc "A whole answer: `{status, JSON}`."
  def answer(s) do
    {status, headers, rest} = head(s)
    left = String.to_integer(headers["content-length"]) - byte_size(rest)
    {:ok, more} = if left > 0, do: :gen_tcp.recv(s, left, 2_000), else: {:ok, ""}
    {status, JSON.decode!(rest <> more)}
  end

  def get(port, path, headers \\ []), do: port |> request("GET", path, headers) |> answer()
  def post(port, path, body, headers \\ []), do: port |> request("POST", path, headers, JSON.encode!(body)) |> answer()

  # Not `issue/2` each time: requests of one test come at once.
  defp home_token do
    case :persistent_term.get(__MODULE__, nil) do
      t when is_binary(t) ->
        if LlmOs.AppToken.owner(t) == "home", do: t, else: new_home_token()

      nil ->
        new_home_token()
    end
  end

  defp new_home_token do
    t = LlmOs.AppToken.issue("home", :screen)
    :persistent_term.put(__MODULE__, t)
    t
  end

  def bearer(token), do: [{"authorization", "Bearer " <> token}]
  def admin, do: [{"x-llmos-admin-token", @admin}]

  def grant(c, app, permission, granted \\ true) do
    headers = if granted, do: admin(), else: []
    post(c.local, "/v1/llmos/devices/grants", %{app: app, permission: permission, granted: granted}, headers)
  end

  def listen(c, app, id \\ "mic-1"), do: request(c.local, "GET", "/v1/llmos/devices/#{id}/stream", bearer(c.tokens[app]))

  @doc "Starts to speak: the body comes with `say/2`, in chunks, and ends with `said/1`."
  def speak(c, app, id, rate \\ 16_000) do
    type = {"content-type", "audio/L16;rate=#{rate};channels=1"}
    headers = [type, {"transfer-encoding", "chunked"} | bearer(c.tokens[app])]
    request(c.local, "POST", "/v1/llmos/devices/#{id}/stream", headers)
  end

  def say(s, data), do: :gen_tcp.send(s, [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"])
  def said(s), do: :gen_tcp.send(s, "0\r\n\r\n")

  @doc "Everything that has arrived already."
  def arrived(s, acc \\ "") do
    case :gen_tcp.recv(s, 0, 0) do
      {:ok, more} -> arrived(s, acc <> more)
      _ -> acc
    end
  end

  @doc "Reads to the end of the connection."
  def rest(s, acc \\ "") do
    case :gen_tcp.recv(s, 0, 2_000) do
      {:ok, more} -> rest(s, acc <> more)
      # A Mac says :enotconn for a socket that both sides have closed.
      {:error, e} when e in [:closed, :enotconn] -> acc
    end
  end

  @doc "Waits until `fun` is true (2 s)."
  def until(fun, tries \\ 2000) do
    cond do
      fun.() -> true
      tries > 0 -> Process.sleep(5) && until(fun, tries - 1)
      true -> false
    end
  end
end
