defmodule LlmOs.KeyScreen do
  @moduledoc """
  Shows the network API key on the text console's screen, and nowhere else
  (docs/first-boot-key.ko.md 4절).

  stdout is the serial port, and the kernel copies it to the framebuffer
  (patch 9006), so a key printed there would end up in serial logs. What is
  written to `/dev/tty1` is drawn on the framebuffer only.

  Both draw on the same framebuffer from text buffers of their own: when
  the copy of the serial console scrolls it draws all of its own text, over
  the key. So the page is drawn again four times a second until it is hidden.
  Hiding clears the terminal, its buffer in the kernel included; the copy of
  the serial console, which never had the key, comes back with its next line.

  This process never holds the key: it asks `LlmOs.ApiKey` each time it
  draws. The Flutter screen shows the key itself (`LlmOs.Display`).
  """
  use GenServer

  @tty "/dev/tty1"
  @redraw_ms 250
  @width 99
  @top 4

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Is there a screen a person could read the key from?"
  def available? do
    case Application.get_env(:llmos, :key_screen) do
      nil -> File.exists?("/dev/fb0") and File.exists?(@tty) and LlmOs.Native.loaded?()
      write when is_function(write, 1) -> true
    end
  end

  @doc """
  Clears the screen and shows the key, or why there is none, until `hide/0`.
  `enter?`: is somebody waiting for Enter (the page says so)?
  """
  def show(enter? \\ true), do: GenServer.call(__MODULE__, {:show, enter?})

  @doc "Takes the key off the screen."
  def hide, do: GenServer.call(__MODULE__, :hide)

  @impl true
  def init(nil), do: {:ok, %{shown: nil, enter?: true}}

  @impl true
  def handle_call({:show, enter?}, _from, state) do
    if state.shown, do: Process.cancel_timer(state.shown)
    write("\e[0m\e[2J\e[H")
    {:reply, :ok, draw(%{state | enter?: enter?})}
  end

  def handle_call(:hide, _from, state) do
    if state.shown do
      Process.cancel_timer(state.shown)
      write("\e[2J\e[H")
    end

    {:reply, :ok, %{state | shown: nil}}
  end

  @impl true
  # A timer that was cancelled too late finds nothing shown.
  def handle_info(:draw, %{shown: nil} = state), do: {:noreply, state}
  def handle_info(:draw, state), do: {:noreply, draw(state)}

  # The same cells with the same text: no flicker.
  defp draw(state) do
    case LlmOs.ApiKey.info() do
      nil ->
        :ok

      info ->
        info
        |> page(LlmOs.ApiKey.reveal(), addresses(), state.enter?)
        |> Enum.with_index(@top)
        |> Enum.map(fn {line, row} -> ["\e[#{row};1H", String.pad_trailing("    " <> line, @width)] end)
        |> IO.iodata_to_binary()
        |> write()
    end

    %{state | shown: Process.send_after(self(), :draw, @redraw_ms)}
  end

  defp write(data) do
    case Application.get_env(:llmos, :key_screen) do
      nil -> LlmOs.Native.tty_write_safe(@tty, data)
      write -> write.(data)
    end
  end

  @doc false
  # English: the kernel's font has no other letters. At most 95 columns.
  def page(info, key, addresses, enter?) do
    rule = String.duplicate("-", 80)

    body =
      case key do
        nil ->
          [
            "THIS MACHINE HAS NO API KEY",
            "",
            "It has nothing to make a random key from (reason: #{info.reason}): the CPU has no",
            "RDRAND and there is no /dev/hwrng. A key that can be guessed would be worse than none,",
            "so its network API answers nobody. This screen and the console chat work.",
            "",
            "To use it over the network, make the USB image again with API_KEY=<your key>,",
            "or put a key into /data/llmos/api_key on the data disk."
          ]

        key ->
          [
            "API KEY OF THIS MACHINE",
            "",
            "      " <> key,
            "",
            "Open one of these in a browser on the same network and enter the key (with the dashes):",
            ""
          ] ++
            Enum.map(addresses, &("      " <> &1)) ++
            ["", "Programs send it as   Authorization: Bearer <key>"] ++ kept(info)
      end

    again = if key, do: ["To see it again, type /key here."], else: []
    enter = if enter?, do: ["", "Press Enter to go on."], else: []
    [rule, ""] ++ body ++ [""] ++ again ++ enter ++ ["", rule, ""]
  end

  defp kept(%{kept: "memory"}) do
    [
      "",
      "There is no data disk that keeps this key: it changes when the machine is switched off.",
      "For one that stays, attach a data disk, or give API_KEY= when making the USB image."
    ]
  end

  defp kept(%{source: :cmdline}), do: ["", "The kernel command line sets this key."]
  defp kept(_), do: ["", "It is kept on the data disk and stays the same after a restart."]

  @doc "The addresses of the chat page on this machine's network, as URLs."
  def addresses do
    port = LlmOs.Cmdline.int("llmos.port", 8080)

    found =
      case :inet.getifaddrs() do
        {:ok, interfaces} ->
          for {_name, opts} <- interfaces,
              {:addr, {a, _, _, _} = ip} <- opts,
              a not in [0, 127],
              do: "http://#{:inet.ntoa(ip)}:#{port}/"

        _ ->
          []
      end

    if found == [], do: ["http://<address of this machine>:#{port}/"], else: Enum.uniq(found)
  end
end
