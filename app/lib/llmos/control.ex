defmodule LlmOs.Control do
  @moduledoc """
  The machine's changeable state and the changes waiting for approval.

  State: the generation defaults (`temperature`, `max_tokens`) used by
  requests that do not set them. Only overrides are kept here; a key that was
  never changed is `nil` and means the backend's own default (the engine's
  `0.7`/`512`, or whatever the upstream does in gateway mode). Every approved
  change pushes the previous overrides on a stack, so a change can be undone.

  Nothing here is on disk: the image is immutable and a reboot starts from
  the defaults again (docs/PLAN.md section 5).

  Approvals: a tool loop that reaches a state-changing tool stops and parks
  itself here under a fresh id. It continues only through `take/1`, which
  hands the parked loop out once (`LlmOs.Router`, `POST
  /v1/llmos/approvals/:id`). Parked loops expire after #{div(300_000, 1000)} s.

  Audit log: every change that touches the state is written to an
  append-only log in the same step (`audit/0`, `GET /v1/llmos/audit`), with
  a sequence number the tool loop keeps in its record of the call. It is
  what the machine knows it did; a model's "I changed it" is checked against
  it (`LlmOs.ClaimCheck`, docs/formal/approval.md). Like the state it lives
  in memory only. The newest #{1000} entries are kept; `dropped` counts the
  rest, and sequence numbers never repeat.
  """
  use GenServer

  @keys ["temperature", "max_tokens"]
  @ttl_ms 300_000
  @max_pending 32
  @max_audit 1000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def keys, do: @keys
  def ttl_ms, do: @ttl_ms

  @doc "Current overrides: `%{\"temperature\" => nil | number, \"max_tokens\" => nil | integer}`."
  def overrides, do: GenServer.call(__MODULE__, :overrides)

  @doc """
  The defaults a request gets, with the backend's own where nothing is
  overridden (`nil` in gateway mode: the upstream decides).
  """
  def effective(overrides \\ overrides()) do
    base =
      case LlmOs.Upstream.backend() do
        :builtin ->
          d = LlmOs.Engine.default_opts()
          %{"temperature" => d.temperature, "max_tokens" => d.max_tokens}

        _ ->
          %{"temperature" => nil, "max_tokens" => nil}
      end

    Map.merge(base, overrides, fn _k, b, o -> if is_nil(o), do: b, else: o end)
  end

  @doc """
  Fills the overridden defaults into a chat request that does not set them.
  The request's own values always win.
  """
  def fill(req) when is_map(req) do
    o = overrides()

    req
    |> put_new(o["temperature"], "temperature", ["temperature"])
    |> put_new(o["max_tokens"], "max_tokens", ["max_tokens", "max_completion_tokens"])
  end

  defp put_new(req, nil, _key, _set_by), do: req

  defp put_new(req, v, key, set_by),
    do: if(Enum.any?(set_by, &Map.has_key?(req, &1)), do: req, else: Map.put(req, key, v))

  @doc "What `/v1/llmos/status` shows."
  def status do
    s = GenServer.call(__MODULE__, :status)

    Map.merge(effective(s.overrides), %{
      "overridden" => for(k <- @keys, not is_nil(s.overrides[k]), do: k),
      "undo_depth" => s.undo_depth,
      "changes_applied" => s.applied,
      "pending_approvals" => s.pending
    })
  end

  @doc "Depth of the undo stack."
  def undo_depth, do: GenServer.call(__MODULE__, :status).undo_depth

  @doc """
  Applies new overrides (merged into the current ones) and writes the audit
  entry. `{:ok, before, after, audit_seq}`. `meta` goes into the entry
  (tool, approval id).
  """
  def set(changes, meta \\ %{}) when is_map(changes),
    do: GenServer.call(__MODULE__, {:set, changes, meta})

  @doc """
  Undoes the last change and writes the audit entry.
  `{:ok, before, after, audit_seq}` or `{:error, :nothing_to_revert}`.

  With `expect` (from `revert_preview/0`) it undoes only the change the
  administrator was shown: if the overrides or the top of the undo stack
  are no longer what they were then, nothing happens and the answer is
  `{:error, :stale}`. Without it, a revert approved before another change
  would undo that other change instead (docs/formal/approval.md).
  """
  def revert(expect \\ nil, meta \\ %{}),
    do: GenServer.call(__MODULE__, {:revert, expect, meta})

  @doc """
  The audit log, oldest first: `%{entries: [entry], dropped: n}`. An entry is
  `%{"seq", "at" (unix s), "change" ("set" | "revert"), "before", "after"}`
  (overrides, `nil` = default) plus its `meta` (`"tool"`, `"approval"`),
  or the record of an external verdict (`note_verdict/1`).
  """
  def audit, do: GenServer.call(__MODULE__, :audit)

  @doc """
  Writes the audit entry of an external judge's verdict on a task
  (`"change" => "external_verdict"` plus `fields`: `task_id`, `judge`,
  `results`, `contract_sha256`, `verdict`). It changes no setting, so it
  has no `before`/`after`. Returns its `seq`.
  """
  def note_verdict(fields) when is_map(fields),
    do: GenServer.call(__MODULE__, {:note_verdict, fields})

  @doc "The entries that changed a setting (`set`, `revert`), as audit predicates read them."
  def change_entry?(%{"change" => c}), do: c in ["set", "revert"]
  def change_entry?(_), do: false

  @doc """
  What `revert/0` would do now, without doing it:
  `{:ok, before, after, expect}` (`expect` for `revert/1`) or
  `{:error, :nothing_to_revert}`.
  """
  def revert_preview, do: GenServer.call(__MODULE__, :revert_preview)

  @doc "Parks a stopped tool loop. Returns its approval id."
  def park(entry), do: GenServer.call(__MODULE__, {:park, entry})

  @doc "Looks at a parked loop without taking it."
  def peek(id), do: GenServer.call(__MODULE__, {:peek, id})

  @doc "Takes a parked loop out, once. `{:ok, entry}` or `:error` (unknown or expired)."
  def take(id), do: GenServer.call(__MODULE__, {:take, id})

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  # ------------------------------------------------------------------ server

  @impl true
  def init(_), do: {:ok, fresh()}

  defp fresh,
    do: %{
      overrides: Map.new(@keys, &{&1, nil}),
      undo: [],
      applied: 0,
      pending: %{},
      audit: [],
      seq: 0,
      dropped: 0
    }

  @impl true
  def handle_call(:overrides, _from, s), do: {:reply, s.overrides, s}

  def handle_call(:status, _from, s) do
    s = prune(s)

    {:reply,
     %{
       overrides: s.overrides,
       undo_depth: length(s.undo),
       applied: s.applied,
       pending: map_size(s.pending)
     }, s}
  end

  def handle_call({:set, changes, meta}, _from, s) do
    new = Map.merge(s.overrides, Map.take(changes, @keys))
    s2 = record(s, "set", new, meta)

    {:reply, {:ok, effective(s.overrides), effective(new), s2.seq},
     %{s2 | overrides: new, undo: [s.overrides | s.undo], applied: s.applied + 1}}
  end

  def handle_call({:note_verdict, fields}, _from, s) do
    seq = s.seq + 1

    entry =
      Map.merge(fields, %{
        "seq" => seq,
        "at" => System.os_time(:second),
        "change" => "external_verdict"
      })

    {:reply, seq, append(%{s | seq: seq}, entry)}
  end

  def handle_call(:audit, _from, s),
    do: {:reply, %{entries: Enum.reverse(s.audit), dropped: s.dropped}, s}

  def handle_call(:revert_preview, _from, %{undo: []} = s),
    do: {:reply, {:error, :nothing_to_revert}, s}

  def handle_call(:revert_preview, _from, %{undo: [prev | _]} = s),
    do:
      {:reply, {:ok, effective(s.overrides), effective(prev), %{from: s.overrides, to: prev}}, s}

  def handle_call({:revert, _, _}, _from, %{undo: []} = s),
    do: {:reply, {:error, :nothing_to_revert}, s}

  def handle_call({:revert, expect, meta}, _from, %{undo: [prev | rest]} = s) do
    if is_nil(expect) or (expect.from == s.overrides and expect.to == prev) do
      s2 = record(s, "revert", prev, meta)

      {:reply, {:ok, effective(s.overrides), effective(prev), s2.seq},
       %{s2 | overrides: prev, undo: rest, applied: s.applied + 1}}
    else
      {:reply, {:error, :stale}, s}
    end
  end

  def handle_call({:park, entry}, _from, s) do
    s = prune(s)
    id = "apr_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    now = System.monotonic_time(:millisecond)

    # Oldest out first when full: a flood of requests cannot grow memory.
    pending =
      if map_size(s.pending) >= @max_pending do
        {old, _} = Enum.min_by(s.pending, fn {_, e} -> e.parked_at end)
        Map.delete(s.pending, old)
      else
        s.pending
      end

    {:reply, id, %{s | pending: Map.put(pending, id, Map.put(entry, :parked_at, now))}}
  end

  def handle_call({:peek, id}, _from, s) do
    s = prune(s)
    {:reply, Map.fetch(s.pending, id), s}
  end

  def handle_call({:take, id}, _from, s) do
    s = prune(s)

    case Map.pop(s.pending, id) do
      {nil, _} -> {:reply, :error, s}
      {entry, rest} -> {:reply, {:ok, entry}, %{s | pending: rest}}
    end
  end

  def handle_call(:reset, _from, _s), do: {:reply, :ok, fresh()}

  # The audit entry of a change, written in the same call as the change.
  defp record(s, change, new, meta) do
    seq = s.seq + 1

    entry =
      Map.merge(Map.new(meta, fn {k, v} -> {to_string(k), v} end), %{
        "seq" => seq,
        "at" => System.os_time(:second),
        "change" => change,
        "before" => s.overrides,
        "after" => new
      })

    append(%{s | seq: seq}, entry)
  end

  defp append(s, entry) do
    {audit, dropped} =
      if length(s.audit) >= @max_audit,
        do: {[entry | Enum.drop(s.audit, -1)], s.dropped + 1},
        else: {[entry | s.audit], s.dropped}

    %{s | audit: audit, dropped: dropped}
  end

  defp prune(s) do
    now = System.monotonic_time(:millisecond)
    %{s | pending: Map.reject(s.pending, fn {_, e} -> now - e.parked_at > @ttl_ms end)}
  end
end
