defmodule LlmOs.Application do
  @moduledoc false
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # The boot lines are short on purpose; llmos.verbose=1 brings back the
    # detail (full NIF info, model paths, llama.cpp warnings) as debug logs.
    if LlmOs.Cmdline.get("llmos.verbose") == "1", do: Logger.configure(level: :debug)
    IO.puts("")

    LlmOs.System.say("starting",
      uptime: LlmOs.System.uptime(),
      otp: System.otp_release(),
      elixir: System.version()
    )

    LlmOs.Setup.close_dir()
    LlmOs.SelfTest.nif()

    port = LlmOs.Cmdline.int("llmos.port", 8080)

    # Gateway mode needs neither a model nor the engine.
    engine = if LlmOs.Upstream.backend() == :builtin, do: [LlmOs.Engine], else: []
    announce_backend()

    # llmos.memlog=MS: periodic memory lines, started before the engine so
    # they cover the model load.
    memlog = if LlmOs.MemLog.enabled?(), do: [LlmOs.MemLog], else: []

    # llmos.pressure=off: no memory pressure Manager (docs/memory-pressure.ko.md).
    pressure = if LlmOs.Pressure.config().enabled, do: [LlmOs.Pressure.Manager], else: []

    # Apps that run on top of llm-os (docs/apps/README.md), started last so
    # that the API they use is already listening.
    apps? = LlmOs.Apps.any?()
    apps = if apps?, do: [LlmOs.Apps], else: []

    # The machine makes its own API key when it was given none; with
    # llmos.api_key_auto=0 it warns that it is open instead. After the audit
    # log, before any network port (docs/first-boot-key.ko.md).
    api_key =
      if LlmOs.ApiKey.auto?(), do: [LlmOs.KeyScreen, LlmOs.ApiKey], else: [LlmOs.ApiKey]

    # This process outlives the state servers: what they need to tell a crash
    # of one of them from a boot stays here (LlmOs.State).
    LlmOs.State.keep()
    LlmOs.AppToken.keep()

    children =
      [LlmOs.State] ++
        api_key ++
        memlog ++
        pressure ++
        engine ++
        [
          LlmOs.Devices,
          LlmOs.Providers,
          LlmOs.KnowledgeRead,
          {Bandit,
           plug: LlmOs.Router, scheme: :http, ip: {0, 0, 0, 0}, port: port, startup_log: false},
          {Task, &LlmOs.SelfTest.generation/0}
        ] ++ console() ++ LlmOs.Display.children(apps?) ++ apps

    # A child that cannot start must not take the VM down with it: there is
    # nothing above beam.smp but /init, which would reboot the machine.
    result =
      Supervisor.start_link(children,
        strategy: :one_for_one,
        max_restarts: 1000,
        max_seconds: 60,
        name: LlmOs.Supervisor
      )

    # `clock`: the wall clock the machine judges admin tokens by (hardware
    # clock read as UTC, no NTP; docs/admin-token.ko.md 5절).
    LlmOs.System.say("listening",
      port: port,
      uptime: LlmOs.System.uptime(),
      clock: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    )

    LlmOs.AdminToken.warn_clock()

    # Tasks the judge was checking when the machine went down are checked
    # again now that the API (http predicates) listens.
    if Process.whereis(LlmOs.Task), do: spawn(fn -> LlmOs.Task.recheck_all() end)

    cond do
      Process.whereis(LlmOs.Console) -> LlmOs.Console.go()
      # No console to press Enter at: the key stays on the screen.
      Process.whereis(LlmOs.Display) -> :ok
      true -> show_api_key()
    end

    result
  end

  @doc false
  # Without the text console: the page alone, if this boot has one to show.
  def show_api_key do
    if LlmOs.ApiKey.show_at_boot?() and LlmOs.KeyScreen.available?(),
      do: LlmOs.KeyScreen.show(false),
      else: :ok
  end

  # The text console (first screen and chat) owns the serial console, so it
  # runs only in app mode (`uniapp.mode=app`; IEx mode keeps the console for
  # IEx) and never under `mix test`. `llmos.console=off` turns it off.
  defp console do
    if LlmOs.Cmdline.get("uniapp.mode") == "app" and LlmOs.Cmdline.get("llmos.console") != "off",
      do: [LlmOs.Console],
      else: []
  end

  @doc """
  Makes the running backend match `LlmOs.Upstream.backend/0` after the
  console changed the saved choice: starts the engine for `:builtin`, stops
  it (and frees the model) otherwise.
  """
  def apply_backend do
    running? = is_pid(Process.whereis(LlmOs.Engine))

    case {LlmOs.Upstream.backend(), running?} do
      {:builtin, false} ->
        Supervisor.delete_child(LlmOs.Supervisor, LlmOs.Engine)
        Supervisor.start_child(LlmOs.Supervisor, LlmOs.Engine)

      {:builtin, true} ->
        # The engine picked its model at start; a different saved model needs
        # a restart.
        wanted = (LlmOs.Setup.current() || %{})["model"]

        if wanted && wanted != LlmOs.Engine.status().model_path do
          Supervisor.terminate_child(LlmOs.Supervisor, LlmOs.Engine)
          Supervisor.restart_child(LlmOs.Supervisor, LlmOs.Engine)
        end

      {_, true} ->
        Supervisor.terminate_child(LlmOs.Supervisor, LlmOs.Engine)
        Supervisor.delete_child(LlmOs.Supervisor, LlmOs.Engine)

      {_, false} ->
        :ok
    end

    announce_backend()
    :ok
  end

  def announce_backend do
    case {LlmOs.Upstream.backend(), LlmOs.Upstream.config()} do
      {:builtin, _} ->
        LlmOs.System.say("backend", ["builtin"])

      {_, {:ok, cfg}} ->
        LlmOs.System.say("backend", [
          "gateway",
          upstream: cfg.url,
          model: cfg.model || "-",
          upstream_key: if(LlmOs.Upstream.api_key?(), do: "set", else: "none")
        ])

      {_, {:error, reason}} ->
        LlmOs.System.say("backend_error", [reason])
    end
  end
end
