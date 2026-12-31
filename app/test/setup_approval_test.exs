defmodule LlmOs.SetupApprovalTest do
  @moduledoc """
  Approval and audit of where conversations go (docs/setup-approval.ko.md):
  who may change it, the audit entry before the change, the order of the
  writes, a power cut after each of them, and that the key appears nowhere.

  A reboot is played as in persistence_test.exs, plus forgetting what this
  boot keeps in memory.
  """
  use ExUnit.Case
  import ExUnit.{CaptureIO, CaptureLog}
  import Plug.Test

  alias LlmOs.{Console, Control, Schema, Setup, Store, Task, Upstream}

  @schema Path.expand("../priv/schemas/llmos-state.v1.schema.json", __DIR__)
  @a "http://127.0.0.1:1/v1"
  @b "http://127.0.0.1:2/v1"
  @key "sk-first-SECRET-aaaa"
  @key2 "sk-second-SECRET-bbbb"
  @unset %{"backend" => "builtin", "api_key" => "unset"}

  setup ctx do
    old = for v <- ["UNIAPP_DATA", "KERNEL_CMDLINE"], do: {v, System.get_env(v)}
    dir = Path.join(System.tmp_dir!(), "llmos-appr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    if ctx[:no_disk], do: System.delete_env("UNIAPP_DATA"), else: System.put_env("UNIAPP_DATA", dir)
    cmdline("llmos.admin_token=adm")
    # `apply_backend/0` starts and stops the engine under it.
    {:ok, sup} = Supervisor.start_link([], strategy: :one_for_one, name: LlmOs.Supervisor)
    Process.unlink(sup)
    reboot()

    on_exit(fn ->
      capture_log(fn -> Supervisor.stop(sup) end)
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      File.rm_rf!(dir)
      reboot()
    end)

    %{dir: dir}
  end

  defp cmdline(s), do: System.put_env("KERNEL_CMDLINE", s)

  defp reboot do
    for m <- [Task, Control, Store], Process.whereis(m), do: :ok = GenServer.stop(m)
    Setup.reload()
    Control.forget_boot()
    {:ok, _} = GenServer.start(Store, [], name: Store)
    {:ok, _} = GenServer.start(Control, [], name: Control)
    {:ok, _} = GenServer.start(Task, [], name: Task)
    :ok
  end

  defp entries, do: for(%{"change" => "setup"} = e <- Control.audit().entries, do: e)
  defp gw(url, key), do: %{"backend" => "gateway", "upstream" => url, "api_key" => key}

  defp post(body, opts) do
    c =
      conn(:post, "/v1/llmos/setup", JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    c = if opts[:token], do: Plug.Conn.put_req_header(c, "x-llmos-admin-token", opts[:token]), else: c
    c = if opts[:net], do: c, else: Plug.Conn.put_private(c, :llmos_local, true)
    c = LlmOs.Router.call(c, [])
    {c.status, JSON.decode!(c.resp_body)}
  end

  defp gateway(url, key \\ nil) do
    b = %{"backend" => "gateway", "upstream" => url, "model" => "m"}
    if key, do: Map.put(b, "api_key", key), else: b
  end

  # Address A with its key, set up by the administrator.
  defp at_a do
    assert {200, %{"saved" => true}} = post(gateway(@a, @key), token: "adm")
    assert Upstream.destination() == gw(@a, "set")
  end

  # What is in effect, and the files behind it.
  defp state do
    {Upstream.destination(), Setup.current(), File.read(Setup.key_path() || "/nonexistent")}
  end

  defp degrade(dir) do
    File.write!(Path.join(dir, "blocked"), "")
    Application.put_env(:llmos, :state_dir, Path.join(dir, "blocked/state"))
    capture_log(fn -> reboot() end)
    Application.delete_env(:llmos, :state_dir)
    assert Store.status().mode == :degraded
  end

  describe "who may (HTTP)" do
    test "a new address or key needs the token on the local socket too" do
      for body <- [gateway(@a), gateway(@a, @key)], net <- [true, false] do
        before = state()
        assert {403, %{"error" => %{"code" => "token_missing"}}} = post(body, net: net)
        assert {403, %{"error" => %{"code" => "token_invalid"}}} = post(body, net: net, token: "no")
        assert state() == before
      end

      assert entries() == []

      at_a()
      before = state()
      # The key alone: another, the same one, or none.
      for k <- [@key2, @key, ""] do
        assert {403, %{"error" => %{"code" => "token_missing"}}} = post(gateway(@a, k), [])
      end

      assert state() == before
      assert length(entries()) == 1
    end

    test "a machine without an administrator says so" do
      cmdline("")
      assert {403, %{"error" => %{"code" => "admin_key_missing"}}} = post(gateway(@a), [])
      assert Setup.current() == nil
      assert entries() == []
    end

    test "with the token: one entry, with before, after and the token's record" do
      at_a()

      assert [
               %{
                 "seq" => _,
                 "at" => _,
                 "setup" => %{
                   "before" => @unset,
                   "after" => after_,
                   "key_replaced" => true,
                   "authorized_by" => "admin"
                 },
                 "admin" => %{"method" => "secret"}
               }
             ] = entries()

      assert after_ == gw(@a, "set")

      # Another key for the same address: set -> set, told by key_replaced.
      assert {200, _} = post(gateway(@a, @key2), token: "adm", net: true)
      assert %{"setup" => c} = List.last(entries())
      assert {c["before"], c["after"], c["key_replaced"]} == {gw(@a, "set"), gw(@a, "set"), true}
      assert File.read!(Setup.key_path()) == @key2 <> "\n"

      # Deleting it.
      assert {200, _} = post(gateway(@a, ""), token: "adm")
      assert %{"setup" => c} = List.last(entries())
      assert {c["after"], c["key_replaced"]} == {gw(@a, "unset"), false}
      refute File.exists?(Setup.key_path())
    end

    test "back to built-in: local without a token, the network with one" do
      at_a()
      before = state()
      assert {403, _} = post(%{"backend" => "builtin"}, net: true)
      assert state() == before

      capture_log(fn -> assert {200, _} = post(%{"backend" => "builtin"}, []) end)
      assert %{"setup" => %{"authorized_by" => "local", "after" => @unset}} = e = List.last(entries())
      refute Map.has_key?(e, "admin")
      refute File.exists?(Setup.key_path())
    end

    test "what the Flutter screen sends needs no token and writes no entry", %{dir: dir} do
      # First screen: the built-in engine; the time zone.
      capture_log(fn -> assert {200, %{"saved" => true}} = post(%{"backend" => "builtin"}, []) end)
      assert {200, _} = post(%{"tz" => "Asia/Seoul"}, [])
      assert entries() == []

      # A saved gateway chosen again: the same address, no key.
      at_a()
      body = %{"backend" => "gateway", "upstream" => @a, "model" => "m2", "lang" => "ko", "tz" => "Asia/Seoul"}
      assert {200, %{"current" => %{"model" => "m2"}}} = post(body, [])
      assert length(entries()) == 1
      assert File.read!(Path.join(dir, "llmos/upstream_api_key")) == @key <> "\n"
    end

    test "an address with a secret in it is a 400 and is not repeated" do
      for u <- ["http://u:pw-SECRET@h/v1", "http://h/v1?k=pw-SECRET", "http://h/v1#pw-SECRET", "ftp://h"] do
        {status, body} = post(gateway(u), token: "adm")
        assert status == 400
        refute JSON.encode!(body) =~ "SECRET"
      end

      assert entries() == []
    end
  end

  describe "the key stays with its address" do
    test "a new address without a key starts without one" do
      at_a()
      assert {200, _} = post(gateway(@b), token: "adm")
      assert Upstream.destination() == gw(@b, "unset")
      refute File.exists?(Setup.key_path())
      assert %{"setup" => %{"key_replaced" => false}} = List.last(entries())

      # Nor does it come back with the old address.
      assert {200, _} = post(gateway(@a), token: "adm")
      assert Upstream.destination() == gw(@a, "unset")
    end

    test "a key file left by an older image is not used for a new address" do
      capture_log(fn -> assert {200, _} = post(%{"backend" => "builtin"}, []) end)
      File.write!(Setup.key_path(), "left-over\n")
      assert {200, _} = post(gateway(@a), token: "adm")
      assert Upstream.destination() == gw(@a, "unset")
    end

    test "llmos.upstream= gets the saved key only for the same address or a bare key file" do
      File.mkdir_p!(Path.dirname(Setup.key_path()))
      File.write!(Setup.key_path(), "from-volume\n")
      cmdline("llmos.upstream=#{@b}")
      assert Upstream.destination() == gw(@b, "set")

      cmdline("llmos.admin_token=adm")
      at_a()
      cmdline("llmos.upstream=#{@b}")
      assert Upstream.destination() == gw(@b, "unset")
      cmdline("llmos.upstream=#{@a}")
      assert Upstream.destination() == gw(@a, "set")
    end

    test "a request that read the old address does not get the new key" do
      {port, got} = listen()
      url = "http://127.0.0.1:#{port}/v1"
      assert {200, _} = post(gateway(url, @key), token: "adm")
      {:ok, cfg} = Upstream.config()
      send_one = fn -> Upstream.request(cfg, "GET", "/models", nil, nil, fn _, a -> {:cont, a} end) end

      send_one.()
      assert got.() =~ "Bearer " <> @key
      assert {200, _} = post(gateway(@b, @key2), token: "adm")
      send_one.()
      refute got.() =~ ~r/authorization|SECRET/i
    end
  end

  describe "the audit entry comes first" do
    test "when it cannot be written: 503, nothing changed", %{dir: dir} do
      at_a()
      before = state()
      degrade(dir)

      for {body, opts} <- [
            {gateway(@b, @key2), [token: "adm"]},
            {gateway(@a, @key2), [token: "adm"]},
            {%{"backend" => "builtin"}, []}
          ] do
        assert {503, %{"error" => %{"type" => "persistence_degraded"}}} = post(body, opts)
        assert state() == before
      end

      # No new destination, no entry: goes on as before.
      assert {200, _} = post(Map.put(gateway(@a), "model", "m9"), [])
    end

    test "every entry fits the disk schema", %{dir: dir} do
      at_a()
      assert {200, _} = post(gateway(@b), token: "adm")
      capture_log(fn -> assert {200, _} = post(%{"backend" => "builtin"}, []) end)
      cmdline("llmos.upstream=#{@a}")
      reboot()

      s = Schema.load!(@schema)
      lines = dir |> Path.join("llmos/state/audit.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)
      assert Enum.count(lines, &(&1["entry"]["change"] == "setup")) == 4
      for l <- lines, do: assert(Schema.validate(s, l) == :ok, inspect(l))
    end

    test "an old key that cannot be removed stops the change, and the log says so" do
      at_a()
      File.rm!(Setup.key_path())
      File.mkdir!(Setup.key_path())
      assert {503, _} = post(gateway(@b, @key2), token: "adm")
      assert Setup.current()["upstream"] == @a
      assert List.last(entries())["setup"]["after"] == Upstream.destination()
    end

    test "a disk that fails after the entry: this boot only, and the log ends with what is in effect" do
      at_a()
      File.rm!(Setup.path())
      File.mkdir!(Setup.path())
      assert {200, %{"saved" => false}} = post(gateway(@b, @key2), token: "adm")
      # The new key is not written beside an address that is not on disk.
      assert Upstream.destination() == gw(@b, "unset")
      refute File.exists?(Setup.key_path())
      assert List.last(entries())["setup"]["after"] == gw(@b, "unset")
    end
  end

  describe "a power cut" do
    # Every change, cut after each number of steps.
    for {name, url, key} <- [{"with a new key", @b, @key2}, {"without a key", @b, nil}, {"to built-in", nil, nil}],
        n <- 0..4 do
      @tag change: {url, key}, steps: n
      test "#{name}, after #{n} steps", %{change: {url, key}, steps: n} do
        at_a()
        choice = if url, do: gateway(url), else: %{"backend" => "builtin"}
        {:ok, plan} = Setup.plan(choice, key)
        steps = Setup.steps(plan, {"admin", %{"method" => "secret"}})
        assert Keyword.keys(steps) == [:audit, :drop_key, :address, :key]
        for {_, step} <- Enum.take(steps, n), do: assert(step.() == :ok)

        recorded = List.last(entries())["setup"]["after"]
        reboot()
        now = Upstream.destination()

        # A key only beside its own address.
        saved_key = with {:ok, k} <- File.read(Setup.key_path()), do: String.trim(k)

        case {now["upstream"], saved_key} do
          {_, {:error, :enoent}} -> :ok
          {@a, k} -> assert k == @key
          {@b, k} -> assert k == @key2
        end

        # The log agrees with what is in effect; the machine adds an entry
        # only where the cut left something else.
        last = List.last(entries())["setup"]
        assert last["after"] == now
        assert last["authorized_by"] == if(now == recorded, do: "admin", else: "boot_config")
        if n == 4, do: assert(now == plan.change["after"])
      end
    end

    # A write empties the file first. The spare is whole before that, so one of
    # the two always is: the choice before, or the new one.
    for {file, now} <- [{"the spare", :before}, {"the file", :after}], left <- [:empty, :half] do
      @tag torn: {file, now, left}
      test "in the middle of writing #{file} (#{left}): the choice #{now}", %{torn: {file, now, left}} do
        at_a()
        :ok = Setup.put(%{"tz" => "Asia/Seoul"})
        before = File.read!(Setup.path())
        {:ok, plan} = Setup.plan(gateway(@b), @key2)
        steps = Setup.steps(plan, {"admin", %{"method" => "secret"}})
        for {_, step} <- Enum.take(steps, 3), do: :ok = step.()

        torn = fn body -> if left == :empty, do: "", else: binary_part(body, 0, div(byte_size(body), 2)) end
        whole = File.read!(Setup.path())

        if file == "the spare" do
          File.write!(Setup.path() <> ".new", torn.(whole))
          File.write!(Setup.path(), before)
        else
          File.write!(Setup.path(), torn.(whole))
        end

        reboot()
        # The old key is gone by then, and the new one not there yet.
        there = gw(if(now == :before, do: @a, else: @b), "unset")
        assert Upstream.destination() == there
        assert Setup.tz() == "Asia/Seoul"
        assert %{"authorized_by" => "boot_config", "after" => ^there} = List.last(entries())["setup"]
      end
    end

    test "a deleted file asks again: the spare does not bring the choice back" do
      at_a()
      File.rm!(Setup.path())
      reboot()
      assert Setup.current() == nil
    end

    test "both broken: built-in, and the log says so" do
      at_a()
      for f <- [Setup.path(), Setup.path() <> ".new"], do: File.write!(f, "{")
      reboot()
      assert Upstream.destination() == @unset
      assert %{"authorized_by" => "boot_config", "after" => @unset} = List.last(entries())["setup"]
    end
  end

  describe "boot_config" do
    test "the command line's upstream is recorded once, and so is its end" do
      cmdline("llmos.upstream=#{@a} llmos.upstream_api_key=#{@key}")
      reboot()
      assert [%{"setup" => c}] = entries()

      assert c == %{
               "before" => @unset,
               "after" => gw(@a, "set"),
               "key_replaced" => false,
               "authorized_by" => "boot_config"
             }

      # After the boot entry; nothing new on the same command line.
      assert ["boot", "boot", "setup"] = for(e <- Control.audit().entries, do: e["change"])
      reboot()
      assert length(entries()) == 1

      cmdline("")
      reboot()
      assert %{"before" => b, "after" => @unset} = List.last(entries())["setup"]
      assert b == gw(@a, "set")
    end

    test "a disk changed while the machine was off" do
      at_a()
      File.write!(Setup.path(), JSON.encode!(gateway(@b)))
      reboot()
      assert %{"authorized_by" => "boot_config", "after" => a} = List.last(entries())["setup"]
      assert a["upstream"] == @b
    end

    test "Control starting again on its own is not a boot" do
      at_a()
      :ok = GenServer.stop(Control)
      {:ok, _} = GenServer.start(Control, [], name: Control)
      refute Enum.any?(entries(), &(&1["setup"]["authorized_by"] == "boot_config"))
    end
  end

  describe "without a data disk" do
    @describetag :no_disk

    test "the entry is in memory and the choice lasts for this boot" do
      assert Store.status().mode == :memory
      assert {200, %{"saved" => false}} = post(gateway(@a), token: "adm")
      assert Upstream.destination() == gw(@a, "unset")
      assert [%{"setup" => %{"authorized_by" => "admin", "after" => a}}] = entries()
      assert a == gw(@a, "unset")

      # A key has nowhere to stay.
      assert {400, _} = post(gateway(@b, @key), token: "adm")
      assert length(entries()) == 1

      reboot()
      assert {Upstream.destination(), entries()} == {@unset, []}
    end

    test "the command line's upstream is recorded in memory" do
      cmdline("llmos.upstream=#{@a}")
      reboot()
      assert [%{"seq" => 1, "setup" => %{"authorized_by" => "boot_config"}}] = entries()
    end

    test "the console sets up an address and says that the key is not kept" do
      {st, out} = type(["1", @a, @key])
      assert st.stage == :confirm
      assert out =~ "key cannot be kept"
      assert out =~ "built-in engine → #{@a}, no key"
      {_, _} = type(st, ["y"])
      assert Upstream.destination() == gw(@a, "unset")
      assert [%{"setup" => %{"authorized_by" => "first_setup", "key_replaced" => false}}] = entries()
    end
  end

  describe "the console" do
    test "first setup: shown without the key, made only on a yes" do
      cmdline("")
      {st, out} = type(["1", @a, @key])
      assert out =~ "built-in engine → #{@a}, key set"
      assert st.stage == :confirm
      assert {Setup.current(), entries()} == {nil, []}

      # Anything else asks again; an empty line goes back.
      {st, _} = type(st, ["hm"])
      assert st.stage == :confirm
      {st, _} = type(st, [""])
      assert st.stage == :menu
      assert {Setup.current(), entries()} == {nil, []}

      {st, _} = type(st, ["1", @a, @key, "y"])
      assert st.stage == :api_model
      assert [%{"setup" => %{"authorized_by" => "first_setup", "after" => a}} = e] = entries()
      assert a == gw(@a, "set")
      refute Map.has_key?(e, "admin")

      # The model alone is no new destination: no second question or entry.
      {st, _} = type(st, ["m"])
      assert st.stage == :tz
      assert Setup.current()["model"] == "m"
      assert length(entries()) == 1
      assert Upstream.destination() == gw(@a, "set")
    end

    test "/setup later is `console`, also with an administrator; Korean" do
      at_a()
      {st, out} = type(%{Console.new("ko") | stage: :chat}, ["/setup", "1", @b, "", "네"])
      assert out =~ "#{@a}, 키 있음 → #{@b}, 키 없음"
      assert st.stage == :api_model
      assert %{"authorized_by" => "console"} = List.last(entries())["setup"]
      refute File.exists?(Setup.key_path())
    end

    test "the built-in engine: asked only when conversations came from elsewhere", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "models"))
      File.write!(Path.join(dir, "models/x.gguf"), "")
      cmdline("llmos.models_dir=#{dir}/models")

      capture_log(fn ->
        {st, _} = type(["2"])
        assert st.stage == :wait_model
        assert entries() == []

        cmdline("llmos.models_dir=#{dir}/models llmos.admin_token=adm")
        at_a()
        {st, out} = type(["2"])
        assert out =~ "#{@a}, key set → built-in engine"
        assert st.stage == :confirm
        assert Upstream.destination() == gw(@a, "set")
        {st, _} = type(st, ["y"])
        assert st.stage == :wait_model
        Process.sleep(50)
      end)

      assert %{"authorized_by" => "console", "after" => @unset} = List.last(entries())["setup"]
    end

    test "settings that changed after the question are asked about again" do
      {st, _} = type(["1", @b, ""])
      at_a()
      {st, out} = type(st, ["y"])
      assert st.stage == :confirm
      assert out =~ "#{@a}, key set → #{@b}, no key"
      assert Upstream.destination() == gw(@a, "set")
    end

    test "nothing changes when it cannot be recorded", %{dir: dir} do
      degrade(dir)
      {st, out} = type(["1", @a, @key, "y"])
      assert out =~ "Nothing changed"
      assert st.stage == :menu
      assert Setup.current() == nil
    end

    test "llmos.setup=1 does not ask when the command line chose the backend" do
      cmdline("llmos.setup=1")
      assert Setup.needed?()
      cmdline("llmos.setup=1 llmos.backend=builtin")
      refute Setup.needed?()
      assert Setup.change(gateway(@a), nil, fn _ -> flunk("asked") end) == {:error, :configured_by_cmdline}
    end
  end

  describe "the key appears nowhere" do
    test "audit, files, answers, log, console, status", %{dir: dir} do
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: Application.get_env(:logger, :level, :debug)) end)

      {answers, log} =
        with_log(fn ->
          capture_io(fn ->
            a = [
              post(gateway(@a, @key), token: "adm"),
              post(gateway(@b, @key2), []),
              post(gateway(@b, @key2), token: "adm"),
              post(gateway(@b, @key2 <> "\n\u0001"), token: "adm"),
              get("/v1/llmos/setup"),
              get("/v1/llmos/status"),
              get("/v1/llmos/audit"),
              get("/v1/models")
            ]

            {st, out} = type(["1", @a, @key, "y"])
            send(self(), {:answers, inspect({a, out, st}, limit: :infinity, printable_limit: :infinity)})
          end)
          |> then(fn out -> assert_received({:answers, a}) && a <> out end)
        end)

      assert Upstream.destination() == gw(@a, "set")
      refute answers =~ "SECRET"
      refute log =~ "SECRET"

      for f <- Path.wildcard(Path.join(dir, "llmos/**"), match_dot: true), File.regular?(f), f != Setup.key_path() do
        refute File.read!(f) =~ "SECRET", f
      end

      assert Bitwise.band(File.stat!(Setup.key_path()).mode, 0o777) == 0o600
      # Nor its length or a hash of it: the entry has only the named fields.
      for %{"setup" => c} <- entries() do
        assert Map.keys(c) |> Enum.sort() == ["after", "authorized_by", "before", "key_replaced"]
        for d <- [c["before"], c["after"]], do: assert(d["api_key"] in ["set", "unset"])
      end
    end

    test "a key no header can carry: refused, and never quoted by the HTTP client" do
      for k <- ["sk SECRET\nx", "sk-SECRET-é", " \t"] do
        assert {400, b} = post(gateway(@a, k), token: "adm")
        refute JSON.encode!(b) =~ "SECRET"
      end

      # One that was put on the disk by hand.
      {port, _} = listen()
      assert {200, _} = post(gateway("http://127.0.0.1:#{port}/v1"), token: "adm")
      File.write!(Setup.key_path(), "sk-SECRET\nline\n")
      assert {:error, reason} = LlmOs.Chat.upstream_models()
      assert reason =~ "authorization"
      refute reason =~ "SECRET"

      {st, out} = type(["1", @a, "sk-SECRET-é"])
      assert st.stage == :api_key and st.secret
      refute out =~ "SECRET"
    end

    test "a crash report of the console hides its state" do
      {:ok, pid} = GenServer.start(LlmOs.SetupApprovalTest.CrashingConsole, nil)
      ref = Process.monitor(pid)

      log =
        capture_log(fn ->
          send(pid, {:line, @key})
          assert_receive {:DOWN, ^ref, _, _, _}
          Process.sleep(50)
        end)

      assert log =~ "boom"
      refute log =~ "SECRET"
    end
  end

  # ------------------------------------------------------------- helpers

  defp get(path) do
    c = conn(:get, path) |> Plug.Conn.put_private(:llmos_local, true) |> LlmOs.Router.call([])
    {c.status, c.resp_body}
  end

  # Lines typed at the console; its state after them and what it printed.
  defp type(st \\ %{Console.new("en") | stage: :menu}, lines) do
    out =
      capture_io(fn ->
        st =
          Enum.reduce(lines, st, fn line, st ->
            {:noreply, st} = Console.handle_info({:line, line}, st)
            st
          end)

        send(self(), {:typed, st})
      end)

    assert_received {:typed, st}
    {st, out}
  end

  # A server that answers every request with an empty 200; `got.()` is the
  # last request's text.
  defp listen do
    me = self()
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(l)
    pid = spawn_link(fn -> serve(l, me) end)
    :gen_tcp.controlling_process(l, pid)

    {port,
     fn ->
       assert_receive {:got, text}, 2000
       text
     end}
  end

  defp serve(l, me) do
    with {:ok, s} <- :gen_tcp.accept(l) do
      with {:ok, text} <- :gen_tcp.recv(s, 0) do
        send(me, {:got, text})
        :gen_tcp.send(s, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}")
      end

      :gen_tcp.close(s)
      serve(l, me)
    end
  end
end

defmodule LlmOs.SetupApprovalTest.CrashingConsole do
  # The console's own crash report, without its terminals.
  use GenServer
  def init(_), do: {:ok, %{LlmOs.Console.new("en") | form: %{key: "sk-SECRET-in-state"}}}
  def handle_info({:line, _}, _st), do: raise("boom")
  defdelegate format_status(s), to: LlmOs.Console
end
