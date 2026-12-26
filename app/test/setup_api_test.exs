defmodule LlmOs.SetupApiTest do
  use ExUnit.Case, async: true
  import Plug.Test

  alias LlmOs.SetupApi

  test "gateway choice keeps the key apart from the saved fields" do
    assert {:ok, choice, "sk-1"} =
             SetupApi.validate(%{
               "backend" => "gateway",
               "upstream" => "https://host.example/v1",
               "model" => "m",
               "lang" => "ko",
               "api_key" => "sk-1"
             })

    assert choice == %{
             "backend" => "gateway",
             "upstream" => "https://host.example/v1",
             "model" => "m",
             "lang" => "ko"
           }
  end

  test "bad fields are 400s" do
    assert {400, _, _} = SetupApi.validate(%{"backend" => "gateway", "upstream" => "ftp://x"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "gateway"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "other"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "builtin", "api_key" => "k"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "builtin", "model" => "/etc/passwd"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "builtin", "lang" => "fr"})
    assert {400, _, _} = SetupApi.validate([1])
    assert {:ok, %{"backend" => "builtin"}, nil} = SetupApi.validate(%{"backend" => "builtin"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "builtin", "tz" => "Mars/Olympus"})
    assert {400, _, _} = SetupApi.validate(%{"backend" => "builtin", "tz" => 9})

    assert {:ok, %{"backend" => "builtin", "tz" => "Asia/Seoul"}, nil} =
             SetupApi.validate(%{"backend" => "builtin", "tz" => "Asia/Seoul"})
  end
end

