defmodule LlmOs.OpenApiTest do
  @moduledoc """
  The HTTP contract (`specs/openapi/llmos.v1.yaml`) and the router
  (`app/lib/llmos/router.ex`) list the same paths and methods.

  Both sides are read as text, without new dependencies: the router's
  `get`/`post`/.../`match` calls from its source (`Code.string_to_quoted/1`),
  the contract's `paths:` keys by indentation (the layout rule written at the
  top of the YAML file). The YAML's form is checked against the OpenAPI 3.1
  schema in CI (`.github/workflows/contracts.yml`).
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @router Path.join(@root, "app/lib/llmos/router.ex")
  @openapi Path.join(@root, "specs/openapi/llmos.v1.yaml")

  # Plug.Router's `match` without `via:` takes any method; the contract
  # writes those out.
  @any ~w(get post put patch delete head options)
  @verbs ~w(get post put patch delete head options)a

  test "every router route is in the OpenAPI contract and nothing else is" do
    router = router_routes()
    doc = openapi_routes()

    assert router != [] and doc != []

    missing = router -- doc
    extra = doc -- router

    assert missing == [] and extra == [],
           """
           router.ex and specs/openapi/llmos.v1.yaml disagree.
             in the router, not in the contract: #{inspect(missing)}
             in the contract, not in the router: #{inspect(extra)}
           Change the contract first (specs/README.md), then the router.
           """
  end

  test "the route readers see what is there" do
    r = router_routes()
    assert {"GET", "/healthz"} in r
    assert {"POST", "/v1/llmos/approvals/{id}"} in r
    assert {"DELETE", "/apps/{id}/{path}"} in r
    # The catch-all 404 is not a route.
    refute Enum.any?(r, fn {_, p} -> p == "/_" or p == "_" end)

    d = openapi_routes()
    assert {"POST", "/v1/chat/completions"} in d
    refute Enum.any?(d, fn {m, _} -> m not in Enum.map(@any, &String.upcase/1) end)
  end

  # [{"GET", "/v1/llmos/apps/{id}/open"}, ...], sorted, from the router source.
  defp router_routes do
    {:ok, ast} = @router |> File.read!() |> Code.string_to_quoted()

    {_, acc} =
      Macro.prewalk(ast, [], fn
        {verb, _, [path | _]} = node, acc when verb in @verbs and is_binary(path) ->
          {node, [{verb |> Atom.to_string() |> String.upcase(), openapi_path(path)} | acc]}

        {:match, _, [path, opts | _]} = node, acc when is_binary(path) ->
          methods =
            case is_list(opts) && Keyword.get(opts, :via) do
              v when is_atom(v) and v not in [nil, false] -> [Atom.to_string(v)]
              v when is_list(v) -> Enum.map(v, &Atom.to_string/1)
              _ -> @any
            end

          {node, for(m <- methods, do: {String.upcase(m), openapi_path(path)}) ++ acc}

        node, acc ->
          {node, acc}
      end)

    acc |> Enum.uniq() |> Enum.sort()
  end

  # "/v1/llmos/approvals/:id" -> "/v1/llmos/approvals/{id}";
  # "/apps/:id/*_rest" -> "/apps/{id}/{path}" (the glob is the rest of the path).
  defp openapi_path(path) do
    path
    |> String.split("/")
    |> Enum.map(fn
      ":" <> name -> "{#{name}}"
      "*" <> _ -> "{path}"
      seg -> seg
    end)
    |> Enum.join("/")
  end

  defp openapi_routes do
    lines = @openapi |> File.read!() |> String.split("\n")

    {_, _, acc} =
      Enum.reduce(lines, {false, nil, []}, fn line, {in_paths?, path, acc} ->
        path_key = Regex.run(~r/^  (\/[^:\s]*):\s*$/, line)
        op_key = Regex.run(~r/^    ([a-z]+):/, line)

        cond do
          line == "paths:" ->
            {true, nil, acc}

          # Another top-level key ends `paths:`.
          Regex.match?(~r/^[^\s#]/, line) ->
            {false, nil, acc}

          not in_paths? ->
            {false, nil, acc}

          path_key ->
            {true, Enum.at(path_key, 1), acc}

          path != nil and op_key != nil and Enum.at(op_key, 1) in @any ->
            {true, path, [{String.upcase(Enum.at(op_key, 1)), path} | acc]}

          true ->
            {true, path, acc}
        end
      end)

    acc |> Enum.uniq() |> Enum.sort()
  end
end
