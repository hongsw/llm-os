defmodule LlmOs.State do
  @moduledoc """
  Supervises `LlmOs.Store`, `LlmOs.Control` and `LlmOs.Task`, in that order
  and `:rest_for_one`: Control goes on from what Store has, and Task waits
  for approvals Control holds, so whoever comes after the one that crashed
  is started again too (docs/persistence.ko.md 14절).

  A part that starts again is not a boot. What says so, and what a crash of
  Store itself would lose (this boot's setting and numbers, `degraded`, and
  without a data disk the log and the tasks), is kept in an ETS table that
  `keep/0` makes. Its owner must outlive the three: the application's own
  process (`LlmOs.Application.start/2`). A reboot ends the VM and with it
  the table. Without the table (tests that start the three by hand) a Store
  that starts is a boot.
  """
  use Supervisor

  @table __MODULE__

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_),
    do:
      Supervisor.init([LlmOs.Store, LlmOs.Control, LlmOs.Task],
        strategy: :rest_for_one,
        max_restarts: 1000,
        max_seconds: 60
      )

  @doc "Makes the table, owned by the caller: the machine has just booted."
  def keep do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    :ets.new(@table, [:named_table, :public, :set])
    :ok
  end

  @doc false
  def put(key, value) do
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {key, value})
    :ok
  end

  @doc false
  def get(key) do
    with ref when ref != :undefined <- :ets.whereis(@table), [{_, v}] <- :ets.lookup(@table, key) do
      v
    else
      _ -> nil
    end
  end
end
