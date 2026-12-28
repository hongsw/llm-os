defmodule LlmOs.Engine do
  @moduledoc """
  Owns the model and runs generations one at a time.

  The model is loaded in the background at start (the NIF runs on a dirty I/O
  scheduler), so the HTTP server answers `/healthz` and `/v1/llmos/status`
  while the weights are still being read from the data volume.

  A generation runs on a native thread inside the NIF. Its messages arrive
  here and are forwarded to the requester as

      {:llmos, ref, {:token, text}}
      {:llmos, ref, {:done, reason, stats}}     # reason: :stop | :length | :cancelled
      {:llmos, ref, {:error, message}}

  Requests that arrive while one is running wait in a queue. `cancel/1` ends a
  generation, also while its prompt is processed, or takes it out of the
  queue; the router calls it when the client closes its connection
  (`LlmOs.Disconnect`). A requester that dies cancels its generation too.

  Two backends, chosen with `llmos.engine=` on the kernel command line:

    * `llama` (default) - llama.cpp. Options: `llmos.ctx=` (context tokens,
      default 4096), `llmos.threads=` (default: one per CPU), `llmos.load=`
      `mmap` (default) | `read` | `direct`, `llmos.repack=0` (no repacked
      second copy of the weights).
    * `candle` - candle's quantized Qwen2; needs `tokenizer.json` next to the
      GGUF.

  Memory pressure (`llmos-pressure` v1, docs/memory-pressure.ko.md): while a
  model is loaded the Engine sends `LlmOs.Pressure.Manager` a heartbeat every
  second and at every turn's start and end, and takes its directives
  (`{:llmos_pressure, directive}`) through `LlmOs.Pressure.Gate`. A request
  that passes `turn: %{id, kind, messages, tools}` in its options can be
  compressed at its start (the safe point) when it is a `chat` turn; `tool`
  and `awaiting_approval` turns never are.
  """
  use GenServer
  require Logger

  alias LlmOs.Pressure
  alias LlmOs.Pressure.{Gate, Window}

  @default_opts %{
    max_tokens: 512,
    temperature: 0.7,
    top_p: 0.8,
    top_k: 20,
    seed: nil,
    repeat_penalty: 1.05
  }

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sampling defaults for options a request leaves out (`LlmOs.Control` can override some)."
  def default_opts, do: @default_opts

  @doc """
  Queues a generation for `prompt`.

  The returned map records its FIFO position and an estimate based on recently
  completed requests.  Keeping this decision in the single GenServer makes
  queueing fair even when several Bandit request processes arrive together.
  """
  def generate(prompt, opts \\ %{}) when is_binary(prompt) do
    GenServer.call(__MODULE__, {:generate, prompt, Map.merge(@default_opts, opts), self()})
  end

  def cancel(ref), do: GenServer.cast(__MODULE__, {:cancel, ref})
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "Blocks until the model is loaded (or failed to). `:ready | {:error, reason}`."
  def await_ready(timeout \\ 600_000), do: GenServer.call(__MODULE__, :await_ready, timeout)

  # ------------------------------------------------------------------ server

  @impl true
  def init(_opts) do
    state = %{
      status: :loading,
      model: nil,
      backend: nil,
      meta: %{},
      paths: nil,
      current: nil,
      queue: :queue.new(),
      waiters: [],
      next_job: 1,
      last: nil,
      totals: %{requests: 0, completion_tokens: 0},
      average_request_ms: nil,
      # llmos-pressure: the Engine side of the contract, and what the KV
      # cache holds (prompt + completion of the last turn, as llama.cpp
      # keeps it for the next one).
      gate: Gate.new(),
      kv_used: 0
    }

    {:ok, state, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    cond do
      not LlmOs.Native.loaded?() ->
        {:noreply,
         failed(
           state,
           "static NIF not linked into this beam.smp: #{inspect(LlmOs.Native.load_result())}"
         )}

      true ->
        with nil <- probe(),
             {:ok, backend} <- backend(),
             {:ok, gguf, tok} <- model_paths(backend),
             {:ok, load} <- loader(backend, gguf, tok) do
          me = self()
          Logger.debug("engine: loading #{gguf} (#{backend})")
          t0 = System.monotonic_time(:millisecond)

          spawn_link(fn ->
            send(me, {:loaded, load.(), System.monotonic_time(:millisecond) - t0})
          end)

          {:noreply, %{state | paths: {gguf, tok}, backend: backend}}
        else
          {:error, reason} -> {:noreply, failed(state, reason)}
        end
    end
  end

  @impl true
  def handle_call({:generate, _prompt, _opts, _pid}, _from, %{status: {:error, reason}} = state),
    do: {:reply, {:error, {:model_unavailable, reason}}, state}

  def handle_call({:generate, _prompt, _opts, _pid}, _from, %{status: :loading} = state),
    do: {:reply, {:error, :model_loading}, state}

  def handle_call({:generate, prompt, opts, pid}, _from, state) do
    limit = queue_limit()
    queued = :queue.len(state.queue)

    if queued >= limit do
      {:reply, {:error, {:queue_full, limit}}, state}
    else
      # Position 0 means the request can start immediately; positions after it
      # include the job currently running.
      position = queued + if(state.current, do: 1, else: 0)
      estimate = estimate_wait_ms(state, position)
      ref = make_ref()

      job = %{
        ref: ref,
        pid: pid,
        mon: Process.monitor(pid),
        prompt: prompt,
        opts: opts,
        id: state.next_job,
        queue_position: position,
        queue_estimate_ms: estimate,
        enqueued_at: System.monotonic_time(:millisecond)
      }

      state = %{state | queue: :queue.in(job, state.queue), next_job: state.next_job + 1}
      {:reply, {:ok, ref, %{position: position, estimated_wait_ms: estimate}}, maybe_start(state)}
    end
  end

  def handle_call(:status, _from, state) do
    reply = %{
      status: status_name(state.status),
      error: error_reason(state.status),
      model: state.meta,
      model_path: state.paths && elem(state.paths, 0),
      busy: state.current != nil,
      queued: :queue.len(state.queue),
      queue_limit: queue_limit(),
      last_generation: state.last,
      totals: state.totals
    }

    {:reply, reply, state}
  end

  def handle_call(:await_ready, from, %{status: :loading} = state),
    do: {:noreply, %{state | waiters: [from | state.waiters]}}

  def handle_call(:await_ready, _from, state), do: {:reply, state.status, state}

  @impl true
  def handle_cast({:cancel, ref}, state), do: {:noreply, drop(state, ref)}

  @impl true
  def handle_info({:loaded, {:ok, {model, meta}}, ms}, state) do
    meta =
      meta
      |> Map.new()
      |> Map.put("load_call_ms", Integer.to_string(ms))
      |> Map.put_new("engine", "candle")

    Logger.debug("engine: model ready in #{ms} ms (#{meta["name"]}, #{meta["engine"]})")

    LlmOs.System.say("model_ready", [
      {:uptime, LlmOs.System.uptime()},
      {:load_ms, ms},
      {:name, meta["name"]},
      # Two inference threads on one CPU stall generation on Asterinas
      # (native/llama_shim/thread_placement.h). Absent with one thread.
      meta["thread_cpus"] && {:thread_cpus, meta["thread_cpus"]},
      meta["thread_pool_tries"] && {:thread_pool_tries, meta["thread_pool_tries"]}
    ])

    state = %{state | status: :ready, model: model, meta: meta}
    for w <- state.waiters, do: GenServer.reply(w, :ready)
    send(self(), :pressure_tick)
    {:noreply, maybe_start(%{state | waiters: []})}
  end

  def handle_info({:loaded, {:error, msg}, _ms}, state), do: {:noreply, failed(state, msg)}

  def handle_info({:llmos_token, id, text}, %{current: %{id: id} = job} = state) do
    send(job.pid, {:llmos, job.ref, {:token, text}})
    {:noreply, state}
  end

  def handle_info({:llmos_done, id, reason, stats}, %{current: %{id: id} = job} = state) do
    stats =
      stats
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.merge(%{
        "queue_position" => job.queue_position,
        "queue_estimated_wait_ms" => job.queue_estimate_ms,
        "queue_wait_ms" => System.monotonic_time(:millisecond) - job.enqueued_at
      })
      |> summarize()

    send(job.pid, {:llmos, job.ref, {:done, reason, stats}})
    Process.demonitor(job.mon, [:flush])
    state = turn_ended(state, trunc(stats["prompt_tokens"]) + trunc(stats["completion_tokens"]))

    totals = %{
      requests: state.totals.requests + 1,
      completion_tokens: state.totals.completion_tokens + trunc(stats["completion_tokens"])
    }

    request_ms = trunc(stats["prompt_ms"]) + trunc(stats["gen_ms"])
    average_request_ms = average(state.average_request_ms, request_ms)

    {:noreply,
     maybe_start(%{
       state
       | current: nil,
         last: Map.put(stats, "finish_reason", reason),
         totals: totals,
         average_request_ms: average_request_ms
     })}
  end

  def handle_info({:llmos_error, id, msg}, %{current: %{id: id} = job} = state) do
    Logger.error("engine: generation failed: #{msg}")
    send(job.pid, {:llmos, job.ref, {:error, msg}})
    Process.demonitor(job.mon, [:flush])
    # llama.cpp clears the KV cache when a decode fails.
    {:noreply, maybe_start(turn_ended(state, 0))}
  end

  def handle_info({:DOWN, _mon, :process, pid, _}, state) do
    state =
      case state.current do
        %{pid: ^pid, ref: ref} -> drop(state, ref)
        _ -> %{state | queue: :queue.filter(&(&1.pid != pid), state.queue)}
      end

    {:noreply, state}
  end

  def handle_info(:retry, state), do: {:noreply, maybe_start(state)}

  def handle_info({:llmos_pressure, %{"kind" => "directive"} = msg}, state) do
    case Pressure.validate(msg) do
      :ok ->
        busy? = state.current != nil or not :queue.is_empty(state.queue)
        {gate, out} = Gate.arrive(state.gate, msg, busy?, state.kv_used)
        to_manager(out)
        {:noreply, %{state | gate: gate}}

      {:error, errs} ->
        Logger.warning("engine: pressure directive off contract: #{Enum.join(errs, "; ")}")
        {:noreply, state}
    end
  end

  def handle_info(:pressure_tick, %{status: :ready} = state) do
    Process.send_after(self(), :pressure_tick, 1000)
    {:noreply, heartbeat(state)}
  end

  def handle_info(:pressure_tick, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # ----------------------------------------------------------------- helpers

  defp maybe_start(%{status: :ready, current: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, job}, rest} ->
        {state, job} = safe_point(state, job)
        o = job.opts
        seed = o.seed || :erlang.unique_integer([:positive]) + System.os_time(:millisecond)

        args = [
          state.model,
          self(),
          job.id,
          job.prompt,
          o.max_tokens,
          o.temperature * 1.0,
          o.top_p * 1.0,
          o.top_k,
          seed,
          o.repeat_penalty * 1.0
        ]

        # A turn the safe point compressed reuses the KV of what it kept,
        # at most reuse_gap/0 turns in a row (llmos-pressure,
        # docs/memory-pressure.ko.md 9.3).
        gap = if Map.get(job, :compressed, false), do: reuse_gap(), else: 0

        started =
          if state.backend == :llama,
            do: apply(LlmOs.Native, :llama_generate, args ++ [gap]),
            else: apply(LlmOs.Native, :generate, args)

        case started do
          {:ok, _} ->
            heartbeat(%{state | current: job, queue: rest})

          {:error, :busy} ->
            # The native thread of the previous (cancelled) job is still
            # finishing its last token: try again shortly. The job keeps its
            # place, and the safe point it passed (gated: true) is not run
            # again.
            Process.send_after(self(), :retry, 20)
            %{state | queue: :queue.in_r(job, rest)}

          {:error, other} ->
            send(
              job.pid,
              {:llmos, job.ref, {:error, "could not start generation: #{inspect(other)}"}}
            )

            maybe_start(turn_ended(%{state | queue: rest}, state.kv_used))
        end

      {:empty, _} ->
        state
    end
  end

  defp maybe_start(state), do: state

  # Cancels the running job if it is `ref`, or removes it from the queue.
  defp drop(%{current: %{ref: ref}} = state, ref) do
    if state.backend == :llama,
      do: LlmOs.Native.llama_cancel(state.model),
      else: LlmOs.Native.cancel(state.model)

    state
  end

  defp drop(state, ref) do
    keep? = fn job ->
      if job.ref == ref, do: Process.demonitor(job.mon, [:flush])
      job.ref != ref
    end

    %{state | queue: :queue.filter(keep?, state.queue)}
  end

  # ------------------------------------------------------ llmos-pressure

  # The safe point of a turn (LlmOs.Pressure.Gate): once per job, before its
  # prompt is evaluated. A job without turn information (the self test) is
  # never compressed.
  defp safe_point(state, %{gated: true} = job), do: {state, job}

  defp safe_point(state, %{opts: %{turn: %{} = turn}} = job) do
    gate_turn = %{"id" => turn.id, "kind" => turn.kind}

    plan = fn target, policies ->
      Window.plan(turn.messages, target, policies, &LlmOs.ChatTemplate.render(&1, turn[:tools] || []), &count(state, &1))
    end

    {gate, action, out} =
      Gate.safe_point(state.gate, gate_turn, plan, &LlmOs.Control.note_kv_compressed/1, state.kv_used)

    to_manager(out)

    job =
      case action do
        {:prompt, p} -> Map.merge(job, %{prompt: p, compressed: true})
        :as_is -> job
      end

    {%{state | gate: gate}, Map.put(job, :gated, true)}
  end

  defp safe_point(state, job), do: {state, Map.put(job, :gated, true)}

  defp count(%{backend: :llama, model: m}, text) do
    case LlmOs.Native.llama_count_tokens(m, text) do
      n when is_integer(n) and n >= 0 -> n
      {:ok, n} when is_integer(n) -> n
      _ -> div(byte_size(text), 3)
    end
  end

  defp count(%{model: m}, text) do
    case LlmOs.Native.count_tokens(m, text) do
      n when is_integer(n) and n >= 0 -> n
      {:ok, n} when is_integer(n) -> n
      _ -> div(byte_size(text), 3)
    end
  end

  defp turn_ended(state, kv_used) do
    state = %{state | current: nil, kv_used: kv_used}
    {gate, out} = Gate.turn_end(state.gate, not :queue.is_empty(state.queue), kv_used)
    to_manager(out)
    heartbeat(%{state | gate: gate})
  end

  defp to_manager([]), do: :ok

  defp to_manager(msgs) do
    case Process.whereis(LlmOs.Pressure.Manager) do
      nil -> :ok
      pid -> for m <- msgs, do: send(pid, {:llmos_pressure, m})
    end

    :ok
  end

  @reuse_gap_default 4

  @doc """
  How many compressed turns in a row keep the KV of what `sliding_window`
  kept (shifted back, not evaluated again) before one is evaluated in full:
  `llmos.pressure.reuse_gap=N`, default #{@reuse_gap_default}; 0 evaluates
  every compressed turn in full.
  """
  def reuse_gap(value \\ LlmOs.Cmdline.get("llmos.pressure.reuse_gap")) do
    case value && Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> @reuse_gap_default
    end
  end

  # One heartbeat to the Manager (when there is one and the memory can be
  # counted: /proc is there in the image, not on a build host).
  defp heartbeat(%{status: :ready} = state) do
    with pid when is_pid(pid) <- Process.whereis(LlmOs.Pressure.Manager),
         free when is_integer(free) <- free_ram_bytes() do
      {gate, seq} = Gate.next_seq(state.gate)
      send(pid, {:llmos_pressure, Pressure.message("heartbeat", seq, heartbeat_body(state, free))})
      %{state | gate: gate}
    else
      _ -> state
    end
  end

  defp heartbeat(state), do: state

  @doc false
  def heartbeat_body(state, free) do
    capacity = max(int(state.meta["context_length"]) || LlmOs.Cmdline.int("llmos.ctx", 4096), 1)
    used = min(state.kv_used, capacity)

    rate =
      if state.current && state.last,
        do: (state.last["completion_tokens_per_s"] || 0) * 1.0,
        else: 0.0

    body = %{
      "kv" => %{
        "used_tokens" => used,
        "capacity_tokens" => capacity,
        "bytes" => used * kv_bytes_per_token(state.meta)
      },
      "free_ram_bytes" => free,
      "tokens_per_s" => rate,
      "policy" => Gate.policy(state.gate),
      "co_runners" => Enum.map(Pressure.co_runners(), &elem(&1, 0))
    }

    case state.current do
      %{opts: %{turn: %{id: id, kind: kind}}} -> Map.put(body, "turn", %{"id" => id, "kind" => kind})
      _ -> body
    end
  end

  @doc """
  Free memory as llm-os counts it (`llmos-pressure` heartbeat
  `free_ram_bytes`): `MemTotal` minus what llm-os accounts for, beam.smp's
  resident set (model pages it touched, KV cache, the BEAM) and the
  co-runners'. Not `MemAvailable`: Asterinas reports `MemFree` there and
  never reclaims page cache (docs/asterinas-memory.md). nil without /proc.
  """
  def free_ram_bytes do
    with %{"MemTotal" => total} <- LlmOs.System.meminfo(),
         rss when is_integer(rss) <- LlmOs.System.rss_kb() do
      co = Pressure.co_runners() |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      max(total * 1024 - rss * 1024 - co, 0)
    else
      _ -> nil
    end
  end

  @doc """
  Bytes one token takes in the KV cache (f16 K and V of every layer), from
  the GGUF metadata; 0 when the model does not say.

      iex> LlmOs.Engine.kv_bytes_per_token(%{"block_count" => "24", "embedding_length" => "896", "head_count" => "14", "head_count_kv" => "2"})
      12288
  """
  def kv_bytes_per_token(meta) do
    with l when is_integer(l) <- int(meta["block_count"]),
         e when is_integer(e) <- int(meta["embedding_length"]),
         h when is_integer(h) and h > 0 <- int(meta["head_count"]),
         kv when is_integer(kv) <- int(meta["head_count_kv"]) do
      2 * l * kv * div(e, h) * 2
    else
      _ -> 0
    end
  end

  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp failed(state, reason) do
    Logger.error("engine: no model: #{reason}")
    LlmOs.System.say("model_error", [reason])
    for w <- state.waiters, do: GenServer.reply(w, {:error, reason})
    %{state | status: {:error, reason}, waiters: []}
  end

  defp error_reason({:error, r}), do: r
  defp error_reason(_), do: nil

  defp status_name({:error, _}), do: "error"
  defp status_name(s), do: Atom.to_string(s)

  defp summarize(s) do
    evaluated = s["prompt_tokens"] - s["reused_tokens"]
    n = s["completion_tokens"]

    s
    |> Map.put("prompt_tokens_per_s", rate(evaluated, s["prompt_ms"]))
    # The first completion token is sampled from the prompt's logits; the
    # remaining n - 1 are what gen_ms covers.
    |> Map.put("completion_tokens_per_s", rate(n - 1, s["gen_ms"]))
  end

  defp rate(n, ms) when n > 0 and ms > 0, do: Float.round(n * 1000 / ms, 2)
  defp rate(_, _), do: 0.0

  # A queue limit is deliberately small by default: each client otherwise
  # occupies a Bandit process for minutes on a CPU-only 7B model.
  defp queue_limit do
    LlmOs.Cmdline.int("llmos.queue", 8)
    |> max(0)
    |> min(1024)
  end

  defp estimate_wait_ms(_state, 0), do: 0
  defp estimate_wait_ms(%{average_request_ms: nil}, position), do: position * 30_000
  defp estimate_wait_ms(%{average_request_ms: ms}, position), do: position * ms

  defp average(nil, ms), do: ms
  defp average(old, ms), do: trunc(old * 0.75 + ms * 0.25)

  # llmos.probe=NAME runs a storage probe on the model file instead of loading it.
  defp probe do
    with name when name != nil <- LlmOs.Cmdline.get("llmos.probe"),
         {:ok, gguf, _} <- model_paths(:llama) do
      spawn(fn -> LlmOs.Probe.run(name, gguf) end)
      {:error, "probe mode (llmos.probe=#{name}): model not loaded"}
    end
  end

  defp backend do
    compiled = Map.new(LlmOs.Native.info())
    name = LlmOs.Cmdline.get("llmos.engine", "llama")

    case {name, compiled["llama"], compiled["llm"]} do
      {"llama", "true", _} -> {:ok, :llama}
      {"candle", _, "true"} -> {:ok, :candle}
      _ -> {:error, "engine #{inspect(name)} is not built into this image"}
    end
  end

  defp loader(:candle, gguf, tok), do: {:ok, fn -> LlmOs.Native.load_model(gguf, tok) end}

  defp loader(:llama, gguf, _tok) do
    ctx = LlmOs.Cmdline.int("llmos.ctx", 4096)
    threads = LlmOs.Cmdline.int("llmos.threads", 0)

    # llmos.repack=0: no second (repacked) copy of the weights. See
    # docs/asterinas-memory.md.
    no_repack = if LlmOs.Cmdline.get("llmos.repack", "1") == "0", do: 0x100, else: 0

    case LlmOs.Cmdline.get("llmos.load", "mmap") do
      "mmap" -> {:ok, fn -> LlmOs.Native.llama_load(gguf, ctx, threads, 1 + no_repack) end}
      "read" -> {:ok, fn -> LlmOs.Native.llama_load(gguf, ctx, threads, 0 + no_repack) end}
      "direct" -> direct_loader(gguf, ctx, threads, no_repack)
      other -> {:error, "llmos.load=#{other}: expected mmap, read or direct"}
    end
  end

  # Direct I/O on Asterinas only stays direct when the file size is a multiple
  # of the 4096-byte block: otherwise the read at end of file fails with
  # EINVAL, llama.cpp silently switches to buffered reads, and the whole model
  # ends up in a page cache Asterinas never frees (more memory than mmap).
  # Volumes from scripts/mkmodel-volume.sh are padded; older ones get mmap.
  defp direct_loader(gguf, ctx, threads, no_repack) do
    case File.stat(gguf) do
      {:ok, %{size: size}} when rem(size, 4096) != 0 ->
        IO.puts("LLMOS load_warning llmos.load=direct needs a file size that is a multiple of 4096 (#{size}); using mmap. Rebuild the volume with scripts/mkmodel-volume.sh")
        {:ok, fn -> LlmOs.Native.llama_load(gguf, ctx, threads, 1 + no_repack) end}

      _ ->
        {:ok, fn -> LlmOs.Native.llama_load(gguf, ctx, threads, 4 + no_repack) end}
    end
  end

  @doc "The `*.gguf` files in `llmos.models_dir` (default `/data/models`), sorted."
  def list_models(dir \\ LlmOs.Cmdline.get("llmos.models_dir", "/data/models")) do
    dir |> Path.join("*.gguf") |> Path.wildcard() |> Enum.sort()
  end

  # llmos.model=/path/to/file.gguf (default: the model saved on the console's
  # first screen, else the first *.gguf under llmos.models_dir, /data/models). The candle backend also needs
  # llmos.tokenizer= (default: tokenizer.json next to the GGUF).
  defp model_paths(backend) do
    dir = LlmOs.Cmdline.get("llmos.models_dir", "/data/models")

    saved =
      case LlmOs.Setup.current() do
        %{"backend" => "builtin", "model" => m} when is_binary(m) -> m
        _ -> nil
      end

    gguf = LlmOs.Cmdline.get("llmos.model") || saved || dir |> list_models() |> List.first()

    cond do
      gguf == nil ->
        {:error, "no *.gguf in #{dir} (is the model volume attached? uniapp.data=auto)"}

      not File.exists?(gguf) ->
        {:error, "model file #{gguf} not found"}

      backend == :llama ->
        {:ok, gguf, nil}

      true ->
        tok =
          LlmOs.Cmdline.get("llmos.tokenizer") || Path.join(Path.dirname(gguf), "tokenizer.json")

        if File.exists?(tok), do: {:ok, gguf, tok}, else: {:error, "tokenizer #{tok} not found"}
    end
  end
end
