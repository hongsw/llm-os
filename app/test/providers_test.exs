defmodule LlmOs.ProvidersTest do
  use ExUnit.Case, async: false
  import Plug.Test
  alias LlmOs.Providers.Api

  defmodule Backend do
    import Plug.Conn
    def init(x), do: x

    def call(conn, _) do
      {:ok, bytes, conn} = read_body(conn)
      body = JSON.decode!(bytes)

      cond do
        conn.request_path == "/embed" ->
          if body["inputs"] == ["slow"], do: Process.sleep(500)
          send_resp(conn, 200, JSON.encode!(Enum.map(body["inputs"], fn _ -> [1.0, 0.5] end)))

        conn.request_path == "/bad" ->
          send_resp(conn, 500, "secret provider path and credential")

        true ->
          send_resp(conn, 200, JSON.encode!([%{index: 1, score: 0.3}, %{index: 0, score: 0.3}]))
      end
    end
  end

  setup do
    port = free_port()
    start_supervised!({Bandit, plug: Backend, port: port, ip: {127, 0, 0, 1}, startup_log: false})

    other_port = free_port()

    start_supervised!(
      Supervisor.child_spec(
        {Bandit, plug: Backend, port: other_port, ip: {127, 0, 0, 1}, startup_log: false},
        id: :other_backend
      )
    )

    start_supervised!(
      {LlmOs.Providers,
       config: %{
         "embedding" => %{
           "kind" => "embed",
           "dimensions" => 2,
           "url" => "http://127.0.0.1:#{port}/embed"
         },
         "independent" => %{
           "kind" => "embed",
           "dimensions" => 2,
           "url" => "http://127.0.0.1:#{other_port}/embed"
         },
         "ranking" => %{"kind" => "rerank", "url" => "http://127.0.0.1:#{port}/rank"},
         "bad" => %{"kind" => "embed", "dimensions" => 2, "url" => "http://127.0.0.1:#{port}/bad"}
       }}
    )

    :ok
  end

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(s)
    :gen_tcp.close(s)
    port
  end

  defp request(kind, body), do: Api.handle(conn(:post, "/", JSON.encode!(body)), kind)

  test "embedding shape, alias and fixed destination" do
    r = request("embed", %{"model" => "embedding", "input" => ["hello"]})
    assert r.status == 200

    assert JSON.decode!(r.resp_body)["data"] == [
             %{"object" => "embedding", "index" => 0, "embedding" => [1.0, 0.5]}
           ]

    assert request("embed", %{
             "model" => "embedding",
             "input" => ["x"],
             "url" => "http://example.com"
           }).status == 400

    assert request("embed", %{"model" => "unknown", "input" => ["x"]}).status == 400
  end

  test "ranking ties are deterministic and top_n bounded" do
    i = %{"model" => "ranking", "query" => "q", "documents" => ["a", "b"], "top_n" => 1}
    r = request("rerank", i)
    assert r.status == 200
    assert JSON.decode!(r.resp_body)["results"] == [%{"index" => 0, "relevance_score" => 0.3}]
    assert request("rerank", Map.put(i, "top_n", 3)).status == 400
  end

  test "provider errors never leak response bytes" do
    r = request("embed", %{"model" => "bad", "input" => ["x"]})
    assert r.status == 502
    refute r.resp_body =~ "secret"
  end

  test "admission rejects overlapping requests and releases after worker death" do
    t = Task.async(fn -> request("embed", %{"model" => "embedding", "input" => ["slow"]}) end)
    Process.sleep(100)
    assert request("embed", %{"model" => "embedding", "input" => ["fast"]}).status == 429
    assert Task.await(t).status == 200
    Process.sleep(10)
    assert request("embed", %{"model" => "embedding", "input" => ["fast"]}).status == 200
  end

  test "real client disconnect closes only its worker and discards late output" do
    port = free_port()

    start_supervised!(
      Supervisor.child_spec(
        {Bandit, plug: LlmOs.Router, port: port, ip: {127, 0, 0, 1}, startup_log: false},
        id: :api
      )
    )

    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    body = JSON.encode!(%{model: "embedding", input: ["slow"]})

    :ok =
      :gen_tcp.send(
        sock,
        "POST /v1/embeddings HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <>
          body
      )

    await(fn -> map_size(:sys.get_state(LlmOs.Providers).active) == 1 end)

    other =
      Task.async(fn -> request("embed", %{"model" => "independent", "input" => ["slow"]}) end)

    await(fn -> map_size(:sys.get_state(LlmOs.Providers).active) == 2 end)
    :gen_tcp.close(sock)
    await(fn -> map_size(:sys.get_state(LlmOs.Providers).active) == 1 end)
    assert Task.await(other).status == 200
    await(fn -> map_size(:sys.get_state(LlmOs.Providers).active) == 0 end)
    assert request("embed", %{"model" => "embedding", "input" => ["fast"]}).status == 200
    Process.sleep(550)

    assert request("embed", %{"model" => "embedding", "input" => ["after late response"]}).status ==
             200
  end

  defp await(fun, remaining \\ 100)

  defp await(fun, remaining) when remaining > 0 do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          await(fun, remaining - 1)
        )
  end

  defp await(_, 0), do: flunk("condition did not become true")

  test "schema rejects malformed inputs and upstream shapes" do
    assert Api.validate("embed", %{"model" => "m", "input" => []}) == {:error, :invalid_request}

    assert Api.output("embed", %{"model" => "m", "input" => ["a", "b"]}, [[1], [1, 2]]) ==
             {:error, :upstream_error}

    assert Api.output("rerank", %{"documents" => ["a", "b"]}, [
             %{"index" => 0, "score" => 1},
             %{"index" => 0, "score" => 2}
           ]) == {:error, :upstream_error}
  end

  test "PCM WAV duration is measured from actual data" do
    data = :binary.copy(<<0>>, 32_000)

    wav =
      <<"RIFF", 36 + byte_size(data)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
        1::little-16, 16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data",
        byte_size(data)::little-32, data::binary>>

    assert Api.wav(wav) == {:ok, 16_000, 1.0}

    assert Api.validate("stt", %{
             "model" => "m",
             "audio" => Base.encode64(wav),
             "language" => "en"
           }) == :ok

    assert Api.wav(wav <> "extra") == :error

    assert Api.validate("stt", %{"model" => "m", "audio" => "invalid", "language" => "en"}) ==
             {:error, :unsupported_audio}
  end
end
