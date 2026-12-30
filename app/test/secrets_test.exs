defmodule LlmOs.SecretsTest do
  # What an app is started with, and who may open <data>/llmos
  # (docs/security-layers.ko.md 3.5). Every secret here is made up.
  use ExUnit.Case, async: false

  @planted "planted-secret-9f2c"

  setup do
    dir = Path.join(System.tmp_dir!(), "secrets-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      for v <- ~w(KERNEL_CMDLINE LLMOS_APPS_ROOT UNIAPP_DATA PLANTED), do: System.delete_env(v)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "an exec app gets the settings of the contract and nothing else of the environment", %{dir: dir} do
    System.put_env("KERNEL_CMDLINE", "llmos.api_key=#{@planted} llmos.admin_token=#{@planted}")
    System.put_env("PLANTED", @planted)
    System.put_env("LLMOS_APPS_ROOT", Path.join(dir, "apps"))
    out = Path.join(dir, "seen")
    app = Path.join(dir, "apps/looker")
    File.mkdir_p!(Path.join(app, "bin"))

    File.write!(Path.join(app, "bin/app"), """
    #!/bin/sh
    { /usr/bin/env; echo "args: $*"; } > #{out}.tmp
    /bin/mv #{out}.tmp #{out}
    exec /bin/cat > /dev/null
    """)

    File.chmod!(Path.join(app, "bin/app"), 0o755)

    File.write!(
      Path.join(app, "llmos-app.json"),
      JSON.encode!(%{"llmos_app" => 1, "id" => "looker", "kind" => "exec", "exec" => %{"path" => "bin/app"}})
    )

    start_supervised!(LlmOs.Apps)
    assert [%{state: :running}] = LlmOs.Apps.list()
    seen = wait_for(out)

    refute seen =~ @planted
    names = for line <- String.split(seen, "\n"), [_, n] <- [Regex.run(~r/^(\w+)=/, line)], do: n

    # The shell of the test app adds its own three.
    # The shell adds the first four; the token is there once #108 is.
    assert Enum.sort(names -- ~w(PWD SHLVL _ OLDPWD LLMOS_APP_TOKEN)) ==
             ~w(HOME LLMOS_API_SOCKET LLMOS_API_URL LLMOS_APP_DATA LLMOS_APP_DIR LLMOS_APP_ID) ++
               ~w(LLMOS_APP_SOCKET OPENAI_API_KEY OPENAI_BASE_URL)
  end

  test "<data>/llmos is closed before anything is in it", %{dir: dir} do
    System.put_env("UNIAPP_DATA", dir)
    assert LlmOs.Setup.close_dir() == :ok
    assert mode(Path.join(dir, "llmos")) == 0o700
  end

  test "<data>/llmos of an earlier version is closed, and what is in it stays", %{dir: dir} do
    System.put_env("UNIAPP_DATA", dir)
    state = Path.join(dir, "llmos/state")
    File.mkdir_p!(state)
    File.chmod!(Path.join(dir, "llmos"), 0o755)
    File.write!(Path.join(state, "audit.jsonl"), "kept")

    assert LlmOs.Setup.close_dir() == :ok
    assert mode(Path.join(dir, "llmos")) == 0o700
    assert File.read!(Path.join(state, "audit.jsonl")) == "kept"
  end

  test "without a data volume there is nothing to close" do
    assert LlmOs.Setup.close_dir() == :ok
  end

  defp wait_for(path, n \\ 100) do
    case File.read(path) do
      {:ok, text} ->
        text

      _ when n > 0 ->
        Process.sleep(50)
        wait_for(path, n - 1)
    end
  end
end
