defmodule LlmOs.Apps.Confine do
  @moduledoc """
  How an `exec` app is started shut in by the kernel: the arguments and the
  answer of the launcher `native/confine/confine.c`, which does it
  (docs/security-layers.ko.md 3.1).

  The launcher's first line says whether everything was set up and was
  refused when it was tried; without `confine: ok` the app does not run.
  Asterinas has none of what it needs, so there it always says why not.
  """

  @launcher "/opt/llmos/confine"
  @enforced ~w(user files processes network limits syscalls)

  # A quarter of the machine for all apps together and half of that for one.
  @all_share 4
  @min_all 128 * 1024 * 1024
  @all_pids 512
  @pids 128

  @doc "The launcher's path, or nil on a machine without it."
  def launcher do
    path = Application.get_env(:llmos, :confine, @launcher)
    if path && File.regular?(path), do: path
  end

  @doc """
  The app's own user: the same on every boot, far above what the files of a
  data disk belong to. Two ids may meet by chance (2^30 numbers): the caller
  must not run both.
  """
  def uid(id) do
    <<n::30, _::bitstring>> = :crypto.hash(:sha256, ["llmos-app:", id])
    2 ** 30 + n
  end

  @doc "Makes `path` belong to `uid`. (Tests are not root: they set `:confine_give`.)"
  def give(path, uid), do: Application.get_env(:llmos, :confine_give, &File.chown/2).(path, uid)

  @doc "`{memory of all apps, memory of one}` in bytes."
  def memory(total_kb \\ total_kb()) do
    all = max(div(total_kb * 1024, @all_share), @min_all)
    {all, div(all, 2)}
  end

  defp total_kb, do: LlmOs.System.meminfo_full()["MemTotal"] || 0

  @doc "The launcher's arguments. `base` holds the API socket (`api/api.sock`) and the app's (`run/app.sock`)."
  def args(m, base, data) do
    {all, one} = memory()

    options = [
      id: m.id,
      uid: uid(m.id),
      package: m.dir,
      data: data,
      base: base,
      memory: one,
      pids: @pids,
      "all-memory": all,
      "all-pids": @all_pids
    ]

    Enum.flat_map(options, fn {k, v} -> ["--#{k}", to_string(v)] end) ++ ["--" | command(m)]
  end

  # As the app sees it: its package is /app.
  defp command(%{dir: dir, exec: e}) do
    inside = &Path.join("/app", Path.relative_to(&1, Path.expand(dir)))

    if e.loader,
      do: [inside.(e.loader), "--library-path", Path.dirname(inside.(e.loader)), inside.(e.path) | e.args],
      else: [inside.(e.path) | e.args]
  end

  @doc "The settings of a confined app: `env` of `LlmOs.Apps` with the paths it sees, and no address on the network."
  def env(env) do
    env
    |> Map.drop(["LLMOS_API_URL", "OPENAI_BASE_URL"])
    |> Map.merge(%{
      "LLMOS_APP_DIR" => "/app",
      "LLMOS_APP_DATA" => "/data",
      "HOME" => "/data",
      "LLMOS_APP_SOCKET" => "/run/app/app.sock",
      "LLMOS_API_SOCKET" => "/run/llmos/api.sock"
    })
  end

  @doc "Reads the launcher's first line: `{:ok, enforced}`, `{:error, why}` or `:other`."
  def answer("confine: ok " <> list) do
    enforced = String.split(String.trim(list), ",")

    if enforced == @enforced,
      do: {:ok, enforced},
      else: {:error, "the launcher says only: #{Enum.join(enforced, ",")}"}
  end

  def answer("confine: fail " <> why), do: {:error, String.trim(why)}
  def answer(_), do: :other

  @doc "Memory the app's processes hold, or nil."
  def rss_kb(id) do
    with {:ok, text} <- File.read("/sys/fs/cgroup/apps/#{id}/memory.stat"),
         [_, bytes] <- Regex.run(~r/^anon (\d+)$/m, text) do
      div(String.to_integer(bytes), 1024)
    else
      _ -> nil
    end
  end
end
