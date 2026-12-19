defmodule LlmOs.MemLog do
  @moduledoc """
  With `llmos.memlog=MS` on the kernel command line, prints one
  `LLMOS mem ...` line every MS milliseconds from application start: the
  kernel's `/proc/meminfo` and `beam.smp`'s own `/proc/self/status` counters.
  Used to compare kernels phase by phase (boot, model load, generation); the
  phases are read off the `model_ready` and `first_token` lines around it.
  See docs/asterinas-memory.md.
  """

  def child_spec(_), do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}}

  def enabled?, do: LlmOs.Cmdline.int("llmos.memlog", 0) > 0

  def run do
    every = LlmOs.Cmdline.int("llmos.memlog", 0)
    loop(every)
  end

  defp loop(every) do
    print()
    Process.sleep(every)
    loop(every)
  end

  def print(tag \\ "") do
    mi = LlmOs.System.meminfo_full()
    st = LlmOs.System.status_kb(~w(VmSize VmRSS VmHWM RssAnon RssFile))

    kv =
      Enum.map(~w(MemTotal MemFree MemAvailable Cached AnonPages Mapped Slab), &{&1, mi[&1]}) ++
        Enum.map(~w(VmSize VmRSS VmHWM RssAnon RssFile), &{&1, st[&1]})

    line = for {k, v} <- kv, v != nil, do: "#{k}=#{v}"
    IO.puts("LLMOS mem#{tag} uptime=#{LlmOs.System.uptime()} erl_kb=#{div(:erlang.memory(:total), 1024)} " <> Enum.join(line, " "))
  end
end
