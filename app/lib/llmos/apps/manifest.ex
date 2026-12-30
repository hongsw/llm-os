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
        "permissions": ["audio.input"],
        "license": "Apache-2.0"
      }

  `kind` is `"otp"` (an OTP application loaded into the machine's BEAM),
  `"exec"` (one executable run as its own OS process) or `"screen"` (only a
  Flutter screen, no server part). Paths are relative to the package and may
  not leave it. `permissions` is what the app asks for, not what it gets
  (`LlmOs.Devices`).
  """

  @contract 1

  # The contract itself: priv/schemas/llmos-app.v1.schema.json. Read at
  # compile time, so the release carries no extra file and a broken schema
  # fails the build.
  @schema_path Path.expand("../../../priv/schemas/llmos-app.v1.schema.json", __DIR__)
  @external_resource @schema_path
  @schema LlmOs.Schema.load!(@schema_path)

  @doc "The contract version this llm-os implements (`llmos_app` in the manifest)."
  def contract, do: @contract

  @doc "The JSON Schema of the manifest (decoded)."
  def schema, do: @schema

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
  Checks a decoded manifest: first against the schema, then the two rules a
  schema cannot say (the id is the directory name, paths stay inside the
  package). `dir` is the package directory. `{:error, reason}` names every
  field that is wrong.
  """
  def parse(m, dir) do
    with :ok <- LlmOs.Schema.validate_text(@schema, m),
         :ok <- same_as_dir(m["id"], dir),
         :ok <- not_reserved(m["id"]) do
      kind = String.to_atom(m["kind"])

      with {:ok, exec} <- exec(kind, m["exec"], dir),
           {:ok, screen} <- screen(m["screen"], dir) do
        {:ok,
         %{
           id: m["id"],
           name: str(m["name"]) || m["id"],
           version: str(m["version"]) || "0",
           kind: kind,
           otp: otp(kind, m["otp"]),
           exec: exec,
           screen: screen,
           expose: m["expose"] == true,
           permissions: m["permissions"] || [],
           license: str(m["license"]),
           dir: dir
         }}
      end
    end
  end

  defp same_as_dir(id, dir) do
    if dir != nil and Path.basename(dir) != id,
      do: {:error, "id #{id} differs from the directory name #{Path.basename(dir)}"},
      else: :ok
  end

  # The machine's own home screen, where permissions are given to an app id
  # (docs/device-connections.ko.md section 4).
  defp not_reserved("home"), do: {:error, "id home is reserved for the machine's home screen"}
  defp not_reserved(_), do: :ok

  defp otp(:otp, o),
    do: %{app: String.to_atom(o["app"]), plug: o["plug"] && Module.concat([o["plug"]])}

  defp otp(_, _), do: nil

  defp exec(:exec, e, dir) do
    with {:ok, path} <- inside(dir, e["path"], "exec.path"),
         {:ok, loader} <- optional_inside(dir, e["loader"], "exec.loader") do
      {:ok, %{path: path, args: e["args"] || [], loader: loader}}
    end
  end

  defp exec(_, _, _), do: {:ok, nil}

  defp screen(nil, _), do: {:ok, nil}

  defp screen(s, dir) do
    with {:ok, a} <- inside(dir, s["assets"], "screen.assets"),
         {:ok, aot} <- optional_inside(dir, s["aot"], "screen.aot") do
      {:ok, %{assets: a, aot: aot}}
    end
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
