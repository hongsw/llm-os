defmodule LlmOs.AppsManifestTest do
  use ExUnit.Case, async: true
  alias LlmOs.Apps.Manifest

  @dir "/opt/apps/hello"

  defp m(extra),
    do:
      Map.merge(
        %{"llmos_app" => 1, "id" => "hello", "kind" => "otp", "otp" => %{"app" => "hello"}},
        extra
      )

  test "a minimal otp manifest" do
    assert {:ok,
            %{
              id: "hello",
              kind: :otp,
              otp: %{app: :hello, plug: nil},
              expose: false,
              name: "hello"
            }} =
             Manifest.parse(m(%{}), @dir)

    assert {:ok, %{otp: %{plug: Hello.Router}}} =
             Manifest.parse(m(%{"otp" => %{"app" => "hello", "plug" => "Hello.Router"}}), @dir)
  end

  test "exec and screen paths stay inside the package" do
    exec = %{"kind" => "exec", "otp" => nil, "exec" => %{"path" => "bin/hello"}}

    assert {:ok, %{exec: %{path: "/opt/apps/hello/bin/hello", args: []}}} =
             Manifest.parse(m(exec), @dir)

    for bad <- ["../x", "/bin/sh", "bin/../../x"] do
      assert {:error, _} = Manifest.parse(m(%{exec | "exec" => %{"path" => bad}}), @dir)
    end

    screen = %{
      "kind" => "screen",
      "screen" => %{"assets" => "screen/flutter_assets", "aot" => "screen/app.so"}
    }

    assert {:ok, %{screen: %{aot: "/opt/apps/hello/screen/app.so"}}} =
             Manifest.parse(m(screen), @dir)

    assert {:error, _} = Manifest.parse(m(%{"kind" => "screen"}), @dir)
  end

  test "bad manifests are refused with a reason" do
    assert {:error, "llmos_app is missing" <> _} =
             Manifest.parse(Map.delete(m(%{}), "llmos_app"), @dir)

    assert {:error, "llmos_app 2 " <> _} = Manifest.parse(m(%{"llmos_app" => 2}), @dir)
    assert {:error, "id must match" <> _} = Manifest.parse(m(%{"id" => "Hello"}), "/x/Hello")
    assert {:error, "id hello differs" <> _} = Manifest.parse(m(%{}), "/opt/apps/other")
    assert {:error, "kind must" <> _} = Manifest.parse(m(%{"kind" => "nif"}), @dir)
    assert {:error, "otp.app" <> _} = Manifest.parse(m(%{"otp" => %{}}), @dir)

    assert {:error, "otp.plug" <> _} =
             Manifest.parse(m(%{"otp" => %{"app" => "hello", "plug" => "x"}}), @dir)

    assert {:error, "expose" <> _} = Manifest.parse(m(%{"expose" => "yes"}), @dir)
  end
end

