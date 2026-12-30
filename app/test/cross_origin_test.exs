defmodule LlmOs.CrossOriginTest do
  # Which browser pages may ask a machine without an API key to do something.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  @gateway "llmos.upstream=http://127.0.0.1:1/v1 llmos.upstream_model=m"

  setup do
    System.put_env("KERNEL_CMDLINE", @gateway)
    on_exit(fn -> System.delete_env("KERNEL_CMDLINE") end)
  end

  @paths [
    "/v1/chat/completions",
    "/v1/llmos/tasks",
    "/v1/llmos/tasks/t/hand_in",
    "/v1/llmos/approvals/a",
    "/v1/llmos/setup"
  ]

  # As it comes from the network: the Host header is there.
  defp post(path, headers, opts \\ []) do
    body = ~s({"messages": [{"role": "user", "content": "hi"}], "decision": "deny"})
    conn = conn(:post, path, body)
    conn = %{conn | req_headers: [{"host", "192.0.2.7:8080"}, {"content-type", "text/plain"} | headers]}
    conn = if opts[:local], do: put_private(conn, :llmos_local, true), else: conn
    conn = case opts[:private] do
      {k, v} -> put_private(conn, k, v)
      nil -> conn
    end

    LlmOs.Router.call(conn, LlmOs.Router.init([]))
  end

  defp refused?(conn), do: conn.status == 403 and JSON.decode!(conn.resp_body)["error"]["code"] == "cross_origin"

  test "a page of another site is refused, on every route that acts" do
    for path <- @paths,
        origin <- ["http://other.example", "null", "http://192.0.2.7", "http://192.0.2.7:8081", ""] do
      assert refused?(post(path, [{"origin", origin}])), "#{path} from #{origin}"
    end

    assert refused?(post("/v1/chat/completions", [{"sec-fetch-site", "cross-site"}]))
    assert refused?(post("/v1/chat/completions", [{"sec-fetch-site", "same-site"}]))
    assert refused?(post("/v1/chat/completions", [{"origin", "http://192.0.2.7:8080"}, {"origin", "http://b"}]))
  end

  test "the machine's own page, and programs that are no browser, are not" do
    for path <- @paths,
        headers <- [
          [],
          [{"origin", "http://192.0.2.7:8080"}],
          # Behind an HTTPS proxy that sends the machine's own name as Host.
          [{"origin", "https://llm.example"}, {"sec-fetch-site", "same-origin"}]
        ] do
      refute refused?(post(path, headers)), "#{path} #{inspect(headers)}"
    end
  end

  test "reading is not refused" do
    conn = conn(:get, "/v1/llmos/status") |> put_req_header("origin", "http://other.example")
    assert LlmOs.Router.call(conn, LlmOs.Router.init([])).status == 200
  end

  test "with a key, the key decides" do
    System.put_env("KERNEL_CMDLINE", @gateway <> " llmos.api_key=k-1")
    other = {"origin", "http://other.example"}
    assert post("/v1/chat/completions", [other]).status == 401
    refute refused?(post("/v1/chat/completions", [other, {"authorization", "Bearer k-1"}]))
  end

  test "the local listeners do not look" do
    refute refused?(post("/v1/chat/completions", [{"origin", "http://other.example"}], local: true))

    # The home screen, and an app (LlmOs.AppToken).
    for caller <- [:home, {:app, "alpha"}] do
      refute refused?(post("/v1/chat/completions", [{"origin", "http://other.example"}], private: {:llmos_caller, caller}))
    end
  end
end
