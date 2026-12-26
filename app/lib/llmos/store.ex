defmodule LlmOs.Store do
  @moduledoc """
  The audit log and the tasks on the data disk, so that a reboot keeps them
  (docs/persistence.ko.md, the line format in
  `priv/schemas/llmos-state.v1.schema.json`).

  Files in `<data>/llmos/state/` (`<data>` = `UNIAPP_DATA`, `/data`):

      audit.jsonl     the audit log, current segment
      audit.1.jsonl   the segment before (rotated at 1 MiB)
      tasks.jsonl     one line per step of a task; the last line of an id
                      wins. Rewritten with one line per kept task at 4 MiB

  Every line is appended and synced (fsync) before the caller goes on, so
  what the machine did is never ahead of the disk. Every line carries the
  SHA-256 of the line before it (`prev`), checked at boot (`integrity`).

  Modes (`status/0`): `:disk`; `:memory` without a data disk or with
  `llmos.persist=off` (nothing is written, as before); `:degraded` when the
  data disk is there but a write failed or the directory is not writable.
  Once degraded, every write is refused until the next boot: the callers
  then refuse whatever must be recorded.

  Started before `LlmOs.Control` and `LlmOs.Task`, which take what was read
  back with `take_loaded/1` in their `init`. When one of the three crashes
  and starts again while the machine stays up (`LlmOs.State`,
  docs/persistence.ko.md 14절), they get what was written up to now, not
  what was read at boot: `now` follows every audit entry of this boot.
  """
  use GenServer
  require Logger

  @zero String.duplicate("0", 64)
  @audit_segment 1_048_576
  @tasks_file 4_194_304

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The 64 zeros that start a chain."
  def zero, do: @zero

  @doc """
  What there is to go on from.

  `take_loaded(:audit)` (for `LlmOs.Control`), at boot: `%{boot: true,
  audit: [entry], seq: n, mode, integrity, truncated: [..], tasks: n,
  approvals_lost: n}`. `seq` is the highest audit seq known (also from task
  records), so that numbers never repeat. Once this boot's entry is written
  (or could not be), `%{boot: false, audit: [entry], seq: n, dropped: n,
  setting: %{overrides, undo, applied}}`: the machine as the log says it is.

  `take_loaded(:tasks)` (for `LlmOs.Task`): `{after, [{record, ok?}]}`, the
  records in order; `ok?` is false for a task whose record failed the chain
  check. `after` is `:boot`, `:control` (Control started again too, so the
  approvals it held are gone) or `:task` (nothing else did). It stays so
  until `tasks_ready/0`.
  """
  def take_loaded(part) when part in [:audit, :tasks],
    do: GenServer.call(__MODULE__, {:take_loaded, part})

  @doc false
  # With `LlmOs.Control.reset/0` (tests): this boot has changed nothing yet.
  def forget, do: GenServer.call(__MODULE__, :forget)

  @doc "Task has taken over its records (`take_loaded(:tasks)`)."
  def tasks_ready, do: GenServer.call(__MODULE__, :tasks_ready)

  @doc "Appends an audit entry. `:ok` or `{:error, reason}`."
  def append_audit(entry) when is_map(entry),
    do: GenServer.call(__MODULE__, {:append, :audit, entry}, 30_000)

  @doc "Appends a task record (`llmos-state` taskRecord). `:ok` or `{:error, reason}`."
  def append_task(record) when is_map(record),
    do: GenServer.call(__MODULE__, {:append, :task, record}, 30_000)

  @doc "A task left the kept set (256): the next rewrite of the file drops it."
  def drop_task(id), do: GenServer.cast(__MODULE__, {:drop_task, id})

  @doc "Whether writes go through (`:disk` or `:memory`)."
  def writable?, do: status().mode != :degraded

  @doc "`%{mode, dir, reason, integrity, head}` (`head`: hash of the newest audit line)."
  def status, do: GenServer.call(__MODULE__, :status)

  # --------------------------------------------------------------- server

  @impl true
  def init(opts) do
    s =
      case dir(opts) do
        nil -> memory()
        d -> open_dir(d, opts)
      end

    {:ok, resume(s, LlmOs.State.get(:now))}
  end

  # `now`: this boot so far. `booted`: its boot entry was dealt with.
  # `tasks_after`: what Task starts after. `degraded`: the reason, if so.
  # `audit`: the newest entries, newest first.
  defp first(l) do
    {kept, dropped} = trim(Enum.reverse(l.audit), 0)

    %{
      booted: false,
      tasks_after: :boot,
      degraded: nil,
      seq: l.seq,
      setting: %{overrides: LlmOs.Control.defaults(), undo: [], applied: 0},
      audit: kept,
      dropped: dropped
    }
  end

  defp resume(s, nil), do: keep(s, first(s.loaded))

  # Store itself crashed. The disk may have one entry more than `now`: the
  # crash came between the two.
  defp resume(s, now) do
    now =
      s.loaded.audit
      |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] > now.seq))
      |> Enum.reduce(now, &follow/2)

    s =
      if s.mode == :memory,
        do: %{s | latest: LlmOs.State.get(:latest) || %{}, order: LlmOs.State.get(:order) || []},
        else: s

    s = if now.degraded, do: degrade(%{s | now: now}, now.degraded), else: s
    keep(s, now)
  end

  defp keep(s, now) do
    now = if s.mode == :degraded, do: %{now | degraded: s.reason}, else: now
    LlmOs.State.put(:now, now)
    %{s | now: now}
  end

  # What an audit entry makes of `now` (LogMatchesState in
  # specs/tla/Approval.tla: the setting is the log of this boot, replayed).
  defp follow(e, now) do
    {audit, dropped} = trim([e | now.audit], now.dropped)
    now = %{now | seq: e["seq"], audit: audit, dropped: dropped}
    c = now.setting

    case e do
      %{"change" => "set", "before" => b, "after" => a} ->
        %{now | setting: %{overrides: a, undo: [b | c.undo], applied: c.applied + 1}}

      %{"change" => "revert", "after" => a} ->
        %{now | setting: %{overrides: a, undo: Enum.drop(c.undo, 1), applied: c.applied + 1}}

      %{"change" => "boot"} ->
        %{now | booted: true}

      _ ->
        now
    end
  end

  defp trim(audit, dropped) do
    kept = Enum.take(audit, LlmOs.Control.max_audit())
    {kept, dropped + length(audit) - length(kept)}
  end

  # Tests set the directory and limits through the application environment.
  defp dir(opts) do
    cond do
      Keyword.has_key?(opts, :dir) -> opts[:dir]
      d = Application.get_env(:llmos, :state_dir) -> d
      LlmOs.Cmdline.get("llmos.persist") == "off" -> nil
      data = LlmOs.Setup.data_dir() -> Path.join([data, "llmos", "state"])
      true -> nil
    end
  end

  defp limit(key, default), do: Application.get_env(:llmos, key, default)

  defp base,
    do: %{
      mode: :memory,
      dir: nil,
      reason: nil,
      integrity: %{"audit" => "ok", "tasks" => "ok"},
      audit_head: @zero,
      tasks_head: @zero,
      audit_fd: nil,
      tasks_fd: nil,
      audit_size: 0,
      tasks_size: 0,
      latest: %{},
      order: [],
      now: nil,
      loaded: %{audit: [], tasks: [], seq: 0, truncated: []}
    }

  defp memory, do: base()

  defp open_dir(d, _opts) do
    s = %{base() | mode: :disk, dir: d}

    with :ok <- File.mkdir_p(d),
         :ok <- probe(d) do
      s = read_all(s)

      with {:ok, afd} <- open_append(Path.join(d, "audit.jsonl")),
           {:ok, tfd} <- open_append(Path.join(d, "tasks.jsonl")) do
        %{s | audit_fd: afd, tasks_fd: tfd}
      else
        {:error, r} -> degrade(s, r)
      end
    else
      {:error, r} ->
        Logger.warning("state directory #{d} is not writable: #{inspect(r)}")
        s = if File.dir?(d), do: read_all(s), else: s
        degrade(s, r)
    end
  end

  # A write that reaches the disk, or the reason it cannot.
  defp probe(d) do
    p = Path.join(d, ".probe")

    with :ok <- write_synced(p, "ok\n") do
      File.rm(p)
      :ok
    end
  end

  defp write_synced(path, data) do
    with {:ok, fd} <- :file.open(path, [:write, :binary, :raw]) do
      r = with :ok <- :file.write(fd, data), do: :file.sync(fd)
      :file.close(fd)
      r
    end
  end

  # Synced right after opening. On Linux's ext2 driver (the volume is
  # mounted synchronous, builder/init-patches/0002) a new file's directory
  # entry reaches the disk at once but its inode only with an fsync; a file
  # created here and not written before a power cut was read at the next
  # boot as a deleted inode, and every state write failed with EIO.
  defp open_append(path) do
    with {:ok, fd} <- :file.open(path, [:append, :binary, :raw]) do
      case :file.sync(fd) do
        :ok ->
          {:ok, fd}

        err ->
          :file.close(fd)
          err
      end
    end
  end

  defp degrade(s, reason) do
    if s.mode != :degraded,
      do:
        Logger.error(
          "state on the data disk degraded: #{inspect(reason)}; writes refused until reboot"
        )

    %{s | mode: :degraded, reason: reason_name(reason)}
  end

  defp reason_name(r) when is_binary(r), do: r
  defp reason_name(r) when is_atom(r), do: Atom.to_string(r)
  defp reason_name(r), do: inspect(r)

  @impl true
  def handle_call({:take_loaded, :audit}, _from, %{now: %{booted: true} = n} = s) do
    after_ = if n.tasks_after == :boot, do: :boot, else: :control
    out = %{boot: false, audit: Enum.reverse(n.audit), seq: n.seq, dropped: n.dropped, setting: n.setting}
    {:reply, out, keep(s, %{n | tasks_after: after_})}
  end

  def handle_call({:take_loaded, :audit}, _from, s) do
    l = s.loaded
    live = for {t, true} <- l.tasks, t["machine"]["phase"] not in ["done", "failed"], do: t["machine"]

    out = %{
      boot: true,
      audit: l.audit,
      seq: l.seq,
      mode: s.mode,
      integrity: s.integrity,
      truncated: l.truncated,
      tasks: length(l.tasks),
      approvals_lost: Enum.count(live, &(&1["phase"] == "await" or &1["approved"] == true))
    }

    # In memory no boot entry is written: this is all there is of the boot.
    {:reply, out, if(s.mode == :memory, do: keep(s, %{s.now | booted: true}), else: s)}
  end

  # At boot, or when Store read the disk again: with the check of each line.
  def handle_call({:take_loaded, :tasks}, _from, %{loaded: %{tasks: [_ | _] = t}} = s),
    do: {:reply, {s.now.tasks_after, t}, s}

  # Later: the newest record of each, as written since.
  def handle_call({:take_loaded, :tasks}, _from, s) do
    t = for id <- s.order, line = s.latest[id], do: {JSON.decode!(line)["task"], true}
    {:reply, {s.now.tasks_after, t}, s}
  end

  def handle_call(:forget, _from, s) do
    now = %{first(%{audit: [], seq: 0}) | booted: true, tasks_after: s.now.tasks_after}
    {:reply, :ok, keep(s, now)}
  end

  def handle_call(:tasks_ready, _from, s) do
    s = %{s | loaded: %{s.loaded | audit: [], tasks: []}}
    {:reply, :ok, keep(s, %{s.now | tasks_after: :task})}
  end

  def handle_call(:status, _from, s) do
    {:reply,
     %{
       mode: s.mode,
       dir: s.dir,
       reason: s.reason,
       integrity: s.integrity,
       head: s.audit_head
     }, s}
  end

  # The boot entry that could not be written is not written later either.
  def handle_call({:append, :audit, %{"change" => "boot"}}, _from, %{mode: :degraded} = s),
    do: {:reply, {:error, :persistence_degraded}, keep(s, %{s.now | booted: true})}

  def handle_call({:append, _, _}, _from, %{mode: :degraded} = s),
    do: {:reply, {:error, :persistence_degraded}, s}

  def handle_call({:append, kind, body}, _from, s) do
    {key, head_key} = if kind == :audit, do: {"entry", :audit_head}, else: {"task", :tasks_head}

    line =
      JSON.encode!(%{
        "llmos_state" => 1,
        "kind" => Atom.to_string(kind),
        "prev" => Map.fetch!(s, head_key),
        key => body
      })

    hash = sha(line)

    case write_line(s, kind, line) do
      {:ok, s} ->
        s = Map.put(s, head_key, hash)

        s =
          if kind == :task,
            do: remember(s, body["id"], line),
            else: keep(s, follow(body, s.now))

        case after_write(s, kind) do
          {:ok, s} -> {:reply, :ok, s}
          # The line is on disk; only the rotation failed. Later writes are refused.
          {:error, r, s} -> {:reply, :ok, s |> degrade(r) |> then(&keep(&1, &1.now))}
        end

      {:error, r} ->
        s = degrade(s, r)
        # The boot entry that could not be written is not written later either.
        booted = s.now.booted or body["change"] == "boot"
        {:reply, {:error, :persistence_degraded}, keep(s, %{s.now | booted: booted})}
    end
  end

  @impl true
  def handle_cast({:drop_task, id}, s),
    do: {:noreply, kept_tasks(%{s | latest: Map.delete(s.latest, id), order: List.delete(s.order, id)})}

  defp remember(s, id, line) do
    order = if Map.has_key?(s.latest, id), do: s.order, else: s.order ++ [id]
    kept_tasks(%{s | latest: Map.put(s.latest, id, line), order: order})
  end

  # Without a disk the records are nowhere else if Store crashes.
  defp kept_tasks(%{mode: :memory} = s) do
    LlmOs.State.put(:latest, s.latest)
    LlmOs.State.put(:order, s.order)
    s
  end

  defp kept_tasks(s), do: s

  defp write_line(%{mode: :memory} = s, _kind, _line), do: {:ok, s}

  defp write_line(s, kind, line) do
    {fd, size} = if kind == :audit, do: {s.audit_fd, :audit_size}, else: {s.tasks_fd, :tasks_size}
    data = line <> "\n"

    with :ok <- :file.write(fd, data),
         :ok <- :file.sync(fd) do
      {:ok, Map.update!(s, size, &(&1 + byte_size(data)))}
    end
  end

  defp after_write(%{mode: :memory} = s, _), do: {:ok, s}

  defp after_write(s, :audit) do
    if s.audit_size >= limit(:audit_segment_bytes, @audit_segment), do: rotate(s), else: {:ok, s}
  end

  defp after_write(s, :task) do
    if s.tasks_size >= limit(:tasks_file_bytes, @tasks_file), do: compact(s), else: {:ok, s}
  end

  # The current segment becomes audit.1.jsonl (the older one is gone) and a
  # new one starts; its first line will carry the hash of the last line
  # here, so the chain runs on across segments.
  defp rotate(s) do
    cur = Path.join(s.dir, "audit.jsonl")
    :file.close(s.audit_fd)

    with :ok <- :file.rename(cur, Path.join(s.dir, "audit.1.jsonl")),
         {:ok, fd} <- open_append(cur) do
      {:ok, %{s | audit_fd: fd, audit_size: 0}}
    else
      {:error, r} -> {:error, r, %{s | audit_fd: nil}}
    end
  end

  # One line per kept task, chained from zero again, written beside the file
  # and renamed over it.
  defp compact(s) do
    {lines, head} =
      Enum.map_reduce(s.order, @zero, fn id, prev ->
        line =
          s.latest[id]
          |> JSON.decode!()
          |> Map.put("prev", prev)
          |> JSON.encode!()

        {line, sha(line)}
      end)

    path = Path.join(s.dir, "tasks.jsonl")
    tmp = path <> ".tmp"
    data = Enum.map_join(lines, &(&1 <> "\n"))
    :file.close(s.tasks_fd)

    with :ok <- write_synced(tmp, data),
         :ok <- :file.rename(tmp, path),
         {:ok, fd} <- open_append(path) do
      latest = Map.new(Enum.zip(s.order, lines))
      {:ok, %{s | tasks_fd: fd, tasks_size: byte_size(data), tasks_head: head, latest: latest}}
    else
      {:error, r} -> {:error, r, %{s | tasks_fd: nil}}
    end
  end

  defp sha(line), do: :crypto.hash(:sha256, line) |> Base.encode16(case: :lower)

  # ------------------------------------------------------------ reading

  defp read_all(s) do
    {old, t1} = read_lines(Path.join(s.dir, "audit.1.jsonl"))
    {cur, t2} = read_lines(Path.join(s.dir, "audit.jsonl"))
    {tl, t3} = read_lines(Path.join(s.dir, "tasks.jsonl"))
    truncated = if(t1 or t2, do: ["audit"], else: []) ++ if(t3, do: ["tasks"], else: [])

    # The first line of audit.1 follows a segment that is gone: its `prev`
    # is taken as given. Without audit.1 the log must start from zero.
    start = if old == [], do: @zero, else: :any
    {audit, a_head, a_broken} = chain(old ++ cur, start, "entry")
    {tasks, t_head, t_broken} = chain(tl, @zero, "task")

    entries = for {:ok, e, _} <- audit, do: e

    max_seq =
      entries |> Enum.map(& &1["seq"]) |> Enum.filter(&is_integer/1) |> Enum.max(fn -> 0 end)

    # A task knows of audit entries the log does not have: its end is gone.
    refs =
      for {:ok, t, _} <- tasks,
          n <- [t["last_change_seq"], t["audit_start"]],
          is_integer(n),
          do: n

    max_ref = Enum.max(refs, fn -> 0 end)

    a_broken =
      cond do
        a_broken -> a_broken
        max_ref > max_seq -> {:seq, max_seq + 1}
        true -> nil
      end

    # The last line of each task id wins; a task with a line at or after
    # the break is not trusted.
    {order, latest, bad} =
      Enum.reduce(tasks, {[], %{}, MapSet.new()}, fn
        {:ok, t, idx}, {o, l, b} ->
          id = t["id"]
          o = if Map.has_key?(l, id), do: o, else: o ++ [id]
          # A line that does not match its `prev`: it or the line before
          # was changed, so neither is trusted.
          b = if t_broken && idx >= elem(t_broken, 1) - 1, do: MapSet.put(b, id), else: b
          {o, Map.put(l, id, t), b}

        _, acc ->
          acc
      end)

    integrity =
      %{
        "audit" => if(a_broken, do: "broken", else: "ok"),
        "tasks" => if(t_broken, do: "broken", else: "ok")
      }
      |> then(fn i ->
        case a_broken do
          {:seq, n} -> Map.put(i, "audit_broken_at", n)
          _ -> i
        end
      end)

    %{
      s
      | integrity: integrity,
        audit_head: a_head,
        tasks_head: t_head,
        audit_size: file_size(Path.join(s.dir, "audit.jsonl")),
        tasks_size: file_size(Path.join(s.dir, "tasks.jsonl")),
        latest: Map.new(raw_latest(tl)),
        order: order,
        loaded: %{
          audit: entries,
          tasks: for(id <- order, do: {Map.fetch!(latest, id), not MapSet.member?(bad, id)}),
          seq: max(max_seq, max_ref),
          truncated: truncated
        }
    }
  end

  defp file_size(p) do
    case File.stat(p) do
      {:ok, %{size: n}} -> n
      _ -> 0
    end
  end

  # The raw last line of each task id, for the next rewrite.
  defp raw_latest(lines) do
    Enum.reduce(lines, %{}, fn line, acc ->
      case JSON.decode(line) do
        {:ok, %{"task" => %{"id" => id}}} -> Map.put(acc, id, line)
        _ -> acc
      end
    end)
  end

  # Lines of a file, without a last line cut short by a power loss (no
  # newline, or not JSON): that line was never acknowledged, so it is cut
  # off the file. `{lines, truncated?}`.
  defp read_lines(path) do
    case File.read(path) do
      {:ok, ""} ->
        {[], false}

      {:ok, body} ->
        parts = String.split(body, "\n")
        {full, rest} = Enum.split(parts, -1)
        cut_newline = rest != [""]

        {full, cut_bad} =
          case List.last(full) do
            nil ->
              {full, false}

            last ->
              if match?({:ok, %{}}, JSON.decode(last)),
                do: {full, false},
                else: {Enum.drop(full, -1), true}
          end

        if cut_newline or cut_bad do
          keep = Enum.map_join(full, &(&1 <> "\n"))
          Logger.warning("#{path}: last line cut short (power lost while writing); dropped")

          case :file.open(path, [:read, :write, :binary, :raw]) do
            {:ok, fd} ->
              :file.position(fd, byte_size(keep))
              :file.truncate(fd)
              :file.sync(fd)
              :file.close(fd)

            _ ->
              :ok
          end

          {full, true}
        else
          {full, false}
        end

      {:error, _} ->
        {[], false}
    end
  end

  # Walks the chain. `[{:ok, body, index} | {:bad, index}]`, the hash of the
  # last line, and the first break (`{:seq, n}` for the audit log, `{:line,
  # index}` for tasks) or nil. An unknown format number stops the reading.
  defp chain(lines, start, key) do
    {items, head, broken, _} =
      Enum.reduce_while(Enum.with_index(lines), {[], start, nil, nil}, fn {line, idx},
                                                                          {acc, prev, broken,
                                                                           last_seq} ->
        decoded = JSON.decode(line)
        hash = sha(line)

        case decoded do
          {:ok, %{"llmos_state" => 1, "prev" => p} = o} when is_map_key(o, key) ->
            body = o[key]
            seq = if key == "entry", do: body["seq"], else: nil
            matches = prev == :any or p == prev

            broken =
              cond do
                broken -> broken
                matches -> nil
                key == "entry" -> {:seq, seq || (last_seq || 0) + 1}
                true -> {:line, idx}
              end

            {:cont, {[{:ok, body, idx} | acc], hash, broken, seq || last_seq}}

          {:ok, %{"llmos_state" => n}} when n != 1 ->
            b = broken || if(key == "entry", do: {:seq, (last_seq || 0) + 1}, else: {:line, idx})
            {:halt, {acc, prev, b, last_seq}}

          _ ->
            b = broken || if(key == "entry", do: {:seq, (last_seq || 0) + 1}, else: {:line, idx})
            {:cont, {[{:bad, idx} | acc], hash, b, last_seq}}
        end
      end)

    head = if head == :any, do: @zero, else: head
    {Enum.reverse(items), head, broken}
  end
end
