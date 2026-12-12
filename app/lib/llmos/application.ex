defmodule LlmOs.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    IO.puts("LLMOS starting uptime=#{LlmOs.System.uptime()} otp=#{System.otp_release()} elixir=#{System.version()}")
    LlmOs.SelfTest.nif()

    port = LlmOs.Cmdline.int("llmos.port", 8080)

    children = [
      LlmOs.Engine,
      {Bandit, plug: LlmOs.Router, scheme: :http, ip: {0, 0, 0, 0}, port: port, startup_log: false},
      {Task, &LlmOs.SelfTest.generation/0}
    ]

    # A child that cannot start must not take the VM down with it: there is
    # nothing above beam.smp but /init, which would reboot the machine.
    result = Supervisor.start_link(children, strategy: :one_for_one, max_restarts: 1000, max_seconds: 60, name: LlmOs.Supervisor)
    IO.puts("LLMOS listening port=#{port} uptime=#{LlmOs.System.uptime()}")
    result
  end
end
