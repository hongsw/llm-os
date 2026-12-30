defmodule LlmOs.AppAccessTest do
  @moduledoc """
  Who may ask what on the local listeners (docs/security-layers.ko.md 3.3 and
  step 1 of section 6), over real sockets: without a token, with a wrong one,
  as an app, as the home screen.
  """
  use ExUnit.Case, async: false
  import LlmOs.DeviceApps
  alias LlmOs.{AppToken, Control, Devices, FakeSound}

  @moduletag :capture_log

  setup do
    Control.reset()
    LlmOs.Task.reset()

    on_exit(fn ->
      Control.reset()
      LlmOs.Task.reset()
    end)

    c = start([{"alpha", ["audio.output"]}, {"beta", ["audio.output"]}], [FakeSound.speaker(:s)])
    {:home, port} = c.local
    until(fn -> length(Devices.list()) == 1 end)
    Map.merge(c, %{port: port, alpha: bearer(c.tokens["alpha"]), beta: bearer(c.tokens["beta"])})
  end

  defp code({status, %{"error" => e}}), do: {status, e["code"] || e["type"]}
  defp code({status, _}), do: status

  # Every route of the router but /healthz, as {method, path}.
  defp routes do
    text = File.read!(Path.expand("../lib/llmos/router.ex", __DIR__))

    for [_, m, p] <- Regex.scan(~r/^  (get|post) "([^"]+)" do$/m, text), p != "/healthz" do
      {String.upcase(m), p |> String.replace(":id", "alpha") |> String.replace("*_rest", "x")}
    end
  end

  test "without a token, or with a wrong one, nothing but /healthz answers", c do
    assert length(routes()) > 20
    dead = AppToken.issue("gone")
    AppToken.drop("gone")

    for headers <- [[], bearer("x"), bearer("llm-os-local"), bearer(dead), bearer("home"), [{"x-llmos-local", "1"}], admin()],
        {method, path} <- routes() ++ [{"GET", "/apps/alpha/x"}, {"PUT", "/v1/llmos/setup"}, {"GET", "/nowhere"}] do
      s = request(c.port, method, path, headers, if(method == "GET", do: nil, else: "{}"))
      assert {path, code(answer(s))} == {path, {401, "app_token"}}
      :gen_tcp.close(s)
    end

    for h <- [[], bearer("x"), c.alpha], do: assert({200, _, _} = c.port |> request("GET", "/healthz", h) |> head())
  end

  test "an app reads the state and the lists", c do
    for path <- ~w(/v1/llmos/tools /v1/llmos/audit /v1/llmos/tasks /v1/llmos/setup /v1/llmos/apps /v1/llmos/devices /v1/llmos/devices/grants),
        do: assert({path, code(get(c.port, path, c.alpha))} == {path, 200})

    # And chats: with no engine here the request gets as far as that.
    assert {status, _} = code(post(c.port, "/v1/chat/completions", %{messages: []}, c.alpha))
    assert status not in [401, 403]
  end

  test "an app does not set, approve, submit, judge or switch the screen", c do
    id = Control.park(%{x: 1})
    approve = "/v1/llmos/approvals/" <> id

    refused = [
      {"/v1/llmos/setup", %{backend: "builtin"}, "token_missing"},
      {"/v1/llmos/setup", %{lang: "ko"}, "token_missing"},
      {"/v1/llmos/tasks", %{}, "token_missing"},
      {"/v1/llmos/tasks/t/external_verdict", %{}, "token_missing"},
      {approve, %{decision: "approve"}, "token_missing"},
      {approve, %{decision: "deny"}, "token_missing"},
      {"/v1/llmos/devices/grants", %{app: "alpha", permission: "audio.output", granted: true}, "token_missing"},
      {"/v1/llmos/devices/grants", %{app: "beta", permission: "audio.output", granted: false}, "token_missing"},
      {"/v1/llmos/tasks/t/hand_in", %{}, "app_not_allowed"},
      {"/v1/llmos/apps/alpha/open", %{}, "app_not_allowed"},
      {"/v1/llmos/screen/home", %{}, "app_not_allowed"},
      # What there is not is refused too, not let through.
      {"/v1/llmos/new", %{}, "app_not_allowed"}
    ]

    for {path, body, why} <- refused do
      assert {path, body, code(post(c.port, path, body, c.alpha))} == {path, body, {403, why}}
      # A wrong admin token is no better than none.
      wrong = [{"x-llmos-admin-token", c.tokens["alpha"]} | c.alpha]
      assert {403, _} = code(post(c.port, path, body, wrong))
    end

    # Nothing happened: the change still waits.
    assert %{entries: []} = Control.audit()
    assert {:ok, _} = Control.peek(id)
  end

  test "an administrator may, through an app as over the network", c do
    grant = %{app: "alpha", permission: "audio.output", granted: true}
    assert {200, %{"granted" => true}} = post(c.port, "/v1/llmos/devices/grants", grant, admin() ++ c.beta)
    assert {200, %{"granted" => false}} = post(c.port, "/v1/llmos/devices/grants", %{grant | granted: false}, admin() ++ c.beta)
    assert [_, %{"admin" => %{"method" => "secret"}, "device_grant" => %{"authorized_by" => "admin"}}] = Control.audit().entries
    # Past the token the body is judged.
    assert {400, _} = post(c.port, "/v1/llmos/tasks", %{}, admin() ++ c.alpha)
  end

  test "an app gives up its own permission and stops its own use, not another's", c do
    for app <- ["alpha", "beta"], do: {200, _} = grant(c, app, "audio.output")
    s = speak(c, "alpha", "speaker-1")
    :ok = say(s, String.duplicate("ab", 3_200))
    assert until(fn -> hd(Devices.list())["in_use_by"] == "alpha" end)

    assert code(post(c.port, "/v1/llmos/devices/speaker-1/stop", %{}, c.beta)) == {403, "app_not_allowed"}
    assert hd(Devices.list())["in_use_by"] == "alpha"
    assert {200, _} = post(c.port, "/v1/llmos/devices/speaker-1/stop", %{}, c.alpha)
    # Nobody uses it: nothing to protect.
    assert {200, _} = post(c.port, "/v1/llmos/devices/speaker-1/stop", %{}, c.beta)

    assert {200, _} = post(c.port, "/v1/llmos/devices/grants", %{app: "alpha", permission: "audio.output", granted: false}, c.alpha)
    assert [%{"granted" => false}, %{"app" => "beta", "granted" => true}] = Devices.grants()
  end

  test "the home screen may what it could, but not give a permission by itself", c do
    assert {400, _} = post(c.local, "/v1/llmos/tasks", %{})
    # As before: no screen in this test, but the request is not refused.
    assert {409, _} = post(c.local, "/v1/llmos/screen/home", %{})
    assert code(grant_as_home(c, true)) == {403, "token_missing"}
    assert {200, _} = grant_as_home(c, false)
    # It has no permission of its own yet.
    s = request(c.local, "POST", "/v1/llmos/devices/speaker-1/stream", [{"content-type", "audio/L16;rate=16000"}], "ab")
    assert code(answer(s)) == {403, "device_not_granted"}
  end

  test "an app reaches its own pages, and another's only if they are open to the network", c do
    # These two have no server: 502 or 503 from the mount, not a refusal.
    {own, _, _} = c.port |> request("GET", "/apps/alpha/", c.alpha) |> head()
    assert own not in [401, 403, 404]
    {other, _, _} = c.port |> request("GET", "/apps/beta/", c.alpha) |> head()
    assert other == 404
    {home, _, _} = c.local |> request("GET", "/apps/beta/") |> head()
    assert home == own
  end

  test "the token stays here: an app that is asked does not see it" do
    test = self()

    conn =
      Plug.Test.conn(:get, "/healthz2")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> AppToken.issue("home", :screen))
      |> Plug.Conn.register_before_send(fn conn ->
        send(test, {:headers, conn.req_headers})
        conn
      end)
      |> LlmOs.Display.Local.call(LlmOs.Display.Local.init([]))

    assert conn.status == 404
    assert_received {:headers, headers}
    refute List.keymember?(headers, "authorization", 0)
  end

  test "a screen and a server have a token each; a new start ends the old one" do
    a = AppToken.issue("app1")
    b = AppToken.issue("app1", :screen)
    assert AppToken.owner(a) == "app1" and AppToken.owner(b) == "app1"
    a2 = AppToken.issue("app1")
    assert AppToken.owner(a) == nil and AppToken.owner(a2) == "app1" and AppToken.owner(b) == "app1"
    AppToken.drop("app1", :screen)
    assert AppToken.owner(b) == nil and AppToken.owner(a2) == "app1"
    AppToken.drop_servers()
    assert AppToken.owner(a2) == nil
    assert AppToken.redact("x #{a} y") == "x llmosapp_... y"
  end

  defp grant_as_home(c, granted),
    do: post(c.local, "/v1/llmos/devices/grants", %{app: "alpha", permission: "audio.output", granted: granted})
end