defmodule LlmOs.AppsTest do
  use ExUnit.Case, async: false
  import Plug.Test

  # Builds an OTP app package the way scripts/build-app.sh lays it out:
  # <root>/<id>/llmos-app.json and lib/<app>-<vsn>/ebin/{*.beam,<app>.app}.
  defp package(root, id, app, source, manifest_extra \\ %{}) do
    dir = Path.join(root, id)
    ebin = Path.join(dir, "lib/#{app}-0.1.0/ebin")
    File.mkdir_p!(ebin)

    mods =
      for {mod, bin} <- Code.compile_string(source) do
        File.write!(Path.join(ebin, "#{mod}.beam"), bin)
        # Unload what compile_string loaded: the app loader must load it.
        :code.purge(mod)
        :code.delete(mod)
        mod
      end

    spec =
      {:application, app,
       [
         vsn: ~c"0.1.0",
         modules: mods,
         applications: [:kernel, :stdlib, :elixir, :plug],
         registered: []
       ]}

    File.write!(Path.join(ebin, "#{app}.app"), :io_lib.format(~c"~p.~n", [spec]))

    manifest =
      Map.merge(
        %{
          "llmos_app" => 1,
          "id" => id,
          "name" => "T #{id}",
          "kind" => "otp",
          "otp" => %{
            "app" => "#{app}",
            "plug" => "#{app |> to_string() |> Macro.camelize()}.Router"
          }
        },
        manifest_extra
      )

    File.write!(Path.join(dir, "llmos-app.json"), JSON.encode!(manifest))
    dir
  end

  defp router_source(mod) do
    """
    defmodule #{mod}.Router do
      use Plug.Router
      plug :match
      plug :dispatch
      get "/" do
        env = Application.get_env(:#{Macro.underscore(mod)}, :llmos)
        send_resp(conn, 200, "hi " <> env["LLMOS_APP_ID"] <> " " <> Enum.join(conn.script_name, "/"))
      end
      match _, do: send_resp(conn, 404, "app 404")
    end
    """
  end

  setup do
    # unique_integer starts over in every `mix test` run, so the same name
    # comes back across runs: clear whatever an earlier run left there.
    root = Path.join(System.tmp_dir!(), "apps-#{System.unique_integer([:positive])}")
    File.rm_rf!(root)
    File.mkdir_p!(root)
    System.put_env("LLMOS_APPS_ROOT", root)

    on_exit(fn ->
      System.delete_env("LLMOS_APPS_ROOT")
      System.delete_env("KERNEL_CMDLINE")
      File.rm_rf!(root)
    end)

    {:ok, root: root}
  end

  defp start_apps do
    start_supervised!(LlmOs.Apps)
    # init sends itself :start_all; a call after it returns once it ran.
    LlmOs.Apps.list()
  end

  defp local(conn), do: Plug.Conn.put_private(conn, :llmos_local, true)
  defp route(conn), do: LlmOs.Router.call(conn, LlmOs.Router.init([]))

  test "discovers packages, reports bad ones, and honours llmos.apps", %{root: root} do
    package(root, "alpha", :t_alpha, router_source("TAlpha"))
    File.mkdir_p!(Path.join(root, "broken"))

    assert {[%{id: "alpha"}], [{bad, "no llmos-app.json"}]} = LlmOs.Apps.discover([root])
    assert Path.basename(bad) == "broken"

    System.put_env("KERNEL_CMDLINE", "llmos.apps=off")
    assert {[], []} = LlmOs.Apps.discover([root])
    refute LlmOs.Apps.any?()
    System.put_env("KERNEL_CMDLINE", "llmos.apps=other")
    assert {[], []} = LlmOs.Apps.discover([root])
  end

  test "an otp app starts, gets its settings and answers under /apps/<id>/ locally", %{root: root} do
    package(root, "beta", :t_beta, router_source("TBeta"))
    assert [%{id: "beta", state: :running, mount: "/apps/beta/", screen: false}] = start_apps()

    conn = conn(:get, "/apps/beta/") |> local() |> route()
    assert conn.status == 200
    assert conn.resp_body == "hi beta apps/beta"

    conn = conn(:get, "/apps/beta/nope") |> local() |> route()
    assert {conn.status, conn.resp_body} == {404, "app 404"}

    # Not exposed: the network port does not see it.
    assert (conn(:get, "/apps/beta/") |> route()).status == 404
    assert (conn(:get, "/apps/none/") |> local() |> route()).status == 404

    conn = conn(:get, "/v1/llmos/apps") |> route()

    assert [%{"id" => "beta", "state" => "running", "kind" => "otp"}] =
             JSON.decode!(conn.resp_body)["data"]
  end

  test "an exposed app is on the network port, behind llmos.api_key", %{root: root} do
    package(root, "gamma", :t_gamma, router_source("TGamma"), %{"expose" => true})
    start_apps()
    assert (conn(:get, "/apps/gamma/") |> route()).status == 200

    System.put_env("KERNEL_CMDLINE", "llmos.api_key=sekret")
    assert (conn(:get, "/apps/gamma/") |> route()).status == 401

    conn =
      conn(:get, "/apps/gamma/")
      |> Plug.Conn.put_req_header("authorization", "Bearer sekret")
      |> route()

    assert conn.status == 200
  end

  test "an app that redefines an llm-os module is refused, the others still run", %{root: root} do
    package(
      root,
      "bad",
      :t_bad,
      "defmodule LlmOs.Router.Evil do end\ndefmodule TBad.Router do end"
    )

    # Pretend the first module is ours: it is loaded before the app.
    defmodule Elixir.LlmOs.Router.Evil, do: nil
    package(root, "good", :t_good, router_source("TGood"))

    assert [%{id: "bad", state: :failed, error: err}, %{id: "good", state: :running}] =
             start_apps()

    assert err =~ "already exists in llm-os"
  end

  test "libraries llm-os already has are not loaded twice", %{root: root} do
    dir = package(root, "delta", :t_delta, router_source("TDelta"))
    # A stale copy of plug inside the package: must be skipped, not loaded.
    fake = Path.join(dir, "lib/plug-0.0.1/ebin")
    File.mkdir_p!(fake)

    File.write!(
      Path.join(fake, "plug.app"),
      "{application, plug, [{vsn, \"0.0.1\"}, {modules, []}]}.\n"
    )

    before = Application.spec(:plug, :vsn)

    assert [%{state: :running}] = start_apps()
    assert Application.spec(:plug, :vsn) == before
  end

  test "an exec app's answers are relayed from its Unix socket, streaming included", %{root: root} do
    # Inside this test's own directory, which on_exit removes: a socket file
    # left in the shared tmp dir by an earlier run made Bandit fail with
    # :eaddrinuse when unique_integer gave the same number again.
    sock = Path.join(root, "app.sock")

    defmodule Echo do
      import Plug.Conn
      def init(o), do: o

      def call(%{request_path: "/sse"} = conn, _) do
        conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
        {:ok, conn} = chunk(conn, "data: 1\n\n")
        {:ok, conn} = chunk(conn, "data: 2\n\n")
        conn
      end

      def call(conn, _) do
        {:ok, body, conn} = read_body(conn)

        send_resp(
          conn,
          201,
          "#{conn.method} #{conn.request_path}?#{conn.query_string} #{body} local=#{get_req_header(conn, "x-llmos-local")}"
        )
      end
    end

    start_supervised!({Bandit, plug: Echo, ip: {:local, sock}, port: 0, startup_log: false})

    conn = conn(:post, "/apps/x/a/b?q=1", "body") |> local() |> LlmOs.Apps.Mount.proxy(sock)
    assert {conn.status, conn.resp_body} == {201, "POST /a/b?q=1 body local=1"}

    conn = conn(:get, "/apps/x/sse") |> local() |> LlmOs.Apps.Mount.proxy(sock)
    assert conn.status == 200
    assert conn.resp_body == "data: 1\n\ndata: 2\n\n"
    assert Plug.Conn.get_resp_header(conn, "content-type") |> hd() =~ "text/event-stream"

    conn = conn(:get, "/apps/x/") |> local() |> LlmOs.Apps.Mount.proxy(sock <> ".missing")
    assert conn.status == 502
  end

  test "an exec app runs as its own process and its memory is reported", %{root: root} do
    dir = Path.join(root, "proc")
    File.mkdir_p!(Path.join(dir, "bin"))
    bin = Path.join(dir, "bin/app")
    # Ends when its stdin closes, as the contract asks.
    File.write!(bin, "#!/bin/sh\nexec cat > /dev/null\n")
    File.chmod!(bin, 0o755)

    File.write!(
      Path.join(dir, "llmos-app.json"),
      ~s({"llmos_app": 1, "id": "proc", "kind": "exec", "exec": {"path": "bin/app"}})
    )

    assert [%{id: "proc", state: :running, rss_kb: kb}] = start_apps()
    if File.exists?("/proc/self/status"), do: assert(is_integer(kb) and kb > 0), else: assert(kb == nil)
    assert LlmOs.System.rss_kb("no-such-pid") == nil
  end

  test "screens: only local callers may switch, and only to an app with a screen", %{root: root} do
    package(root, "eps", :t_eps, router_source("TEps"))
    start_apps()
    assert (conn(:post, "/v1/llmos/apps/eps/open") |> route()).status == 403
    assert (conn(:post, "/v1/llmos/apps/eps/open") |> local() |> route()).status == 409
    assert (conn(:post, "/v1/llmos/apps/none/open") |> local() |> route()).status == 404
    # No Flutter screen under mix test.
    assert (conn(:post, "/v1/llmos/screen/home") |> local() |> route()).status == 409
  end
end
