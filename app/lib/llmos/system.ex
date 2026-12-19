defmodule LlmOs.System do
  @moduledoc "Facts about the machine, read from /proc where the kernel provides it."

  # The console is also the boot screen: an 800x600 framebuffer with an 8x16
  # font is 100 columns. Boot lines stay within it.
  @columns 100
  @key_width 12

  @doc "Width of the boot screen in columns."
  def columns, do: @columns

  @doc """
  Formats one boot line, `LLMOS <key padded> field  field ...`, wrapped at
  the screen width with continuation lines under the first field. Fields are
  strings or `{name, value}` pairs (printed `name=value`); nils are dropped.
  The `LLMOS <key>` prefix is what the test scripts look for.
  """
  def boot_line(key, fields) do
    indent = String.duplicate(" ", 6 + @key_width + 1)
    head = "LLMOS " <> String.pad_trailing(key, @key_width) <> " "

    fields
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn
      {k, v} -> "#{k}=#{v}"
      s -> to_string(s)
    end)
    |> Enum.reduce({[], head}, fn f, {lines, cur} ->
      cond do
        cur == head or cur == indent -> {lines, cur <> f}
        String.length(cur) + 2 + String.length(f) <= @columns -> {lines, cur <> "  " <> f}
        true -> {[cur | lines], indent <> f}
      end
    end)
    |> then(fn {lines, cur} -> Enum.reverse([cur | lines]) end)
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.join("\n")
  end

  @doc "Prints `boot_line/2`."
  def say(key, fields), do: IO.puts(boot_line(key, fields))

  @doc "Seconds since kernel boot as a string, or \"?\"."
  def uptime do
    case File.read("/proc/uptime") do
      {:ok, s} -> s |> String.split() |> hd()
      _ -> "?"
    end
  end

  @doc "Resident set size in kB of beam.smp, or of OS process `pid`; nil if unknown."
  def rss_kb(pid \\ "self"), do: proc_status("VmRSS", pid)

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

  defp proc_status(key, pid \\ "self") do
    with {:ok, s} <- File.read("/proc/#{pid}/status"),
         [_, kb] <- Regex.run(~r/^#{key}:\s+(\d+)\s*kB/m, s) do
      String.to_integer(kb)
    else
      _ -> nil
    end
  end
end
