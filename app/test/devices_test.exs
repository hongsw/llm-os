defmodule LlmOs.DevicesTest do
  @moduledoc """
  The rules of docs/device-connections.ko.md section 6 with devices that are
  not there (`LlmOs.FakeSound`), the real `LlmOs.Apps`, and real sockets.
  """
  use ExUnit.Case, async: false
  import LlmOs.DeviceApps
  alias LlmOs.{Control, Devices, FakeSound, Schema}

    @schema Schema.load!(Path.expand("../priv/schemas/llmos-device.v1.schema.json", __DIR__))
  @state Schema.load!(Path.expand("../priv/schemas/llmos-state.v1.schema.json", __DIR__))
  @both ["audio.input", "audio.output"]
  @zero String.duplicate("0", 64)

  setup do
    Control.reset()
    on_exit(fn -> Control.reset() end)
  end

  defp devices, do: [FakeSound.mic(:m), FakeSound.speaker(:s)]

  defp ready(apps \\ [{"alpha", @both}], devices \\ devices()) do
    c = start(apps, devices)
    # The devices came before the first request.
    until(fn -> length(Devices.list()) == length(devices) end)
    for {app, ps} <- apps, p <- ps, do: {200, _} = grant(c, app, p)
    :ok = Devices.subscribe()
    c
  end

  # A stream that has begun, and its events.
  defp listening(c, app \\ "alpha", id \\ "mic-1") do
    s = listen(c, app, id)
    assert {200, %{"content-type" => "audio/L16;rate=16000;channels=1"}, _} = head(s)
    assert_receive {:device_event, %{"type" => "use_started", "app" => ^app, "device" => %{"id" => ^id, "in_use_by" => ^app}}}
    s
  end

  defp speaking(c, bytes, id \\ "speaker-2") do
    s = speak(c, "alpha", id)
    :ok = say(s, :binary.copy(<<1, 2>>, div(bytes, 2)))
    assert_receive {:device_event, %{"type" => "use_started"}}, 1_000
    assert until(fn -> Enum.any?(FakeSound.log(), &match?({:play, :s, _}, &1)) end)
    s
  end

  defp entries, do: for(%{"change" => "device_grant"} = e <- Control.audit().entries, do: e)
  defp free?(id), do: Enum.find(Devices.list(), &(&1["id"] == id))["in_use_by"] == nil

  # What came before the answer may still be read; after it nothing comes but
  # the end of the body.
  defp nothing_more(s) do
    arrived(s)
    Process.sleep(60)
    assert arrived(s) in ["", "0\r\n\r\n"]
    assert rest(s) in ["", "0\r\n\r\n"]
  end

  describe "rule 1 and 2: after the answer there is no sound" do
    test "a revoke: the app gets nothing more, the device is closed, and it cannot start again" do
      c = ready()
      s = listening(c)
      assert until(fn -> arrived(s) != "" end)

      assert {200, %{"app" => "alpha", "permission" => "audio.input", "granted" => false}} =
               grant(c, "alpha", "audio.input", false)

      # Closed before the answer, not some time after it.
      refute FakeSound.open?(:m)
      assert free?("mic-1")
      nothing_more(s)

      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "revoked", "device" => %{"in_use_by" => nil}} = e1}
      assert_receive {:device_event, %{"type" => "grant_changed", "grant" => %{"granted" => false}} = e2}
      for e <- [e1, e2], do: assert(Schema.validate(@schema, e) == :ok)

      assert {403, %{"error" => %{"code" => "device_not_granted"}}} = c |> listen("alpha") |> answer()
      # The other permission is another one.
      assert %{"granted" => true} = Enum.find(Devices.grants(), &(&1["permission"] == "audio.output"))
    end

    test "a stop needs no token and keeps the permission; the app has to ask again" do
      c = ready()
      s = listening(c)
      assert {200, %{"id" => "mic-1", "in_use_by" => nil}} = post(c.network, "/v1/llmos/devices/mic-1/stop", %{})
      refute FakeSound.open?(:m)
      nothing_more(s)
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "stopped"}}
      refute_receive {:device_event, %{"type" => "use_started"}}, 50
      # Nothing to stop is fine too.
      assert {200, _} = post(c.local, "/v1/llmos/devices/mic-1/stop", %{})
      assert {404, _} = post(c.local, "/v1/llmos/devices/mic-9/stop", %{})
      listening(c)
    end

    test "a speaker drops what is left and says how much was heard" do
      c = ready()
      # 1 s of sound, more than the machine takes at once.
      s = speaking(c, 32_000)
      Process.sleep(80)
      t = System.monotonic_time(:millisecond)
      assert {200, _} = post(c.local, "/v1/llmos/devices/speaker-2/stop", %{})
      assert System.monotonic_time(:millisecond) - t < 100
      refute FakeSound.open?(:s)
      assert {200, %{"played_ms" => ms, "stopped" => "stopped"}} = answer(s)
      assert ms in 10..400
      n = length(FakeSound.log())
      Process.sleep(50)
      assert length(FakeSound.log()) == n
    end

    test "a stop finds a speaker that waits for more of the body, also in the middle of a chunk" do
      c = ready()

      for part <- ["", "280\r\nabc"] do
        s = speaking(c, 640)
        :ok = :gen_tcp.send(s, part)
        Process.sleep(60)
        assert {200, _} = post(c.local, "/v1/llmos/devices/speaker-2/stop", %{})
        assert {200, %{"stopped" => "stopped", "played_ms" => 20}} = answer(s)
        assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "stopped"}}
      end
    end

    test "all of a body that ended is heard before the answer" do
      c = ready()
      # Sent faster than it is heard, with a sample cut in two by a chunk.
      sound = for i <- 1..4_000, into: <<>>, do: <<i::16>>
      <<a::binary-size(1_001), b::binary>> = sound
      s = speaking(c, 640)
      for part <- [a, b], do: :ok = say(s, part)
      :ok = said(s)
      assert {200, %{"played_ms" => ms, "stopped" => nil}} = answer(s)
      assert ms == div(8_640 * 1000, 32_000)
      assert for({:play, :s, d} <- FakeSound.log(), into: "", do: d) == :binary.copy(<<1, 2>>, 320) <> sound
      assert until(fn -> free?("speaker-2") end)
    end

    test "a driver that does not close is killed, and so is a connection nobody reads" do
      c = ready()
      s = listening(c)
      FakeSound.set(close: :hangs)
      # Fills the socket: the process of the connection sits in a write.
      Process.sleep(300)
      t = System.monotonic_time(:millisecond)
      assert {200, _} = grant(c, "alpha", "audio.input", false)
      assert System.monotonic_time(:millisecond) - t < 300
      assert free?("mic-1")
      nothing_more(s)
    end
  end

  describe "rule 3: the audit log" do
    test "who did what is written; asking for what is already so writes nothing" do
      c = ready([{"alpha", ["audio.input"]}])
      grant(c, "alpha", "audio.input")
      grant(c, "alpha", "audio.input", false)
      grant(c, "alpha", "audio.input", false)

      assert [
               %{"device_grant" => %{"event" => "granted", "authorized_by" => "admin"}, "admin" => %{"method" => "secret"}},
               %{"device_grant" => %{"event" => "revoked", "authorized_by" => "none"}} = revoke
             ] = entries()

      refute Map.has_key?(revoke, "admin")

      for e <- entries(),
          do: assert(Schema.validate(@state, %{"llmos_state" => 1, "kind" => "audit", "prev" => @zero, "entry" => e}) == :ok)
    end

    test "when it cannot be written: no grant, and a revoke still stops" do
      dir = with_disk()
      c = ready([{"alpha", @both}, {"beta", ["audio.input"]}])
      {200, _} = grant(c, "beta", "audio.input", false)
      s = listening(c)
      break_disk(dir)

      assert {503, %{"error" => %{"type" => "persistence_degraded"}}} = grant(c, "beta", "audio.input")
      refute Enum.find(Devices.grants(), &(&1["app"] == "beta"))["granted"]
      assert {403, _} = c |> listen("beta") |> answer()

      assert {503, %{"error" => %{"type" => "persistence_degraded"}}} = grant(c, "alpha", "audio.input", false)
      refute FakeSound.open?(:m)
      nothing_more(s)
      assert {403, _} = c |> listen("alpha") |> answer()
      # Asked again, it is still not on the disk.
      assert {503, _} = grant(c, "alpha", "audio.input", false)

      # The server crashes: what the disk does not know is not forgotten.
      crash_devices()
      refute Enum.find(Devices.grants(), &(&1["app"] == "alpha" and &1["permission"] == "audio.input"))["granted"]
      assert Enum.find(Devices.grants(), &(&1["app"] == "alpha" and &1["permission"] == "audio.output"))["granted"]

      # After a reboot the disk is right, and it says granted.
      fix_disk(dir)
      reboot()
      assert Enum.find(Devices.grants(), &(&1["app"] == "alpha" and &1["permission"] == "audio.input"))["granted"]
    end

    test "a permission survives reboots, and the log being cut" do
      dir = with_disk()
      c = ready([{"alpha", @both}])
      grant(c, "alpha", "audio.output", false)
      want = Devices.grants()
      reboot()
      assert Devices.grants() == want

      # The file alone (the log has been cut), then the log alone.
      for p <- Path.wildcard(Path.join(dir, "audit*.jsonl")), do: File.rm!(p)
      reboot()
      assert Devices.grants() == want
      grant(c, "alpha", "audio.output")
      grant(c, "alpha", "audio.input", false)
      want = Devices.grants()
      for p <- Path.wildcard(Path.join(dir, "device_grants*")), do: File.rm!(p)
      reboot()
      assert Devices.grants() == want

      # A file cut short: the spare is whole.
      p = Path.join(dir, "device_grants.json")
      File.write!(p, "{\"llmos_dev")
      reboot()
      assert Devices.grants() == want
    end

    test "a revoke that only the log has is answered as not kept" do
      dir = with_disk()
      c = ready([{"alpha", ["audio.input"]}])
      p = Path.join(dir, "device_grants.json.new")
      File.rm!(p)
      File.mkdir!(p)
      assert {503, _} = grant(c, "alpha", "audio.input", false)
      assert [%{"granted" => false}] = Devices.grants()
      # The next boot reads the log.
      File.rmdir!(p)
      reboot()
      assert [%{"granted" => false}] = Devices.grants()
    end
  end

  describe "rule 4: nothing starts by itself" do
    test "an app that dies closes the device" do
      c = ready()
      s = listening(c)
      :gen_tcp.close(s)
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "closed"}}, 500
      refute FakeSound.open?(:m)

      # While it speaks: what it had sent is heard, and no more.
      s = speaking(c, 9_600)
      :gen_tcp.close(s)
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "closed"}}, 1_000
      refute FakeSound.open?(:s)
    end

    test "its token dies with it, and so does a use that goes on elsewhere" do
      c = ready()
      listening(c)
      old = c.tokens["alpha"]
      # As when its process ends: LlmOs.Apps sees the exit status.
      %{apps: %{"alpha" => %{port: port}}} = :sys.get_state(LlmOs.Apps)
      File.rm!(Path.join([c.root, "alpha", "token"]))
      send(LlmOs.Apps, {port, {:exit_status, 1}})
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "closed"}}, 500
      assert {401, _} = get(c.local, "/v1/llmos/devices/mic-1/stream", bearer(old))
      # The new start has a new one.
      send(LlmOs.Apps, {:restart, "alpha"})
      new = token(c.root, "alpha")
      assert new != old
      c = %{c | tokens: %{"alpha" => new}}
      listening(c)

      # What a dead app had sent already is not heard to its end.
      s = speaking(c, 64_000)
      %{apps: %{"alpha" => %{port: port}}} = :sys.get_state(LlmOs.Apps)
      send(LlmOs.Apps, {port, {:exit_status, 1}})
      assert {200, %{"stopped" => "closed", "played_ms" => ms}} = answer(s)
      assert ms < 1_000
    end

    test "an unplugged device: cut off, out of the list, told; plugged in again it is another" do
      c = ready()
      s = listening(c)
      assert [%{"id" => "speaker-2"}] = FakeSound.plug([FakeSound.speaker(:s)])
      refute FakeSound.open?(:m)
      nothing_more(s)
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "removed"}}
      assert_receive {:device_event, %{"type" => "device_removed", "device" => %{"id" => "mic-1", "in_use_by" => nil}} = e}
      assert Schema.validate(@schema, e) == :ok
      assert {404, _} = c |> listen("alpha") |> answer()

      assert [_, %{"id" => "mic-3", "in_use_by" => nil} = d] = FakeSound.plug([FakeSound.speaker(:s), FakeSound.mic(:m2, "a\nb\e[31m" <> String.duplicate("x", 200))])
      assert Schema.validate(@schema, d) == :ok
      refute d["name"] =~ ~r/[\n\e]/
      refute_receive {:device_event, %{"type" => "use_started"}}, 50
      # The permission is for the kind: no new question.
      listening(c, "alpha", "mic-3")
    end

    test "the driver sees it gone first" do
      c = ready()
      listening(c)
      FakeSound.break(:m, :removed)
      assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "removed"}}
      assert_receive {:device_event, %{"type" => "device_removed"}}
      assert [%{"id" => "speaker-2"}] = Devices.list()
    end

    test "a driver that fails or crashes ends the use, once" do
      c = ready()

      for how <- [:eio, :crash] do
        s = listening(c)
        FakeSound.break(:m, how)
        assert_receive {:device_event, %{"type" => "use_stopped", "reason" => "failed"}}
        nothing_more(s)
        refute_receive {:device_event, _}, 50
      end

      s = speaking(c, 6_400)
      FakeSound.break(:s, :eio)
      assert {200, %{"stopped" => "failed"}} = answer(s)
    end

    test "a device that does not open" do
      c = ready()
      FakeSound.set(open: {:failed, :ebusy})
      assert {503, %{"error" => %{"code" => "device_failed"}}} = c |> listen("alpha") |> answer()
      assert free?("mic-1")

      # And one that takes long, while its permission is taken back.
      FakeSound.set(open: :hangs)
      s = listen(c, "alpha")
      assert until(fn -> not free?("mic-1") end)
      assert {200, _} = grant(c, "alpha", "audio.input", false)
      assert {403, %{"error" => %{"code" => "device_not_granted"}}} = answer(s)
    end

    test "the server crashes: the device closes, the connection ends, nothing comes back" do
      c = ready()
      s = listening(c)
      crash_devices()
      assert until(fn -> not FakeSound.open?(:m) end)
      assert rest(s) =~ ~r/0\r\n\r\n\z/
      assert until(fn -> length(Devices.list()) == 2 end)
      assert free?("mic-1")
    end
  end

  describe "rule 5: a permission and a revoke at once" do
    test "whatever comes together, a device is never open without its permission" do
      c = ready([{"alpha", @both}, {"beta", @both}])
      seed = ExUnit.configuration()[:seed]
      stop = :atomics.new(1, [])

      # Looks at one state of the server at a time, all along.
      watch =
        Task.async(fn ->
          Stream.repeatedly(fn ->
            s = :sys.get_state(Devices)
            revoking = for {k, false, _, _} <- s.changes, do: k
            for {_, u} <- s.uses, do: {u.app, u.kind} in s.grants.granted and {u.app, u.kind} not in revoking
          end)
          |> Enum.reduce_while([], fn oks, acc ->
            if :atomics.get(stop, 1) == 1, do: {:halt, acc}, else: {:cont, [Enum.all?(oks) | acc]}
          end)
        end)

      workers =
        for n <- 1..6 do
          Task.async(fn ->
            :rand.seed(:exsss, {seed, n, 7})

            for _ <- 1..25 do
              app = Enum.random(["alpha", "beta"])

              case :rand.uniform(4) do
                1 ->
                  {200, %{"granted" => true}} = grant(c, app, "audio.input")

                2 ->
                  {200, %{"granted" => false}} = grant(c, app, "audio.input", false)

                3 ->
                  {200, _} = post(c.local, "/v1/llmos/devices/mic-1/stop", %{})

                4 ->
                  s = listen(c, app)
                  {status, _, _} = head(s)
                  true = status in [200, 403, 409, 503]
                  Process.sleep(:rand.uniform(15))
                  :gen_tcp.close(s)
              end
            end
          end)
        end

      Task.await_many(workers, 30_000)
      :atomics.put(stop, 1, 1)
      seen = Task.await(watch)
      assert seen != [] and Enum.all?(seen)

      # The log, replayed, is what is allowed now, and it never says the same twice.
      by_app = Enum.group_by(entries(), &{&1["device_grant"]["app"], &1["device_grant"]["permission"]}, & &1["device_grant"]["event"])
      for {_, events} <- by_app, do: assert(events == Enum.take(Stream.cycle(["granted", "revoked"]), length(events)))

      for g <- Devices.grants(),
          do: assert(g["granted"] == (List.last(by_app[{g["app"], g["permission"]}]) == "granted"))

      assert until(fn -> free?("mic-1") end)
      refute FakeSound.open?(:m)
    end

    test "a revoke that comes while the grant is being written stops what the grant allows" do
      c = ready([{"alpha", ["audio.input"]}])
      grant(c, "alpha", "audio.input", false)
      # The disk is slow: Control answers nobody for a while.
      :sys.suspend(Control)
      yes = Task.async(fn -> grant(c, "alpha", "audio.input") end)
      assert until(fn -> length(:sys.get_state(Devices).changes) == 1 end)
      no = Task.async(fn -> grant(c, "alpha", "audio.input", false) end)
      assert until(fn -> length(:sys.get_state(Devices).changes) == 2 end)
      # A stop does not wait for the disk.
      assert {200, _} = post(c.local, "/v1/llmos/devices/mic-1/stop", %{})
      :sys.resume(Control)
      assert {200, %{"granted" => true}} = Task.await(yes)
      assert {200, %{"granted" => false}} = Task.await(no)
      assert {403, _} = c |> listen("alpha") |> answer()
      assert ["granted", "revoked", "granted", "revoked"] = Enum.map(entries(), & &1["device_grant"]["event"])
    end
  end

  # -------------------------------------------------------------- the disk

  defp with_disk do
    dir = Path.join(System.tmp_dir!(), "llmos-grants-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    Application.put_env(:llmos, :state_dir, dir)
    LlmOs.State.keep()
    restart_state()

    on_exit(fn ->
      Application.delete_env(:llmos, :state_dir)
      File.rm_rf!(dir)
      restart_state()
    end)

    dir
  end

  defp restart_state do
    for m <- [LlmOs.Task, Control, LlmOs.Store], Process.whereis(m), do: :ok = GenServer.stop(m)
    for m <- [LlmOs.Store, Control, LlmOs.Task], do: {:ok, _} = GenServer.start(m, [], name: m)
  end

  # Writes fail from now on: the files are closed under the server.
  defp break_disk(_dir) do
    :sys.replace_state(LlmOs.Store, fn s ->
      :file.close(s.audit_fd)
      s
    end)
  end

  defp fix_disk(_dir), do: :ok

  defp reboot do
    stop_supervised!(Devices)
    LlmOs.State.keep()
    restart_state()
    start_supervised!({Devices, driver: FakeSound, indicator: fn _, _ -> :ok end})
  end

  defp crash_devices do
    pid = Process.whereis(Devices)
    m = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^m, _, _, _}
    until(fn -> Process.whereis(Devices) not in [nil, pid] end)
  end
end
