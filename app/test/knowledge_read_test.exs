defmodule LlmOs.KnowledgeReadTest do
  use ExUnit.Case, async: false
  import Plug.Test

  setup do
    path = Path.join(System.tmp_dir!(), "knowledge-#{System.unique_integer([:positive])}.json")
    project = %{"id" => "aurora", "label" => "Aurora", "type" => "Project"}
    team = %{"id" => "team", "label" => "Team", "type" => "Team"}
    person = %{"id" => "person", "label" => "Person", "type" => "Person"}

    sources = %{
      "project" => %{
        "title" => "Project",
        "text" => "Aurora belongs to Team",
        "revision" => "p1",
        "entities" => [project, team],
        "edges" => [["aurora", "owned_by", "team"]],
        "wiki" => %{
          "source_revision" => "p1",
          "markdown" => "Aurora [project@p1]",
          "model" => "configured-alias"
        }
      },
      "team" => %{
        "title" => "Team",
        "text" => "Team is led by Person",
        "revision" => "t1",
        "entities" => [team, person],
        "edges" => [["team", "led_by", "person"]]
      }
    }

    File.write!(path, JSON.encode!(%{sources: sources}))
    start_supervised!({LlmOs.KnowledgeRead, path: path})
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "original, derived wiki, typed two-hop graph and restart preserve the snapshot" do
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :source).status == 200
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :wiki).status == 200

    r =
      LlmOs.KnowledgeRead.graph(
        conn(:post, "/", JSON.encode!(%{start: "Aurora", relations: ["owned_by", "led_by"]}))
      )

    assert r.status == 200
    [path] = JSON.decode!(r.resp_body)["paths"]
    assert length(path) == 2
    assert Enum.map(path, & &1["revision"]) == ["p1", "t1"]
    old = GenServer.call(LlmOs.KnowledgeRead, :snapshot)
    Supervisor.terminate_child(self_supervisor(), LlmOs.KnowledgeRead)
    Supervisor.restart_child(self_supervisor(), LlmOs.KnowledgeRead)
    assert GenServer.call(LlmOs.KnowledgeRead, :snapshot) == old
  end

  defp self_supervisor, do: ExUnit.fetch_test_supervisor() |> elem(1)

  test "external replacement invalidates reads rather than serving old evidence", %{path: path} do
    File.write!(path, JSON.encode!(%{sources: %{}}))
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :source).status == 503
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :wiki).status == 503
  end

  test "deleted snapshot invalidates reads", %{path: path} do
    File.rm!(path)
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :source).status == 503
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "project", :wiki).status == 503
  end

  test "missing sources and nonexistent relationships do not invent evidence" do
    assert LlmOs.KnowledgeRead.get(conn(:get, "/"), "unknown", :source).status == 404

    r =
      LlmOs.KnowledgeRead.graph(
        conn(:post, "/", JSON.encode!(%{start: "unknown", relations: ["owned_by"]}))
      )

    assert JSON.decode!(r.resp_body) == %{"paths" => []}
  end

  test "writes are denied even on a trusted local connection pending contract approval" do
    for method <- [:put, :delete] do
      r =
        conn(method, "/v1/llmos/knowledge/sources/project", "{}")
        |> Plug.Conn.put_private(:llmos_local, true)
        |> LlmOs.Router.call([])

      assert r.status == 403
      assert JSON.decode!(r.resp_body)["error"]["code"] == "approval_required"
    end
  end
end
