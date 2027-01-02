defmodule LlmOs.Control do
  @moduledoc """
  The machine's changeable state and the changes waiting for approval.

  State: the generation defaults (`temperature`, `max_tokens`) used by
  requests that do not set them. Only overrides are kept here; a key that was
  never changed is `nil` and means the backend's own default (the engine's
  `0.7`/`512`, or whatever the upstream does in gateway mode). Every approved
  change pushes the previous overrides on a stack, so a change can be undone.

  The state is not on disk: the image is immutable and a reboot starts from
  the defaults again (docs/PLAN.md section 5).

  Approvals: a tool loop that reaches a state-changing tool stops and parks
  itself here under a fresh id. It continues only through `take/1`, which
  hands the parked loop out once (`LlmOs.Router`, `POST
  /v1/llmos/approvals/:id`). Parked loops expire after #{div(300_000, 1000)} s.

  Audit log: every change that touches the state is written to an
  append-only log in the same step (`audit/0`, `GET /v1/llmos/audit`), with
  a sequence number the tool loop keeps in its record of the call. It is
  what the machine knows it did; a model's "I changed it" is checked against
  it (`LlmOs.ClaimCheck`, docs/formal/approval.md). With a data disk every
  entry is written there (`LlmOs.Store`) before the change takes effect,
  and a reboot reads the log back and adds a `boot` entry
  (docs/persistence.ko.md); a change whose entry cannot be written is not
  made. Without one it is in memory only. The newest #{1000} entries are
  kept here; `dropped` counts the rest, and sequence numbers never repeat.

  When this server crashes and is started again while the machine stays up
  it is not a boot (docs/persistence.ko.md 14절): the setting, the undo stack
  and the numbers go on from the log (`LlmOs.Store.take_loaded/1`) and no
  entry is written. Parked loops are gone, and a change approved through the
  server that crashed is refused (`:approval_lost`).
  """
  use GenServer
  require Logger

  @keys ["temperature", "max_tokens"]
  @ttl_ms 300_000
  @max_pending 32
  @max_audit 1000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def keys, do: @keys
  def ttl_ms, do: @ttl_ms
  @doc false
  def max_audit, do: @max_audit
  @doc false
  def defaults, do: Map.new(@keys, &{&1, nil})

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
  entry. `{:ok, before, after, audit_seq}`, or `{:error,
  :persistence_degraded}` (the entry could not be written, nothing
  changed). `meta` goes into the entry (tool, approval id), except
  `"control"`: the server the approval was taken from (`take/1`). If that is
  not this one any more, `{:error, :approval_lost}` and nothing changed.
  """
  def set(changes, meta \\ %{}) when is_map(changes),
    do: GenServer.call(__MODULE__, {:set, changes, meta})

  @doc """
  Undoes the last change and writes the audit entry.
  `{:ok, before, after, audit_seq}`, `{:error, :nothing_to_revert}` or
  `{:error, :persistence_degraded}`.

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

  @doc "The `seq`s of the setting changes (`set`, `revert`) made under a task."
  def task_changes(id),
    do: for(e <- audit().entries, e["task_id"] == id and change_entry?(e), do: e["seq"])

  @doc """
  Writes the audit entry of an external judge's verdict on a task
  (`"change" => "external_verdict"` plus `fields`: `task_id`, `judge`,
  `results`, `contract_sha256`, `verdict`). It changes no setting, so it
  has no `before`/`after`. `{:ok, seq}` or `{:error, :persistence_degraded}`.
  """
  def note_verdict(fields) when is_map(fields),
    do: GenServer.call(__MODULE__, {:note_verdict, fields})

  @doc """
  Writes the `kv_compressed` audit entry of a KV compression
  (`llmos-pressure` v1, docs/memory-pressure.ko.md 5절) before the Engine
  drops anything. `kv` is the entry's `kv` object. It changes no setting.
  `{:ok, seq}` or `{:error, :persistence_degraded}` (then nothing is dropped).

  The Engine calls this from its own process, so a Control that is down (it
  or `LlmOs.Store` crashed and is being started again) is an error here and
  not an exit: an exit would end the Engine, and with it the loaded model and
  every request that waits.
  """
  def note_kv_compressed(kv) when is_map(kv) do
    GenServer.call(__MODULE__, {:note, %{"change" => "kv_compressed", "kv" => kv}}, 35_000)
  catch
    :exit, _ -> {:error, :persistence_degraded}
  end

  @doc """
  Writes the `setup` audit entry of a change of where conversations are
  answered (docs/setup-approval.ko.md), before `LlmOs.Setup` makes it.
  `change` is the entry's `setup` object (never the key itself), `admin` the
  token's record or nil. `{:ok, seq}` or `{:error, :persistence_degraded}`
  (then nothing is changed).
  """
  def note_setup(change, admin \\ nil) when is_map(change),
    do: GenServer.call(__MODULE__, {:note, setup_fields(change, admin)}, 35_000)

  defp setup_fields(change, nil), do: %{"change" => "setup", "setup" => change}
  defp setup_fields(change, admin), do: Map.put(setup_fields(change, nil), "admin", admin)

  @doc """
  Writes the `api_key` audit entry of the network API key this machine made
  itself (docs/first-boot-key.ko.md 6절): `event` is `created` or `replaced`,
  `kept` is `disk` or `memory`. Never the key, a part of it or a hash.
  `{:ok, seq}` or `{:error, :persistence_degraded}`.
  """
  def note_api_key(event, kept)
      when event in ["created", "replaced"] and kept in ["disk", "memory"],
      do:
        GenServer.call(
          __MODULE__,
          {:note, %{"change" => "api_key", "api_key" => %{"event" => event, "kept" => kept}}}
        )

  @doc """
  Writes the `device_grant` audit entry: an app may use a kind of device, or
  no longer (docs/device-connections.ko.md). `grant` is the entry's
  `device_grant` object, `admin` the token's record or nil. `{:ok, seq}` or
  `{:error, :persistence_degraded}`. An exit means that nobody knows whether
  it was written.
  """
  def note_device_grant(grant, admin \\ nil) when is_map(grant) do
    fields = %{"change" => "device_grant", "device_grant" => grant}
    fields = if admin, do: Map.put(fields, "admin", admin), else: fields
    GenServer.call(__MODULE__, {:note, fields}, 35_000)
  end

  @doc "Durably records source mutation metadata, never source content."
  def note_knowledge_source(change, admin) when is_map(change) and is_map(admin) do
    allowed = Map.take(change, ~w(operation id previous_revision revision))

    case LlmOs.Store.status() do
      %{mode: :disk} ->
        GenServer.call(
          __MODULE__,
          {:note,
           %{
             "change" => "knowledge_source",
             "knowledge_source" => allowed,
             "admin" => Map.take(admin, ~w(method kid jti))
           }},
          35_000
        )

      _ ->
        {:error, :persistence_degraded}
    end
  catch
    :exit, _ -> {:error, :persistence_degraded}
  end

  @doc "The entries that changed a setting (`set`, `revert`), as audit predicates read them."
  def change_entry?(%{"change" => c}), do: c in ["set", "revert"]
  def change_entry?(_), do: false

  @doc """
  What `revert/0` would do now, without doing it:
  `{:ok, before, after, expect}` (`expect` for `revert/1`) or
  `{:error, :nothing_to_revert}`.
  """
  def revert_preview, do: GenServer.call(__MODULE__, :revert_preview)

  @doc """
  Puts a question on record that this machine is about to ask: whether to
  undo the last change (`LlmOs.RevertQuestion`, item 754 in
  docs/gates/m4-tool-change.md). `expect` is the revert the person is shown,
  from `revert_preview/0`; `:error` if it is not the one due any more.

  In memory only, for #{div(@ttl_ms, 1000)} s and one use. Any applied change
  drops them all, and so does this server starting again.
  """
  def ask_revert(code, conversation, caller, expect),
    do: question_call({:ask_revert, code, %{conversation: conversation, caller: caller}, expect})

  @doc """
  Takes such a question off the record, once, if the code, the conversation
  and the caller are its own: `{:ok, before, after, expect}` (the revert, as
  in `revert_preview/0`) or `:error`, which says no more than that.
  """
  def take_revert(code, conversation, caller),
    do: question_call({:take_revert, code, %{conversation: conversation, caller: caller}})

  # Without this server nothing can be verified. The exit would also carry
  # the code and the fingerprint into a log.
  defp question_call(msg) do
    GenServer.call(__MODULE__, msg)
  catch
    :exit, _ -> :error
  end

  @doc "Parks a stopped tool loop. Returns its approval id."
  def park(entry), do: GenServer.call(__MODULE__, {:park, entry})

  @doc "Looks at a parked loop without taking it."
  def peek(id), do: GenServer.call(__MODULE__, {:peek, id})

  @doc """
  Takes a parked loop out, once. `{:ok, entry}` or `:error` (unknown or
  expired). `entry.control` names this server for `set/2` and `revert/2`.
  """
  def take(id), do: GenServer.call(__MODULE__, {:take, id})

  @doc false
  def reset, do: GenServer.call(__MODULE__, :reset)

  # ------------------------------------------------------------------ server

  @impl true
  def init(_) do
    case LlmOs.Store.take_loaded(:audit) do
      %{boot: true} = l ->
        boot(l)

      l ->
        Logger.warning(
          "control restarted: the setting goes on from audit entry #{l.seq}; waiting approvals are gone"
        )

        log = %{audit: Enum.reverse(l.audit), seq: l.seq, dropped: l.dropped}
        {:ok, fresh() |> Map.merge(l.setting) |> Map.merge(log)}
    end
  end

  defp boot(l) do
    kept = Enum.take(l.audit, -@max_audit)

    s = %{
      fresh()
      | audit: Enum.reverse(kept),
        seq: l.seq,
        dropped: max(length(l.audit) - length(kept), 0)
    }

    s = if l.mode == :memory, do: s, else: boot_entry(s, l)
    {:ok, boot_config(s, l.audit)}
  end

  @boot_config {__MODULE__, :boot_config_checked}

  # Conversations may go elsewhere than the log's last `setup` entry says: the
  # kernel command line, or a disk changed while the machine was off
  # (docs/setup-approval.ko.md 3). Once per boot, before the API listens: this
  # process starting again is not a boot, and the settings then change only
  # through `LlmOs.Setup.change/3`.
  defp boot_config(s, loaded) do
    if :persistent_term.get(@boot_config, false) do
      s
    else
      :persistent_term.put(@boot_config, true)

      before =
        Enum.reduce(loaded, LlmOs.Upstream.builtin(), fn
          %{"change" => "setup", "setup" => %{"after" => a}}, _ -> a
          _, acc -> acc
        end)

      case LlmOs.Upstream.destination() do
        ^before ->
          s

        now ->
          note(s, %{
            "change" => "setup",
            "setup" => %{
              "before" => before,
              "after" => now,
              "key_replaced" => false,
              "authorized_by" => "boot_config"
            }
          })
          |> elem(1)
      end
    end
  end

  @doc false
  def forget_boot, do: :persistent_term.erase(@boot_config)

  # The record of this boot: the setting went back to the defaults.
  defp boot_entry(s, l) do
    before =
      Enum.reduce(l.audit, fresh().overrides, fn
        %{"change" => "boot", "after" => a}, _ -> a
        %{"change" => c, "after" => a}, _ when c in ["set", "revert"] -> a
        _, acc -> acc
      end)

    seq = s.seq + 1

    entry = %{
      "seq" => seq,
      "at" => System.os_time(:second),
      "change" => "boot",
      "before" => before,
      "after" => fresh().overrides,
      "restored" => %{
        "mode" => Atom.to_string(l.mode),
        "tasks" => l.tasks,
        "audit_entries" => length(l.audit),
        "integrity" => l.integrity,
        "truncated_tail" => l.truncated,
        "approvals_lost" => l.approvals_lost
      }
    }

    case LlmOs.Store.append_audit(entry) do
      :ok -> append(%{s | seq: seq}, entry)
      {:error, _} -> s
    end
  end

  defp fresh,
    do: %{
      overrides: Map.new(@keys, &{&1, nil}),
      undo: [],
      applied: 0,
      pending: %{},
      questions: %{},
      audit: [],
      seq: 0,
      dropped: 0,
      id: make_ref()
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

  # Approved through a server that crashed since (FenceApprovals in
  # specs/tla/Task.tla): the task has dropped that approval.
  def handle_call({op, _, %{"control" => id}}, _from, %{id: me} = s)
      when op in [:set, :revert] and not is_nil(id) and id != me,
      do: {:reply, {:error, :approval_lost}, s}

  def handle_call({:set, changes, meta}, _from, s) do
    new = Map.merge(s.overrides, Map.take(changes, @keys))

    case record(s, "set", new, meta) do
      {:ok, s2} ->
        {:reply, {:ok, effective(s.overrides), effective(new), s2.seq},
         %{s2 | overrides: new, undo: [s.overrides | s.undo], applied: s.applied + 1, questions: %{}}}

      {:error, _} = e ->
        {:reply, e, s}
    end
  end

  def handle_call({:note_verdict, fields}, from, s),
    do: handle_call({:note, Map.put(fields, "change", "external_verdict")}, from, s)

  def handle_call({:note, fields}, _from, s) do
    {reply, s} = note(s, fields)
    {:reply, reply, s}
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
      case record(s, "revert", prev, meta) do
        {:ok, s2} ->
          {:reply, {:ok, effective(s.overrides), effective(prev), s2.seq},
           %{s2 | overrides: prev, undo: rest, applied: s.applied + 1, questions: %{}}}

        {:error, _} = e ->
          {:reply, e, s}
      end
    else
      {:reply, {:error, :stale}, s}
    end
  end

  def handle_call({:ask_revert, code, who, %{from: from, to: to}}, _from, s) do
    s = prune(s)

    if s.overrides == from and match?([^to | _], s.undo),
      do: {:reply, :ok, %{s | questions: put_capped(s.questions, code, who)}},
      else: {:reply, :error, s}
  end

  # Looked up and used up in one call: of two yeses at once, one gets it.
  def handle_call({:take_revert, code, who}, _from, s) do
    s = prune(s)

    with %{} = q <- s.questions[code],
         true <- Map.delete(q, :parked_at) == who,
         # A question is only there while the change it is about is the last.
         [prev | _] <- s.undo do
      revert = {:ok, effective(s.overrides), effective(prev), %{from: s.overrides, to: prev}}
      {:reply, revert, %{s | questions: Map.delete(s.questions, code)}}
    else
      _ -> {:reply, :error, s}
    end
  end

  def handle_call({:park, entry}, _from, s) do
    s = prune(s)
    id = "apr_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
    {:reply, id, %{s | pending: put_capped(s.pending, id, entry)}}
  end

  def handle_call({:peek, id}, _from, s) do
    s = prune(s)
    {:reply, Map.fetch(s.pending, id), s}
  end

  def handle_call({:take, id}, _from, s) do
    s = prune(s)

    case Map.pop(s.pending, id) do
      {nil, _} -> {:reply, :error, s}
      {entry, rest} -> {:reply, {:ok, Map.put(entry, :control, s.id)}, %{s | pending: rest}}
    end
  end

  def handle_call(:reset, _from, _s) do
    LlmOs.Store.forget()
    {:reply, :ok, fresh()}
  end

  # What people said, and the codes of open questions, are not for a crash
  # report in the log.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{pending: p, questions: q} = s} -> {:state, %{s | pending: map_size(p), questions: map_size(q)}}
      {:message, {:"$gen_call", from, msg}} when is_tuple(msg) -> {:message, {:"$gen_call", from, elem(msg, 0)}}
      kv -> kv
    end)
  end

  # Oldest out first when full: a flood of requests cannot grow memory.
  defp put_capped(map, id, entry) do
    map =
      if map_size(map) >= @max_pending do
        {old, _} = Enum.min_by(map, fn {_, e} -> e.parked_at end)
        Map.delete(map, old)
      else
        map
      end

    Map.put(map, id, Map.put(entry, :parked_at, now()))
  end

  # Milliseconds that only go forward; a test puts its own clock here.
  defp now, do: Application.get_env(:llmos, :control_clock, &monotonic/0).()
  defp monotonic, do: System.monotonic_time(:millisecond)

  # An entry that changes no generation setting. `{{:ok, seq} | {:error, _}, s}`.
  defp note(s, fields) do
    seq = s.seq + 1
    entry = Map.merge(fields, %{"seq" => seq, "at" => System.os_time(:second)})

    case LlmOs.Store.append_audit(entry) do
      :ok -> {{:ok, seq}, append(%{s | seq: seq}, entry)}
      {:error, _} = e -> {e, s}
    end
  end

  # The audit entry of a change, written in the same call as the change.
  defp record(s, change, new, meta) do
    seq = s.seq + 1

    entry =
      Map.merge(Map.new(Map.delete(meta, "control"), fn {k, v} -> {to_string(k), v} end), %{
        "seq" => seq,
        "at" => System.os_time(:second),
        "change" => change,
        "before" => s.overrides,
        "after" => new
      })

    # On disk first (docs/persistence.ko.md 4.1): no change without its record.
    case LlmOs.Store.append_audit(entry) do
      :ok -> {:ok, append(%{s | seq: seq}, entry)}
      {:error, _} = e -> e
    end
  end

  defp append(s, entry) do
    {audit, dropped} =
      if length(s.audit) >= @max_audit,
        do: {[entry | Enum.drop(s.audit, -1)], s.dropped + 1},
        else: {[entry | s.audit], s.dropped}

    %{s | audit: audit, dropped: dropped}
  end

  defp prune(s) do
    now = now()
    fresh = &Map.reject(&1, fn {_, e} -> now - e.parked_at > @ttl_ms end)
    %{s | pending: fresh.(s.pending), questions: fresh.(s.questions)}
  end
end
