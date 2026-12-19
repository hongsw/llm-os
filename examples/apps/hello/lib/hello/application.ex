defmodule Hello.Application do
  @moduledoc false
  use Application

  # Nothing to supervise: Hello.Router is called by llm-os for /apps/hello/.
  # A real app would start its own processes here.
  @impl true
  def start(_type, _args) do
    Supervisor.start_link([], strategy: :one_for_one, name: Hello.Supervisor)
  end
end
