defmodule Sound.Processes do
  @moduledoc """
  What the kernel says about the sound processes of llm-os
  (`native/llmos_sound`), for scripts/sound-test.py: whose they are, and what
  they can still open. An app can only read this because apps are not isolated
  yet; when they are, this has to move out of the app.
  """

  def list do
    for dir <- Path.wildcard("/proc/[0-9]*"),
        {:ok, cmdline} <- [File.read(dir <> "/cmdline")],
        ["/opt/sound/llmos_sound", what | _] <- [String.split(cmdline, <<0>>)],
        do: about(dir, what)
  end

  defp about(dir, what) do
    status = fields(dir <> "/status", ":")

    %{
      what: what,
      uid: status["Uid"],
      gid: status["Gid"],
      groups: status["Groups"],
      caps: status["CapEff"],
      no_new_privs: status["NoNewPrivs"],
      # Names only: a value could be a secret.
      env: for(v <- String.split(File.read!(dir <> "/environ"), <<0>>, trim: true), do: hd(String.split(v, "="))),
      root: link(dir <> "/root"),
      files: open_files(dir),
      open: for(fd <- Path.wildcard(dir <> "/fd/*"), do: link(fd))
    }
  end

  defp fields(path, sep) do
    for line <- String.split(File.read!(path), "\n"),
        [k, v] <- [String.split(line, sep, parts: 2)],
        into: %{} do
      {k, v |> String.split() |> Enum.join(" ")}
    end
  end

  # "Max open files    3    3    files"
  defp open_files(dir) do
    case Regex.run(~r/^Max open files\s+(\S+)/m, File.read!(dir <> "/limits")) do
      [_, n] -> n
      nil -> nil
    end
  end

  defp link(path) do
    case File.read_link(path) do
      {:ok, to} -> to
      {:error, why} -> "#{why}"
    end
  end
end
