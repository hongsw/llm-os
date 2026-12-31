defmodule LlmOs.Providers.Http do
  @moduledoc false
  # The upstream socket belongs to the worker, never the caller or another request.
  # Killing that worker closes its socket; admission is held until its DOWN.
  def call(conn, config, body) do
    LlmOs.Disconnect.track(conn)
    socket = LlmOs.Disconnect.listen()
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        owner = Process.monitor(parent)

        result =
          with :ok <- LlmOs.Providers.claim({config.uri.scheme, config.uri.host, config.uri.port}) do
            request(config, body, owner)
          end

        send(parent, {self(), result})
      end)

    try do
      receive do
        {^pid, result} ->
          result

        {:DOWN, ^ref, :process, ^pid, _} ->
          {:error, :upstream_error}

        {:tcp_closed, ^socket} when not is_nil(socket) ->
          LlmOs.Disconnect.gone(socket)
          {:error, :cancelled}

        {:tcp_error, ^socket, _} when not is_nil(socket) ->
          {:error, :cancelled}
      after
        120_000 -> {:error, :upstream_timeout}
      end
    after
      Process.exit(pid, :kill)
      Process.demonitor(ref, [:flush])
      LlmOs.Disconnect.release(socket)

      receive do
        {^pid, _} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp request(c, body, owner) do
    u = c.uri
    tls = if u.scheme == "https", do: [cacerts: :public_key.cacerts_get()], else: []

    auth =
      case c["key_file"] do
        nil ->
          []

        file ->
          key = File.read!(file) |> String.trim()
          true = key != "" and LlmOs.Upstream.valid_key?(key)
          [{"authorization", "Bearer " <> key}]
      end

    opts = [mode: :active, protocols: [:http1], transport_opts: [timeout: 5_000] ++ tls]

    with {:ok, socket} <-
           Mint.HTTP.connect(String.to_existing_atom(u.scheme), u.host, u.port, opts) do
      try do
        case Mint.HTTP.request(
               socket,
               "POST",
               u.path || "/",
               [{"content-type", "application/json"} | auth],
               JSON.encode!(body)
             ) do
          {:ok, socket, ref} -> loop(socket, ref, owner, %{status: nil, bytes: 0, parts: []})
          _ -> {:error, :upstream_error}
        end
      after
        Mint.HTTP.close(socket)
      end
    else
      _ -> {:error, :upstream_error}
    end
  rescue
    _ -> {:error, :provider_unavailable}
  end

  defp loop(socket, ref, owner, acc) do
    receive do
      {:DOWN, ^owner, :process, _, _} ->
        {:error, :cancelled}

      message ->
        case Mint.HTTP.stream(socket, message) do
          {:ok, socket, events} ->
            case collect(events, ref, acc) do
              {:more, acc} ->
                loop(socket, ref, owner, acc)

              {:done, %{status: 200, parts: parts}} ->
                case JSON.decode(IO.iodata_to_binary(Enum.reverse(parts))) do
                  {:ok, data} -> {:ok, data}
                  _ -> {:error, :upstream_error}
                end

              _ ->
                {:error, :upstream_error}
            end

          :unknown ->
            loop(socket, ref, owner, acc)

          _ ->
            {:error, :upstream_error}
        end
    end
  end

  defp collect([], _, acc), do: {:more, acc}

  defp collect([{:status, ref, status} | rest], ref, acc),
    do: collect(rest, ref, %{acc | status: status})

  defp collect([{:data, ref, bytes} | rest], ref, acc) do
    size = acc.bytes + byte_size(bytes)

    if size > 12_000_000,
      do: :too_large,
      else: collect(rest, ref, %{acc | bytes: size, parts: [bytes | acc.parts]})
  end

  defp collect([{:done, ref} | _], ref, acc), do: {:done, acc}
  defp collect([_ | rest], ref, acc), do: collect(rest, ref, acc)
end
