defmodule LlmOs.System do
  @moduledoc "Facts about the machine, read from /proc where the kernel provides it."

  @doc "Seconds since kernel boot as a string, or \"?\"."
  def uptime do
    case File.read("/proc/uptime") do
      {:ok, s} -> s |> String.split() |> hd()
      _ -> "?"
    end
  end

  @doc "Resident set size of beam.smp in kB, or nil."
  def rss_kb, do: proc_status("VmRSS")

  @doc "Peak resident set size in kB, or nil."
  def peak_rss_kb, do: proc_status("VmHWM")

  def meminfo do
    case File.read("/proc/meminfo") do
      {:ok, s} ->
        for line <- String.split(s, "\n", trim: true),
            [k, v | _] <- [String.split(line, [":", " ", "\t"], trim: true)],
            k in ~w(MemTotal MemFree MemAvailable),
            {n, _} <- [Integer.parse(v)],
            into: %{},
            do: {k, n}

      _ ->
        %{}
    end
  end

  @doc "Every `/proc/meminfo` field, in kB."
  def meminfo_full do
    case File.read("/proc/meminfo") do
      {:ok, s} ->
        for line <- String.split(s, "\n", trim: true),
            [k, v | _] <- [String.split(line, [":", " ", "\t"], trim: true)],
            {n, _} <- [Integer.parse(v)],
            into: %{},
            do: {k, n}

      _ ->
        %{}
    end
  end

  @doc "The given `/proc/self/status` fields, in kB (missing ones are left out)."
  def status_kb(keys) do
    case File.read("/proc/self/status") do
      {:ok, s} ->
        for k <- keys, [_, kb] <- [Regex.run(~r/^#{k}:\s+(\d+)\s*kB/m, s)], into: %{}, do: {k, String.to_integer(kb)}

      _ ->
        %{}
    end
  end

  defp proc_status(key) do
    with {:ok, s} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/^#{key}:\s+(\d+)\s*kB/m, s) do
      String.to_integer(kb)
    else
      _ -> nil
    end
  end
end
