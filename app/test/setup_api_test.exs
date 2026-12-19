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

  defp req(method, body \\ nil, local \\ true) do
    c =
      conn(method, "/v1/llmos/setup", body && JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    c = if local, do: Plug.Conn.put_private(c, :llmos_local, true), else: c
    c = LlmOs.Router.call(c, [])
    {c.status, JSON.decode!(c.resp_body)}
  end

  test "the screen's socket saves a choice through LlmOs.Setup", %{dir: dir} do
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

  test "over the network a change needs the admin token" do
    assert {403, %{"error" => %{"type" => "permission_error"}}} =
             req(:post, %{"backend" => "gateway", "upstream" => "http://h/v1"}, false)

    assert LlmOs.Setup.current() == nil
  end
end