defmodule LlmOs.SetupApiLiveTest do
  use ExUnit.Case, async: false
  import Plug.Test

  setup do
    dir = Path.join(System.tmp_dir!(), "sapi-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = System.get_env("UNIAPP_DATA")
    System.put_env("UNIAPP_DATA", dir)
    LlmOs.Setup.clear()

    on_exit(fn ->
      if old, do: System.put_env("UNIAPP_DATA", old), else: System.delete_env("UNIAPP_DATA")
      :persistent_term.erase({LlmOs.Setup, :current})
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  # `llmos.admin_token=` on the command line, for changes that need it.
  defp admin do
    old = System.get_env("KERNEL_CMDLINE")
    System.put_env("KERNEL_CMDLINE", "llmos.admin_token=adm")

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
    end)
  end

  defp req(method, body \\ nil, local \\ true) do
    c =
      conn(method, "/v1/llmos/setup", body && JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    c = if local, do: Plug.Conn.put_private(c, :llmos_local, true), else: c

    c =
      if System.get_env("KERNEL_CMDLINE") == "llmos.admin_token=adm",
        do: Plug.Conn.put_req_header(c, "x-llmos-admin-token", "adm"),
        else: c

    c = LlmOs.Router.call(c, [])
    {c.status, JSON.decode!(c.resp_body)}
  end

  test "the screen's socket saves a choice through LlmOs.Setup", %{dir: dir} do
    admin()

    assert {200,
            %{"needed" => true, "current" => nil, "configured_by" => nil, "has_api_key" => false}} =
             req(:get)

    assert {200, %{"saved" => true, "applies" => "now", "current" => cur}} =
             req(:post, %{
               "backend" => "gateway",
               "upstream" => "http://h/v1",
               "model" => "m",
               "api_key" => "sk-x"
             })

    assert cur == %{"backend" => "gateway", "upstream" => "http://h/v1", "model" => "m"}
    assert File.read!(Path.join(dir, "llmos/upstream_api_key")) == "sk-x\n"

    assert {200, %{"configured_by" => "saved", "has_api_key" => true, "needed" => false} = g} =
             req(:get)

    refute JSON.encode!(g) =~ "sk-x"
  end

  test "the time zone: listed in GET, saved alone or with a choice, kept across reloads", %{
    dir: dir
  } do
    admin()
    assert {200, %{"timezones" => zones}} = req(:get)
    assert %{"id" => "Asia/Seoul", "offset_minutes" => 540, "dst" => "none"} =
             Enum.find(zones, &(&1["id"] == "Asia/Seoul"))

    # Only the zone, before any backend choice: kept, the first screen is
    # still needed, and `current` names the backend running now.
    assert {200, %{"saved" => true, "current" => %{"backend" => _, "tz" => "Asia/Seoul"}}} =
             req(:post, %{"tz" => "Asia/Seoul"})

    assert JSON.decode!(File.read!(Path.join([dir, "llmos", "setup.json"]))) == %{"tz" => "Asia/Seoul"}
    assert {200, %{"needed" => true, "current" => nil}} = req(:get)
    assert LlmOs.Setup.reload() == nil
    assert LlmOs.Setup.tz() == "Asia/Seoul"

    # A backend choice without tz keeps the saved zone.
    assert {200, %{"current" => %{"backend" => "gateway", "tz" => "Asia/Seoul"}}} =
             req(:post, %{"backend" => "gateway", "upstream" => "http://h/v1"})

    # The zone alone again: the backend stays.
    assert {200, %{"current" => %{"backend" => "gateway", "tz" => "Europe/Berlin"}}} =
             req(:post, %{"tz" => "Europe/Berlin"})

    LlmOs.Setup.reload()

    assert LlmOs.Setup.current() ==
             %{"backend" => "gateway", "upstream" => "http://h/v1", "tz" => "Europe/Berlin"}
    assert {200, %{"current" => %{"tz" => "Europe/Berlin"}}} = req(:get)

    assert {400, _} = req(:post, %{"tz" => "Nowhere/City"})
    assert {400, _} = req(:post, %{"tz" => "Asia/Seoul", "api_key" => "k"})
  end

  test "the time-zone-only form is not refused when the command line chose the backend" do
    old = System.get_env("KERNEL_CMDLINE")
    System.put_env("KERNEL_CMDLINE", "llmos.backend=builtin")

    try do
      assert {409, _} = req(:post, %{"backend" => "builtin"})

      assert {200, %{"current" => %{"backend" => "builtin", "tz" => "Asia/Tokyo"}}} =
               req(:post, %{"tz" => "Asia/Tokyo"})

      assert {200, %{"configured_by" => "cmdline", "current" => %{"backend" => "builtin", "tz" => "Asia/Tokyo"}}} =
               req(:get)
    after
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
    end
  end

  test "over the network a time zone change needs the admin token too" do
    assert {403, _} = req(:post, %{"tz" => "Asia/Seoul"}, false)
  end

  test "over the network a change needs the admin token" do
    assert {403, %{"error" => %{"type" => "permission_error"}}} =
             req(:post, %{"backend" => "gateway", "upstream" => "http://h/v1"}, false)

    assert LlmOs.Setup.current() == nil
  end

  test "over the network a signed token needs scope setup" do
    old = System.get_env("KERNEL_CMDLINE")

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
    end)

    {pub, priv} = LlmOs.AdminToken.keypair()

    System.put_env(
      "KERNEL_CMDLINE",
      "llmos.admin_key=k1:#{Base.url_encode64(pub, padding: false)}"
    )

    now = System.os_time(:second)

    token = fn scope ->
      LlmOs.AdminToken.sign(
        %{
          "llmos_admin_token" => 1,
          "kid" => "k1",
          "scope" => scope,
          "iat" => now,
          "exp" => now + 60,
          "jti" => "setup_test_1"
        },
        priv
      )
    end

    send_with = fn t ->
      c =
        conn(
          :post,
          "/v1/llmos/setup",
          JSON.encode!(%{"backend" => "gateway", "upstream" => "http://h/v1"})
        )
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("x-llmos-admin-token", t)
        |> LlmOs.Router.call([])

      {c.status, JSON.decode!(c.resp_body)}
    end

    assert {403, %{"error" => %{"code" => "token_scope"}}} = send_with.(token.(["approve"]))
    assert LlmOs.Setup.current() == nil
    assert {200, %{"saved" => true}} = send_with.(token.(["setup"]))
  end
end
