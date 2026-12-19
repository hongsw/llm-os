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

  @root "/opt/flutter"
  @socket "/tmp/llmos.sock"
  @restart_ms 3_000
  @max_failures 3

  def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc "Path of the API socket the screen uses."
  def socket, do: @socket

  @doc "The children to add to the supervisor for this boot: none, or the socket listener and the screen."
  def children do
    if enabled?() do
      File.rm(@socket)

      [
        Supervisor.child_spec(
          {Bandit,
           plug: LlmOs.Display.Local,
           scheme: :http,
           ip: {:local, @socket},
           port: 0,
           startup_log: false},
          id: :ui_socket
        ),
        __MODULE__
      ]
    else
      []
    end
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

  @impl true
  def init(nil) do
    send(self(), :start)
    {:ok, %{port: nil, starts: 0, drawn: false, failures: 0}}
  end

  @impl true
  def handle_info(:start, state) do
    loader = Path.join(@root, "lib/ld-linux-x86-64.so.2")

    args =
      [
        "--library-path",
        Path.join(@root, "lib"),
        Path.join(@root, "flutter_fb"),
        "--assets",
        Path.join(@root, "flutter_assets"),
        "--icu",
        Path.join(@root, "icudtl.dat"),
        "--fb",
        fb()
      ] ++
        aot() ++
        if(LlmOs.Cmdline.get("llmos.ui_stats") == "1", do: ["--stats"], else: []) ++
        engine_switches()

    port =
      Port.open({:spawn_executable, loader}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        args: args,
        cd: @root,
        env: [{~c"HOME", ~c"/tmp"}]
      ])

    IO.puts("LLMOS ui=flutter started uptime=#{LlmOs.System.uptime()}")
    Process.send_after(self(), {:memory, port}, 20_000)
    {:noreply, %{state | port: port, starts: state.starts + 1, drawn: false}}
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

  def handle_info({port, {:data, {_, line}}}, %{port: port} = state) do
    IO.puts("LLMOS ui | " <> line)
    drawn = state.drawn or String.contains?(line, "] first frame ")
    {:noreply, %{state | drawn: drawn, failures: if(drawn, do: 0, else: state.failures)}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    failures = if state.drawn, do: 0, else: state.failures + 1

    if failures >= @max_failures do
      IO.puts(
        "LLMOS ui=flutter exited status=#{code}; #{failures} starts without a frame, the console keeps the screen"
      )

      {:noreply, %{state | port: nil, failures: failures}}
    else
      IO.puts("LLMOS ui=flutter exited status=#{code}; again in #{@restart_ms} ms")
      Process.send_after(self(), :start, @restart_ms)
      {:noreply, %{state | port: nil, failures: failures}}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call({:key, _msg}, _from, %{port: nil} = state),
    do: {:reply, {:error, :not_running}, state}

  def handle_call({:key, msg}, _from, %{port: port} = state) do
    Port.command(port, msg <> "\n")
    {:reply, :ok, state}
  end

  # A release image carries the app compiled ahead of time (app.so) and a
  # release engine; a debug image runs kernel_blob.bin from the assets.
  defp aot do
    app = Path.join(@root, "app.so")
    if File.exists?(app), do: ["--aot", app], else: []
  end

  # The debug (JIT) engine would otherwise open a Dart VM service port.
  defp engine_switches do
    ["--", "--disable-vm-service"]
  end
end

defmodule LlmOs.Display.Local do
  @moduledoc """
  The router as seen from the API socket: the same routes, marked as local.
  Only processes inside the image can reach the socket, so `llmos.api_key`
  (which guards the network port) does not apply to it.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: LlmOs.Router.init(opts)

  @impl true
  def call(conn, opts),
    do: conn |> Plug.Conn.put_private(:llmos_local, true) |> LlmOs.Router.call(opts)
end
