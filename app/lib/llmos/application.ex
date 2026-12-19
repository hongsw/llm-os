defmodule LlmOs.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    IO.puts("LLMOS starting uptime=#{LlmOs.System.uptime()} otp=#{System.otp_release()} elixir=#{System.version()}")
    LlmOs.SelfTest.nif()

    port = LlmOs.Cmdline.int("llmos.port", 8080)

    # Gateway mode needs neither a model nor the engine.
    engine = if LlmOs.Upstream.backend() == :builtin, do: [LlmOs.Engine], else: []
    announce_backend()

    # llmos.memlog=MS: periodic memory lines, started before the engine so
    # they cover the model load.
    memlog = if LlmOs.MemLog.enabled?(), do: [LlmOs.MemLog], else: []

    children = memlog ++ engine ++ [
      {Bandit, plug: LlmOs.Router, scheme: :http, ip: {0, 0, 0, 0}, port: port, startup_log: false},
      {Task, &LlmOs.SelfTest.generation/0}
    ]

    # A child that cannot start must not take the VM down with it: there is
    # nothing above beam.smp but /init, which would reboot the machine.
    result = Supervisor.start_link(children, strategy: :one_for_one, max_restarts: 1000, max_seconds: 60, name: LlmOs.Supervisor)
    IO.puts("LLMOS listening port=#{port} uptime=#{LlmOs.System.uptime()}")
    result
  end

  defp announce_backend do
    case {LlmOs.Upstream.backend(), LlmOs.Upstream.config()} do
      {:builtin, _} ->
        IO.puts("LLMOS backend=builtin")

      {_, {:ok, cfg}} ->
        IO.puts("LLMOS backend=gateway upstream=#{cfg.url} model=#{cfg.model || "-"} upstream_key=#{if LlmOs.Upstream.api_key?(), do: "set", else: "none"}")

      {_, {:error, reason}} ->
        IO.puts("LLMOS backend_error #{reason}")
    end
  end
end
