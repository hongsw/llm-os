defmodule LlmOs.EngineTest do
  # The real Engine over a stand-in for the static NIF: the queue, cancelling,
  # a requester that dies, errors from the native thread, a model that does
  # not load. `LlmOs.Native` is replaced for the test and loaded again after
  # it, so nothing in the product knows. What the C++ side does with the calls
  # is not tested here (scripts/smoke-test.py).
  use ExUnit.Case
  import ExUnit.{CaptureIO, CaptureLog}

  alias LlmOs.Engine

  # Tells the test about every call; the answer to `llama_load` and to each
  # `llama_generate` is what the test put there.
  @fake """
  defmodule LlmOs.Native do
    def loaded?, do: true
    def load_result, do: :ok
    def info, do: [{"llama", "true"}]
    def llama_count_tokens(_, text), do: byte_size(text)

    def llama_load(path, _ctx, _threads, _mode) do
      send(:engine_test, {:load, self(), path})
      receive do: ({:loaded, r} -> r)
    end

    def llama_generate(_m, engine, id, prompt, _, _, _, _, _, _, _) do
      r = Agent.get_and_update(:engine_test_starts, fn [h | t] -> {h, t}; [] -> {{:ok, :ok}, []} end)
      send(:engine_test, {:start, engine, id, prompt, r})
      r
    end

    def llama_cancel(_), do: send(:engine_test, :native_cancel)
  end
  """
  @stats [prompt_tokens: 4.0, reused_tokens: 0.0, completion_tokens: 3.0, prompt_ms: 2.0, gen_ms: 1.0]

  setup do
    old = System.get_env("KERNEL_CMDLINE")
    model = Path.join(System.tmp_dir!(), "llmos-engine-#{System.unique_integer([:positive])}.gguf")
    File.write!(model, "")
    System.put_env("KERNEL_CMDLINE", "llmos.model=#{model} llmos.queue=2")
    Process.register(self(), :engine_test)
    start_supervised!(%{id: :starts, start: {Agent, :start_link, [fn -> [] end, [name: :engine_test_starts]]}})
    {_, beam, file} = :code.get_object_code(LlmOs.Native)
    capture_io(:stderr, fn -> Code.compile_string(@fake) end)

    on_exit(fn ->
      :code.purge(LlmOs.Native)
      {:module, _} = :code.load_binary(LlmOs.Native, file, beam)
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
      File.rm(model)
    end)

    %{model: model}
  end

  defp start do
    # The boot lines ("LLMOS model_ready ...") go to the group leader.
    {:ok, io} = StringIO.open("")
    start_supervised!(%{id: Engine, start: {__MODULE__, :start_engine, [io]}})
    assert_receive {:load, loader, path}
    {loader, path}
  end

  def start_engine(io) do
    Process.group_leader(self(), io)
    Engine.start_link([])
  end

  defp ready do
    {loader, _} = start()
    send(loader, {:loaded, {:ok, {:model, [{"name", "fake"}]}}})
    assert Engine.await_ready() == :ready
  end

  defp starts(list), do: Agent.update(:engine_test_starts, fn _ -> list end)
  defp done(id, reason \\ :stop), do: send(Engine, {:llmos_done, id, reason, @stats})

  # A request from a process of its own, as each HTTP request is.
  defp request(prompt) do
    test = self()

    pid =
      spawn(fn ->
        send(test, {:asked, self(), Engine.generate(prompt)})
        Process.sleep(:infinity)
      end)

    assert_receive {:asked, ^pid, {:ok, ref, _}}
    {pid, ref}
  end

  test "while the model loads a request is refused, not queued; then the file asked for is ready", %{model: model} do
    {loader, path} = start()
    assert path == model
    assert Engine.generate("a") == {:error, :model_loading}
    assert %{status: "loading", busy: false, queued: 0} = Engine.status()
    send(loader, {:loaded, {:ok, {:model, [{"name", "fake"}]}}})
    assert Engine.await_ready() == :ready
    assert %{status: "ready", error: nil} = Engine.status()
  end

  test "a model that does not load: whoever waits is told why, and so is every request" do
    {loader, _} = start()
    waiting = Task.async(fn -> Engine.await_ready() end)
    refute Task.yield(waiting, 20)

    log =
      capture_log(fn ->
        send(loader, {:loaded, {:error, "bad magic"}})
        assert Task.await(waiting) == {:error, "bad magic"}
      end)

    assert log =~ "bad magic"
    assert Engine.generate("a") == {:error, {:model_unavailable, "bad magic"}}
    assert %{status: "error", error: "bad magic"} = Engine.status()
  end

  test "one at a time, in order; tokens go to the one who asked; a full queue refuses" do
    ready()
    assert {:ok, a, %{position: 0, estimated_wait_ms: 0}} = Engine.generate("a")
    assert {:ok, b, %{position: 1}} = Engine.generate("b")
    assert {:ok, _c, %{position: 2}} = Engine.generate("c")
    assert Engine.generate("d") == {:error, {:queue_full, 2}}
    assert_receive {:start, _, id_a, "a", _}
    refute_received {:start, _, _, "b", _}

    send(Engine, {:llmos_token, id_a, "hi"})
    done(id_a)
    assert_receive {:llmos, ^a, {:token, "hi"}}
    assert_receive {:llmos, ^a, {:done, :stop, %{"completion_tokens" => 3.0}}}
    assert_receive {:start, _, id_b, "b", _}

    # Late messages of the one before are nobody's.
    send(Engine, {:llmos_token, id_a, "late"})
    done(id_b, :length)
    assert_receive {:llmos, ^b, {:done, :length, _}}
    refute_received {:llmos, _, {:token, "late"}}
    assert_receive {:start, _, _, "c", _}
    assert %{totals: %{requests: 2, completion_tokens: 6}} = Engine.status()
  end

  test "cancel stops the one that runs, and only takes a waiting one out" do
    ready()
    {:ok, a, _} = Engine.generate("a")
    {:ok, b, _} = Engine.generate("b")
    {:ok, _c, _} = Engine.generate("c")
    assert_receive {:start, _, id_a, "a", _}

    Engine.cancel(b)
    assert %{busy: true, queued: 1} = Engine.status()
    refute_received :native_cancel

    Engine.cancel(a)
    assert_receive :native_cancel
    # The native thread says when it has stopped; nothing else starts before.
    assert %{busy: true} = Engine.status()
    refute_received {:start, _, _, "c", _}
    done(id_a, :cancelled)
    assert_receive {:llmos, ^a, {:done, :cancelled, _}}
    assert_receive {:start, _, _, "c", _}
    refute_received {:start, _, _, "b", _}
  end

  test "a requester that dies: its generation is cancelled, its place in the queue is free" do
    ready()
    {running, _} = request("a")
    {waiting, _} = request("b")
    {:ok, _, _} = Engine.generate("c")
    assert_receive {:start, _, id_a, "a", _}

    for pid <- [waiting, running] do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
    end

    assert_receive :native_cancel
    assert %{busy: true, queued: 1} = Engine.status()
    done(id_a, :cancelled)
    assert_receive {:start, _, _, "c", _}
  end

  test "an error of the native thread reaches the requester, and the next one runs" do
    ready()
    {:ok, a, _} = Engine.generate("a")
    {:ok, b, _} = Engine.generate("b")
    assert_receive {:start, _, id_a, "a", _}

    log =
      capture_log(fn ->
        send(Engine, {:llmos_error, id_a, "decode failed"})
        assert_receive {:llmos, ^a, {:error, "decode failed"}}
        assert_receive {:start, _, id_b, "b", _}
        done(id_b)
        assert_receive {:llmos, ^b, {:done, :stop, _}}
      end)

    assert log =~ "decode failed"
    assert %{status: "ready", busy: false, queued: 0} = Engine.status()
  end

  test "busy: the same request is tried again and keeps its place; another refusal is its error" do
    ready()
    starts([{:error, :busy}, {:error, :busy}, {:ok, :ok}, {:error, :no_memory}])
    {:ok, a, _} = Engine.generate("a")
    {:ok, b, _} = Engine.generate("b")
    assert_receive {:start, _, id, "a", {:error, :busy}}
    assert_receive {:start, _, ^id, "a", {:error, :busy}}, 500
    assert_receive {:start, _, ^id, "a", {:ok, :ok}}, 500
    refute_received {:start, _, _, "b", _}
    done(id)
    assert_receive {:llmos, ^a, {:done, :stop, _}}
    assert_receive {:llmos, ^b, {:error, "could not start generation: :no_memory"}}
    assert %{busy: false, queued: 0} = Engine.status()
  end
end
