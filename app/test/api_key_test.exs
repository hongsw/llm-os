defmodule LlmOs.ApiKeyTest do
  @moduledoc """
  The API key a machine makes for itself (docs/first-boot-key.ko.md): where
  it comes from, where it is kept, what is refused meanwhile, and that the
  key never leaves by stdout, HTTP or the audit log.
  """
  # The state servers, the command line and the key are global.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import Plug.Test

  @moduletag :capture_log

  alias LlmOs.{ApiKey, Console, Control, Display, KeyScreen, Schema, Store, Task}

  @shape ~r/^[a-km-np-z2-9]{4}(-[a-km-np-z2-9]{4}){3}$/
  @schema Path.expand("../priv/schemas/llmos-state.v1.schema.json", __DIR__)

  setup ctx do
    data = Path.join(System.tmp_dir!(), "llmos-key-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(data)
    test = self()

    File.write!(Path.join(data, "cpu-rdrand"), "processor : 0\nflags\t\t: fpu aes rdrand avx2\n")
    File.write!(Path.join(data, "cpu-plain"), "processor : 0\nflags\t\t: fpu aes rdrandom avx2\n")
    File.write!(Path.join(data, "hwrng"), :crypto.strong_rand_bytes(64))
    File.write!(Path.join(data, "hwrng-stuck"), :binary.copy(<<0>>, 64))

    sources(data, "cpu-rdrand", "absent")
    Application.put_env(:llmos, :key_screen, fn text -> send(test, {:screen, text}) && :ok end)
    # What a machine has when nobody said anything about a key.
    Application.delete_env(:llmos, :api_key_auto)
    cmdline(ctx[:cmdline] || "")

    unless ctx[:no_disk] do
      System.put_env("UNIAPP_DATA", data)
      Application.put_env(:llmos, :state_dir, Path.join(data, "llmos/state"))
    end

    ApiKey.forget()
    {:ok, screen} = GenServer.start(KeyScreen, nil, name: KeyScreen)

    on_exit(fn ->
      if Process.alive?(screen), do: GenServer.stop(screen)
      File.chmod(Path.join(data, "llmos"), 0o755)
      for k <- [:random_sources, :key_screen, :state_dir], do: Application.delete_env(:llmos, k)
      for v <- ["KERNEL_CMDLINE", "UNIAPP_DATA"], do: System.delete_env(v)
      Application.put_env(:llmos, :api_key_auto, "0")
      LlmOs.Setup.reload()
      restart()
      File.rm_rf!(data)
    end)

    %{data: data, kept: Path.join(data, "llmos/api_key")}
  end

  defp cmdline(s), do: System.put_env("KERNEL_CMDLINE", s)

  defp sources(data, cpu, hwrng),
    do:
      Application.put_env(:llmos, :random_sources,
        cpuinfo: Path.join(data, cpu),
        hwrng: Path.join(data, hwrng)
      )

  # What a boot leaves of the state: nothing but the disk.
  defp restart do
    ApiKey.forget()
    for m <- [Task, Control, Store], Process.whereis(m), do: GenServer.stop(m)
    for m <- [Store, Control, Task], do: {:ok, _} = GenServer.start(m, [], name: m)
  end

  defp boot do
    restart()
    capture_io(fn -> assert ApiKey.start_link() == :ignore end)
  end

  defp get(path, key \\ nil) do
    conn = conn(:get, path)
    conn = if key, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> key), else: conn
    LlmOs.Router.call(conn, LlmOs.Router.init([]))
  end

  defp code(conn), do: JSON.decode!(conn.resp_body)["error"]["code"]
  defp key_entries, do: for(%{"change" => "api_key"} = e <- Control.audit().entries, do: e)

  defp screen(acc \\ "") do
    receive do
      {:screen, text} -> screen(acc <> text)
    after
      0 -> acc
    end
  end

  # ------------------------------------------------------------ which key

  test "made on the first boot, on the disk with mode 0600, the same after a restart", c do
    out = boot()
    key = ApiKey.reveal()
    assert key =~ @shape
    assert File.read!(c.kept) == key <> "\n"
    assert Bitwise.band(File.stat!(c.kept).mode, 0o777) == 0o600
    refute File.exists?(c.kept <> ".new")
    assert out =~ ~r/^LLMOS api_key      made at boot  kept=disk  \(shown on the screen only\)$/m
    refute out =~ key

    assert [%{"seq" => 2, "api_key" => %{"event" => "created", "kept" => "disk"}} = e] = key_entries()
    assert map_size(e) == 4

    out = boot()
    assert ApiKey.reveal() == key
    assert ApiKey.info() == %{source: :file, kept: "disk", reason: nil}
    refute ApiKey.show_at_boot?()
    assert out =~ "read from the disk"
    refute out =~ key
    # Two boots, one key made.
    assert Enum.map(Control.audit().entries, & &1["change"]) == ["boot", "api_key", "boot"]
  end

  @tag :no_disk
  test "no data disk: in memory, another one on each boot" do
    out = boot()
    key = ApiKey.reveal()
    assert key =~ @shape
    assert out =~ "kept=memory  (shown on the screen only)"
    assert [%{"api_key" => %{"event" => "created", "kept" => "memory"}}] = key_entries()
    boot()
    assert ApiKey.reveal() =~ @shape
    assert ApiKey.reveal() != key
  end

  test "the command line comes first, then the file; neither is overwritten or recorded", c do
    File.mkdir_p!(Path.dirname(c.kept))
    File.write!(c.kept, "from-the-file\n")
    boot()
    assert ApiKey.required() == {:key, "from-the-file"}
    cmdline("llmos.api_key=from-the-line")
    out = boot()
    assert ApiKey.required() == {:key, "from-the-line"}
    refute out =~ "from-the-line"
    assert File.read!(c.kept) == "from-the-file\n"
    assert key_entries() == []
    refute ApiKey.show_at_boot?()
  end

  test "an empty file is no key", c do
    File.mkdir_p!(Path.dirname(c.kept))
    File.write!(c.kept, "\n")
    boot()
    assert File.read!(c.kept) == ApiKey.reveal() <> "\n"
  end

  test "a file that cannot be read is left alone; this boot has a key in memory", c do
    File.mkdir_p!(c.kept)
    out = boot()
    assert ApiKey.reveal() =~ @shape
    assert %{source: :made, kept: "memory", reason: :eisdir} = ApiKey.info()
    assert out =~ "not_on_disk=eisdir"
    assert File.dir?(c.kept)
    assert get("/v1/models").status == 401
  end

  test "a disk that takes no file: a key in memory", c do
    # The name of the new file is taken by a directory.
    File.mkdir_p!(c.kept <> ".new/x")
    boot()
    assert ApiKey.reveal() =~ @shape
    assert %{kept: "memory"} = ApiKey.info()
    refute File.exists?(c.kept)
    assert [%{"api_key" => %{"event" => "created", "kept" => "memory"}}] = key_entries()
  end

  test "degraded: not recorded, in memory, and said so", c do
    # The state directory cannot be made: its parent is a file.
    Application.put_env(:llmos, :state_dir, Path.join(c.data, "hwrng/state"))
    out = boot()
    assert Store.status().mode == :degraded
    assert ApiKey.reveal() =~ @shape
    assert %{kept: "memory", reason: :not_recorded} = ApiKey.info()
    assert out =~ "not_on_disk=not_recorded"
    refute File.exists?(c.kept)
    assert get("/v1/models").status == 401
    assert ApiKey.replace() == {:error, :persistence_degraded}
  end

  @tag cmdline: "llmos.api_key_auto=0"
  test "llmos.api_key_auto=0 leaves the machine open, and it says so", c do
    out = boot()
    assert out =~ "NONE"
    assert out =~ "WARNING"
    assert ApiKey.info() == nil
    assert ApiKey.reveal() == nil
    assert ApiKey.required() == :open
    refute File.exists?(c.kept)
    assert ApiKey.replace() == {:error, :not_auto}
    assert get("/v1/llmos/tools").status == 200
    # With a key it is not open, and there is nothing to warn of.
    for {line, file} <- [{"llmos.api_key=sekret", nil}, {"", "sekret\n"}] do
      cmdline("llmos.api_key_auto=0 " <> line)
      if file, do: File.write!(c.kept, file)
      assert boot() == ""
      assert get("/v1/llmos/tools").status == 401
      assert get("/v1/llmos/tools", "sekret").status == 200
    end
  end

  test "only 0 and off open the machine" do
    for {line, auto} <- [
          {"", true},
          {"llmos.api_key_auto", true},
          {"llmos.api_key_auto=", true},
          {"llmos.api_key_auto=1", true},
          {"llmos.api_key_auto=no", true},
          {"llmos.api_key_auto=0", false},
          {"llmos.api_key_auto=off", false}
        ] do
      cmdline(line)
      assert ApiKey.auto?() == auto, line
    end
  end

  test "a part that starts again keeps the key; settle decides once" do
    boot()
    key = ApiKey.reveal()
    GenServer.stop(Control)
    {:ok, _} = GenServer.start(Control, [], name: Control)
    capture_io(fn -> ApiKey.settle() end)
    assert ApiKey.reveal() == key
  end

  # ----------------------------------------------------------- randomness

  test "80 bits, five to a letter, all 32 letters" do
    assert ApiKey.encode(<<0::80>>) == "aaaa-aaaa-aaaa-aaaa"
    assert ApiKey.encode(<<-1::80>>) == "9999-9999-9999-9999"
    all = ApiKey.encode(for n <- 0..15, into: <<>>, do: <<n::5>>) <> ApiKey.encode(for n <- 16..31, into: <<>>, do: <<n::5>>)
    assert all |> String.replace("-", "") |> String.graphemes() |> Enum.uniq() |> length() == 32
    keys = for _ <- 1..500, do: elem(ApiKey.random_key(), 1)
    assert length(Enum.uniq(keys)) == 500
    assert Enum.all?(keys, &(&1 =~ @shape))
  end

  test "no RDRAND: /dev/hwrng is mixed in", c do
    sources(c.data, "cpu-plain", "hwrng")
    assert {:ok, a} = ApiKey.random_key()
    # The same device bytes twice: the kernel's are in it too.
    assert {:ok, b} = ApiKey.random_key()
    assert a =~ @shape and b =~ @shape and a != b
  end

  test "no RDRAND and no usable /dev/hwrng: no key, and the network API is shut", c do
    for hwrng <- ["absent", "hwrng-stuck"] do
      sources(c.data, "cpu-plain", hwrng)
      assert ApiKey.random_key() == {:error, :no_randomness}
    end

    out = boot()
    assert out =~ "NONE  reason=no_randomness"
    assert ApiKey.required() == :unavailable
    assert ApiKey.show_at_boot?()
    refute File.exists?(c.kept)
    assert key_entries() == []

    for path <- ["/v1/models", "/v1/llmos/status", "/v1/llmos/audit", "/apps/x/"], key <- [nil, "", "nil"] do
      conn = get(path, key)
      assert conn.status == 401
      assert code(conn) == "api_key_unavailable"
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == ["Bearer"]
    end

    assert get("/").status == 200
    assert get("/healthz").status == 200
    home = "Bearer " <> LlmOs.AppToken.issue("home", :screen)

    local =
      conn(:get, "/v1/llmos/tools")
      |> Plug.Conn.put_req_header("authorization", home)
      |> Display.Local.call(Display.Local.init([]))

    assert local.status == 200
  end

  # -------------------------------------------------------------- network

  test "shut until settled, then only with the key; 401 for a wrong one has no code" do
    ApiKey.forget()
    assert code(get("/v1/llmos/tools")) == "api_key_unavailable"
    boot()
    key = ApiKey.reveal()
    assert get("/v1/llmos/tools", key).status == 200

    for wrong <- [nil, String.replace(key, "-", ""), String.upcase(key), "aaaa-aaaa-aaaa-aaaa"] do
      conn = get("/v1/llmos/tools", wrong)
      assert conn.status == 401
      assert code(conn) == nil
      refute conn.resp_body =~ key
    end
  end

  # -------------------------------------------------------------- replace

  test "/key new: recorded, on the disk, the old key refused at once", c do
    boot()
    old = ApiKey.reveal()
    assert ApiKey.replace() == :ok
    new = ApiKey.reveal()
    assert new =~ @shape and new != old
    assert get("/v1/llmos/tools", old).status == 401
    assert get("/v1/llmos/tools", new).status == 200
    assert File.read!(c.kept) == new <> "\n"
    assert Bitwise.band(File.stat!(c.kept).mode, 0o777) == 0o600
    assert [_, %{"api_key" => %{"event" => "replaced", "kept" => "disk"}}] = key_entries()
    boot()
    assert ApiKey.reveal() == new
  end

  test "a disk that does not take the new key: the old one stays, everywhere", c do
    boot()
    old = ApiKey.reveal()
    File.mkdir_p!(c.kept <> ".new/x")
    assert {:error, _} = ApiKey.replace()
    assert ApiKey.reveal() == old
    assert File.read!(c.kept) == old <> "\n"
  end

  test "a power cut while the key takes its name: another key, shown again; the one left beside it is not used", c do
    boot()
    old = ApiKey.reveal()
    File.rename!(c.kept, c.kept <> ".new")
    boot()
    new = ApiKey.reveal()
    assert new =~ @shape and new != old
    assert ApiKey.show_at_boot?()
    assert File.read!(c.kept) == new <> "\n"
    refute File.exists?(c.kept <> ".new")
    assert get("/v1/llmos/tools", old).status == 401
  end

  test "setup.json and the key are saved and forgotten apart", c do
    boot()
    key = ApiKey.reveal()
    setup = Path.join(c.data, "llmos/setup.json")
    assert LlmOs.Setup.put(%{"tz" => "Asia/Seoul"}) == :ok
    assert File.read!(c.kept) == key <> "\n"

    saved = File.read!(setup)
    assert ApiKey.replace() == :ok
    key = ApiKey.reveal()
    assert File.read!(setup) == saved and File.read!(setup <> ".new") == saved
    for f <- [setup, setup <> ".new"], do: refute(File.read!(f) =~ key)

    # A setup.json cut short is read from its spare; the key stays as it is.
    File.write!(setup, "")
    LlmOs.Setup.reload()
    boot()
    assert LlmOs.Setup.tz() == "Asia/Seoul"
    assert ApiKey.reveal() == key

    LlmOs.Setup.clear()
    boot()
    assert ApiKey.reveal() == key
  end

  test "what is written about it passes the schema and never has the key" do
    boot()
    first = ApiKey.reveal()
    :ok = ApiKey.replace()
    second = ApiKey.reveal()
    schema = Schema.load!(@schema)
    lines = Store.status().dir |> Path.join("audit.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)
    assert length(lines) == 3
    for l <- lines, do: assert(Schema.validate(schema, l) == :ok)

    for text <- [inspect(lines), get("/v1/llmos/audit", second).resp_body, inspect(ApiKey.info())],
        key <- [first, second],
        part <- [key | String.split(key, "-")],
        do: refute(text =~ part)
  end

  # --------------------------------------------------------------- screen

  defp type(st, lines) do
    parent = self()

    out =
      capture_io(fn ->
        st =
          Enum.reduce(lines, st, fn line, st ->
            {:noreply, st} = Console.handle_info({:keys, :keyboard, line <> "\r"}, st)
            st
          end)

        send(parent, {:st, st})
      end)

    assert_receive {:st, st}
    {st, out}
  end

  test "the boot that made it: the key on the screen only, until Enter" do
    boot()
    key = ApiKey.reveal()
    screen()
    parent = self()
    out = capture_io(fn -> send(parent, Console.handle_info(:go, Console.new("en"))) end)
    assert_receive {:noreply, %{stage: :key} = st}
    shown = screen()
    assert shown =~ key and shown =~ "http://"
    assert shown =~ "stays the same after a restart"
    assert shown =~ "Press Enter"
    refute out =~ key

    # The copy of the serial console may draw over it: it is drawn again.
    Process.sleep(400)
    assert screen() =~ key

    # Typed at the other console meanwhile: not there on its next line.
    {:noreply, st} = Console.handle_info({:keys, :serial, "xxx"}, st)
    assert st.editors.serial.buf == ""

    # What is typed is not echoed into it; Enter goes on.
    {st, out} = type(st, ["x"])
    refute st.stage == :key
    refute out =~ "x\n"
    assert screen() == "\e[2J\e[H"
    Process.sleep(400)
    assert screen() == ""
  end

  test "/key and /key new in the chat, over the serial console too", c do
    boot()
    old = ApiKey.reveal()
    screen()
    chat = %{Console.new("en") | stage: :chat}

    {st, out1} = type(chat, ["/key"])
    assert st.stage == :key
    assert screen() =~ old
    {st, out2} = type(st, [""])
    assert st.stage == :chat
    screen()

    {st, out3} = type(st, ["/key new", ""])
    assert st.stage == :chat
    assert out3 =~ "not changed"
    assert ApiKey.reveal() == old

    {st, out4} = type(st, ["/key new", "y"])
    assert st.stage == :key
    new = ApiKey.reveal()
    assert new != old
    shown = screen()
    assert shown =~ new
    refute shown =~ old
    for out <- [out1, out2, out3, out4], key <- [old, new], do: refute(out =~ key)
    assert File.read!(c.kept) == new <> "\n"

    {_, out} = type(chat, ["/help"])
    assert out =~ "/key new"
  end

  defmodule Upstream do
    @moduledoc false
    def init(test), do: test

    def call(conn, test) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:upstream, conn.req_headers, body})

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        ~s(data: {"choices":[{"index":0,"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n)
      )
    end
  end

  # One line at the console, and what the external API is sent for it.
  defp ask(st, line) do
    parent = self()

    out =
      capture_io(fn ->
        {:noreply, st} = Console.handle_info({:keys, :keyboard, line <> "\r"}, st)
        assert_receive {:gen_done, _, _} = done, 5_000
        {:noreply, st} = Console.handle_info(done, st)
        send(parent, {:st, st})
      end)

    assert_receive {:st, st}
    assert_receive {:upstream, headers, body}
    {st, inspect(headers) <> body, out}
  end

  test "the key shown between two questions is not sent to the external API" do
    up =
      start_supervised!(
        {Bandit, plug: {Upstream, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(up)
    cmdline("llmos.upstream=http://127.0.0.1:#{port}/v1 llmos.upstream_model=m")
    boot()
    old = ApiKey.reveal()

    {st, sent1, out1} = ask(%{Console.new("en") | stage: :chat}, "first")
    {st, _} = type(st, ["/key", ""])
    {st, sent2, out2} = ask(st, "second")
    {st, _} = type(st, ["/key new", "y", ""])
    new = ApiKey.reveal()
    assert new != old
    {st, sent3, out3} = ask(st, "third")

    # The conversation goes on, without a trace of the commands or the keys.
    assert ["first", "ok", "second", "ok", "third", "ok"] = for(m <- st.history, do: m["content"])
    assert sent3 =~ "first" and sent3 =~ "second" and sent3 =~ "third"

    for text <- [sent1, sent2, sent3, out1, out2, out3, inspect(st, limit: :infinity)],
        key <- [old, new],
        part <- [key, "/key" | String.split(key, "-")],
        do: refute(text =~ part)
  end

  test "/key new with a key from the command line, and /key without auto" do
    cmdline("llmos.api_key=from-the-line")
    boot()
    chat = %{Console.new("ko") | stage: :chat}
    {st, out} = type(chat, ["/key new"])
    assert st.stage == :chat
    assert out =~ "커널 명령줄"
    cmdline("llmos.api_key_auto=0")
    {st, out} = type(chat, ["/key", "/key new"])
    assert st.stage == :chat
    refute out =~ "API 키 보기"
    assert screen() == ""
  end

  test "no screen: the boot line says what to do, and /key shows nothing", c do
    Application.delete_env(:llmos, :key_screen)
    out = boot()
    assert out =~ "NO SCREEN"
    assert out =~ "llmos/api_key on the data disk"
    assert out =~ "llmos.api_key="
    refute out =~ ApiKey.reveal()
    {st, out} = type(%{Console.new("en") | stage: :chat}, ["/key"])
    assert st.stage == :chat
    assert out =~ "no screen"
    refute out =~ File.read!(c.kept) |> String.trim()
  end

  test "llmos.api_key_show=1 shows a key read from the disk" do
    boot()
    cmdline("llmos.api_key_show=1")
    boot()
    assert ApiKey.info().source == :file
    assert ApiKey.show_at_boot?()
  end

  test "every page fits the screen, in the letters its font has" do
    pages =
      for {info, key} <- [
            {%{source: :made, kept: "memory", reason: nil}, "k7mq-3xwd-9rta-hn5e"},
            {%{source: :file, kept: "disk", reason: nil}, "k7mq-3xwd-9rta-hn5e"},
            {%{source: :cmdline, kept: nil, reason: nil}, "given"},
            {%{source: :unavailable, kept: nil, reason: :no_randomness}, nil}
          ],
          do: KeyScreen.page(info, key, ["http://192.168.0.12:8080/"], true)

    for page <- pages, line <- page do
      assert String.length(line) <= 95
      assert line =~ ~r/^[ -~]*$/
    end

    assert Enum.join(hd(pages), " ") =~ "changes when the machine is switched off"
  end

  # -------------------------------------------------------- Flutter screen

  # `cat` in place of flutter_fb: what it is sent comes back as a port message.
  defp port do
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, {:line, 4096}])
  end

  defp display(port, more \\ %{}) do
    Map.merge(
      %{port: port, starts: 1, drawn: true, failures: 0, screen: :home, next: nil, key: false},
      more
    )
  end

  test "the home screen gets the key with its first frame, and when it asks" do
    boot()
    key = ApiKey.reveal()
    p = port()
    line = "#{"a:" <> key} disk"

    out =
      capture_io(fn ->
        {:noreply, st} =
          Display.handle_info({p, {:data, {:eol, "[1] first frame 800x600"}}}, display(p, %{drawn: false, key: true}))

        assert_receive {^p, {:data, {:eol, ^line}}}, 2_000
        {:noreply, st} = Display.handle_info({p, {:data, {:eol, "llmos-req:key"}}}, st)
        assert_receive {^p, {:data, {:eol, ^line}}}, 2_000
        {:noreply, st} = Display.handle_info({p, {:data, {:eol, "llmos-req:key new"}}}, st)
        assert_receive {^p, {:data, {:eol, "a:" <> rest}}}, 2_000
        assert rest == ApiKey.reveal() <> " disk"
        refute inspect(st) =~ ApiKey.reveal()
      end)

    assert ApiKey.reveal() != key
    refute out =~ key
    refute out =~ ApiKey.reveal()
    Port.close(p)
  end

  test "an app's screen gets nothing and changes nothing" do
    boot()
    key = ApiKey.reveal()
    p = port()
    st = display(p, %{screen: {:app, %{id: "x"}}})

    capture_io(fn ->
      for l <- ["llmos-req:key", "llmos-req:key new"], do: Display.handle_info({p, {:data, {:eol, l}}}, st)
    end)

    assert Display.handle_call(:show_key, nil, st) == {:reply, {:error, :app}, st}
    refute_receive {^p, _}, 200
    assert ApiKey.reveal() == key
    Port.close(p)
  end

  test "no key: an empty a: line", c do
    sources(c.data, "cpu-plain", "absent")
    boot()
    p = port()
    assert {:reply, :ok, _} = Display.handle_call(:show_key, nil, display(p))
    assert_receive {^p, {:data, {:eol, "a:"}}}, 2_000
    Port.close(p)
  end
end
