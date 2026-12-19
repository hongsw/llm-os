defmodule LlmOs.Apps.Manifest do
  @moduledoc """
  `llmos-app.json`, the file that makes a directory an llm-os app package
  (docs/apps/README.md). Pure: reads and checks, starts nothing.

      {
        "llmos_app": 1,
        "id": "hello",
        "name": "Hello",
        "version": "0.1.0",
        "kind": "otp",
        "otp": {"app": "hello", "plug": "Hello.Router"},
        "screen": {"aot": "screen/app.so", "assets": "screen/flutter_assets"},
        "expose": false,
        "license": "Apache-2.0"
      }

  `kind` is `"otp"` (an OTP application loaded into the machine's BEAM),
  `"exec"` (one executable run as its own OS process) or `"screen"` (only a
  Flutter screen, no server part). Paths are relative to the package and may
  not leave it.
  """

  @contract 1
  @id ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @kinds ~w(otp exec screen)

  @doc "The contract version this llm-os implements (`llmos_app` in the manifest)."
  def contract, do: @contract

  @doc "Reads `<dir>/llmos-app.json` and checks it."
  def read(dir) do
    path = Path.join(dir, "llmos-app.json")

    with {:ok, text} <- File.read(path),
         {:ok, json} <- decode(text) do
      parse(json, dir)
    else
      {:error, :enoent} -> {:error, "no llmos-app.json"}
      {:error, reason} when is_atom(reason) -> {:error, "llmos-app.json: #{reason}"}
      {:error, msg} -> {:error, msg}
    end
  end

  defp decode(text) do
    case JSON.decode(text) do
      {:ok, %{} = m} -> {:ok, m}
      {:ok, _} -> {:error, "llmos-app.json must be a JSON object"}
      {:error, _} -> {:error, "llmos-app.json is not valid JSON"}
    end
  end

  @doc """
  Checks a decoded manifest. `dir` is the package directory; the id must be
  its name, so that one id is one directory.
  """
  def parse(m, dir) do
    with :ok <- contract(m["llmos_app"]),
         {:ok, id} <- id(m["id"], dir),
         {:ok, kind} <- kind(m["kind"]),
         {:ok, otp} <- otp(kind, m["otp"]),
         {:ok, exec} <- exec(kind, m["exec"], dir),
         {:ok, screen} <- screen(kind, m["screen"], dir),
         :ok <- bool(m, "expose") do
      {:ok,
       %{
         id: id,
         name: str(m["name"]) || id,
         version: str(m["version"]) || "0",
         kind: kind,
         otp: otp,
         exec: exec,
         screen: screen,
         expose: m["expose"] == true,
         license: str(m["license"]),
         dir: dir
       }}
    end
  end

  defp contract(@contract), do: :ok
  defp contract(nil), do: {:error, "llmos_app is missing (this llm-os implements #{@contract})"}

  defp contract(v),
    do: {:error, "llmos_app #{inspect(v)} is not supported (this llm-os implements #{@contract})"}

  defp id(id, dir) when is_binary(id) do
    cond do
      not Regex.match?(@id, id) ->
        {:error, "id must match #{Regex.source(@id)}"}

      dir != nil and Path.basename(dir) != id ->
        {:error, "id #{id} differs from the directory name #{Path.basename(dir)}"}

      true ->
        {:ok, id}
    end
  end

  defp id(_, _), do: {:error, "id is missing"}

  defp kind(k) when k in @kinds, do: {:ok, String.to_atom(k)}
  defp kind(k), do: {:error, "kind must be one of #{Enum.join(@kinds, ", ")}, got #{inspect(k)}"}

  defp otp(:otp, %{"app" => app} = o) when is_binary(app) do
    cond do
      not Regex.match?(~r/\A[a-z][a-z0-9_]*\z/, app) ->
        {:error, "otp.app must be an OTP application name"}

      o["plug"] != nil and
          not (is_binary(o["plug"]) and Regex.match?(~r/\A[A-Z][A-Za-z0-9_.]*\z/, o["plug"])) ->
        {:error, "otp.plug must be an Elixir module name"}

      true ->
        {:ok, %{app: String.to_atom(app), plug: o["plug"] && Module.concat([o["plug"]])}}
    end
  end

  defp otp(:otp, _), do: {:error, "otp.app is missing"}
  defp otp(_, _), do: {:ok, nil}

  defp exec(:exec, %{"path" => p} = e, dir) when is_binary(p) do
    args = e["args"] || []

    with {:ok, path} <- inside(dir, p, "exec.path"),
         {:ok, loader} <- optional_inside(dir, e["loader"], "exec.loader"),
         true <-
           (is_list(args) and Enum.all?(args, &is_binary/1)) ||
             {:error, "exec.args must be a list of strings"} do
      {:ok, %{path: path, args: args, loader: loader}}
    end
  end

  defp exec(:exec, _, _), do: {:error, "exec.path is missing"}
  defp exec(_, _, _), do: {:ok, nil}

  defp screen(kind, nil, _) when kind != :screen, do: {:ok, nil}
  defp screen(_, nil, _), do: {:error, "screen is missing"}

  defp screen(_, %{"assets" => assets} = s, dir) when is_binary(assets) do
    with {:ok, a} <- inside(dir, assets, "screen.assets"),
         {:ok, aot} <- optional_inside(dir, s["aot"], "screen.aot") do
      {:ok, %{assets: a, aot: aot}}
    end
  end

  defp screen(_, _, _), do: {:error, "screen.assets is missing"}

  defp bool(m, k) do
    if m[k] in [nil, true, false], do: :ok, else: {:error, "#{k} must be true or false"}
  end

  defp optional_inside(_dir, nil, _what), do: {:ok, nil}
  defp optional_inside(dir, p, what), do: inside(dir, p, what)

  # Relative, and still inside the package once expanded.
  defp inside(dir, p, what) when is_binary(p) do
    full = Path.expand(p, dir)
    root = Path.expand(dir)

    if Path.type(p) == :relative and String.starts_with?(full, root <> "/"),
      do: {:ok, full},
      else: {:error, "#{what} must be a path inside the package"}
  end

  defp inside(_, _, what), do: {:error, "#{what} must be a path inside the package"}

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil
end
