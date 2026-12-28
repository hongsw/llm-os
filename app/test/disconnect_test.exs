defmodule LlmOs.DisconnectTest do
  # A client that closes its connection while nothing is being written to it:
  # its request waits in the queue, or its prompt is being processed
  # (docs/gates/exp2-barge-in.md). Real sockets, as the router runs in Bandit;
  # the engine is a stand-in that never answers until told to, except in the
  # queue test.
  use ExUnit.Case

  defmodule SlowEngine do
    @moduledoc false
    use GenServer
    def start_link(test), do: GenServer.start_link(__MODULE__, test, name: LlmOs.Engine)
    def init(test), do: {:ok, test}

    def handle_call(:status, _from, test),
      do: {:reply, %{status: "ready", error: nil, model: %{"name" => "slow"}}, test}

    def handle_call({:generate, _prompt, _opts, pid}, _from, test) do
      ref = make_ref()
      send(test, {:generate, ref, pid})
      {:reply, {:ok, ref, %{position: 0, estimated_wait_ms: 0}}, test}
    end

    def handle_cast({:cancel, ref}, test) do
      send(test, {:cancel, ref})
      {:noreply, test}
    end
  end

  defmodule Home do
    @moduledoc false
    # The home screen's requests, without a token in each of them here.
    @behaviour Plug
    def init(opts), do: LlmOs.Display.Local.init(opts)

    def call(conn, opts) do
      token = LlmOs.AppToken.issue("home", :screen)
      conn |> Plug.Conn.put_req_header("authorization", "Bearer " <> token) |> LlmOs.Display.Local.call(opts)
    end
  end

  @soon 1_000
  @token "disconnect-token"
  @stats %{"prompt_tokens" => 3, "completion_tokens" => 1}

  setup do
    old = System.get_env("KERNEL_CMDLINE")
    System.put_env("KERNEL_CMDLINE", "llmos.admin_token=#{@token}")
    LlmOs.Control.reset()

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
      LlmOs.Control.reset()
    end)

    :ok
  end

  defp slow_engine(_), do: %{engine: start_supervised!({SlowEngine, self()})}

  defp serve(plug, opts) do
    spec =
      {Bandit,
       [plug: plug, port: 0, startup_log: false, thousand_island_options: [shutdown_timeout: 50]] ++ opts}

    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, addr} = ThousandIsland.listener_info(pid)
    addr
  end

  # The network port, or the Unix socket the Flutter screen uses.
  defp connect(:tcp) do
    {_, port} = serve(LlmOs.Router, ip: {127, 0, 0, 1})
    dial({127, 0, 0, 1}, port)
  end

  defp connect(:unix) do
    path = Path.join(System.tmp_dir!(), "llmos-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    serve(__MODULE__.Home, ip: {:local, path})
    dial({:local, path}, 0)
  end

  defp dial(host, port) do
    {:ok, s} = :gen_tcp.connect(host, port, [:binary, active: false])
    s
  end

  defp post(path, body, headers \\ "") do
    body = JSON.encode!(body)
    "POST #{path} HTTP/1.1\r\nhost: x\r\n#{headers}content-length: #{byte_size(body)}\r\n\r\n#{body}"
  end

  defp chat(extra, text \\ "hi"),
    do: post("/v1/chat/completions", Map.merge(%{messages: [%{role: "user", content: text}]}, extra))

  defp answer(ref, pid, text) do
    send(pid, {:llmos, ref, {:token, text}})
    send(pid, {:llmos, ref, {:done, :stop, @stats}})
  end

  # Reads until `text` has come.
  defp read_until(s, text, acc \\ "") do
    if acc =~ text do
      acc
    else
      {:ok, more} = :gen_tcp.recv(s, 0, 2_000)
      read_until(s, text, acc <> more)
    end
  end

  # Until the connection's process listens: closing before that is the easier case.
  defp waiting(pid) do
    case Process.info(pid, :status) do
      {:status, :waiting} -> :ok
      _ -> Process.sleep(5) && waiting(pid)
    end
  end

  for where <- [:tcp, :unix], stream <- [true, false] do
    @tag where: where, stream: stream
    test "#{where}, stream #{stream}: a close before the first token cancels", ctx do
      slow_engine(ctx)
      s = connect(ctx.where)
      :ok = :gen_tcp.send(s, chat(%{stream: ctx.stream}))
      assert_receive {:generate, ref, pid}, @soon
      if ctx.stream, do: read_until(s, "assistant")
      waiting(pid)
      refute_received {:cancel, _}
      mon = Process.monitor(pid)

      :gen_tcp.close(s)
      assert_receive {:cancel, ^ref}, @soon
      # The connection's process goes too, without waiting for a read timeout.
      assert_receive {:DOWN, ^mon, :process, _, _}, @soon
    end
  end

  test "a close between two tokens cancels without another token" do
    slow_engine(nil)
    s = connect(:tcp)
    :ok = :gen_tcp.send(s, chat(%{stream: true}))
    assert_receive {:generate, ref, pid}, @soon
    send(pid, {:llmos, ref, {:token, "one"}})
    read_until(s, "one")
    :gen_tcp.close(s)
    assert_receive {:cancel, ^ref}, @soon
  end

  test "a tool loop stops: the round that waits is cancelled, no other starts" do
    slow_engine(nil)
    s = connect(:tcp)
    tools = [%{type: "function", function: %{name: "llmos_memory"}}]
    :ok = :gen_tcp.send(s, chat(%{tools: tools, stream: true}, "memory?"))
    assert_receive {:generate, first, pid}, @soon
    answer(first, pid, ~s(<tool_call>\n{"name": "llmos_memory", "arguments": {}}\n</tool_call>))
    assert_receive {:generate, second, ^pid}, @soon
    waiting(pid)
    :gen_tcp.close(s)
    assert_receive {:cancel, ^second}, @soon
    refute_receive {:generate, _, _}, 100
  end

  test "after an approval it is the approving client that counts" do
    slow_engine(nil)
    asking = connect(:tcp)
    tools = [%{type: "function", function: %{name: "llmos_set_generation"}}]
    :ok = :gen_tcp.send(asking, chat(%{tools: tools}, "Set the temperature to 0.2."))
    assert_receive {:generate, ref, pid}, @soon
    answer(ref, pid, ~s(<tool_call>\n{"name": "llmos_set_generation", "arguments": {"temperature": 0.2}}\n</tool_call>))
    [_, id] = Regex.run(~r{/v1/llmos/approvals/([\w-]+)}, read_until(asking, "/v1/llmos/approvals/") <> "\"")

    approving = connect(:tcp)
    path = "/v1/llmos/approvals/#{id}"
    :ok = :gen_tcp.send(approving, post(path, %{decision: "approve"}, "x-llmos-admin-token: #{@token}\r\n"))
    assert_receive {:generate, ref, pid}, @soon
    waiting(pid)
    :gen_tcp.close(asking)
    refute_receive {:cancel, _}, 100
    :gen_tcp.close(approving)
    assert_receive {:cancel, ^ref}, @soon
    # What was approved stays done.
    assert LlmOs.Control.effective()["temperature"] == 0.2
  end

  for where <- [:tcp, :unix] do
    @tag where: where
    test "#{where}: a silent client is not gone, and its connection stays usable", ctx do
      slow_engine(ctx)
      s = connect(ctx.where)

      for n <- 1..3, stream <- [true, false] do
        :ok = :gen_tcp.send(s, chat(%{stream: stream}))
        assert_receive {:generate, ref, pid}, @soon
        refute_receive {:cancel, _}, 150
        answer(ref, pid, "answer #{n}")
        assert read_until(s, if(stream, do: "[DONE]\n\n\r\n0\r\n\r\n", else: "llmos")) =~ "answer #{n}"
      end

      refute_received {:cancel, _}
    end
  end

  # The next request's bytes: with the first request, while it waits, and cut
  # in two so that Bandit has to read on from the socket.
  for {name, cut} <- [together: :together, whole: 0, "in two pieces": 40], where <- [:tcp, :unix] do
    @tag cut: cut, where: where
    test "#{where}: a pipelined request is kept, sent #{name}", ctx do
      slow_engine(ctx)
      s = connect(ctx.where)
      [a, b] = [chat(%{}, "first"), chat(%{}, "second")]

      if ctx.cut == :together do
        :ok = :gen_tcp.send(s, a <> b)
      else
        :ok = :gen_tcp.send(s, a)
      end

      assert_receive {:generate, first, pid}, @soon
      waiting(pid)

      rest =
        case ctx.cut do
          :together -> ""
          0 -> :gen_tcp.send(s, b) && ""
          n -> :gen_tcp.send(s, binary_part(b, 0, n)) && binary_part(b, n, byte_size(b) - n)
        end

      refute_receive {:cancel, _}, 100
      # The rest is on the socket already when the first one is answered.
      if rest != "", do: :ok = :gen_tcp.send(s, rest)
      Process.sleep(20)
      answer(first, pid, "answer one")
      assert_receive {:generate, second, ^pid}, @soon
      answer(second, pid, "answer two")
      assert read_until(s, "answer two") =~ "answer one"

      # And the connection is watched again.
      :ok = :gen_tcp.send(s, a)
      assert_receive {:generate, third, ^pid}, @soon
      :gen_tcp.close(s)
      assert_receive {:cancel, ^third}, @soon
    end
  end

  test "a queued request leaves the queue when its client goes; the others stay" do
    # The real Engine, with a generation that never ends in front.
    ExUnit.CaptureLog.capture_log(fn ->
      ExUnit.CaptureIO.capture_io(fn ->
        start_supervised!(LlmOs.Engine)
        LlmOs.Engine.status()
      end)
    end)

    running = %{ref: make_ref(), pid: self(), mon: make_ref(), id: 0, opts: %{}}

    :sys.replace_state(LlmOs.Engine, fn st ->
      %{st | status: :ready, backend: :llama, meta: %{"name" => "m"}, current: running}
    end)

    [a, b, c] = for _ <- 1..3, do: connect(:tcp)
    for {s, n} <- [{a, 1}, {b, 2}, {c, 3}] do
      :ok = :gen_tcp.send(s, chat(%{stream: rem(n, 2) == 1}))
      eventually(fn -> LlmOs.Engine.status().queued == n end)
    end

    [_, second, _] = queue()
    :gen_tcp.close(b)
    eventually(fn -> LlmOs.Engine.status().queued == 2 end)
    refute second in queue()
    :gen_tcp.close(a)
    eventually(fn -> LlmOs.Engine.status().queued == 1 end)
    Process.sleep(100)
    assert %{queued: 1, busy: true} = LlmOs.Engine.status()
  end

  defp queue, do: for(j <- :queue.to_list(:sys.get_state(LlmOs.Engine).queue), do: j.ref)

  defp eventually(f, tries \\ 100) do
    cond do
      f.() -> :ok
      tries == 0 -> flunk("did not happen within a second")
      true -> Process.sleep(10) && eventually(f, tries - 1)
    end
  end
end
