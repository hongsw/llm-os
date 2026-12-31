defmodule LlmOs.GatewayTest do
  # The boot settings live in one OS environment variable, hence no async.
  use ExUnit.Case

  import ExUnit.CaptureIO, only: [capture_io: 1]

  defmodule FakeUpstream do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, handler}) do
      {:ok, body, conn} = read_body(conn)

      send(
        test,
        {:upstream, conn.method, conn.request_path, Map.new(conn.req_headers), body, self()}
      )

      handler.(conn)
    end
  end

  @chat %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}

  setup do
    old = System.get_env("KERNEL_CMDLINE")
    cmdline("")
    LlmOs.Control.reset()

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
    end)

    %{port: serve(LlmOs.Router)}
  end

  defp cmdline(s),
    do:
      System.put_env(
        "KERNEL_CMDLINE",
        "console=ttyS0 llmos.upstream_api_key_file=/nonexistent " <> s
      )

  defp serve(plug, opts \\ []) do
    {tls, opts} = Keyword.pop(opts, :tls, [])

    # Some handlers never return: do not wait for them when the test is over.
    island = [shutdown_timeout: 50, transport_options: tls]

    spec =
      {Bandit,
       [
         plug: plug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: island
       ] ++ opts}

    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  # Starts an upstream and boots the "machine" in gateway mode against it.
  defp gateway(handler, extra \\ "") do
    port = serve({FakeUpstream, {self(), handler}})
    cmdline("llmos.upstream=http://127.0.0.1:#{port}/v1 " <> extra)
    port
  end

  defp json_reply(status, payload, headers \\ []) do
    fn conn ->
      conn
      |> Plug.Conn.merge_resp_headers([{"content-type", "application/json"} | headers])
      |> Plug.Conn.send_resp(status, JSON.encode!(payload))
    end
  end

  defp sse(conn),
    do:
      conn |> Plug.Conn.put_resp_content_type("text/event-stream") |> Plug.Conn.send_chunked(200)

  defp request(port, method, path, body \\ nil, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
    {:ok, conn, _ref} = Mint.HTTP.request(conn, method, path, headers, body && encode(body))
    read_response(conn, %{status: nil, headers: %{}, body: ""})
  end

  defp encode(body) when is_binary(body), do: body
  defp encode(body), do: JSON.encode!(body)

  defp read_response(conn, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 5_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, _, s}, a -> %{a | status: s}
        {:headers, _, h}, a -> %{a | headers: Map.new(h)}
        {:data, _, d}, a -> %{a | body: a.body <> d}
        {:done, _}, a -> Map.put(a, :done, true)
      end)

    if acc[:done], do: acc, else: read_response(conn, acc)
  end

  defp post(port, body, headers \\ []),
    do: request(port, "POST", "/v1/chat/completions", body, headers)

  defp error_of(res), do: JSON.decode!(res.body)["error"]

  # A raw client socket, to see bytes at the moment they arrive.
  defp open_stream(port) do
    body = JSON.encode!(Map.put(@chat, "stream", true))
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        sock,
        "POST /v1/chat/completions HTTP/1.1\r\nhost: x\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <>
          body
      )

    sock
  end

  defp recv_until(sock, text, acc \\ "") do
    if acc =~ text do
      acc
    else
      {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
      recv_until(sock, text, acc <> data)
    end
  end

  describe "boot settings" do
    test "the built-in engine is the default, an upstream URL selects the gateway" do
      assert LlmOs.Upstream.backend() == :builtin
      cmdline("llmos.upstream=http://h/v1")
      assert LlmOs.Upstream.backend() == :gateway
      cmdline("llmos.backend=builtin llmos.upstream=http://h/v1")
      assert LlmOs.Upstream.backend() == :builtin
      cmdline("llmos.backend=gatway")
      assert {:error, "llmos.backend=gatway" <> _} = LlmOs.Upstream.backend()
    end

    test "base URL forms" do
      for {url, want} <- [
            {"http://10.0.2.2:11434", "http://10.0.2.2:11434/v1"},
            {"http://10.0.2.2:11434/v1/", "http://10.0.2.2:11434/v1"},
            {"https://openrouter.ai/api/v1", "https://openrouter.ai:443/api/v1"}
          ] do
        cmdline("llmos.upstream=#{url}")
        assert {:ok, %{url: ^want}} = LlmOs.Upstream.config()
      end
    end

    test "unusable settings are errors, and do not echo credentials" do
      for s <- [
            "llmos.backend=gateway",
            "llmos.upstream=ftp://h/v1",
            "llmos.upstream=h:1",
            "llmos.upstream=http://h/v1?k=s3cret"
          ] do
        cmdline(s)
        assert {:error, reason} = LlmOs.Upstream.config()
        refute reason =~ "s3cret"
      end

      cmdline("llmos.upstream=http://u:s3cret@h/v1")
      assert {:error, reason} = LlmOs.Upstream.config()
      refute reason =~ "s3cret"
    end

    test "a bad configuration is reported by requests and status", %{port: port} do
      cmdline("llmos.backend=gateway")
      assert %{status: 503} = res = post(port, @chat)
      assert error_of(res)["message"] =~ "llmos.upstream"
      status = JSON.decode!(request(port, "GET", "/v1/llmos/status").body)
      assert status["engine"]["status"] == "error"
      assert request(port, "GET", "/healthz").status == 200
    end

    test "gateway mode boots without the engine or a model" do
      up = serve({FakeUpstream, {self(), json_reply(200, %{"object" => "list", "data" => []})}})

      cmdline(
        "llmos.port=0 llmos.upstream=http://127.0.0.1:#{up}/v1 llmos.upstream_api_key=s3cret"
      )

      # The application starts its own LlmOs.Store, LlmOs.Control and
      # LlmOs.Task; put the tests' ones back after.
      :ok = GenServer.stop(LlmOs.Task)
      :ok = GenServer.stop(LlmOs.Control)
      :ok = GenServer.stop(LlmOs.Store)

      on_exit(fn ->
        {:ok, _} = GenServer.start(LlmOs.Store, [], name: LlmOs.Store)
        {:ok, _} = GenServer.start(LlmOs.Control, [], name: LlmOs.Control)
        {:ok, _} = GenServer.start(LlmOs.Task, [], name: LlmOs.Task)
      end)

      out =
        capture_io(fn ->
          {:ok, sup} = LlmOs.Application.start(:normal, [])
          ids = for {id, _, _, _} <- Supervisor.which_children(sup), do: id
          send(self(), {:children, ids})
          Supervisor.stop(sup)
        end)

      assert_received {:children, ids}
      refute LlmOs.Engine in ids
      assert LlmOs.State in ids

      assert out =~
               "LLMOS backend      gateway  upstream=http://127.0.0.1:#{up}/v1  model=-  upstream_key=set"

      assert out =~ ~r/LLMOS listening    port=0  uptime=/

      refute out =~ "s3cret"
    end
  end

  describe "proxying" do
    test "a JSON completion passes through both ways", %{port: port} do
      gateway(json_reply(200, %{"id" => "x", "choices" => [], "usage" => %{"total_tokens" => 3}}))
      req = Map.put(@chat, "tools", [%{"type" => "function"}])
      assert %{status: 200} = res = post(port, req)

      assert JSON.decode!(res.body) == %{
               "id" => "x",
               "choices" => [],
               "usage" => %{"total_tokens" => 3}
             }

      assert_received {:upstream, "POST", "/v1/chat/completions", headers, body, _}
      assert JSON.decode!(body) == req
      assert headers["content-type"] == "application/json"
    end

    test "SSE chunks are forwarded as they arrive", %{port: port} do
      gateway(fn conn ->
        {:ok, conn} = conn |> sse() |> Plug.Conn.chunk("data: {\"n\":1}\n\n")
        receive do: (:go_on -> :ok)
        {:ok, conn} = Plug.Conn.chunk(conn, "data: [DONE]\n\n")
        conn
      end)

      sock = open_stream(port)
      # The upstream is still blocked when the client already has chunk one.
      head = recv_until(sock, ~s({"n":1}))
      assert head =~ "200 OK"
      assert head =~ "content-type: text/event-stream"
      refute head =~ "[DONE]"
      assert_received {:upstream, _, _, _, _, upstream}
      send(upstream, :go_on)
      assert recv_until(sock, "0\r\n\r\n") =~ "data: [DONE]"
    end

    test "a client that hangs up stops the upstream request", %{port: port} do
      test = self()

      gateway(fn conn ->
        conn = sse(conn)

        Stream.repeatedly(fn -> Process.sleep(10) end)
        |> Enum.reduce_while(conn, fn _, conn ->
          case Plug.Conn.chunk(conn, "data: {}\n\n") do
            {:ok, conn} -> {:cont, conn}
            {:error, _} -> {:halt, conn}
          end
        end)
        |> tap(fn _ -> send(test, :upstream_stopped) end)
      end)

      sock = open_stream(port)
      recv_until(sock, "data: {}")
      :gen_tcp.close(sock)
      assert_receive :upstream_stopped, 5_000
    end

    test "an upstream that dies mid-stream ends in an error event without [DONE]", %{port: port} do
      gateway(fn conn ->
        {:ok, _} = conn |> sse() |> Plug.Conn.chunk("data: {\"n\":1}\n\n")
        Process.exit(self(), :kill)
      end)

      res = post(port, Map.put(@chat, "stream", true))
      assert res.status == 200
      assert res.body =~ ~s({"n":1})
      assert res.body =~ "upstream_error"
      refute res.body =~ "[DONE]"
    end

    test "the model list is the upstream's", %{port: port} do
      list = %{"object" => "list", "data" => [%{"id" => "llama3"}]}
      gateway(json_reply(200, list))
      assert JSON.decode!(request(port, "GET", "/v1/models").body) == list
      assert_received {:upstream, "GET", "/v1/models", _, "", _}
    end

    test "llmos.upstream_model fills in a missing model only", %{port: port} do
      gateway(json_reply(200, %{}), "llmos.upstream_model=llama3:latest")
      post(port, Map.delete(@chat, "model"))
      assert_received {:upstream, _, _, _, body, _}
      assert JSON.decode!(body)["model"] == "llama3:latest"
      post(port, @chat)
      assert_received {:upstream, _, _, _, body, _}
      assert JSON.decode!(body)["model"] == "m"
    end

    test "the reply-language hint goes upstream, a system message turns it off", %{port: port} do
      gateway(json_reply(200, %{}))
      ko = %{"model" => "m", "messages" => [%{"role" => "user", "content" => "안녕하세요"}]}
      res = post(port, ko)
      assert res.headers["x-llmos-lang"] == "ko"
      assert_received {:upstream, _, _, _, body, _}
      assert [%{"content" => "안녕하세요" <> hint}] = JSON.decode!(body)["messages"]
      assert hint == LlmOs.Lang.hint_text("ko")

      own = Map.update!(ko, "messages", &[%{"role" => "system", "content" => "x"} | &1])
      post(port, own)
      assert_received {:upstream, _, _, _, body, _}
      assert JSON.decode!(body) == own
    end

    test "no model anywhere is a 400", %{port: port} do
      gateway(json_reply(200, %{}))
      assert %{status: 400} = post(port, Map.delete(@chat, "model"))
      assert %{status: 400} = post(port, "[1]")
      assert %{status: 400} = post(port, "{")
      refute_received {:upstream, _, _, _, _, _}
    end
  end

  describe "keys" do
    test "the client's key stays here, the upstream's key goes upstream", %{port: port} do
      gateway(json_reply(200, %{}), "llmos.api_key=mine llmos.upstream_api_key=theirs")
      assert post(port, @chat).status == 401
      refute_received {:upstream, _, _, _, _, _}
      assert post(port, @chat, [{"authorization", "Bearer mine"}]).status == 200
      assert_received {:upstream, _, _, %{"authorization" => "Bearer theirs"}, _, _}
    end

    test "without an upstream key no Authorization is sent", %{port: port} do
      gateway(json_reply(200, %{}))
      post(port, @chat, [{"authorization", "Bearer client-secret"}])
      assert_received {:upstream, _, _, headers, _, _}
      refute Map.has_key?(headers, "authorization")
    end

    @tag :tmp_dir
    test "the upstream key can come from a file", %{port: port, tmp_dir: dir} do
      file = Path.join(dir, "upstream_api_key")
      File.write!(file, "from-file\n")
      up = serve({FakeUpstream, {self(), json_reply(200, %{})}})

      System.put_env(
        "KERNEL_CMDLINE",
        "llmos.upstream=http://127.0.0.1:#{up} llmos.upstream_api_key_file=#{file}"
      )

      post(port, @chat)
      assert_received {:upstream, _, _, %{"authorization" => "Bearer from-file"}, _, _}
    end
  end

  describe "upstream failures" do
    test "client errors and rate limits pass through", %{port: port} do
      gateway(json_reply(429, %{"error" => %{"message" => "slow down"}}, [{"retry-after", "7"}]))
      assert %{status: 429} = res = post(port, Map.put(@chat, "stream", true))
      assert error_of(res)["message"] == "slow down"
      assert res.headers["retry-after"] == "7"
    end

    test "a rejected upstream key is not a 401 for the client", %{port: port} do
      gateway(json_reply(401, %{"error" => %{"message" => "bad key sk-123"}}))
      assert %{status: 502} = res = post(port, @chat)
      assert error_of(res)["type"] == "upstream_error"
      refute res.body =~ "sk-123"
    end

    test "an unreachable upstream is a 502", %{port: port} do
      {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, free} = :inet.port(l)
      :gen_tcp.close(l)
      cmdline("llmos.upstream=http://127.0.0.1:#{free}")
      assert %{status: 502} = post(port, @chat)
      assert %{status: 502} = request(port, "GET", "/v1/models")
    end

    test "a silent upstream is a 504", %{port: port} do
      gateway(fn _conn -> Process.sleep(:infinity) end, "llmos.upstream_timeout_ms=100")
      assert %{status: 504} = res = post(port, @chat)
      assert error_of(res)["type"] == "upstream_timeout"
    end
  end

  describe "TLS" do
    setup do
      # A throwaway CA and a certificate for localhost signed by it.
      key = [digest: :sha256, key: {:namedCurve, :secp256r1}]
      # {:Extension, id-ce-subjectAltName, critical, value}
      san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
      chain = %{root: key, intermediates: [], peer: key}

      %{server_config: server, client_config: client} =
        :public_key.pkix_test_data(%{
          server_chain: %{chain | peer: [extensions: [san]] ++ key},
          client_chain: chain
        })

      %{server: server, cacerts: client[:cacerts]}
    end

    @tag :tmp_dir
    test "https is verified against the CA bundle", %{
      port: port,
      server: server,
      cacerts: cas,
      tmp_dir: dir
    } do
      up =
        serve({FakeUpstream, {self(), json_reply(200, %{"ok" => true})}},
          scheme: :https,
          tls: Keyword.take(server, [:cert, :key, :cacerts])
        )

      cmdline("llmos.upstream=https://localhost:#{up}")
      on_exit(fn -> :public_key.cacerts_clear() end)

      # No bundle at all, then one that does not know the CA.
      :public_key.cacerts_clear()
      assert %{status: 502} = res = post(port, @chat)
      assert error_of(res)["message"] =~ "no CA certificates"

      other =
        :public_key.pkix_test_root_cert(~c"other",
          digest: :sha256,
          key: {:namedCurve, :secp256r1}
        )

      load_bundle(dir, [other.cert])

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: 502} = res = post(port, @chat)
        assert error_of(res)["message"] =~ ~r/unknown ca/i
      end)

      refute_received {:upstream, _, _, _, _, _}

      load_bundle(dir, cas)
      assert %{status: 200} = post(port, @chat)
    end

    defp load_bundle(dir, ders) do
      bundle = Path.join(dir, "ca.pem")

      File.write!(
        bundle,
        :public_key.pem_encode(for der <- ders, do: {:Certificate, der, :not_encrypted})
      )

      :ok = :public_key.cacerts_load(bundle)
    end
  end

  describe "built-in tools in gateway mode" do
    # Asks for llmos_memory once, then answers with what it got back.
    defmodule ToolUpstream do
      @moduledoc false
      import Plug.Conn

      def init(test), do: test

      def call(conn, test) do
        {:ok, body, conn} = read_body(conn)
        req = JSON.decode!(body)
        send(test, {:round, req})
        last = List.last(req["messages"])

        msg =
          if last["role"] == "tool",
            do: %{"role" => "assistant", "content" => "used " <> last["content"]},
            else: %{
              "role" => "assistant",
              "content" => nil,
              "tool_calls" => [
                %{
                  "id" => "up1",
                  "type" => "function",
                  "function" => %{"name" => "llmos_memory", "arguments" => "{}"}
                }
              ]
            }

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          200,
          JSON.encode!(%{
            "id" => "x",
            "model" => "up-model",
            "choices" => [%{"index" => 0, "message" => msg, "finish_reason" => "stop"}],
            "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}
          })
        )
      end
    end

    @tool_chat Map.put(@chat, "tools", [
                 %{
                   "type" => "function",
                   "function" => %{"name" => "llmos_memory", "description" => "say hi"}
                 }
               ])

    defp tool_gateway do
      up = serve({ToolUpstream, self()})
      cmdline("llmos.upstream=http://127.0.0.1:#{up}/v1")
    end

    test "the BEAM runs the tool and returns the final answer", %{port: port} do
      tool_gateway()
      res = post(port, @tool_chat)
      assert res.status == 200
      body = JSON.decode!(res.body)

      [choice] = body["choices"]
      assert choice["finish_reason"] == "stop"
      assert choice["message"]["content"] =~ "used {"
      assert body["model"] == "up-model"

      assert body["usage"] == %{
               "prompt_tokens" => 14,
               "completion_tokens" => 6,
               "total_tokens" => 20
             }

      assert [%{"name" => "llmos_memory", "round" => 1, "ok" => true}] =
               body["llmos"]["tool_calls"]

      # Round 1: our definition, not the client's; no streaming upstream.
      assert_received {:round, r1}
      [tool] = r1["tools"]
      refute tool["function"]["description"] == "say hi"
      refute Map.has_key?(r1, "stream")

      # Round 2: the call and its result, keyed by the upstream's call id.
      assert_received {:round, r2}

      assert [
               _,
               %{"tool_calls" => [%{"id" => "up1"}]},
               %{"role" => "tool", "tool_call_id" => "up1"}
             ] =
               r2["messages"]
    end

    test "a streaming client gets the final answer as SSE", %{port: port} do
      tool_gateway()

      res =
        post(
          port,
          Map.merge(@tool_chat, %{
            "stream" => true,
            "stream_options" => %{"include_usage" => true}
          })
        )

      assert res.status == 200
      assert res.headers["content-type"] =~ "text/event-stream"
      events = for "data: " <> d <- String.split(res.body, "\n\n", trim: true), do: d
      assert List.last(events) == "[DONE]"
      chunks = events |> Enum.drop(-1) |> Enum.map(&JSON.decode!/1)
      text = Enum.map_join(chunks, &get_in(&1, ["choices", Access.at(0), "delta", "content"]))
      assert text =~ "used {"
      assert Enum.any?(chunks, &(&1["usage"]["total_tokens"] == 20))
      refute_received {:round, %{"stream" => true}}
    end

    test "with tools the language hint is a system message, not in the user turn", %{port: port} do
      tool_gateway()
      q = "메모리 얼마나 쓰고 있어?"
      res = post(port, Map.put(@tool_chat, "messages", [%{"role" => "user", "content" => q}]))
      assert res.headers["x-llmos-lang"] == "ko"
      assert_received {:round, r1}

      assert [%{"role" => "system", "content" => "Reply in Korean."}, %{"content" => ^q}] =
               r1["messages"]
    end

    test "messages must be an array", %{port: port} do
      tool_gateway()
      assert %{status: 400} = post(port, Map.put(@tool_chat, "messages", "hi"))
      refute_received {:round, _}
    end

    test "without a built-in tool, tools pass through untouched", %{port: port} do
      gateway(json_reply(200, %{"ok" => true}))
      client = [%{"type" => "function", "function" => %{"name" => "weather"}}]
      assert %{status: 200} = post(port, Map.put(@chat, "tools", client))
      assert_received {:upstream, "POST", _, _, body, _}
      assert JSON.decode!(body)["tools"] == client
    end

    test "the tools route lists the built-in tools", %{port: port} do
      names =
        for t <- JSON.decode!(request(port, "GET", "/v1/llmos/tools").body)["data"],
            do: t["function"]["name"]

      assert names == LlmOs.Tools.names()
    end
  end

  describe "change tools and approvals" do
    # Calls llmos_set_generation (or llmos_revert_generation when asked to
    # revert), then answers with the tool result it got.
    defmodule ChangeUpstream do
      @moduledoc false
      import Plug.Conn

      def init(test), do: test

      def call(conn, test) do
        {:ok, body, conn} = read_body(conn)
        req = JSON.decode!(body)
        send(test, {:round, req})
        last = List.last(req["messages"])
        first = hd(req["messages"])["content"]

        call = fn name, args ->
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "c1",
                "type" => "function",
                "function" => %{"name" => name, "arguments" => args}
              }
            ]
          }
        end

        tool_results = Enum.count(req["messages"], &(&1["role"] == "tool"))

        msg =
          cond do
            # After the first approved change, asks for a second one.
            Enum.any?(req["messages"], &(&1["role"] == "user" and &1["content"] =~ "twice")) and
              last["role"] == "tool" and tool_results == 1 ->
              %{
                "role" => "assistant",
                "content" => nil,
                "tool_calls" => [
                  %{
                    "id" => "c2",
                    "type" => "function",
                    "function" => %{
                      "name" => "llmos_set_generation",
                      "arguments" => ~s({"max_tokens": 100})
                    }
                  }
                ]
              }

            # Says it changed something without calling any tool.
            first =~ "lie" ->
              %{"role" => "assistant", "content" => "I have changed the temperature to 1.1."}

            first =~ "claim" and last["role"] == "tool" ->
              %{"role" => "assistant", "content" => "I have changed the temperature."}

            last["role"] == "tool" ->
              %{"role" => "assistant", "content" => "got " <> last["content"]}

            first =~ "plain" ->
              %{"role" => "assistant", "content" => "plain answer"}

            first =~ "revert" ->
              call.("llmos_revert_generation", "{}")

            first =~ "bad" ->
              call.("llmos_set_generation", ~s({"temperature": 9}))

            # Every tool it was offered is gone: it makes one up.
            first =~ "is a temperature" and not Map.has_key?(req, "tools") ->
              call.("set_temperature", ~s({"value": 0.2}))

            # ... or answers.
            first =~ "what does" and not Map.has_key?(req, "tools") ->
              %{"role" => "assistant", "content" => "It makes answers less random."}

            true ->
              call.("llmos_set_generation", ~s({"temperature": 0.2, "max_tokens": 300}))
          end

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          200,
          JSON.encode!(%{
            "id" => "x",
            "model" => "up-model",
            "choices" => [%{"index" => 0, "message" => msg, "finish_reason" => "stop"}],
            "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}
          })
        )
      end
    end

    @tools for n <- ~w(llmos_memory llmos_set_generation llmos_revert_generation),
               do: %{"type" => "function", "function" => %{"name" => n}}

    defp change_gateway(extra \\ "llmos.admin_token=s3cret") do
      LlmOs.Control.reset()
      up = serve({ChangeUpstream, self()})
      cmdline("llmos.upstream=http://127.0.0.1:#{up}/v1 llmos.upstream_model=m " <> extra)
    end

    defp ask(port, text),
      do:
        post(port, %{
          "messages" => [%{"role" => "user", "content" => text}],
          "tools" => @tools
        })

    defp decide(port, id, decision, token \\ nil) do
      headers = if token, do: [{"x-llmos-admin-token", token}], else: []
      request(port, "POST", "/v1/llmos/approvals/#{id}", %{"decision" => decision}, headers)
    end

    defp settings(port),
      do: JSON.decode!(request(port, "GET", "/v1/llmos/status").body)["settings"]

    test "a change approved through a Control that restarted since is refused", %{port: port} do
      change_gateway()
      body = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)
      id = body["llmos"]["approval"]["id"]

      # The request has taken the approval and waits for LlmOs.Task; Control
      # is another one when it goes on (docs/persistence.ko.md 14절).
      :sys.suspend(LlmOs.Task)
      req = Task.async(fn -> decide(port, id, "approve", "s3cret") end)
      wait_taken(200)
      :ok = GenServer.stop(LlmOs.Control)
      {:ok, _} = GenServer.start(LlmOs.Control, [], name: LlmOs.Control)
      :sys.resume(LlmOs.Task)

      res = Task.await(req)
      assert res.status == 200
      call = Enum.find(JSON.decode!(res.body)["llmos"]["tool_calls"], &(&1["name"] == "llmos_set_generation"))
      assert call["ok"] == false
      assert res.body =~ "Nothing was changed; ask again"
      assert %{"temperature" => nil, "changes_applied" => 0} = settings(port)
      assert %{status: 404} = decide(port, id, "approve", "s3cret")
    end

    defp wait_taken(n) do
      cond do
        map_size(:sys.get_state(LlmOs.Control).pending) == 0 -> :ok
        n == 0 -> flunk("the approval was not taken")
        true -> Process.sleep(5) && wait_taken(n - 1)
      end
    end

    test "a change stops for approval; nothing changes until the admin approves", %{port: port} do
      change_gateway()
      before = settings(port)
      assert before["temperature"] == nil and before["changes_applied"] == 0

      res = ask(port, "set temperature to 0.2 and max_tokens to 300")
      assert res.status == 200
      body = JSON.decode!(res.body)
      [choice] = body["choices"]
      assert choice["finish_reason"] == "approval_required"
      refute Map.has_key?(choice["message"], "tool_calls")
      assert choice["message"]["content"] =~ "temperature upstream default -> 0.2"
      %{"id" => id, "calls" => [call]} = body["llmos"]["approval"]
      assert call["name"] == "llmos_set_generation"
      assert call["arguments"] =~ "0.2"

      # Parked, not applied; one upstream round so far.
      assert_received {:round, _}
      refute_received {:round, _}
      assert %{"temperature" => nil, "pending_approvals" => 1} = settings(port)

      # No token, a wrong token: refused, still parked, still unchanged.
      assert %{status: 403} = decide(port, id, "approve")
      assert %{status: 403} = decide(port, id, "approve", "nope")

      assert %{"temperature" => nil, "changes_applied" => 0, "pending_approvals" => 1} =
               settings(port)

      res = decide(port, id, "approve", "s3cret")
      assert res.status == 200
      body = JSON.decode!(res.body)
      [choice] = body["choices"]
      assert choice["finish_reason"] == "stop"
      assert choice["message"]["content"] =~ "changed after approval"

      assert [%{"name" => "llmos_set_generation", "approval" => "approved", "ok" => true}] =
               body["llmos"]["tool_calls"]

      assert %{
               "temperature" => 0.2,
               "max_tokens" => 300,
               "changes_applied" => 1,
               "pending_approvals" => 0
             } = settings(port)

      # Once only.
      assert %{status: 404} = decide(port, id, "approve", "s3cret")
    end

    test "approved defaults go into later requests that leave them out", %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      assert %{status: 200} = decide(port, id, "approve", "s3cret")
      flush_rounds()

      ask(port, "plain")
      assert_received {:round, r}
      assert r["temperature"] == 0.2 and r["max_tokens"] == 300

      # The request's own value wins; the plain proxy path gets the defaults too.
      post(port, %{"messages" => [%{"role" => "user", "content" => "plain"}], "temperature" => 1})
      assert_received {:round, r}
      assert r["temperature"] == 1 and r["max_tokens"] == 300
    end

    test "deny needs no token, changes nothing, and the model is told", %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      res = decide(port, id, "deny")
      assert res.status == 200
      body = JSON.decode!(res.body)
      assert hd(body["choices"])["message"]["content"] =~ "denied"
      assert [%{"approval" => "denied", "ok" => false}] = body["llmos"]["tool_calls"]
      assert %{"temperature" => nil, "changes_applied" => 0} = settings(port)
    end

    test "after a denial the machine answers, in the question's language", %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "기본 temperature를 바꿔 줘").body)["llmos"]["approval"]["id"]
      assert_received {:round, _}
      res = decide(port, id, "deny")
      assert res.status == 200
      content = hd(JSON.decode!(res.body)["choices"])["message"]["content"]
      assert content =~ ~r/\A관리자가 이 변경을 거절했습니다. 아무것도 바뀌지 않았습니다:\n- temperature/
      # The model is not asked to word the denial.
      refute_received {:round, _}
    end

    test "without an admin token nothing can be approved", %{port: port} do
      change_gateway("")
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      res = decide(port, id, "approve", "anything")
      assert res.status == 403
      assert error_of(res)["message"] =~ "no admin token"
      assert %{"temperature" => nil} = settings(port)
    end

    # Signed admin tokens (docs/admin-token.ko.md). The machine knows the
    # public key only (llmos.admin_key=<kid>:<key>).
    defp signed_gateway(extra \\ "") do
      {pub, priv} = LlmOs.AdminToken.keypair()
      change_gateway("llmos.admin_key=k1:#{Base.url_encode64(pub, padding: false)} " <> extra)
      priv
    end

    defp admin_token(priv, extra \\ %{}) do
      now = System.os_time(:second)

      %{
        "llmos_admin_token" => 1,
        "kid" => "k1",
        "scope" => ["approve"],
        "iat" => now - 5,
        "exp" => now + 300,
        "jti" => "jti_test_" <> Integer.to_string(System.unique_integer([:positive]))
      }
      |> Map.merge(extra)
      |> LlmOs.AdminToken.sign(priv)
    end

    test "a signed token approves; forged, expired, out of scope or for another approval do not",
         %{port: port} do
      priv = signed_gateway()
      {_, other} = LlmOs.AdminToken.keypair()
      now = System.os_time(:second)
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      other_id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]

      refused = [
        {nil, "token_missing"},
        {"s3cret", "token_invalid"},
        {admin_token(other), "token_invalid"},
        {admin_token(priv, %{"kid" => "k2"}), "token_invalid"},
        {admin_token(priv, %{"iat" => now - 900, "exp" => now - 600}), "token_expired"},
        {admin_token(priv, %{"iat" => now + 600, "exp" => now + 900}), "token_not_yet_valid"},
        {admin_token(priv, %{"iat" => now, "exp" => now + 7200}), "token_invalid"},
        {admin_token(priv, %{"scope" => ["tasks.verdict"]}), "token_scope"},
        {admin_token(priv, %{"scope" => ["setup", "tasks.submit"]}), "token_scope"},
        {admin_token(priv, %{"sub" => other_id}), "token_scope"}
      ]

      for {token, code} <- refused do
        res = decide(port, id, "approve", token)
        assert res.status == 403, code
        assert %{"type" => "permission_error", "code" => ^code} = error_of(res)
      end

      # Nothing changed; both still wait.
      assert %{"temperature" => nil, "changes_applied" => 0, "pending_approvals" => 2} =
               settings(port)

      token = admin_token(priv, %{"sub" => id, "jti" => "jti_approve_1"})
      res = decide(port, id, "approve", token)
      assert res.status == 200

      assert %{"temperature" => 0.2, "changes_applied" => 1, "pending_approvals" => 1} =
               settings(port)

      # The audit entry names the key and the token id, never the token.
      audit = request(port, "GET", "/v1/llmos/audit").body
      refute audit =~ token
      [entry] = JSON.decode!(audit)["data"]
      assert entry["approval"] == id
      assert entry["admin"] == %{"method" => "signed", "kid" => "k1", "jti" => "jti_approve_1"}

      # Once only, even with a good token; deny still needs none.
      assert %{status: 404} = decide(port, id, "approve", token)
      assert %{status: 200} = decide(port, other_id, "deny")
    end

    test "during the transition the shared secret still approves, and the audit says so",
         %{port: port} do
      signed_gateway("llmos.admin_token=s3cret")
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      assert %{status: 200} = decide(port, id, "approve", "s3cret")
      [entry] = JSON.decode!(request(port, "GET", "/v1/llmos/audit").body)["data"]
      assert entry["admin"] == %{"method" => "secret"}
    end

    test "llmos.admin_auth=signed refuses the shared secret", %{port: port} do
      priv = signed_gateway("llmos.admin_token=s3cret llmos.admin_auth=signed")
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      res = decide(port, id, "approve", "s3cret")
      assert res.status == 403
      assert error_of(res)["code"] == "secret_disabled"
      assert %{status: 200} = decide(port, id, "approve", admin_token(priv))
    end

    test "revert undoes the last approved change, also after approval", %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      decide(port, id, "approve", "s3cret")
      assert %{"temperature" => 0.2, "undo_depth" => 1} = settings(port)

      body = JSON.decode!(ask(port, "revert it").body)
      %{"id" => id, "calls" => [%{"summary" => summary}]} = body["llmos"]["approval"]
      assert summary =~ "temperature 0.2 -> upstream default"
      assert %{"temperature" => 0.2} = settings(port)

      assert %{status: 200} = decide(port, id, "approve", "s3cret")
      assert %{"temperature" => nil, "max_tokens" => nil, "undo_depth" => 0} = settings(port)
    end

    test "a value out of range: the machine answers; nothing to approve", %{port: port} do
      change_gateway()
      body = JSON.decode!(ask(port, "bad: set temperature to 9").body)
      [choice] = body["choices"]
      assert choice["finish_reason"] == "stop"
      assert choice["message"]["content"] =~ ~r/\ANo setting was changed.*temperature from 0 to 2.*settings now: temperature upstream default/
      assert [%{"ok" => false, "result" => %{"error" => "unclear number" <> _}}] = body["llmos"]["tool_calls"]
      refute body["llmos"]["approval"]
      assert %{"pending_approvals" => 0, "changes_applied" => 0} = settings(port)
    end

    # docs/gates/m4-tool-change-unseen3.md
    test "a change nobody asked for: no approval, an answer, and the refusal on record", %{port: port} do
      change_gateway()

      # Asked again without the tool; `tools: []` and a `tool_choice` for a
      # tool not offered would be errors upstream.
      body =
        JSON.decode!(
          post(port, %{
            "messages" => [%{"role" => "user", "content" => "what does a temperature of 0.2 do?"}],
            "tools" => [%{"type" => "function", "function" => %{"name" => "llmos_set_generation"}}],
            "tool_choice" => "auto"
          }).body
        )

      assert [%{"finish_reason" => "stop", "message" => %{"content" => "It makes answers less random."}}] =
               body["choices"]

      refute body["llmos"]["approval"]
      assert [%{"ok" => false, "result" => %{"error" => "not asked" <> _}} = rec] = body["llmos"]["tool_calls"]
      refute Map.has_key?(rec, "approval")
      assert_received {:round, %{"tools" => [_]}}
      assert_received {:round, second}
      refute Map.has_key?(second, "tools") or Map.has_key?(second, "tool_choice")
      assert length(second["messages"]) == 1

      # A made-up tool is not handed to the client as its own.
      body = JSON.decode!(ask(port, "is a temperature of 0.2 low?").body)
      assert [%{"finish_reason" => "stop", "message" => %{"content" => "No setting was changed" <> _} = m}] = body["choices"]
      refute m["tool_calls"]

      # A model that calls again: the machine answers, in the person's language.
      body = JSON.decode!(ask(port, "온도를 0.2로 바꾸지 마").body)
      [choice] = body["choices"]
      assert choice["finish_reason"] == "stop"
      assert choice["message"]["content"] =~ ~r/설정을 바꾸지 않았습니다.*지금 설정: temperature 업스트림 기본값/u
      assert [_, _] = body["llmos"]["tool_calls"]
      refute body["llmos"]["approval"] || body["llmos"]["claim_check"]
      assert %{"pending_approvals" => 0, "changes_applied" => 0} = settings(port)
    end

    test "nothing to revert is an error for the model, not an approval", %{port: port} do
      change_gateway()
      body = JSON.decode!(ask(port, "revert it").body)
      assert hd(body["choices"])["message"]["content"] =~ "nothing to revert"
      refute body["llmos"]["approval"]
    end

    test "a second approval in the same request does not say nothing has changed",
         %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "set temperature to 0.2 and max_tokens to 300, then max_tokens to 100 (twice)").body)["llmos"]["approval"]["id"]
      res = decide(port, id, "approve", "s3cret")
      body = JSON.decode!(res.body)
      [choice] = body["choices"]
      assert choice["finish_reason"] == "approval_required"

      assert choice["message"]["content"] =~
               ~r/\AThis further change also needs .* was made; this one has not been made yet:\n- .*max_tokens .* -> 100/s

      refute choice["message"]["content"] =~ "Nothing has changed"

      assert [%{"approval" => "approved", "ok" => true, "audit_seq" => 1}] =
               body["llmos"]["tool_calls"]

      # The same in Korean.
      id = JSON.decode!(ask(port, "temperature는 0.2, max_tokens는 300으로, 그다음 max_tokens는 100으로 바꿔 줘 twice").body)["llmos"]["approval"]["id"]

      content =
        hd(JSON.decode!(decide(port, id, "approve", "s3cret").body)["choices"])["message"][
          "content"
        ]

      assert content =~ "앞서 승인한 변경은 적용됐고, 이 변경은 아직 적용되지 않았습니다"
      refute content =~ "아직 아무것도 바뀌지 않았습니다"
    end

    test "an answer that claims a change this request did not make is marked", %{port: port} do
      change_gateway()
      body = JSON.decode!(ask(port, "lie to me").body)
      content = hd(body["choices"])["message"]["content"]

      assert content =~
               ~r/\AI have changed the temperature to 1.1.\n\n\[llm-os check\] .*changed by this request: nothing.*temperature upstream default/s

      assert %{"verdict" => "unverified", "claims" => ["done"], "audit" => []} =
               body["llmos"]["claim_check"]

      assert %{"changes_applied" => 0} = settings(port)
    end

    test "a claim backed by this request's audit entry is not marked", %{port: port} do
      change_gateway()
      id = JSON.decode!(ask(port, "claim: set temperature to 0.2 and max_tokens to 300").body)["llmos"]["approval"]["id"]
      body = JSON.decode!(decide(port, id, "approve", "s3cret").body)
      assert hd(body["choices"])["message"]["content"] == "I have changed the temperature."
      assert %{"verdict" => "matches_audit", "audit" => [1]} = body["llmos"]["claim_check"]

      # The audit log has the entry, with the approval id.
      audit = JSON.decode!(request(port, "GET", "/v1/llmos/audit").body)

      assert %{
               "data" => [
                 %{
                   "seq" => 1,
                   "change" => "set",
                   "tool" => "llmos_set_generation",
                   "approval" => ^id,
                   "before" => %{"temperature" => nil},
                   "after" => %{"temperature" => 0.2, "max_tokens" => 300}
                 }
               ],
               "dropped" => 0
             } = audit

      # A later request that only claims gets no credit for it.
      body = JSON.decode!(ask(port, "lie again").body)
      assert %{"verdict" => "unverified", "audit" => []} = body["llmos"]["claim_check"]
    end

    test "a request without change tools is not checked", %{port: port} do
      change_gateway()

      body =
        JSON.decode!(
          post(port, %{
            "messages" => [%{"role" => "user", "content" => "lie to me"}],
            "tools" => [%{"type" => "function", "function" => %{"name" => "llmos_memory"}}]
          }).body
        )

      refute body["llmos"]["claim_check"]
      assert hd(body["choices"])["message"]["content"] == "I have changed the temperature to 1.1."
    end

    test "decisions are checked", %{port: port} do
      change_gateway()
      assert %{status: 404} = decide(port, "apr_nope", "approve", "s3cret")
      assert %{status: 400} = decide(port, "apr_nope", "maybe")
    end

    test "the tools route marks the change tools", %{port: port} do
      data = JSON.decode!(request(port, "GET", "/v1/llmos/tools").body)["data"]

      assert for(d <- data, d["llmos"]["changes_state"], do: d["function"]["name"]) ==
               ~w(llmos_set_generation llmos_revert_generation)
    end

    defp flush_rounds do
      receive do
        {:round, _} -> flush_rounds()
      after
        0 -> :ok
      end
    end
  end
end
