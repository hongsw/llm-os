defmodule LlmOs.Display do
  @moduledoc """
  Starts the Flutter screen (`native/flutter_fb`, docs/flutter-ui.md), the
  machine's GUI: when the image carries it under `/opt/flutter` and there is
  a framebuffer, Flutter draws the first screen, the backend choice and the
  chat. The boot log and logo stay on the text console until its first frame.

  The text console (`LlmOs.Console`) is the fallback. It is what the screen
  shows when there is no framebuffer or no `/opt/flutter`, with
  `llmos.ui=console` on the kernel command line, and when the screen fails
  to start three times in a row without drawing a frame (it then gives the VT
  back in text mode on exit). The console keeps running on the serial port
  either way.

  The screen is a separate OS process. It is a client of the same HTTP API as
  everything else (`LlmOs.Router`), so nothing here passes chat data; this
  module only runs it, logs what it prints, and starts it again if it exits.
  `key/1` types into it through its stdin (the same messages the keyboard
  produces), for tests without a keyboard.

  The network API key a machine made itself (`LlmOs.ApiKey`) is not on that
  API, where every app could read it. The home screen gets it on its stdin,
  `a:<key> disk|memory` or `a:` when there is none, and asks for it on its
  stdout with `llmos-req:key` and `llmos-req:key new`
  (docs/first-boot-key.ko.md 4절). An app's screen gets neither. The key is
  never in this server's state, and what `flutter_fb` prints goes to the log,
  so it does not print `a:` lines.

  A person at the home screen lets an app run unconfined the same way
  (`LlmOs.Devices`): `llmos-req:allow <word> <app id>`, where `<word>` is what
  that start of the home screen got in `LLMOS_SCREEN_REQUEST`. An app's screen
  gets none, and text of others that the home screen prints cannot say it.

  The screen reaches the API on a Unix socket, `/tmp/llmos.sock`, served by
  a second Bandit listener with the same router. Not on `127.0.0.1:8080`:
  Asterinas (`ec5bb9e`) binds `0.0.0.0` to one interface only, the NIC when
  there is one, so a connection to `127.0.0.1` is refused. The socket also
  works on a machine with no network at all.

  `flutter_fb` and the engine are glibc binaries; the image has no `/lib64`,
  so the loader is named explicitly with the libraries next to it.
  """
  use GenServer
  require Logger

  alias LlmOs.AppToken

  @root "/opt/flutter"
  @socket "/tmp/llmos.sock"
  @restart_ms 3_000
  @max_failures 3

  def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc "Path of the API socket the screen uses."
  def socket, do: @socket

  @doc """
  The children to add to the supervisor for this boot. The API socket is
  there when the screen or an app (`LlmOs.Apps`) needs it; apps also get a
  loopback listener (`llmos.app_port`) for clients that cannot speak HTTP
  over a Unix socket. Both are local (`LlmOs.Display.Local`).
  """
  def children(apps? \\ false) do
    screen? = enabled?()
    if screen? or apps?, do: File.rm(@socket)

    socket =
      if screen? or apps?,
        do: [
          Supervisor.child_spec(
            {Bandit,
             plug: LlmOs.Display.Local, scheme: :http, ip: {:local, @socket}, port: 0, startup_log: false},
            id: :ui_socket
          )
        ],
        else: []

    loopback =
      if apps?,
        do: [
          Supervisor.child_spec(
            {Bandit,
             plug: LlmOs.Display.Local,
             scheme: :http,
             ip: {127, 0, 0, 1},
             port: LlmOs.Apps.app_port(),
             startup_log: false},
            id: :app_loopback
          )
        ],
        else: []

    socket ++ loopback ++ if(screen?, do: [__MODULE__], else: [])
  end

  @doc """
  Shows an app's screen (`LlmOs.Apps`, a manifest with `screen`) in place of
  the home screen. The current screen is asked to quit ("q:" on its stdin)
  and the app's starts when it has gone. When the app's screen exits, the
  home screen comes back.
  """
  def open(%{id: _, screen: %{}} = app), do: switch({:app, app})

  @doc "Back to the home screen."
  def home, do: switch(:home)

  @doc "Back to the home screen if the screen of app `id` is shown: it may no longer run."
  def home_from(id), do: if(Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:home_from, id}), else: :ok)

  defp switch(target) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:switch, target}),
      else: {:error, "this boot has no Flutter screen"}
  end

  @doc """
  Does this boot get the Flutter screen? `llmos.ui=console` (or `off`) says
  no; otherwise yes when `/opt/flutter` and the framebuffer are there.
  """
  def enabled? do
    LlmOs.Cmdline.get("llmos.ui", "flutter") not in ["console", "off"] and
      File.exists?(Path.join(@root, "flutter_fb")) and File.exists?(fb())
  end

  defp fb, do: LlmOs.Cmdline.get("llmos.ui_fb", "/dev/fb0")

  def start_link, do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Sends one key message, e.g. `\"c:a\"` or `\"k:Enter\"`."
  def key(msg) when is_binary(msg), do: GenServer.call(__MODULE__, {:key, msg})

  @doc """
  Shows the API key on the home screen, now or with its first frame. `:ok`,
  `{:error, :app}` while an app has the screen, or `{:error, :no_screen}`.
  """
  def show_key do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, :show_key),
      else: {:error, :no_screen}
  end

  @impl true
  def init(nil) do
    send(self(), :start)

    # `key`: the home screen still has to show the API key when it draws.
    {:ok,
     %{
       port: nil,
       starts: 0,
       drawn: false,
       failures: 0,
       screen: :home,
       next: nil,
       word: nil,
       key: LlmOs.ApiKey.show_at_boot?()
     }}
  end

  @impl true
  def handle_info(:start, state) do
    loader = Path.join(@root, "lib/ld-linux-x86-64.so.2")
    {assets, aot} = bundle(state.screen)
    token = AppToken.issue(owner(state.screen), :screen)

    args =
      [
        "--library-path",
        Path.join(@root, "lib"),
        Path.join(@root, "flutter_fb"),
        "--assets",
        assets,
        "--icu",
        Path.join(@root, "icudtl.dat"),
        "--fb",
        fb()
      ] ++
        aot ++
        if(LlmOs.Cmdline.get("llmos.ui_stats") == "1", do: ["--stats"], else: []) ++
        engine_switches()

    word = if state.screen == :home, do: Base.url_encode64(:crypto.strong_rand_bytes(18))
    env = [{~c"HOME", ~c"/tmp"}, {~c"LLMOS_APP_TOKEN", String.to_charlist(token)}] ++ if(word, do: [{~c"LLMOS_SCREEN_REQUEST", String.to_charlist(word)}], else: [])

    port =
      Port.open({:spawn_executable, loader}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        args: args,
        cd: @root,
        # An app's screen is the app's code: beam.smp's environment is not for it.
        env: LlmOs.Apps.only(env)
      ])

    IO.puts("LLMOS ui=flutter started screen=#{screen_name(state.screen)} uptime=#{LlmOs.System.uptime()}")
    Process.send_after(self(), {:memory, port}, 20_000)
    {:noreply, %{state | port: port, starts: state.starts + 1, drawn: false, word: word}}
  end

  # One line with the screen's memory, once it has settled (docs/flutter-ui.md).
  def handle_info({:memory, port}, %{port: port} = state) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         {:ok, text} <- File.read("/proc/#{pid}/status") do
      kb = fn key ->
        Enum.find_value(String.split(text, "\n"), "?", fn line ->
          case String.split(line) do
            [^key <> ":", n | _] -> n
            _ -> nil
          end
        end)
      end

      IO.puts("LLMOS ui memory pid=#{pid} rss_kb=#{kb.("VmRSS")}")
    end

    {:noreply, state}
  end

  # The person asked for the API key on the home screen. An app's screen that
  # prints the same is only logged.
  def handle_info({port, {:data, {_, "llmos-req:key" <> rest}}}, %{port: port, screen: :home} = state) do
    case String.trim(rest) do
      "" ->
        send_key(state)

      "new" ->
        case LlmOs.ApiKey.replace() do
          :ok ->
            send_key(state)

          # No answer: the screen says after a while that nothing changed.
          {:error, reason} ->
            LlmOs.System.say("api_key", ["not replaced", {"reason", inspect(reason)}])
        end

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({port, {:data, {_, "llmos-req:allow " <> rest}}}, %{port: port, screen: :home} = state) do
    allow(String.split(rest), state.word)
    {:noreply, state}
  end

  def handle_info({port, {:data, {_, line}}}, %{port: port} = state) do
    IO.puts("LLMOS ui | " <> AppToken.redact(line))
    drawn = state.drawn or String.contains?(line, "] first frame ")
    if drawn and not state.drawn and state.key and state.screen == :home, do: send_key(state)
    {:noreply, %{state | drawn: drawn, failures: if(drawn, do: 0, else: state.failures)}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    AppToken.drop(owner(state.screen), :screen)
    exited(code, state)
  end

  def handle_info(_, state), do: {:noreply, state}

  # A switch asked for: start the next screen now.
  defp exited(code, %{next: next} = state) when next != nil do
    IO.puts("LLMOS ui=flutter exited status=#{code}; showing #{screen_name(next)}")
    send(self(), :start)
    # Whoever opened an app from the home screen had seen the key there.
    {:noreply, %{state | port: nil, screen: next, next: nil, failures: 0, key: state.key and next == :home}}
  end

  # An app's screen ended by itself (it quit, or crashed): home comes back.
  defp exited(code, %{screen: {:app, _}} = state) do
    IO.puts("LLMOS ui=flutter #{screen_name(state.screen)} exited status=#{code}; back to home")
    send(self(), :start)
    {:noreply, %{state | port: nil, screen: :home, failures: 0}}
  end

  defp exited(code, state) do
    failures = if state.drawn, do: 0, else: state.failures + 1

    if failures >= @max_failures do
      IO.puts(
        "LLMOS ui=flutter exited status=#{code}; #{failures} starts without a frame, the console keeps the screen"
      )

      if state.key do
        if Process.whereis(LlmOs.Console),
          do: LlmOs.Console.show_key(),
          else: LlmOs.Application.show_api_key()
      end

      {:noreply, %{state | port: nil, failures: failures, key: false}}
    else
      IO.puts("LLMOS ui=flutter exited status=#{code}; again in #{@restart_ms} ms")
      Process.send_after(self(), :start, @restart_ms)
      {:noreply, %{state | port: nil, failures: failures}}
    end
  end

  @impl true
  def handle_call({:switch, target}, _from, state) do
    cond do
      same?(target, state.screen) ->
        {:reply, :ok, state}

      state.port == nil and state.failures >= @max_failures ->
        {:reply, {:error, "the screen is not running"}, state}

      state.port == nil ->
        # Between two starts: the next start shows the target.
        {:reply, :ok, %{state | screen: target, next: nil}}

      true ->
        Port.command(state.port, "q:\n")
        {:reply, :ok, %{state | next: target}}
    end
  end

  def handle_call(:show_key, _from, state) do
    cond do
      state.port == nil and state.failures >= @max_failures ->
        {:reply, {:error, :no_screen}, state}

      state.screen != :home or state.next != nil ->
        {:reply, {:error, :app}, state}

      state.drawn and state.port != nil ->
        send_key(state)
        {:reply, :ok, state}

      true ->
        {:reply, :ok, %{state | key: true}}
    end
  end

  def handle_call({:key, _msg}, _from, %{port: nil} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call({:key, msg}, _from, %{port: port} = state) do
    Port.command(port, msg <> "\n")
    {:reply, :ok, state}
  end

  @doc false
  def allow([word, id], word) when is_binary(word) do
    with {:error, reason} <- LlmOs.Devices.set_grant(id, "unconfined", true, {"console", nil}),
         do: LlmOs.System.say("app", [id, "not allowed", reason: inspect(reason)])
  end

  def allow(_, _), do: LlmOs.System.say("app", ["not allowed", reason: "not from the home screen"])

  # Nothing for a key from the command line: the lines have no word for it.
  defp send_key(%{port: port, screen: :home}) when port != nil do
    case {LlmOs.ApiKey.info(), LlmOs.ApiKey.reveal()} do
      {%{source: :unavailable}, _} -> Port.command(port, "a:\n")
      {%{kept: kept}, key} when kept != nil and key != nil -> Port.command(port, "a:#{key} #{kept}\n")
      _ -> :ok
    end
  end

  defp send_key(_), do: :ok

  @impl true
  def handle_cast({:home_from, id}, state) do
    cond do
      match?({:app, %{id: ^id}}, state.next) -> {:noreply, %{state | next: :home}}
      state.next != nil or not match?({:app, %{id: ^id}}, state.screen) -> {:noreply, state}
      state.port == nil -> {:noreply, %{state | screen: :home}}
      true ->
        Port.command(state.port, "q:\n")
        {:noreply, %{state | next: :home}}
    end
  end

  defp same?(:home, :home), do: true
  defp same?({:app, %{id: a}}, {:app, %{id: a}}), do: true
  defp same?(_, _), do: false

  defp owner(:home), do: "home"
  defp owner({:app, %{id: id}}), do: id

  defp screen_name(:home), do: "home"
  defp screen_name({:app, %{id: id}}), do: "app:" <> id

  # A release image carries the app compiled ahead of time (app.so) and a
  # release engine; a debug image runs kernel_blob.bin from the assets. An
  # app's screen brings its own assets and app.so, built for this engine.
  defp bundle(:home), do: {Path.join(@root, "flutter_assets"), aot(Path.join(@root, "app.so"))}
  defp bundle({:app, %{screen: s}}), do: {s.assets, aot(s.aot)}

  defp aot(nil), do: []
  defp aot(app), do: if(File.exists?(app), do: ["--aot", app], else: [])

  # The debug (JIT) engine would otherwise open a Dart VM service port.
  defp engine_switches do
    ["--", "--disable-vm-service"]
  end
end

defmodule LlmOs.Display.Local do
  @moduledoc """
  The router as seen from inside the image: the API socket and the apps'
  loopback port. `llmos.api_key`, which guards the network port, does not
  apply here; instead every request but `/healthz` carries the token its
  process was started with (`LlmOs.AppToken`), and is 401 without one.

  The home screen is `llmos_local`, trusted as the person at the machine. An
  app gets what `LlmOs.Apps.Access` allows. The token goes no further than
  here, so no app gets it with a request passed on to it.
  """
  @behaviour Plug
  import Plug.Conn

  alias LlmOs.{AppToken, Router}

  @impl true
  def init(opts), do: Router.init(opts)

  @impl true
  def call(%{path_info: ["healthz"]} = conn, opts), do: Router.call(conn, opts)

  def call(conn, opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         id when is_binary(id) <- AppToken.owner(token) do
      conn = conn |> delete_req_header("authorization") |> put_private(:llmos_caller, id)

      case LlmOs.Apps.Access.check(conn, id) do
        {:ok, conn} -> Router.call(conn, opts)
        :refused -> LlmOs.Apps.Access.refuse(conn, "an app may not do this")
      end
    else
      _ ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> Router.error(401, "missing or invalid app token (LLMOS_APP_TOKEN)", "authentication_error", "app_token")
    end
  end
end
