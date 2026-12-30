defmodule LlmOs.Devices do
  @moduledoc """
  The devices of the machine, which app may use which kind, and who is using
  one now (docs/device-connections.ko.md). Only sound for now.

  One process decides everything, so that nothing comes between the check of
  a permission and the opening of the device, and a revoke or a stop is one
  step (section 6):

    * a use is one HTTP request (`LlmOs.Devices.Http`). It ends when the
      connection does, on a stop, a revoke, an unplugged device, or when the
      driver fails, and never starts again by itself;
    * ending a use closes the device first, then makes sure that the
      connection's process writes nothing more, and only then is a stop or a
      revoke answered. What was not played is dropped;
    * a grant is in the audit log before it works. A revoke stops first; if
      it cannot be recorded it still holds until the next boot, and the
      caller is told (`:persistence_degraded`).

  Writing the audit log and the grants file waits for the disk, so it is done
  in a process of its own, one change at a time in the order they came: a stop
  is never behind a slow disk.

  This server never handles sound. The driver's process sends it to the
  process of the connection and back (`LlmOs.Devices.Driver`); it is in no
  log, no event and no tool call.

  What an app may do is decided by the token it was started with
  (`LlmOs.AppToken`), never by a name in the request. Apps are not
  isolated from each other or from this VM yet (docs/apps/README.md section
  4), so this stops mistakes, not an app that means harm.

  Limits: #{32} devices, one use for each, #{16} listeners to the events.
  """
  use GenServer
  require Logger

  alias LlmOs.Devices.{Alsa, Driver, Grants, Indicator}

  @kinds ["audio.input", "audio.output"]
  # Not a device: `LlmOs.Apps` asks for it here, so that there is one place
  # that keeps what a person allowed (docs/security-layers.ko.md 5).
  @permissions @kinds ++ ["unconfined"]
  @max_devices 32
  @max_listeners 16
  # An event listener that has this many events waiting does not read them.
  @max_waiting 256
  # How long the process of a connection has to say that it writes no more
  # (twice: the second time its reading is cut), before it is killed.
  @ack_ms 25
  @open_ms 3_000
  @watch_again_ms 1_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The kinds of device, which are also the names of the permissions."
  def kinds, do: @kinds

  @doc "The permissions kept here: the kinds of device, and to run unconfined (`LlmOs.Apps`)."
  def permissions, do: @permissions

  @doc "The devices connected now (`llmos-device` v1 `device`)."
  def list, do: call(:list, [])

  @doc "One `grant` for each device permission an app on this machine asks for."
  def grants, do: call(:grants, [])

  @doc """
  Lets an app use a kind of device, or takes it back. `by` is
  `{"console" | "admin" | "none", admin_info | nil}` and goes into the audit
  entry. `{:ok, grant}`, `{:error, :not_found}` (no such app, or it does not
  ask for this), `{:error, :persistence_degraded}`, or `{:error, :console_only}`:
  `unconfined` is given by a person at the machine and nobody else.
  """
  def set_grant(app, permission, granted, by)
      when is_binary(app) and permission in @permissions and is_boolean(granted) do
    if granted and elem(by, 0) == "none", do: raise(ArgumentError, "a grant needs somebody's authority")

    if granted and permission == "unconfined" and elem(by, 0) != "console",
      do: {:error, :console_only},
      else: call({:set_grant, {app, permission}, granted, by}, {:error, :persistence_degraded}, 60_000)
  end

  @doc "May the app do this now? False also when it cannot be found out."
  def allowed?(app, permission), do: call({:allowed, {app, permission}}, false)

  @doc """
  Stops the use of a device, if there is one. With an app as `by`, only its
  own. `{:ok, device}`, `{:error, :not_found}` or `{:error, :not_yours}`.
  """
  def stop(id, by \\ nil), do: call({:stop, id, by}, {:error, :not_found})

  @doc "Ends everything an app is using: it stopped running."
  def app_gone(app), do: GenServer.cast(__MODULE__, {:app_gone, app})

  @doc """
  The calling process starts using a device. `{:ok, use}` when it is open:

      %{ref, driver, gate, server}

  From then on the caller gets the messages of `LlmOs.Devices.Driver`, and
  `{:use_ended, ref, reason, played_ms}` once, which it must answer with
  `ended/1` as soon as it is sure to write nothing more. It ends the use
  itself with `done/1` and then waits for the same message.

  `{:error, reason}`: `:not_found`, `:not_granted`, `:busy`,
  `:indicator_unavailable`, `:failed`.
  """
  def begin(app, id, kind, rate, socket \\ nil) when kind in @kinds do
    with {:ok, use} <- call({:begin, app, id, kind, rate, socket}, {:error, :failed}, :infinity) do
      say_if_it_crashes(use, self())
      {:ok, use}
    end
  end

  # The drivers end with the server, but the connections wait for its word.
  defp say_if_it_crashes(%{server: server, ref: ref}, pid) do
    spawn(fn ->
      s = Process.monitor(server)
      c = Process.monitor(pid)

      receive do
        {:DOWN, ^s, _, _, _} -> send(pid, {:use_ended, ref, "failed", 0})
        {:DOWN, ^c, _, _, _} -> :ok
      end
    end)
  end

  @doc "The caller of `begin/5` has finished."
  def done(%{server: pid, ref: ref}), do: send(pid, {:done, ref})

  @doc "The caller of `begin/5` writes nothing more."
  def ended(%{server: pid, ref: ref}), do: send(pid, {:ended, ref})

  @doc "Is the use still going on? To be asked right before sound is written."
  def on?(%{gate: gate}), do: :atomics.get(gate, 1) == 0

  @doc "The caller gets `{:device_event, event}` from now on. `:ok` or `{:error, :too_many}`."
  def subscribe, do: call(:subscribe, {:error, :too_many})

  # Not there, or crashed while it was asked: as a machine with no device.
  defp call(msg, default, timeout \\ 10_000) do
    GenServer.call(__MODULE__, msg, timeout)
  catch
    :exit, _ -> default
  end

  # ---------------------------------------------------------------- server

  # `driver`: a `LlmOs.Devices.Driver`, or nil (no devices; an image without
  # the sound process). `indicator`:
  # `fn device, app -> :ok | {:error, :indicator_unavailable} end`.
  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    send(self(), :watch)

    {:ok,
     %{
       driver: Keyword.get(opts, :driver, Application.get_env(:llmos, :device_driver, Alsa.here())),
       indicator: Keyword.get(opts, :indicator, &Indicator.show/2),
       watcher: nil,
       # [%{"id", "kind", "name", "provider", "in_use_by"}], in the order they
       # came, and the driver's name of each.
       devices: [],
       keys: %{},
       made: 0,
       # device id => use
       uses: %{},
       grants: Grants.load(),
       # Changes of the permissions that wait for the disk; the first is being
       # written by `writer`.
       changes: [],
       writer: nil,
       listeners: %{}
     }}
  end

  @impl true
  def handle_call(:list, _from, s), do: {:reply, s.devices, s}

  def handle_call({:allowed, key}, _from, s), do: {:reply, may?(s, key), s}
  def handle_call(:grants, _from, s), do: {:reply, for(k <- asked(), do: grant(s, k)), s}

  # The use ends now; what is waiting for the disk is only the record.
  def handle_call({:set_grant, key, granted, by}, from, s) do
    if key in asked() do
      s = if granted, do: s, else: end_uses(s, &({&1.app, &1.kind} == key), "revoked")
      {:noreply, write_next(%{s | changes: s.changes ++ [{key, granted, by, from}]})}
    else
      {:reply, {:error, :not_found}, s}
    end
  end

  def handle_call({:stop, id, by}, _from, s) do
    case device(s, id) do
      nil ->
        {:reply, {:error, :not_found}, s}

      %{"in_use_by" => app} when by != nil and app not in [nil, by] ->
        {:reply, {:error, :not_yours}, s}

      _ ->
        s = end_uses(s, &(&1.id == id), "stopped")
        {:reply, {:ok, device(s, id)}, s}
    end
  end

  def handle_call({:begin, app, id, kind, rate, socket}, {pid, _} = from, s) do
    d = device(s, id)

    with true <- (d != nil and d["kind"] == kind) || :not_found,
         true <- may?(s, {app, kind}) || :not_granted,
         true <- not is_map_key(s.uses, id) || :busy,
         # Shown first, then opened (section 4).
         :ok <- s.indicator.(d, app) do
      ref = make_ref()
      gate = :atomics.new(2, [])
      s = put_device(s, %{d | "in_use_by" => app})

      {:ok, driver} =
        s.driver.open(s.keys[id], %{kind: kind, rate: rate, ref: ref, sink: pid, gate: gate, server: self()})

      u = %{
        id: id,
        app: app,
        kind: kind,
        ref: ref,
        pid: pid,
        monitor: Process.monitor(pid),
        driver: driver,
        gate: gate,
        socket: socket,
        # Waits for the device to open; nil once it was told.
        from: from,
        timer: Process.send_after(self(), {:open_timeout, ref}, @open_ms)
      }

      s = %{s | uses: Map.put(s.uses, id, u)}
      tell(s, %{"type" => "use_started", "device" => device(s, id), "app" => app})
      {:noreply, s}
    else
      {:error, reason} -> {:reply, {:error, reason}, s}
      reason -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call(:subscribe, {pid, _}, s) do
    cond do
      is_map_key(s.listeners, pid) -> {:reply, :ok, s}
      map_size(s.listeners) >= @max_listeners -> {:reply, {:error, :too_many}, s}
      true -> {:reply, :ok, %{s | listeners: Map.put(s.listeners, pid, Process.monitor(pid))}}
    end
  end

  @impl true
  def handle_cast({:app_gone, app}, s), do: {:noreply, end_uses(s, &(&1.app == app), "closed")}

  @impl true
  def handle_info(:watch, %{driver: nil} = s), do: {:noreply, s}

  def handle_info(:watch, s) do
    case s.driver.watch(self()) do
      {:ok, pid} ->
        {:noreply, %{s | watcher: pid}}

      {:error, reason} ->
        Logger.warning("devices: the driver does not start: #{inspect(reason)}")
        Process.send_after(self(), :watch, @watch_again_ms * 10)
        {:noreply, s}
    end
  end

  # Everything the driver sees now, each with the driver's own name (`key`),
  # which it does not use again for a device that was plugged in later.
  def handle_info({:devices, pid, found}, %{watcher: pid} = s) do
    seen = Enum.map(found, & &1.key)
    gone = for d <- s.devices, s.keys[d["id"]] not in seen, do: d["id"]
    s = Enum.reduce(gone, s, &remove/2)
    known = Map.values(s.keys)
    room = @max_devices - length(s.devices)
    new = found |> Enum.reject(&(&1.key in known)) |> Enum.take(room)
    {:noreply, Enum.reduce(new, s, &add/2)}
  end

  def handle_info({:driver, pid, msg}, s) do
    case {Enum.find(Map.values(s.uses), &(&1.driver == pid)), msg} do
      {nil, _} ->
        {:noreply, s}

      {%{from: from} = u, :opened} when from != nil ->
        Process.cancel_timer(u.timer)
        GenServer.reply(from, {:ok, Map.merge(Map.take(u, [:ref, :driver, :gate]), %{server: self()})})
        {:noreply, %{s | uses: Map.put(s.uses, u.id, %{u | from: nil})}}

      {u, {:failed, :removed}} ->
        {:noreply, remove(u.id, s)}

      {u, {:failed, _}} ->
        {:noreply, end_uses(s, &(&1.ref == u.ref), "failed")}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:open_timeout, ref}, s),
    do: {:noreply, end_uses(s, &(&1.ref == ref and &1.from != nil), "failed")}

  def handle_info({:done, ref}, s), do: {:noreply, end_uses(s, &(&1.ref == ref), "closed")}

  def handle_info({:DOWN, m, :process, pid, why}, s) do
    cond do
      s.writer == {pid, m} ->
        {:noreply, written(%{s | writer: nil}, why)}

      s.listeners[pid] == m ->
        {:noreply, %{s | listeners: Map.delete(s.listeners, pid)}}

      true ->
        # Its process is gone, so there is nobody to wait for.
        uses = Map.new(s.uses, fn {id, u} -> {id, if(u.monitor == m, do: %{u | pid: nil}, else: u)} end)
        {:noreply, end_uses(%{s | uses: uses}, &(&1.monitor == m), "closed")}
    end
  end

  def handle_info({:EXIT, pid, _}, %{watcher: pid} = s) do
    Process.send_after(self(), :watch, @watch_again_ms)
    {:noreply, %{s | watcher: nil}}
  end

  def handle_info({:EXIT, pid, _}, s), do: {:noreply, end_uses(s, &(&1.driver == pid), "failed")}
  # A late `ended/1`.
  def handle_info(_, s), do: {:noreply, s}

  # ------------------------------------------------------------ the devices

  defp device(s, id), do: Enum.find(s.devices, &(&1["id"] == id))

  defp put_device(s, d),
    do: %{s | devices: Enum.map(s.devices, &if(&1["id"] == d["id"], do: d, else: &1))}

  defp add(%{key: key, kind: kind} = found, s) when kind in @kinds do
    n = s.made + 1

    d = %{
      "id" => if(kind == "audio.input", do: "mic-#{n}", else: "speaker-#{n}"),
      "kind" => kind,
      "name" => name(found.name),
      "provider" => found.provider,
      "in_use_by" => nil
    }

    s = %{s | made: n, devices: s.devices ++ [d], keys: Map.put(s.keys, d["id"], key)}
    tell(s, %{"type" => "device_added", "device" => d})
    s
  end

  # Cut off first, then out of the list, then told.
  defp remove(id, s) do
    s = end_uses(s, &(&1.id == id), "removed")
    d = device(s, id)
    s = %{s | devices: List.delete(s.devices, d), keys: Map.delete(s.keys, id)}
    tell(s, %{"type" => "device_removed", "device" => d})
    s
  end

  # A USB device says its own name: printable, one line, not too long.
  defp name(n) do
    n = n |> String.replace_invalid("") |> String.replace(~r/[^[:print:]]+/u, " ") |> String.trim()
    if n == "", do: "sound device", else: String.slice(n, 0, 128)
  end

  # ------------------------------------------------------------- the end

  defp end_uses(s, which, reason) do
    s.uses |> Map.values() |> Enum.filter(which) |> Enum.reduce(s, &end_use(&1, &2, reason))
  end

  # In this order: no more sound may be written, the device is closed, the
  # connection's process has stopped writing.
  defp end_use(u, s, reason) do
    :atomics.put(u.gate, 1, 1)
    Process.cancel_timer(u.timer)
    played = Driver.close(u.driver)
    if u.from, do: GenServer.reply(u.from, {:error, not_opened(reason)}), else: quiet(u, reason, played)
    Process.demonitor(u.monitor, [:flush])

    s = put_device(%{s | uses: Map.delete(s.uses, u.id)}, %{device(s, u.id) | "in_use_by" => nil})

    tell(s, %{"type" => "use_stopped", "device" => device(s, u.id), "app" => u.app, "reason" => reason})
    s
  end

  defp not_opened("revoked"), do: :not_granted
  defp not_opened("removed"), do: :not_found
  defp not_opened(_), do: :failed

  # The process may sit in a read of a body that does not come (a speaker) or
  # in a write nobody takes (a microphone): then its reading is cut, and
  # after that the process goes, and its connection with it.
  defp quiet(%{pid: nil}, _reason, _played), do: :ok

  defp quiet(u, reason, played) do
    send(u.pid, {:use_ended, u.ref, reason, played})

    with false <- ended?(u), false <- cut_reading(u) && ended?(u) do
      Process.exit(u.pid, :kill)

      receive do
        {:DOWN, m, :process, _, _} when m == u.monitor -> :ok
      end
    end

    :ok
  end

  defp ended?(%{ref: ref, monitor: m}) do
    receive do
      {:ended, ^ref} -> true
      {:DOWN, ^m, :process, _, _} -> true
    after
      @ack_ms -> false
    end
  end

  defp cut_reading(%{kind: "audio.output", socket: sock}) when is_port(sock) do
    _ = :gen_tcp.shutdown(sock, :read)
    true
  end

  defp cut_reading(_), do: false

  # ------------------------------------------------------ the permissions

  # What the apps of this boot ask for (`LlmOs.Apps.permissions/0`), in a fixed order.
  # A grant of an app that is gone, or no longer asks, has no effect.
  defp asked do
    for {app, permissions} <- LlmOs.Apps.permissions(), k <- @permissions, k in permissions, do: {app, k}
  end

  # A revoke counts from the moment it came, before it is recorded.
  defp may?(s, key),
    do: Grants.granted?(s.grants, key) and key in asked() and not Enum.any?(s.changes, &match?({^key, false, _, _}, &1))

  defp grant(s, {app, permission}),
    do: %{"app" => app, "permission" => permission, "granted" => Grants.granted?(s.grants, {app, permission})}

  defp write_next(%{writer: nil, changes: [{key, granted, by, _} | _]} = s) do
    if Grants.settled?(s.grants, key, granted) do
      answer(s, {:ok, s.grants})
    else
      g = s.grants
      %{s | writer: spawn_monitor(fn -> exit({:written, Grants.record(g, key, granted, by)}) end)}
    end
  end

  defp write_next(s), do: s

  defp written(s, {:written, result}), do: answer(s, result)

  # The writer died: whether the entry is on the disk is not known.
  defp written(%{changes: [{key, _, _, _} | _]} = s, _),
    do: answer(s, {:error, :persistence_degraded, Grants.unrecorded(s.grants, key)})

  defp answer(%{changes: [{key, granted, _, from} | rest]} = s, result) do
    {reply, grants} =
      case result do
        {:ok, g} -> {{:ok, Map.put(grant(s, key), "granted", granted)}, g}
        {:error, why, g} -> {{:error, why}, g}
      end

    before = Grants.granted?(s.grants, key)
    s = %{s | changes: rest, grants: Grants.keep(grants)}

    if Grants.granted?(grants, key) != before do
      tell(s, %{"type" => "grant_changed", "grant" => grant(s, key)})
      with {app, "unconfined"} <- key, do: LlmOs.Apps.unconfined_changed(app, Grants.granted?(grants, key))
    end

    GenServer.reply(from, reply)
    write_next(s)
  end

  # ------------------------------------------------------------ the events

  defp tell(s, event) do
    event = Map.put(event, "at", System.os_time(:second))

    for {pid, _} <- s.listeners do
      case Process.info(pid, :message_queue_len) do
        {_, n} when n > @max_waiting -> Process.exit(pid, :kill)
        _ -> send(pid, {:device_event, event})
      end
    end

    :ok
  end
end
