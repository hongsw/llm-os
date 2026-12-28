defmodule LlmOs.Apps do
  @moduledoc """
  Apps that are not part of llm-os, run on top of it (docs/apps/README.md).

  An app is a directory with an `llmos-app.json` (`LlmOs.Apps.Manifest`)
  under one of the app roots:

      /opt/apps/<id>/        built into the image (scripts/build.sh APPS=...)
      <data>/apps/<id>/      on the data volume, <data> = /data

  The image wins when both have the same id. `llmos.apps=off` on the kernel
  command line loads none; `llmos.apps=a,b` only those ids.

  What happens to each kind:

    * `otp` - the package's `lib/*/ebin` directories are added to the code
      path (libraries llm-os already has are skipped: llm-os's copy is the one
      that runs), its modules are loaded and its OTP application is started
      as a temporary application, so a crash stops the app, not the machine.
      An app may not define a module that is already loaded. With `otp.plug`
      its Plug answers under `/apps/<id>/`.
    * `exec` - the executable runs as its own OS process (started again when
      it exits, up to a limit). It gets its settings in environment variables
      and, to answer under `/apps/<id>/`, listens for HTTP on the Unix socket
      `LLMOS_APP_SOCKET`. It must exit when its stdin closes. The rest of
      beam.smp's environment is not handed on (`only/1`). The kernel shuts it
      in (`LlmOs.Apps.Confine`), or it does not run.
    * `screen` (and any kind with a `screen`) - a Flutter screen the home
      screen lists; `LlmOs.Display` runs it in place of the home screen.

  Every app reaches the machine through the same HTTP API as the home screen
  (`LlmOs.Router`), on `/tmp/llmos.sock` or `http://127.0.0.1:<llmos.app_port>`.

  Each start of an app makes a new random token for it (`LLMOS_APP_TOKEN`),
  which says who is asking where the API needs to know (`token_owner/1`,
  `LlmOs.Devices`). Only its SHA-256 is kept, and only while the app runs.

  What cannot be shut in reaches everything on the machine: an `otp` app, an
  app's screen, an `exec` app that asks for `unconfined`, and any `exec` app on
  a kernel that lacks what `Confine` needs. From the image it runs, for whoever
  made the image chose it. From the data disk it runs only after a person at
  the machine allowed it once (`unconfined`, `LlmOs.Devices`), and `isolation`
  in `list/0` says what holds each app (docs/security-layers.ko.md 3.2 and 5).
  """
  use GenServer
  require Logger

  alias LlmOs.Apps.{Confine, Manifest}

  @image_root "/opt/apps"
  @sockets "/tmp/apps"
  @exec_restart_ms 3_000
  @exec_max_failures 5
  @token_prefix "llmosapp_"
  @needs_person "runs only unconfined, and nobody has allowed that yet"

  # ------------------------------------------------------------- discovery

  @doc "The directories searched for apps, in order."
  def roots do
    data = LlmOs.Setup.data_dir()
    extra = System.get_env("LLMOS_APPS_ROOT")
    Enum.reject([extra, @image_root, data && Path.join(data, "apps")], &is_nil/1)
  end

  @doc """
  Finds the packages under `roots` that this boot allows: `{apps, errors}`
  where errors are `{dir, message}` for directories that are not valid apps.
  """
  def discover(roots \\ roots()) do
    allow = allowed()

    roots
    |> Enum.flat_map(fn root ->
      case File.ls(root) do
        {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(root, &1))
        _ -> []
      end
    end)
    |> Enum.filter(&File.dir?/1)
    |> Enum.reduce({[], [], MapSet.new()}, fn dir, {ok, bad, seen} ->
      id = Path.basename(dir)

      cond do
        allow != :all and id not in allow ->
          {ok, bad, seen}

        MapSet.member?(seen, id) ->
          {ok, [{dir, "an app with id #{id} was already found"} | bad], seen}

        true ->
          case Manifest.read(dir) do
            {:ok, m} -> {[m | ok], bad, MapSet.put(seen, id)}
            {:error, msg} -> {ok, [{dir, msg} | bad], seen}
          end
      end
    end)
    |> then(fn {ok, bad, _} -> {Enum.reverse(ok), Enum.reverse(bad)} end)
  end

  defp allowed do
    case LlmOs.Cmdline.get("llmos.apps", "all") do
      v when v in ["all", "on", ""] -> :all
      v when v in ["off", "none", "0"] -> []
      list -> String.split(list, ",", trim: true)
    end
  end

  @doc "Are there apps to run on this boot? (Decides whether the local API listeners start.)"
  def any? do
    LlmOs.Cmdline.get("llmos.apps") not in ["off", "none", "0"] and
      match?({[_ | _], _}, discover())
  end

  # ------------------------------------------------------------- the server

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The apps of this boot, as maps for `GET /v1/llmos/apps`."
  def list do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :list), else: []
  end

  @doc "One app's manifest and state, or nil."
  def get(id) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:get, id}), else: nil
  end

  @doc """
  The id of the running app that was started with `token`, or nil. Read from
  a table, not asked of this server, which may be busy starting an app that
  asks.
  """
  def token_owner(token) when is_binary(token) do
    case :ets.lookup(__MODULE__, {:token, sha(token)}) do
      [{_, id}] -> id
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  `[{id, permissions}]`: what each app of this boot asks for, in their order:
  its manifest's, with `unconfined` when it cannot run otherwise and without it
  when it need not ask (an app of the image).
  """
  def permissions do
    case :ets.lookup(__MODULE__, :permissions) do
      [{_, list}] -> list
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "A person allowed an app to run unconfined, or took it back (`LlmOs.Devices`)."
  def unconfined_changed(id, granted), do: GenServer.cast(__MODULE__, {:unconfined, id, granted})

  @doc "`text` without any app token in it: for what goes to a log or an answer."
  def redact(text), do: String.replace(text, ~r/#{@token_prefix}[A-Za-z0-9_-]*/, @token_prefix <> "...")

  defp sha(token), do: :crypto.hash(:sha256, token)

  defp new_token(id) do
    drop_token(id)
    token = @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    :ets.insert(__MODULE__, {{:token, sha(token)}, id})
    token
  end

  defp drop_token(id), do: :ets.match_delete(__MODULE__, {{:token, :_}, id})

  # Its token is no longer good, and what it was using is closed.
  defp ended(id) do
    drop_token(id)
    LlmOs.Devices.app_gone(id)
  end

  @doc "The settings an app gets (also the environment of an `exec` app), but for its token."
  def env(%{id: id}) do
    data = app_data(id)

    %{
      "LLMOS_APP_ID" => id,
      "LLMOS_APP_DATA" => data,
      "LLMOS_APP_SOCKET" => socket(id),
      "LLMOS_API_SOCKET" => LlmOs.Display.socket(),
      "LLMOS_API_URL" => "http://127.0.0.1:#{app_port()}",
      "OPENAI_BASE_URL" => "http://127.0.0.1:#{app_port()}/v1",
      "OPENAI_API_KEY" => "llm-os-local"
    }
  end

  @doc """
  `env` for `Port.open/2` such that the program gets these variables and no
  others: a port adds to beam.smp's own environment, where the kernel command
  line is, unless each of the rest is taken away.
  """
  def only(env) do
    given = MapSet.new(env, fn {k, _} -> List.to_string(k) end)

    env ++
      for {k, _} <- System.get_env(), k not in given, do: {String.to_charlist(k), false}
  end

  @doc "Port of the loopback listener for apps (`llmos.app_port`, default 8081)."
  def app_port, do: LlmOs.Cmdline.int("llmos.app_port", 8081)

  @doc "Where an `exec` app that is not confined listens for the requests under `/apps/<id>/`."
  def socket(id), do: Path.join(@sockets, id <> ".sock")

  # A confined app's: `api/api.sock` for the API and `run/app.sock` for its own.
  defp base(id), do: Path.join(@sockets, id)

  @doc "The app's writable directory (created on start)."
  def app_data(id) do
    case LlmOs.Setup.data_dir() do
      nil -> Path.join("/tmp/app-data", id)
      data -> Path.join([data, "app-data", id])
    end
  end

  @impl true
  def init(opts) do
    {apps, bad} = Keyword.get_lazy(opts, :discovered, fn -> discover() end)

    for {dir, msg} <- bad, do: LlmOs.System.say("app_skipped", [dir, msg])

    :ets.new(__MODULE__, [:named_table, :protected, :set, read_concurrency: true])
    :ets.insert(__MODULE__, {:permissions, for(m <- apps, do: {m.id, asks(m)})})

    state =
      Map.new(apps, fn m ->
        {m.id,
         %{
           manifest: m,
           state: :loaded,
           error: nil,
           port: nil,
           failures: 0,
           monitor: nil,
           # What was tried and found to hold: %{level, enforced}, while it runs.
           isolation: nil,
           # The launcher has not said yet whether it could shut the app in.
           waiting: false,
           # Why it could not.
           refused: nil,
           socket: nil,
           api: nil
         }}
      end)

    send(self(), :start_all)
    {:ok, %{apps: state, order: Enum.map(apps, & &1.id)}}
  end

  @impl true
  def handle_info(:start_all, s) do
    File.mkdir_p(@sockets)
    {:noreply, Enum.reduce(s.order, s, &start_app/2)}
  end

  # Unless its permission was taken back meanwhile.
  def handle_info({:restart, id}, s),
    do: {:noreply, if(s.apps[id].state == :restarting, do: start_app(id, s), else: s)}

  def handle_info({port, {:data, {_, line}}}, s) when is_port(port) do
    case find_port(s, port) do
      nil -> {:noreply, s}
      id ->
        if s.apps[id].waiting do
          {:noreply, shut_in(s, id, Confine.answer(line), line)}
        else
          IO.puts("LLMOS app #{id} | " <> redact(line))
          {:noreply, s}
        end
    end
  end

  def handle_info({port, {:exit_status, code}}, s) when is_port(port) do
    case find_port(s, port) do
      nil ->
        {:noreply, s}

      id ->
        ended(id)
        a = %{s.apps[id] | port: nil, isolation: nil}

        if a.waiting,
          do: {:noreply, not_shut_in(put_app(s, id, %{a | waiting: false}), id)},
          else: {:noreply, exited(put_app(s, id, a), id, code)}
    end
  end

  # An OTP app's own processes are gone; its requests may be running in ours.
  def handle_info({:DOWN, m, :process, _, _}, s) do
    for {id, %{monitor: ^m}} <- s.apps, do: ended(id)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def handle_call(:list, _from, s) do
    {:reply, Enum.map(s.order, &public(s.apps[&1])), s}
  end

  def handle_call({:get, id}, _from, s) do
    {:reply, s.apps[id] && Map.merge(s.apps[id].manifest, Map.take(s.apps[id], [:state, :socket])), s}
  end

  @impl true
  def handle_cast({:unconfined, id, true}, s) do
    # One that waited for it. An app that runs is left alone.
    if match?(%{state: :failed}, s.apps[id]),
      do: {:noreply, start_app(id, put_app(s, id, %{s.apps[id] | failures: 0}))},
      else: {:noreply, s}
  end

  def handle_cast({:unconfined, id, false}, s) do
    a = s.apps[id]

    if a && not trusted?(a.manifest) && a.state in [:running, :restarting] && not shut_in?(a),
      do: {:noreply, take_back(s, id)},
      else: {:noreply, s}
  end

  defp exited(s, id, code) do
    a = s.apps[id]
    failures = a.failures + 1

    if failures >= @exec_max_failures do
      LlmOs.System.say("app_failed", [id, exit: code, starts: failures])
      put_app(s, id, %{a | failures: failures, state: :failed, error: "exited #{code}"})
    else
      LlmOs.System.say("app_exited", [id, exit: code, again_ms: @exec_restart_ms])
      Process.send_after(self(), {:restart, id}, @exec_restart_ms)
      put_app(s, id, %{a | failures: failures, state: :restarting})
    end
  end

  # -------------------------------------------------- who runs unconfined

  # From the image, or from where a developer points this machine at; the data
  # disk is where apps come from later.
  defp trusted?(%{dir: dir}) do
    data = LlmOs.Setup.data_dir()
    is_nil(data) or not String.starts_with?(Path.expand(dir), Path.expand(Path.join(data, "apps")) <> "/")
  end

  # Nothing can shut in an app inside beam.smp, or the screen's process.
  defp never_shut_in?(m), do: m.kind != :exec or m.screen != nil or wants_unconfined?(m)
  defp wants_unconfined?(m), do: "unconfined" in Map.get(m, :permissions, [])

  defp asks(m) do
    asked = Map.get(m, :permissions, []) -- ["unconfined"]
    if never_shut_in?(m) and not trusted?(m), do: asked ++ ["unconfined"], else: asked
  end

  # An app that turned out to need it: now it asks.
  defp ask_too(id) do
    list = for {i, p} <- permissions(), do: {i, if(i == id, do: Enum.uniq(p ++ ["unconfined"]), else: p)}
    :ets.insert(__MODULE__, {:permissions, list})
  end

  defp may_run_unconfined?(m), do: trusted?(m) or LlmOs.Devices.allowed?(m.id, "unconfined")

  defp shut_in?(%{manifest: m, isolation: i, waiting: waiting}),
    do: m.screen == nil and (waiting or match?(%{level: "isolated"}, i))

  # The launcher's first line.
  defp shut_in(s, id, {:ok, enforced}, _line) do
    a = s.apps[id]
    # The part of an app that draws runs in the screen's process.
    level = if a.manifest.screen, do: "partial", else: "isolated"
    running(put_app(s, id, %{a | waiting: false, isolation: %{level: level, enforced: enforced}}), id)
  end

  defp shut_in(s, id, {:error, why}, _line), do: put_app(s, id, %{s.apps[id] | refused: redact(why)})

  defp shut_in(s, id, :other, line) do
    a = s.apps[id]
    put_app(s, id, %{a | refused: a.refused || redact(line)})
  end

  # It ended without running the app, for this kernel cannot hold it: as it is
  # only for whom it was allowed.
  defp not_shut_in(s, id) do
    a = s.apps[id]
    why = a.refused || "the launcher said nothing"
    LlmOs.System.say("app", [id, "cannot be confined", why: why])
    if not trusted?(a.manifest), do: ask_too(id)

    if may_run_unconfined?(a.manifest),
      do: start_app(id, s, :open),
      else: failed(s, id, "cannot be confined on this machine (#{why}); #{@needs_person}")
  end

  # Its stdin closes, or its processes in this VM are stopped; nothing makes
  # sure of either, for it was not shut in.
  defp take_back(s, id) do
    a = s.apps[id]
    if is_port(a.port), do: close(a.port)

    if a.manifest.kind == :otp do
      if a.monitor, do: Process.demonitor(a.monitor, [:flush])
      _ = Application.stop(a.manifest.otp.app)
    end

    if a.manifest.screen, do: LlmOs.Display.home_from(id)
    failed(put_app(s, id, %{a | port: nil, monitor: nil}), id, "#{@needs_person}; restart the machine to be sure that it is gone")
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  defp failed(s, id, msg) do
    ended(id)
    msg = redact(msg)
    LlmOs.System.say("app_failed", [id, msg])
    put_app(s, id, %{s.apps[id] | state: :failed, error: msg, isolation: nil, waiting: false})
  end

  defp running(s, id) do
    a = s.apps[id]
    m = a.manifest

    LlmOs.System.say("app", [
      id,
      kind: m.kind,
      version: m.version,
      screen: if(m.screen, do: "yes", else: "no"),
      isolation: a.isolation.level
    ])

    put_app(s, id, %{a | state: :running, error: nil, monitor: monitor(m)})
  end

  defp find_port(s, port), do: Enum.find_value(s.apps, fn {id, a} -> a.port == port && id end)
  defp put_app(s, id, a), do: %{s | apps: Map.put(s.apps, id, a)}

  defp public(%{manifest: m, state: st, error: err} = a) do
    app = %{
      id: m.id,
      name: m.name,
      version: m.version,
      kind: m.kind,
      state: st,
      error: err,
      screen: m.screen != nil,
      mount: if((m.kind == :otp and m.otp.plug) || m.kind == :exec, do: "/apps/#{m.id}/"),
      expose: m.expose,
      license: m.license,
      rss_kb: if(a.isolation && a.isolation.enforced != [], do: Confine.rss_kb(m.id), else: exec_rss_kb(a.port))
    }

    # Not there: not known, for it does not run.
    if st == :running, do: Map.put(app, :isolation, a.isolation), else: app
  end

  # Memory of a running exec app's process; OTP apps share beam.smp's.
  defp exec_rss_kb(port) when is_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> LlmOs.System.rss_kb(pid)
      _ -> nil
    end
  end

  defp exec_rss_kb(_), do: nil

  # --------------------------------------------------------------- starting

  # `how`: `:confined`, or `:open` for what cannot be or need not be.
  defp start_app(id, s), do: start_app(id, s, how(s.apps[id].manifest))

  defp start_app(id, s, :ask), do: failed(s, id, @needs_person)

  defp start_app(id, s, how) do
    a = s.apps[id]
    m = a.manifest
    File.mkdir_p(app_data(id))
    token = new_token(id)

    result =
      try do
        case m.kind do
          :otp -> start_otp(m, token)
          :exec when how == :confined -> start_confined(s, a, token)
          :exec -> start_exec(m, token)
          :screen -> {:ok, nil}
        end
      rescue
        e -> {:error, Exception.message(e)}
      end

    case result do
      # The app runs when the launcher has said so.
      {:ok, port, api} ->
        socket = Path.join(base(id), "run/app.sock")
        put_app(s, id, %{a | port: port, api: api, socket: socket, waiting: true, refused: nil})

      {:ok, port} ->
        open = %{level: "none", enforced: []}
        running(put_app(s, id, %{a | port: port, socket: socket(id), isolation: open}), id)

      {:error, :no_launcher} ->
        not_shut_in(put_app(s, id, %{a | refused: "this image has no launcher for it"}), id)

      {:error, msg} ->
        failed(s, id, msg)
    end
  end

  defp how(m) do
    cond do
      never_shut_in?(m) and not may_run_unconfined?(m) -> :ask
      m.kind == :exec and not wants_unconfined?(m) -> :confined
      true -> :open
    end
  end

  defp monitor(%{kind: :otp, otp: %{app: app}}) do
    case :application_controller.get_master(app) do
      pid when is_pid(pid) -> Process.monitor(pid)
      _ -> nil
    end
  end

  defp monitor(_), do: nil

  # Adds the package's libraries to the code path, loads them and starts the app.
  defp start_otp(m, token) do
    app = m.otp.app

    with {:ok, libs} <- load_libs(m.dir),
         :ok <-
           if(Application.spec(app, :vsn),
             do: :ok,
             else: {:error, "the package has no #{app}.app"}
           ) do
      Logger.debug("app #{m.id}: libraries #{inspect(libs)}")
      settings = Map.merge(env(m), %{"LLMOS_APP_DIR" => m.dir, "LLMOS_APP_TOKEN" => token})
      Application.put_env(app, :llmos, settings)

      case Application.ensure_all_started(app, :temporary) do
        {:ok, _} ->
          if m.otp.plug && not function_exported?(m.otp.plug, :call, 2),
            do: {:error, "otp.plug #{inspect(m.otp.plug)} is not a Plug"},
            else: {:ok, nil}

        {:error, {dep, reason}} ->
          {:error, "#{dep} did not start: #{inspect(reason, limit: 5)}"}
      end
    end
  end

  # lib/<name>-<vsn>/ebin, or lib/<name>/ebin. Libraries the machine already
  # has (anything the code server can find, or already loaded) are not added:
  # one copy of a library per VM, and it is llm-os's.
  defp load_libs(dir) do
    ebins = Path.wildcard(Path.join(dir, "lib/*/ebin"))

    Enum.reduce_while(ebins, {:ok, []}, fn ebin, {:ok, acc} ->
      case Path.wildcard(Path.join(ebin, "*.app")) do
        [app_file] ->
          name = app_file |> Path.basename(".app") |> String.to_atom()

          if provided?(name) do
            {:cont, {:ok, acc}}
          else
            case add_lib(name, ebin, app_file) do
              :ok -> {:cont, {:ok, [name | acc]}}
              {:error, msg} -> {:halt, {:error, msg}}
            end
          end

        _ ->
          {:halt, {:error, "#{Path.relative_to(ebin, dir)} must hold exactly one .app file"}}
      end
    end)
  end

  defp provided?(name) do
    Application.spec(name, :vsn) != nil or match?(dir when is_list(dir), :code.lib_dir(name))
  end

  defp add_lib(name, ebin, app_file) do
    with {:ok, [{:application, ^name, props}]} <- :file.consult(String.to_charlist(app_file)),
         mods = Keyword.get(props, :modules, []),
         :ok <- no_clash(name, mods) do
      true = :code.add_pathz(String.to_charlist(ebin))
      :ok = Application.load(name)

      case :code.ensure_modules_loaded(mods) do
        :ok ->
          :ok

        {:error, errs} ->
          {:error, "#{name}: modules did not load: #{inspect(Enum.take(errs, 3))}"}
      end
    else
      {:ok, _} -> {:error, "#{Path.basename(app_file)} is not an application resource file"}
      {:error, msg} when is_binary(msg) -> {:error, msg}
      {:error, reason} -> {:error, "#{Path.basename(app_file)}: #{inspect(reason)}"}
    end
  end

  defp no_clash(name, mods) do
    case Enum.find(mods, &(:code.is_loaded(&1) != false or :code.which(&1) != :non_existing)) do
      nil -> :ok
      mod -> {:error, "#{name}: module #{inspect(mod)} already exists in llm-os"}
    end
  end

  # The API on a socket of the app's own, which nobody else may open, and the
  # launcher. `{:ok, port, api}`.
  defp start_confined(s, %{manifest: m} = a, token) do
    uid = Confine.uid(m.id)

    cond do
      not File.regular?(m.exec.path) ->
        {:error, "#{Path.relative_to(m.exec.path, m.dir)} is missing"}

      Confine.launcher() == nil ->
        {:error, :no_launcher}

      other = Enum.find(s.order, &(&1 != m.id and s.apps[&1].api != nil and Confine.uid(&1) == uid)) ->
        {:error, "has the same user as the app #{other}: give it another id"}

      true ->
        api = a.api || start_api(m.id, uid)
        env = m |> env() |> Confine.env() |> Map.put("LLMOS_APP_TOKEN", token)

        port =
          Port.open({:spawn_executable, Confine.launcher()}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:line, 4096},
            args: Confine.args(m, base(m.id), app_data(m.id)),
            env: env |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end) |> only()
          ])

        {:ok, port, api}
    end
  end

  defp start_api(id, uid) do
    dir = Path.join(base(id), "api")
    sock = Path.join(dir, "api.sock")
    File.rm(sock)
    File.mkdir_p!(dir)

    {:ok, pid} =
      Bandit.start_link(
        plug: LlmOs.Display.Local,
        scheme: :http,
        ip: {:local, sock},
        port: 0,
        startup_log: false
      )

    # Until here only root could connect.
    File.chmod!(sock, 0o600)
    with {:error, reason} <- Confine.give(sock, uid), do: raise("#{sock}: #{reason}")
    pid
  end

  defp start_exec(m, token) do
    e = m.exec
    sock = socket(m.id)
    File.rm(sock)

    cond do
      not File.regular?(e.path) ->
        {:error, "#{Path.relative_to(e.path, m.dir)} is missing"}

      true ->
        {exe, args} =
          if e.loader,
            do:
              {e.loader,
               ["--library-path", Path.join(Path.dirname(e.loader), "."), e.path | e.args]},
            else: {e.path, e.args}

        env =
          m
          |> env()
          |> Map.put("LLMOS_APP_DIR", m.dir)
          |> Map.put("LLMOS_APP_TOKEN", token)
          |> Map.put("HOME", app_data(m.id))
          |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

        port =
          Port.open({:spawn_executable, exe}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            {:line, 4096},
            args: args,
            cd: app_data(m.id),
            env: only(env)
          ])

        {:ok, port}
    end
  end
end
