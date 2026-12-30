defmodule LlmOs.DevicesHttpTest do
  @moduledoc """
  `/v1/llmos/devices` over real sockets: who may ask, what is refused, the
  tokens of the apps, the events and the limits. The rules of a stop and a
  revoke are in `devices_test.exs`.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import LlmOs.DeviceApps
  alias LlmOs.{Apps, AppToken, Control, Devices, FakeSound, Schema}

  @schema Schema.load!(Path.expand("../priv/schemas/llmos-device.v1.schema.json", __DIR__))
  @both ["audio.input", "audio.output"]
  @mic "/v1/llmos/devices/mic-1/stream"
  @speaker "/v1/llmos/devices/speaker-2/stream"
  @l16 {"content-type", "audio/L16;rate=16000;channels=1"}

  setup do
    Control.reset()
    on_exit(fn -> Control.reset() end)
  end

  defp ready(apps \\ [{"alpha", @both}, {"beta", @both}], opts \\ []) do
    c = start(apps, [FakeSound.mic(:m), FakeSound.speaker(:s)], opts)
    until(fn -> length(Devices.list()) == 2 end)
    for {app, ps} <- apps, p <- ps, p in @both, do: {200, _} = grant(c, app, p)
    c
  end

  defp code({status, %{"error" => e}}), do: {status, e["code"] || e["type"]}

  describe "the token of an app" do
    test "is another one for each app, and is nowhere to be read" do
      out =
        capture_io(fn ->
          c = ready()
          send(self(), {:c, c})
          # Each app prints its token; the console shows that it did.
          Process.sleep(100)
        end)

      assert_received {:c, c}
      %{"alpha" => a, "beta" => b} = c.tokens
      assert a =~ ~r/\Allmosapp_[A-Za-z0-9_-]{43}\z/ and b =~ ~r/\Allmosapp_/ and a != b
      assert AppToken.owner(a) == "alpha" and AppToken.owner(b) == "beta"

      s = listen(c, "alpha")
      {200, _, _} = head(s)

      answers =
        for path <- ["/v1/llmos/apps", "/v1/llmos/audit", "/v1/llmos/devices", "/v1/llmos/devices/grants"],
            do: inspect(get(c.local, path), limit: :infinity, printable_limit: :infinity)

      state = inspect([:sys.get_state(Apps), :sys.get_state(Devices), :ets.tab2list(AppToken)], limit: :infinity, printable_limit: :infinity)
      for t <- [a, b], text <- [out, state | answers], do: refute(text =~ String.slice(t, 9, 20))
    end

    test "says who is asking, whatever else the request says" do
      c = ready([{"alpha", @both}, {"beta", []}])
      # beta has no permission, and cannot borrow a name.
      headers = bearer(c.tokens["beta"]) ++ [{"x-llmos-app", "alpha"}, {"llmos-app-id", "alpha"}]
      assert code(get(c.local, @mic <> "?app=alpha", headers)) == {403, "device_not_granted"}
      s = listen(c, "alpha")
      {200, _, _} = head(s)
      assert %{"in_use_by" => "alpha"} = hd(Devices.list())
    end

    test "is asked for: none, a wrong one, the API key's place" do
      c = ready()

      for h <- [[], bearer("llmosapp_x"), bearer(""), [{"authorization", c.tokens["alpha"]}], bearer(c.tokens["alpha"] <> "x")] do
        {:home, port} = c.local
        assert code(get(port, @mic, h)) == {401, "app_token"}
        assert code(port |> request("POST", @speaker, [@l16 | h], "ab") |> answer()) == {401, "app_token"}
      end

      # It allows nothing else: a permission needs the administrator.
      Control.reset()
      grant(c, "alpha", "audio.input", false)
      body = %{app: "alpha", permission: "audio.input", granted: true}
      assert code(post(c.local, "/v1/llmos/devices/grants", body, bearer(c.tokens["alpha"]))) == {403, "token_missing"}
      assert code(post(c.local, "/v1/llmos/devices/grants", body, [{"x-llmos-admin-token", c.tokens["alpha"]}])) == {403, "token_invalid"}
    end

    test "is good on this machine only" do
      c = ready()
      assert code(get(c.network, @mic, bearer(c.tokens["alpha"]))) == {403, "local_only"}
      assert code(c.network |> request("POST", @speaker, [@l16 | bearer(c.tokens["alpha"])], "ab") |> answer()) == {403, "local_only"}
    end
  end

  describe "permissions" do
    test "only what a manifest asks for, and only true or false" do
      c = ready([{"alpha", ["audio.output", "video.input"]}])
      assert {200, %{"object" => "list", "data" => [g]}} = get(c.network, "/v1/llmos/devices/grants")
      assert g == %{"app" => "alpha", "permission" => "audio.output", "granted" => true}
      assert Schema.validate(@schema, g) == :ok
      assert code(grant(c, "alpha", "audio.input")) == {404, "not_found"}
      assert code(grant(c, "nobody", "audio.output")) == {404, "not_found"}
      assert code(grant(c, "alpha", "video.input")) == {400, "invalid_request_error"}

      for b <- [%{}, [], %{app: "alpha", permission: "audio.output"}, %{app: "alpha", permission: "audio.output", granted: "false"}, %{app: "alpha", permission: "audio.output", granted: false, device: "x"}, %{app: 1, permission: "audio.output", granted: false}] do
        assert code(post(c.local, "/v1/llmos/devices/grants", b, admin())) == {400, "invalid_request_error"}
      end

      big = %{app: String.duplicate("a", 5_000), permission: "audio.output", granted: false}
      assert code(post(c.local, "/v1/llmos/devices/grants", big)) == {400, "invalid_request_error"}
      assert [%{"granted" => true}] = Devices.grants()
    end

    test "an app may not be called home" do
      m = %{"llmos_app" => 1, "id" => "home", "kind" => "exec", "exec" => %{"path" => "a"}}
      assert {:error, "id home is reserved" <> _} = Apps.Manifest.parse(m, "/x/home")
    end
  end

  describe "the microphone stays off" do
    setup do
      old = System.get_env("KERNEL_CMDLINE")
      on_exit(fn -> if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE") end)
    end

    test "unless this is a test machine without a screen" do
      c = ready([{"alpha", @both}], indicator: &Devices.Indicator.show/2)
      line = System.get_env("KERNEL_CMDLINE")
      fb = Path.join(c.root, "fb")
      assert code(c |> listen("alpha") |> answer()) == {403, "indicator_unavailable"}
      assert FakeSound.log() == []

      System.put_env("KERNEL_CMDLINE", line <> " llmos.test_microphone=1 llmos.ui_fb=#{fb}")
      File.write!(fb, "")
      assert code(c |> listen("alpha") |> answer()) == {403, "indicator_unavailable"}
      File.rm!(fb)
      assert {200, _, _} = c |> listen("alpha") |> head()
    end
  end

  test "an app that is already sending sound still reads why it was refused" do
    c = ready([{"alpha", @both}, {"beta", @both}])
    s = speak(c, "alpha", "speaker-2")
    :ok = say(s, <<0::size(3200)-unit(8)>>)
    assert until(fn -> code(c |> speak("beta", "speaker-2") |> answer()) == {409, "device_busy"} end)

    b = speak(c, "beta", "speaker-2")

    for _ <- 1..10 do
      Process.sleep(10)
      assert say(b, <<0::size(640)-unit(8)>>) == :ok
    end

    assert code(answer(b)) == {409, "device_busy"}
  end

  test "one app at a time" do
    c = ready()
    s = listen(c, "alpha")
    {200, _, _} = head(s)
    assert code(c |> listen("beta") |> answer()) == {409, "device_busy"}
    assert code(c |> listen("alpha") |> answer()) == {409, "device_busy"}
    # A microphone does not play, and a speaker does not listen.
    assert code(c |> listen("alpha", "speaker-2") |> answer()) == {404, "not_found"}
    assert code(c |> speak("alpha", "mic-1") |> answer()) == {404, "not_found"}
    # The two are independent.
    p = speak(c, "beta", "speaker-2")
    :ok = say(p, :binary.copy(<<0, 9>>, 320))
    :ok = said(p)
    assert {200, %{"played_ms" => 20, "stopped" => nil}} = answer(p)
  end

  test "only the two formats" do
    c = ready()

    for t <- ["audio/L16", "audio/L16;rate=44100", "audio/L16;rate=16000;channels=2", "audio/wav;rate=16000", "application/json", "x"] do
      h = [{"content-type", t} | bearer(c.tokens["alpha"])]
      assert code(c.local |> request("POST", @speaker, h, "ab") |> answer()) == {400, "invalid_request_error"}
    end

    for {t, ms} <- [{"audio/l16; channels=1; rate=24000", 20}, {"audio/L16;rate=16000", 30}] do
      h = [{"content-type", t} | bearer(c.tokens["alpha"])]
      assert {200, %{"played_ms" => ^ms}} = c.local |> request("POST", @speaker, h, String.duplicate("ab", 480)) |> answer()
      assert until(fn -> List.last(Devices.list())["in_use_by"] == nil end)
    end
  end

  # Bandit's own buffer, which `readable/3` looks into, holds the start of
  # these bodies; and curl waits for the 100.
  test "a body that came with its header, and one that waits to be asked for" do
    c = ready()
    h = [@l16 | bearer(c.tokens["alpha"])]
    assert {200, %{"played_ms" => 1}} = c.local |> request("POST", @speaker, h, String.duplicate("ab", 16)) |> answer()
    until(fn -> List.last(Devices.list())["in_use_by"] == nil end)

    s = request(c.local, "POST", @speaker, [{"expect", "100-continue"}, {"content-length", "640"} | h])
    assert {100, _, ""} = head(s)
    :ok = :gen_tcp.send(s, String.duplicate("ab", 320))
    assert {200, %{"played_ms" => 20}} = answer(s)
  end

  test "a slow reader of a microphone does not fill the memory" do
    c = ready()
    s = listen(c, "alpha")
    {200, _, _} = head(s)
    %{uses: %{"mic-1" => %{pid: pid, gate: gate}}} = :sys.get_state(Devices)
    # The process of the connection does nothing: as one whose write waits.
    :erlang.suspend_process(pid)
    Process.sleep(400)
    assert :atomics.get(gate, 2) <= Devices.Driver.window(16_000)
    {_, n} = Process.info(pid, :message_queue_len)
    assert n <= 25
    :erlang.resume_process(pid)
  end

  describe "the events" do
    test "of everything, in order, as the contract says" do
      c = ready([{"alpha", @both}])
      e = request(c.network, "GET", "/v1/llmos/devices/events")
      assert {200, %{"content-type" => "text/event-stream" <> _}, _} = head(e)
      until(fn -> map_size(:sys.get_state(Devices).listeners) == 1 end)

      s = listen(c, "alpha")
      {200, _, _} = head(s)
      grant(c, "alpha", "audio.input", false)
      grant(c, "alpha", "audio.input")
      FakeSound.plug([])

      types = ~w(use_started use_stopped grant_changed grant_changed device_removed device_removed)
      text = read_events(e, length(types))
      events = for [_, json] <- Regex.scan(~r/^data: (.*)$/m, text), do: JSON.decode!(json)
      assert Enum.map(events, & &1["type"]) == types
      for ev <- events, do: assert(Schema.validate(@schema, ev) == :ok)

      :gen_tcp.close(e)
      assert until(fn -> :sys.get_state(Devices).listeners == %{} end)
    end

    test "not for more than 16 clients, nor for one that does not read" do
      c = ready([{"alpha", @both}])
      es = for _ <- 1..16, do: request(c.local, "GET", "/v1/llmos/devices/events")
      for e <- es, do: {200, _, _} = head(e)
      assert {429, _} = code(get(c.local, "/v1/llmos/devices/events"))

      {pid, _} = Enum.at(:sys.get_state(Devices).listeners, 0)
      m = Process.monitor(pid)
      :erlang.suspend_process(pid)
      for i <- 1..150, do: FakeSound.plug(if(rem(i, 2) == 1, do: [], else: [FakeSound.mic({:m, i}), FakeSound.speaker({:s, i})]))
      assert_receive {:DOWN, ^m, _, _, :killed}, 2_000
      # The others are told.
      assert until(fn -> map_size(:sys.get_state(Devices).listeners) == 15 end)
    end

    defp read_events(s, n, acc \\ "") do
      if length(String.split(acc, "\n\n")) > n + 1 or length(Regex.scan(~r/^data: .*\n\n/m, acc)) >= n do
        acc
      else
        {:ok, more} = :gen_tcp.recv(s, 0, 2_000)
        read_events(s, n, acc <> more)
      end
    end
  end

  test "not more than 32 devices" do
    c = ready([{"alpha", @both}])
    list = FakeSound.plug(for i <- 1..100, do: FakeSound.speaker({:many, i}))
    assert length(list) == 32
    assert {200, %{"data" => ^list}} = get(c.network, "/v1/llmos/devices")
    for d <- list, do: assert(Schema.validate(@schema, d) == :ok)
  end

  test "a machine without a driver has no devices" do
    start_supervised!({Devices, driver: nil})
    assert Devices.list() == []
    assert Devices.stop("mic-1") == {:error, :not_found}
  end
end
