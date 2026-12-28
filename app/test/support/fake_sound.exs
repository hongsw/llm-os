defmodule LlmOs.FakeSound do
  @moduledoc """
  A driver that makes its sound up (`LlmOs.Devices.Driver`), for the tests of
  `LlmOs.Devices`. No sound card, no recording: a microphone counts up in
  every sample, a speaker "hears" 1 ms of sound in 1 ms.

  What is plugged in is set with `plug/1`; `log/0` says what happened to the
  devices, in order: `{:open, key}`, `{:close, key}`.
  """
  @behaviour LlmOs.Devices.Driver
  use GenServer
  alias LlmOs.Devices.Driver

  @tick 10

  # ----------------------------------------------------------- the test's side

  def setup(devices \\ []) do
    if :ets.whereis(__MODULE__) != :undefined, do: :ets.delete(__MODULE__)
    :ets.new(__MODULE__, [:named_table, :public, :ordered_set])
    # A device may close after the test's own process has gone.
    :ets.give_away(__MODULE__, spawn(fn -> Process.sleep(:infinity) end), nil)
    set(devices: devices, server: nil, open: :ok, close: :ok)
  end

  def mic(key, name \\ "Fake Microphone"), do: %{key: key, kind: "audio.input", name: name, provider: "builtin"}
  def speaker(key, name \\ "Fake Speaker"), do: %{key: key, kind: "audio.output", name: name, provider: "virtual"}

  @doc "`open`: :ok, :hangs or {:failed, reason}; `close`: :ok or :hangs."
  def set(opts), do: Enum.each(opts, &:ets.insert(__MODULE__, &1))
  defp get(k), do: :ets.lookup_element(__MODULE__, k, 2)

  @doc "Now exactly these are plugged in."
  def plug(devices) do
    set(devices: devices)
    send(get(:watcher), :changed)
    # The server has it once it answers.
    :sys.get_state(get(:watcher))
    LlmOs.Devices.list()
  end

  @doc "What happened: `{:open, key}`, `{:play, key, data}`, `{:close, key}`."
  def log, do: for({{:log, _}, e} <- :ets.tab2list(__MODULE__), do: e)

  @doc "Is the device open? A driver that was killed has closed it too."
  def open?(key) do
    Process.alive?(:ets.lookup_element(__MODULE__, {:pid, key}, 2)) and
      log() |> Enum.reverse() |> Enum.find(&(elem(&1, 1) == key)) |> elem(0) == :open
  end


  defp note(e), do: :ets.insert(__MODULE__, {{:log, :erlang.unique_integer([:monotonic])}, e})

  @doc "The driver of a device fails."
  def break(key, reason), do: send(:ets.lookup_element(__MODULE__, {:pid, key}, 2), {:break, reason})

  # ------------------------------------------------------------- the driver

  @impl Driver
  def watch(server), do: GenServer.start_link(__MODULE__, {:watch, server})
  @impl Driver
  def open(key, opts), do: GenServer.start_link(__MODULE__, {:open, key, opts})

  @impl GenServer
  def init({:watch, server}) do
    set(watcher: self())
    send(self(), :changed)
    {:ok, server}
  end

  def init({:open, key, opts}) do
    :ets.insert(__MODULE__, {{:pid, key}, self()})
    send(self(), :open)
    {:ok, %{key: key, opts: opts, n: 0, queued: 0, played: 0, finish: false, open: false}}
  end

  @impl GenServer
  def handle_info(:changed, server) do
    send(server, {:devices, self(), get(:devices)})
    {:noreply, server}
  end

  def handle_info(:open, s) do
    case get(:open) do
      :hangs ->
        {:noreply, s}

      {:failed, _} = f ->
        send(s.opts.server, {:driver, self(), f})
        {:noreply, s}

      :ok ->
        note({:open, s.key})
        send(s.opts.server, {:driver, self(), :opened})
        send(self(), :tick)
        {:noreply, %{s | open: true}}
    end
  end

  def handle_info(:tick, %{opts: %{kind: "audio.input"} = o} = s) do
    Process.send_after(self(), :tick, @tick)
    samples = div(o.rate * @tick, 1000)
    Driver.sound(o, for(i <- 1..samples, into: <<>>, do: <<rem(s.n + i, 32_000) + 1::16>>))
    {:noreply, %{s | n: s.n + samples}}
  end

  def handle_info(:tick, %{opts: o} = s) do
    Process.send_after(self(), :tick, @tick)
    n = min(s.queued, div(o.rate * @tick, 1000) * 2)
    if n > 0, do: send(o.sink, {:room, o.ref, n})
    s = %{s | queued: s.queued - n, played: s.played + n}
    if s.finish and s.queued == 0, do: send(o.sink, {:drained, o.ref, ms(s)})
    {:noreply, %{s | finish: s.finish and s.queued > 0}}
  end

  def handle_info({:play, data}, s) do
    note({:play, s.key, data})
    {:noreply, %{s | queued: s.queued + byte_size(data)}}
  end

  def handle_info(:finish, s), do: {:noreply, %{s | finish: true}}

  def handle_info({:break, :crash}, s), do: {:stop, :shutdown, s}

  def handle_info({:break, reason}, s) do
    send(s.opts.server, {:driver, self(), {:failed, reason}})
    {:noreply, s}
  end

  @impl GenServer
  def handle_call(:close, _from, s) do
    if get(:close) == :hangs, do: Process.sleep(:infinity)
    {:stop, :normal, ms(s), s}
  end

  @impl GenServer
  def terminate(_, %{key: key, open: true}), do: note({:close, key})
  def terminate(_, _), do: :ok

  defp ms(s), do: div(s.played * 1000, s.opts.rate * 2)
end
