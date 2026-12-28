defmodule LlmOs.ConfineTest do
  @moduledoc """
  Who runs shut in, who asks, and who may answer (docs/security-layers.ko.md
  3.1 and 5), with a launcher that only says what it is told to. Whether the
  kernel holds an app is for scripts/confine-test.py, on the machine.
  """
  use ExUnit.Case, async: false
  import Plug.Test
  import LlmOs.DeviceApps, only: [until: 1]
  alias LlmOs.{Apps, Control, Devices, FakeSound}
  alias LlmOs.Apps.Confine

  @ok "confine: ok user,files,processes,network,limits,syscalls"

  setup do
    data = Path.join(System.tmp_dir!(), "llmos-confine-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.rm_rf!(data)
    File.mkdir_p!(Path.join(data, "apps"))
    launcher = Path.join(data, "launcher")
    old = System.get_env("UNIAPP_DATA")
    System.put_env("UNIAPP_DATA", data)
    System.put_env("KERNEL_CMDLINE", "llmos.admin_token=confine-admin")
    Application.put_env(:llmos, :confine, launcher)
    Application.put_env(:llmos, :confine_give, fn _, _ -> :ok end)
    Control.reset()

    on_exit(fn ->
      Control.reset()
      Application.delete_env(:llmos, :confine)
      Application.delete_env(:llmos, :confine_give)
      if old, do: System.put_env("UNIAPP_DATA", old), else: System.delete_env("UNIAPP_DATA")
      System.delete_env("KERNEL_CMDLINE")
      # A launcher that was just started may still be writing its log.
      until(fn -> match?({:ok, _}, File.rm_rf(data)) end)
      File.rm_rf!("/tmp/apps/cf_app")
    end)

    {:ok, data: data, launcher: launcher}
  end

  # Says `first`, then what it was given, and ends as the real one does.
  defp launcher(path, first, code \\ nil) do
    File.write!(path, """
    #!/bin/sh
    echo "#{first}"
    #{if code, do: "exit #{code}"}
    { echo "args $*"; env | sed "s/^/env /"; } > "$0.tmp"
    mv "$0.tmp" "$0.log"
    exec cat > /dev/null
    """)

    File.chmod!(path, 0o755)
  end

  defp package(root, extra \\ %{}, id \\ "cf_app") do
    dir = Path.join(root, id)
    File.mkdir_p!(Path.join(dir, "bin"))
    bin = Path.join(dir, "bin/app")
    File.write!(bin, "#!/bin/sh\necho runs open\nexec cat > /dev/null\n")
    File.chmod!(bin, 0o755)
    m = %{"llmos_app" => 1, "id" => id, "kind" => "exec", "exec" => %{"path" => "bin/app", "args" => ["-x"]}}
    File.write!(Path.join(dir, "llmos-app.json"), JSON.encode!(Map.merge(m, extra)))
  end

  defp start do
    FakeSound.setup([])
    start_supervised!({Devices, driver: FakeSound, indicator: fn _, _ -> :ok end})
    start_supervised!(Apps)
    app()
  end

  defp app(id \\ "cf_app"), do: Enum.find(Apps.list(), &(&1.id == id))
  defp state?(s), do: until(fn -> app().state == s end)

  defp grant(granted, headers) do
    body = JSON.encode!(%{app: "cf_app", permission: "unconfined", granted: granted})
    conn = conn(:post, "/v1/llmos/devices/grants", body) |> Plug.Conn.put_req_header("content-type", "application/json")
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    conn = conn |> Plug.Conn.put_private(:llmos_local, true) |> LlmOs.Router.call(LlmOs.Router.init([]))
    {conn.status, JSON.decode!(conn.resp_body)}
  end

  defp by_console(granted), do: Devices.set_grant("cf_app", "unconfined", granted, {"console", nil})

  test "each id has a user of its own, the same every time and above those of files" do
    ids = for i <- 1..2000, do: Confine.uid("app-#{i}")
    assert Confine.uid("notes") == Confine.uid("notes")
    assert length(Enum.uniq(ids)) == 2000
    assert Enum.all?(ids, &(&1 >= 2 ** 30 and &1 < 2 ** 31))
  end

  test "limits: a quarter of the machine for all, half of that for one" do
    mb = 1024 * 1024
    assert Confine.memory(8 * 1024 * 1024) == {2048 * mb, 1024 * mb}
    assert Confine.memory(256 * 1024) == {128 * mb, 64 * mb}
  end

  test "only the whole list is an answer" do
    assert {:ok, ~w(user files processes network limits syscalls)} = Confine.answer(@ok)
    assert {:error, "the launcher says only: user,files"} = Confine.answer("confine: ok user,files")
    assert {:error, "files: landlock"} = Confine.answer("confine: fail files: landlock\n")
    assert :other = Confine.answer("hello")
  end

  test "an exec app of the data disk runs through the launcher, and is said to be isolated", c do
    package(Path.join(c.data, "apps"))
    launcher(c.launcher, @ok)

    start()
    assert state?(:running)
    assert %{isolation: %{level: "isolated", enforced: [_, _, _, _, _, _]}} = app()
    assert [] = Devices.grants()
    assert Apps.get("cf_app").socket == "/tmp/apps/cf_app/run/app.sock"
    assert until(fn -> File.exists?(c.launcher <> ".log") end)
    out = File.read!(c.launcher <> ".log")
    assert out =~ ~r{args --id cf_app --uid \d+ --package \S+/apps/cf_app .* -- /app/bin/app -x}
    assert out =~ "env LLMOS_API_SOCKET=/run/llmos/api.sock"
    assert out =~ "env LLMOS_APP_DATA=/data"
    refute out =~ "LLMOS_API_URL"
    refute out =~ "KERNEL_CMDLINE"
  end

  test "one that cannot be shut in does not run until a person allows it; taken back, it stops", c do
    package(Path.join(c.data, "apps"))
    launcher(c.launcher, "confine: fail files: landlock: none", 126)
    start()
    assert state?(:failed)
    assert app().error =~ "landlock: none"
    refute Map.has_key?(app(), :isolation)
    assert [%{"app" => "cf_app", "permission" => "unconfined", "granted" => false}] = Devices.grants()

    assert {:ok, _} = by_console(true)
    assert state?(:running)
    assert %{isolation: %{level: "none", enforced: []}} = app()

    assert {200, %{"granted" => false}} = grant(false, [])
    assert state?(:failed)
  end

  test "no launcher: the same", c do
    package(Path.join(c.data, "apps"))
    start()
    assert state?(:failed)
    assert app().error =~ "no launcher"
  end

  test "neither the admin token nor a local request allows it, only the machine's own screens", c do
    package(Path.join(c.data, "apps"), %{"permissions" => ["unconfined"]})
    launcher(c.launcher, @ok)
    start()
    assert state?(:failed)
    assert {403, %{"error" => %{"code" => "console_only"}}} = grant(true, [{"x-llmos-admin-token", "confine-admin"}])
    assert {403, _} = grant(true, [])
    assert {:error, :console_only} = Devices.set_grant("cf_app", "unconfined", true, {"admin", %{}})
    assert app().state == :failed

    # The home screen's line, with the word it was given; and without.
    LlmOs.Display.allow(["guess", "cf_app"], "word")
    LlmOs.Display.allow(["-", "cf_app"], nil)
    assert app().state == :failed
    LlmOs.Display.allow(["word", "cf_app"], "word")
    assert state?(:running)
    # It asked to run unconfined: the launcher is not even tried.
    assert app().isolation.level == "none"
  end

  test "a permission is for the app that asked: others are not found" do
    start()
    assert {:error, :not_found} = by_console(true)
  end

  test "a screen, and an app inside beam.smp, wait too", c do
    package(Path.join(c.data, "apps"), %{"kind" => "screen", "screen" => %{"assets" => "assets"}, "exec" => nil})
    start()
    assert %{state: :failed} = app()
    assert [%{"permission" => "unconfined"}] = Devices.grants()
  end

  test "an app of the image is confined when it can be and needs no permission when it cannot", c do
    root = Path.join(c.data, "image")
    package(root)
    System.put_env("LLMOS_APPS_ROOT", root)
    on_exit(fn -> System.delete_env("LLMOS_APPS_ROOT") end)
    launcher(c.launcher, "confine: fail limits: none", 126)
    start()
    assert state?(:running)
    assert app().isolation.level == "none"
    assert [] = Devices.grants()

    stop_supervised!(Apps)
    launcher(c.launcher, @ok)
    start_supervised!(Apps)
    assert state?(:running)
    assert app().isolation.level == "isolated"
  end
end
