defmodule LlmOs.Devices.Alsa do
  @moduledoc """
  The sound devices of the Linux kernel (`LlmOs.Devices.Driver`), through
  `native/llmos_sound`: the only program that opens `/dev/snd`, one OS
  process for each use and one that says what is plugged in. It gives up root
  and every file but the device before it handles any sound, and it ends when
  its pipe closes, so a use never outlives the process here.

  The messages are described at the top of `llmos_sound.c`. The program is in
  an image only when that was built with `SOUND=1`, for tests, until apps are
  isolated (docs/security-layers.ko.md section 6).
  """
  @behaviour LlmOs.Devices.Driver
  use GenServer
  alias LlmOs.Devices.Driver

  @program "/opt/sound/llmos_sound"
  # Longer than it takes, shorter than `Driver.close/1` waits.
  @close_ms 80
  # A message has its length in two bytes.
  @most 32_768

  @doc "This driver when the image has the program, else nil."
  def here, do: if(File.exists?(@program), do: __MODULE__)

  @impl Driver
  def watch(server), do: GenServer.start_link(__MODULE__, {:watch, server})

  @impl Driver
  def open(key, opts), do: GenServer.start_link(__MODULE__, {:open, key, opts})

  @impl GenServer
  def init({:watch, server}), do: {:ok, %{port: port(["watch"]), server: server, opts: nil}}

  def init({:open, {inode, card, dev, _}, opts}) do
    what = if opts.kind == "audio.input", do: "record", else: "play"
    port = port([what | Enum.map([card, dev, inode, opts.rate], &Integer.to_string/1)])
    {:ok, %{port: port, server: opts.server, opts: opts, failed: nil}}
  end

  defp port(args) do
    program = Application.get_env(:llmos, :sound_program, @program)
    # Nothing of beam.smp's environment, where the kernel command line is.
    env = LlmOs.Apps.only([])

    Port.open({:spawn_executable, program}, [
      :binary,
      :exit_status,
      packet: 2,
      args: args,
      env: env
    ])
  end

  @impl GenServer
  def handle_info({port, {:data, <<type, data::binary>>}}, %{port: port} = s),
    do: message(type, data, s)

  # It says why before it ends; a crash is all that comes here.
  def handle_info({port, {:exit_status, n}}, %{port: port, opts: nil} = s),
    do: {:stop, {:shutdown, {:exit_status, n}}, s}

  def handle_info({port, {:exit_status, n}}, %{port: port} = s) do
    send(s.server, {:driver, self(), {:failed, {:exit_status, n}}})
    {:noreply, s}
  end

  def handle_info({:play, <<part::binary-size(@most), rest::binary>>}, s) when rest != "" do
    tell(s, [?P, part])
    handle_info({:play, rest}, s)
  end

  def handle_info({:play, data}, s) do
    tell(s, [?P, data])
    {:noreply, s}
  end

  def handle_info(:finish, s) do
    tell(s, "F")
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  # It has closed the device, or is about to: the kernel can take a while to
  # let go of one that was pulled out, and nothing is heard from that.
  @impl GenServer
  def handle_call(:close, _from, %{failed: ms} = s) when ms != nil, do: {:stop, :normal, ms, s}

  def handle_call(:close, _from, %{port: port} = s) do
    tell(s, "C")
    {:stop, :normal, closed(port, System.monotonic_time(:millisecond) + @close_ms), s}
  end

  # What was recorded before it heard of the end is thrown away here.
  defp closed(port, until) do
    receive do
      {^port, {:data, <<?X, ms::32>>}} -> ms
      {^port, {:data, <<?E, ms::32, _::binary>>}} -> ms
      {^port, {:data, _}} -> closed(port, until)
      {^port, {:exit_status, _}} -> 0
    after
      max(until - System.monotonic_time(:millisecond), 0) ->
        kill(port)
        0
    end
  end

  # It does not answer, so it may not notice either that its pipe closes.
  # The image has no kill(1).
  defp kill(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid), do: port(["kill", Integer.to_string(pid)])
  end

  # The program may be gone already; then its exit status is on the way.
  defp tell(%{port: port}, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  defp message(?D, list, s) do
    send(s.server, {:devices, self(), devices(list)})
    {:noreply, s}
  end

  defp message(?O, "", s), do: to_server(:opened, s)

  defp message(?E, <<ms::32, "removed">>, s),
    do: to_server({:failed, :removed}, %{s | failed: ms})

  defp message(?E, <<ms::32, why::binary>>, s), do: to_server({:failed, why}, %{s | failed: ms})

  defp message(?S, sound, s) do
    Driver.sound(s.opts, sound)
    {:noreply, s}
  end

  defp message(?R, <<bytes::32>>, s), do: to_sink({:room, s.opts.ref, bytes}, s)
  defp message(?Q, <<ms::32>>, s), do: to_sink({:drained, s.opts.ref, ms}, s)
  defp message(_, _, s), do: {:noreply, s}

  defp to_server(msg, s) do
    send(s.server, {:driver, self(), msg})
    {:noreply, s}
  end

  defp to_sink(msg, s) do
    send(s.opts.sink, msg)
    {:noreply, s}
  end

  @doc ~S"""
  The list of devices as the program writes it.

      iex> LlmOs.Devices.Alsa.devices("402 1 0 c usb Desk Mic\n")
      [%{key: {402, 1, 0, :c}, kind: "audio.input", name: "Desk Mic", provider: "builtin"}]
      iex> LlmOs.Devices.Alsa.devices("")
      []
  """
  def devices(list) do
    for line <- :binary.split(list, "\n", [:global, :trim_all]) do
      [inode, card, dev, way, where, name] = :binary.split(line, " ", [:global]) |> join_name()

      %{
        key:
          {String.to_integer(inode), String.to_integer(card), String.to_integer(dev),
           if(way == "c", do: :c, else: :p)},
        kind: if(way == "c", do: "audio.input", else: "audio.output"),
        name: name,
        # A USB device plugged into a virtual machine is run by this kernel.
        provider: if(where == "virtual", do: "virtual", else: "builtin")
      }
    end
  end

  defp join_name([a, b, c, d, e | name]), do: [a, b, c, d, e, Enum.join(name, " ")]
end
