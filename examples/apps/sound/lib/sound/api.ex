defmodule Sound.Api do
  @moduledoc """
  The device API of llm-os, over the socket it gives every app. Plain HTTP/1.1
  on `:gen_tcp`, because a use of a device is the connection itself: it starts
  with the request and is over when either side closes.

  No sound is kept: what is heard is reduced to numbers as it comes.
  """

  @doc "`{status, decoded JSON}` of a short request."
  def call(method, path, body \\ nil) do
    json = if body, do: JSON.encode!(body), else: ""
    sock = connect()

    :ok =
      :gen_tcp.send(sock, [
        head(method, path, "application/json"),
        "content-length: #{byte_size(json)}\r\n\r\n",
        json
      ])

    {status, rest} = answer(sock)
    # `connection: close`, so the end of the answer is the end of the socket.
    text = rest <> all(sock)
    {status, JSON.decode!(text)}
  end

  @doc "The id of the first device of this kind, or of the one whose name has `name` in it."
  def device(kind, name \\ nil) do
    {200, %{"data" => list}} = call("GET", "/v1/llmos/devices")

    Enum.find_value(
      list,
      &(&1["kind"] == kind and String.contains?(&1["name"], name || "") and &1["id"])
    )
  end

  @doc """
  Plays a tone of `hz` for `ms`. llm-os takes the sound as fast as it is
  played, so this sends as fast as it can.
  """
  def play(id, ms, hz, rate) do
    sock = connect()
    head = head("POST", "/v1/llmos/devices/#{id}/stream", "audio/L16;rate=#{rate};channels=1")
    :ok = :gen_tcp.send(sock, [head, "transfer-encoding: chunked\r\n\r\n"])
    samples = div(ms * rate, 1000)
    step = div(rate, 50)

    # An early answer (a stop, a refusal) ends the sending.
    Enum.reduce_while(0..max(samples - 1, 0)//step, :ok, fn from, _ ->
      n = min(step, samples - from)

      tone =
        for i <- from..(from + n - 1)//1,
            into: <<>>,
            do: <<round(8000 * :math.sin(2 * :math.pi() * hz * i / rate))::16>>

      if :gen_tcp.send(sock, [Integer.to_string(byte_size(tone), 16), "\r\n", tone, "\r\n"]) ==
           :ok,
         do: {:cont, :ok},
         else: {:halt, :ok}
    end)

    _ = :gen_tcp.send(sock, "0\r\n\r\n")
    {status, rest} = answer(sock)
    {status, JSON.decode!(rest <> all(sock))}
  end

  @doc """
  Listens for `ms`, or until llm-os ends it: how loud (RMS, of 32767), how
  high (from the zero crossings), how much, and when it was asked for, and the
  first and the last of it came.
  """
  def listen(id, ms) do
    asked_at = now()
    sock = connect()

    :ok =
      :gen_tcp.send(sock, [head("GET", "/v1/llmos/devices/#{id}/stream", "text/plain"), "\r\n"])

    case answer(sock) do
      {200, rest} ->
        s = %{n: 0, squares: 0, crossings: 0, last: 0, first_at: nil, last_at: nil}
        {ended, s} = hear(sock, rest, "", s, now() + ms * 1000)
        :gen_tcp.close(sock)
        seconds = max(s.n, 1) / 16_000

        {200,
         %{
           ended: ended,
           samples: s.n,
           rms: round(:math.sqrt(s.squares / max(s.n, 1))),
           hz: round(s.crossings / 2 / seconds),
           asked_at: asked_at,
           first_at: s.first_at,
           last_at: s.last_at
         }}

      {status, rest} ->
        {status, JSON.decode!(rest <> all(sock))}
    end
  end

  # `buf`: of the chunked body, not read yet. `half`: an odd byte.
  defp hear(sock, buf, half, s, until) do
    with [size, rest] <- :binary.split(buf, "\r\n"),
         n = String.to_integer(size, 16),
         true <- byte_size(rest) >= n + 2 do
      <<data::binary-size(^n), _::binary-size(2), rest::binary>> = rest

      cond do
        n == 0 ->
          {"stopped", s}

        now() > until ->
          {"time", s}

        true ->
          {s, half} = count(half <> data, s)
          hear(sock, rest, half, %{s | first_at: s.first_at || now(), last_at: now()}, until)
      end
    else
      _ ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, more} -> hear(sock, buf <> more, half, s, until)
          {:error, why} -> {"closed: #{why}", s}
        end
    end
  end

  defp count(<<x::16-signed, rest::binary>>, s) do
    crossed = if x >= 0 != s.last >= 0, do: 1, else: 0

    count(rest, %{
      s
      | n: s.n + 1,
        squares: s.squares + x * x,
        crossings: s.crossings + crossed,
        last: x
    })
  end

  defp count(half, s), do: {s, half}

  @doc "Microseconds on a clock that all of this app shares."
  def now, do: System.monotonic_time(:microsecond)

  defp connect do
    path = env()["LLMOS_API_SOCKET"]
    {:ok, sock} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw])
    sock
  end

  defp head(method, path, type) do
    "#{method} #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\ncontent-type: #{type}\r\n" <>
      "authorization: Bearer #{env()["LLMOS_APP_TOKEN"]}\r\n"
  end

  defp env, do: Application.get_env(:sound, :llmos, %{})

  defp answer(sock, buf \\ "") do
    case :binary.split(buf, "\r\n\r\n") do
      ["HTTP/1.1 " <> <<status::binary-size(3)>> <> _, rest] ->
        if status == "100", do: answer(sock, rest), else: {String.to_integer(status), rest}

      _ ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, more} -> answer(sock, buf <> more)
          {:error, why} -> {0, JSON.encode!(%{error: inspect(why)})}
        end
    end
  end

  defp all(sock) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, more} -> more <> all(sock)
      {:error, _} -> ""
    end
  end
end
