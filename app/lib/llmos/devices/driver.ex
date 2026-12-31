defmodule LlmOs.Devices.Driver do
  @moduledoc """
  What `LlmOs.Devices` needs from the code that holds the devices. The tests
  have one that makes its sound up.

  `watch/1` starts a process, linked to the caller, that sends it
  `{:devices, pid, [%{key, kind, name, provider}]}`, everything there is now,
  at the start and after every change.

  `open/2` starts a process, linked to the caller, and returns at once: a slow
  device must not hold up a stop. The options:

    * `kind`: `"audio.input"` or `"audio.output"`, `rate`: samples a second
    * `server`: told `{:driver, pid, :opened}`, and later, if it comes to
      that, `{:driver, pid, {:failed, :removed | reason}}`
    * `sink`: the process of the connection, `ref`: marks its messages
    * `gate`: `:atomics`, 1: not 0 once the use is over; 2: sound sent to
      `sink` that it has not taken yet, in bytes (`sound/3`, `taken/2`)

  Sound is 16-bit PCM, one channel, big-endian. A microphone's process sends
  `sink` `{:sound, ref, data}`. A speaker's gets `{:play, data}` and
  `:finish` from `sink`, and sends it `{:room, ref, bytes}` as it takes sound
  in and `{:drained, ref, played_ms}` when everything was heard. At the start
  the sink may send `window/1` bytes.

  The process answers the call `:close` with how much was heard, in ms, when
  the device is closed and silent, and exits. What was not played is dropped.
  """

  @type key :: term
  @callback watch(server :: pid) :: {:ok, pid} | {:error, term}
  @callback open(key, opts :: map) :: {:ok, pid}

  # A driver that does not close in this time is killed.
  @close_ms 100

  @doc "Bytes of sound that may be on their way to a speaker or a slow reader: 200 ms."
  def window(rate), do: div(rate * 2, 5)

  @doc "Closes the device. How much was heard, in ms (0 when the driver cannot say)."
  def close(pid) do
    GenServer.call(pid, :close, @close_ms)
  catch
    :exit, _ ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
      0
  end

  @doc """
  Hands sound of a microphone to the connection. Dropped when the use is over
  or when the reader is `window/1` behind, so that nothing piles up.
  """
  def sound(%{gate: gate, sink: sink, ref: ref, rate: rate}, data) do
    size = byte_size(data)

    cond do
      :atomics.get(gate, 1) != 0 -> :dropped
      :atomics.get(gate, 2) + size > window(rate) -> :dropped
      true ->
        :atomics.add(gate, 2, size)
        send(sink, {:sound, ref, data})
        :ok
    end
  end

  @doc "The connection has taken this sound out of its mailbox."
  def taken(%{gate: gate}, data), do: :atomics.sub(gate, 2, byte_size(data))
end
