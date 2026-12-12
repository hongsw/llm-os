defmodule LlmOs.Cmdline do
  @moduledoc """
  `key=value` parameters from the kernel command line. `/init` copies
  `/proc/cmdline` into `KERNEL_CMDLINE` before it execs `beam.smp`; this is the
  image's replacement for environment variables.
  """

  def get(key, default \\ nil) do
    (System.get_env("KERNEL_CMDLINE") || read_proc())
    |> String.split()
    |> Enum.find_value(default, fn tok ->
      case String.split(tok, "=", parts: 2) do
        [^key, v] -> v
        _ -> nil
      end
    end)
  end

  def int(key, default), do: key |> get() |> to_int(default)

  defp to_int(nil, default), do: default

  defp to_int(s, default) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp read_proc do
    case File.read("/proc/cmdline") do
      {:ok, s} -> s
      _ -> ""
    end
  end
end
