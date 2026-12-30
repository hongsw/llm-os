defmodule LlmOs.AppToken do
  @moduledoc """
  The tokens that say who is asking on the local listeners
  (docs/security-layers.ko.md section 3.3): one for each running app and one
  for the machine's own home screen (`"home"`), given to the process as
  `LLMOS_APP_TOKEN` when it starts.

  Each start gets a new random one, and it is good only while that process
  runs. Only its SHA-256 is kept, in memory. An app and its screen are two
  processes with a token each (`part`) and the same id.

  This says who asks; it does not isolate apps. One that runs as the same
  user, or in this VM, can get at another's (docs/apps/README.md section 4).
  """

  @prefix "llmosapp_"
  @table __MODULE__

  @doc "Makes the table, owned by the caller: the application's own process, which outlives all that use it."
  def keep do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  @doc "A new token for this start of `id`; the last one of the same part is no longer good."
  def issue(id, part \\ :server) do
    drop(id, part)
    token = @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    :ets.insert(@table, {sha(token), id, part})
    token
  end

  @doc "The process has ended."
  def drop(id, part \\ :server) do
    :ets.match_delete(@table, {:_, id, part})
    :ok
  end

  @doc "The servers of all apps have ended."
  def drop_servers, do: :ets.match_delete(@table, {:_, :_, :server})

  @doc "Whose token this is, or nil."
  def owner(token) when is_binary(token) do
    case :ets.lookup(@table, sha(token)) do
      [{_, id, _}] -> id
      [] -> nil
    end
  end

  @doc "`text` without any token in it: for what goes to a log or an answer."
  def redact(text), do: String.replace(text, ~r/#{@prefix}[A-Za-z0-9_-]*/, @prefix <> "...")

  defp sha(token), do: :crypto.hash(:sha256, token)
end
