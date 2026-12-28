defmodule LlmOs.Disconnect do
  @moduledoc """
  Notices that a client closed its connection while its request waits for the
  built-in engine.

  Nothing is written while a request is queued or its prompt is processed,
  so a failed write cannot tell (docs/gates/exp2-barge-in.md). Nothing is
  read either: Bandit runs the plug in the HTTP/1 connection's own process
  and leaves the socket passive until the plug returns, and a passive socket
  does not report a close.

  So for as long as the request waits, the socket is `active: :once`, as
  Thousand Island itself has it between two requests:

      Disconnect.track(conn)        # once per request, its body read
      sock = Disconnect.listen()
      receive do
        {:tcp_closed, ^sock} -> ... # the client is gone
      after ...
      end
      Disconnect.release(sock)

  A client that is slow or silent sends nothing, and nothing arrives. Bytes
  of a next request (pipelining) arrive as one `{:tcp, sock, data}` message;
  `release/1` puts them back in front of the socket's unread data, so Bandit
  reads them next. A client that closes after having sent such bytes is
  noticed at the next write only, as before.

  A client that shuts down only its sending side counts as gone: the socket
  cannot tell the two apart, and Erlang closes it either way. HTTP/2 is not
  watched here: its streams run in processes of their own, which end with
  the connection, and `LlmOs.Engine` monitors them.
  """

  @doc """
  Remembers the connection of the request this process is serving. In the
  process dictionary, because a tool loop parked for an approval goes on in
  another request's process, which has another client.
  """
  def track(%Plug.Conn{adapter: {_, adapter}}) do
    Process.put(__MODULE__, socket(adapter))
    :ok
  end

  # Bandit has no public way to the socket. nil (another adapter, HTTP/2, TLS):
  # not watched; test/disconnect_test.exs fails if an update changes this.
  defp socket(%{transport: %{socket: %{socket: s}}}) when is_port(s), do: s
  defp socket(_), do: nil

  @doc "The socket `track/1` found, or nil."
  def socket, do: Process.get(__MODULE__)

  @doc "Starts listening for the close. The socket to match on, or nil."
  def listen do
    sock = Process.get(__MODULE__)
    # An error means it is closed already: the message is in the mailbox.
    if sock, do: _ = :inet.setopts(sock, active: :once)
    sock
  end

  @doc "Gives the socket back as Bandit left it: passive, with nothing read from it."
  def release(nil), do: :ok

  def release(sock) do
    _ = :inet.setopts(sock, active: false)

    receive do
      {:tcp, ^sock, data} -> _ = :gen_tcp.unrecv(sock, data)
    after
      0 -> :ok
    end

    :ok
  end

  @doc """
  Leaves the close in the mailbox after it was matched: the next round of a
  tool loop must see it too, and Thousand Island ends the connection by it.
  """
  def gone(sock) do
    send(self(), {:tcp_closed, sock})
    :ok
  end
end
