defmodule LlmOs.KnowledgeRead do
  @moduledoc "Read-only boot snapshot while knowledge write authority awaits approval."
  use GenServer
  import Plug.Conn
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def init(opts) do
    path = Keyword.get(opts, :path, LlmOs.Cmdline.get("llmos.knowledge_snapshot_file"))

    state =
      with true <- is_binary(path),
           {:ok, bytes} <- File.read(path),
           true <- byte_size(bytes) <= 8_000_000,
           {:ok, %{"sources" => sources}} <- JSON.decode(bytes),
           true <- is_map(sources) and map_size(sources) <= 32,
           true <- Enum.all?(sources, fn {id, source} -> valid_source?(id, source) end),
           {:ok, _, _} <- graph_data(sources) do
        %{path: path, digest: :crypto.hash(:sha256, bytes), sources: sources}
      else
        _ -> %{path: nil, digest: nil, sources: %{}}
      end

    {:ok, state}
  end

  def handle_call(:snapshot, _, s) do
    unchanged =
      is_nil(s.path) or
        case File.read(s.path) do
          {:ok, bytes} -> :crypto.hash(:sha256, bytes) == s.digest
          _ -> false
        end

    {:reply, if(unchanged, do: {:ok, s.sources}, else: {:error, :index_unavailable}), s}
  end

  defp text?(x, max), do: is_binary(x) and String.valid?(x) and String.length(x) in 1..max
  defp id?(id), do: is_binary(id) and Regex.match?(~r/\A[a-z0-9-]{1,64}\z/, id)

  defp valid_source?(id, s) when is_map(s) do
    id?(id) and text?(s["title"], 200) and text?(s["text"], 100_000) and text?(s["revision"], 128) and
      is_list(s["entities"]) and length(s["entities"]) <= 256 and is_list(s["edges"]) and
      length(s["edges"]) <= 512 and
      Enum.all?(s["entities"], fn
        %{"id" => id, "label" => label, "type" => type} ->
          id?(id) and text?(label, 128) and type in ~w(Project Team Person Document)

        _ ->
          false
      end) and
      Enum.all?(s["edges"], fn
        [a, r, b] -> id?(a) and id?(b) and r in ~w(owned_by led_by documents)
        _ -> false
      end)
  end

  defp valid_source?(_, _), do: false

  def get(conn, id, kind) do
    with true <- id?(id),
         {:ok, sources} <- GenServer.call(__MODULE__, :snapshot),
         %{} = source <- sources[id] do
      if kind == :source do
        reply(conn, 200, Map.take(source, ~w(title text revision)) |> Map.put("id", id))
      else
        case source["wiki"] do
          %{"source_revision" => revision, "markdown" => md, "model" => model}
          when is_binary(md) and is_binary(model) ->
            if revision == source["revision"],
              do:
                reply(conn, 200, %{
                  id: id,
                  revision: revision,
                  markdown: md,
                  model: model,
                  stale: false
                }),
              else: error(conn, 503, "index_unavailable")

          _ ->
            error(conn, 503, "index_unavailable")
        end
      end
    else
      {:error, _} -> error(conn, 503, "index_unavailable")
      _ -> error(conn, 404, "not_found")
    end
  catch
    :exit, _ -> error(conn, 503, "index_unavailable")
  end

  def graph(conn) do
    with {:ok, body, conn} <- read_body(conn, length: 16_384),
         {:ok, %{"start" => start, "relations" => relations} = input} <- JSON.decode(body),
         true <- Enum.sort(Map.keys(input)) == ["relations", "start"],
         true <- text?(start, 128) and is_list(relations) and length(relations) in 1..4,
         true <- Enum.all?(relations, &(&1 in ~w(owned_by led_by documents))),
         {:ok, sources} <- GenServer.call(__MODULE__, :snapshot),
         {:ok, entities, edges} <- graph_data(sources) do
      starts = for {id, e} <- entities, id == start or e["label"] == start, do: id

      paths =
        Enum.flat_map(starts, &walk(&1, relations, edges, entities, [], MapSet.new([&1])))
        |> Enum.take(100)

      reply(conn, 200, %{paths: paths})
    else
      {:more, _, conn} -> error(conn, 413, "input_too_large")
      {:error, :index_unavailable} -> error(conn, 503, "index_unavailable")
      _ -> error(conn, 400, "ontology_violation")
    end
  catch
    :exit, _ -> error(conn, 503, "index_unavailable")
  end

  defp graph_data(sources) do
    all = Enum.flat_map(sources, fn {_, s} -> s["entities"] end)
    entities = Map.new(all, &{&1["id"], &1})

    edges =
      for {id, s} <- sources,
          [a, r, b] <- s["edges"],
          do: %{a: a, r: r, b: b, source: id, revision: s["revision"], text: s["text"]}

    types = %{
      "owned_by" => {"Project", "Team"},
      "led_by" => {"Team", "Person"},
      "documents" => {"Document", "Project"}
    }

    valid =
      Enum.all?(all, &(entities[&1["id"]] == &1)) and
        Enum.all?(edges, fn e ->
          a = entities[e.a]
          b = entities[e.b]

          a != nil and b != nil and {a["type"], b["type"]} == types[e.r] and
            String.contains?(e.text, a["label"]) and String.contains?(e.text, b["label"])
        end) and
        Enum.all?(Enum.group_by(edges, &{&1.a, &1.r}), fn {_, es} ->
          length(Enum.uniq_by(es, & &1.b)) == 1
        end)

    if valid,
      do:
        {:ok, entities, edges |> Enum.sort_by(& &1.source) |> Enum.uniq_by(&{&1.a, &1.r, &1.b})},
      else: {:error, :index_unavailable}
  end

  defp walk(_, [], _, _, path, _), do: [Enum.reverse(path)]

  defp walk(id, [relation | rest], edges, entities, path, visited) do
    edges
    |> Enum.filter(&(&1.a == id and &1.r == relation and not MapSet.member?(visited, &1.b)))
    |> Enum.take(100)
    |> Enum.flat_map(fn e ->
      step = %{
        subject: entities[e.a],
        relation: relation,
        object: entities[e.b],
        source: e.source,
        revision: e.revision
      }

      walk(e.b, rest, edges, entities, [step | path], MapSet.put(visited, e.b))
    end)
    |> Enum.take(100)
  end

  defp reply(conn, status, data),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(data))

  defp error(conn, status, code), do: LlmOs.Router.error(conn, status, code, code, code)
end
