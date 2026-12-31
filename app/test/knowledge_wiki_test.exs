defmodule LlmOs.KnowledgeWikiTest do
  use ExUnit.Case, async: false
  alias LlmOs.KnowledgeWiki

  defmodule Provider do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, owner) do
      {:ok, bytes, conn} = read_body(conn)
      body = JSON.decode!(bytes)
      send(owner, {:sent, body})
      original = body["messages"] |> List.last() |> Map.fetch!("content") |> JSON.decode!()
      reason = if original["text"] == "truncated", do: "length", else: "stop"

      response = %{
        choices: [%{message: %{content: String.duplicate("word ", 1500)}, finish_reason: reason}],
        usage: %{completion_tokens: 1500}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(response))
    end
  end

  setup do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)

    start_supervised!(
      {Bandit, plug: {Provider, self()}, port: port, ip: {127, 0, 0, 1}, startup_log: false}
    )

    {:ok, config} = LlmOs.Upstream.parse_url("http://127.0.0.1:#{port}/v1")

    %{
      config: {:ok, config, "muse"},
      source: %{"title" => "Synthetic 합성", "text" => "original", "revision" => "r1"}
    }
  end

  test "default remains 1024; initial and updated requests transmit 4096", %{
    config: config,
    source: source
  } do
    assert {:ok, _} = KnowledgeWiki.generate(config, "source", source)
    assert_receive {:sent, %{"max_tokens" => 1024}}

    for revision <- ["initial", "updated"] do
      assert {:ok, page} =
               KnowledgeWiki.generate(config, "source", %{source | "revision" => revision}, 4096)

      assert_receive {:sent, %{"max_tokens" => 4096, "model" => "muse"}}
      assert String.length(page["markdown"]) > 7000
      assert page["source_revision"] == revision
    end
  end

  test "truncated response is never published with larger budget", %{
    config: config,
    source: source
  } do
    assert {:error, :index_unavailable} =
             KnowledgeWiki.generate(config, "source", %{source | "text" => "truncated"}, 4096)

    assert_receive {:sent, %{"max_tokens" => 4096}}
  end
end
