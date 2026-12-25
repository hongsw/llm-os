defmodule LlmOs.Pressure do
  @moduledoc """
  The memory pressure contract `llmos-pressure` v1 (docs/memory-pressure.ko.md,
  `priv/schemas/llmos-pressure.v1.schema.json`): what the Manager
  (`LlmOs.Pressure.Manager`) and the Engine (`LlmOs.Engine`, through
  `LlmOs.Pressure.Gate`) say to each other, and the pure parts of the
  Manager's decision.

  The three messages are plain Erlang messages inside the BEAM,
  `{:llmos_pressure, message}`, where `message` is the string-keyed map the
  schema describes. Nothing here opens a socket or an HTTP path.

    * `heartbeat` Engine -> Manager, every second and at a turn's start and end
    * `directive` Manager -> Engine, when the level changes or the budget is renewed
    * `response`  Engine -> Manager, exactly one per directive

  This module holds: the message builders, the schema check, the hysteresis
  (`decide/3`), the KV budget of a level, the turn kind of a chat request,
  and the thresholds read from the kernel command line.
  """

  @schema_path Path.expand("../../priv/schemas/llmos-pressure.v1.schema.json", __DIR__)
  @external_resource @schema_path
  @schema LlmOs.Schema.load!(@schema_path)

  @levels ["normal", "elevated", "critical"]
  @signals ["free_ram", "kv_tokens", "tokens_per_s", "co_runner"]

  @doc "The pressure schema, as `LlmOs.Schema` reads it."
  def schema, do: @schema

  @doc "`:ok` or `{:error, [message]}`: does `msg` pass the contract?"
  def validate(msg), do: LlmOs.Schema.validate(@schema, msg)

  # ---------------------------------------------------------------- messages

  @doc "Wraps a body as message `kind` number `seq`."
  def message(kind, seq, body, at \\ nil) when kind in ["heartbeat", "directive", "response"] do
    %{
      "llmos_pressure" => 1,
      "kind" => kind,
      "seq" => seq,
      "at" => at || uptime_ms(),
      kind => body
    }
  end

  @doc "Milliseconds since the VM started, monotonic (not the wall clock)."
  def uptime_ms do
    System.convert_time_unit(
      System.monotonic_time() - :erlang.system_info(:start_time),
      :native,
      :millisecond
    )
  end

  @doc """
  The body of a directive for `level`, decided by `reason`
  (`%{"signal", "value", "enter_at", "exit_at"}`), with KV ceiling `target`
  (nil at `normal`).
  """
  def directive_body(level, transition, reason, target, policies \\ ["sliding_window"])

  def directive_body("normal", transition, reason, _target, _policies),
    do: %{
      "level" => "normal",
      "transition" => transition,
      "reason" => reason,
      "target_kv_tokens" => nil,
      "allowed_policies" => []
    }

  def directive_body(level, transition, reason, target, policies)
      when level in ["elevated", "critical"] and is_integer(target),
      do: %{
        "level" => level,
        "transition" => transition,
        "reason" => reason,
        "target_kv_tokens" => target,
        "allowed_policies" => policies
      }

  # ------------------------------------------------------------- turn kinds

  @doc """
  The turn kind (`chat`, `tool`, `awaiting_approval`) of an OpenAI-style
  chat request, as the contract defines it (docs/memory-pressure.ko.md 4절):

    * `tool` when the request offers tools (non-empty `tools`, `tool_choice`
      not `none`), carries a tool call or a tool result, or is a step of a
      task (`llmos.task_id`): the router's `tools?`
    * `awaiting_approval` when it is such a request and an approval is
      pending. llm-os has no conversation id, so this cannot tell whose
      approval it is; both kinds are refused the same way, the name only
      says why
    * `chat` otherwise

      iex> LlmOs.Pressure.turn_kind(%{"messages" => [%{"role" => "user", "content" => "hi"}]}, 0)
      "chat"
      iex> LlmOs.Pressure.turn_kind(%{"messages" => [], "tools" => [%{}]}, 0)
      "tool"
      iex> LlmOs.Pressure.turn_kind(%{"messages" => [%{"role" => "tool", "content" => "{}"}]}, 1)
      "awaiting_approval"
  """
  def turn_kind(req, pending_approvals \\ 0) when is_map(req) do
    tools? =
      (match?([_ | _], req["tools"]) and req["tool_choice"] != "none") or
        is_binary(get_in_map(req, ["llmos", "task_id"])) or
        tool_history?(req["messages"])

    cond do
      not tools? -> "chat"
      pending_approvals > 0 -> "awaiting_approval"
      true -> "tool"
    end
  end

  defp get_in_map(m, [k]) when is_map(m), do: m[k]
  defp get_in_map(m, [k | rest]) when is_map(m), do: get_in_map(m[k], rest)
  defp get_in_map(_, _), do: nil

  defp tool_history?(msgs) when is_list(msgs) do
    Enum.any?(msgs, fn
      %{"role" => "tool"} -> true
      %{"role" => "assistant", "tool_calls" => [_ | _]} -> true
      _ -> false
    end)
  end

  defp tool_history?(_), do: false

  @doc "A fresh turn id (`t-` and 12 hex digits), the form `kv.turn_id` takes."
  def turn_id, do: "t-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  # -------------------------------------------------------------- hysteresis

  @doc "Level names, lowest first."
  def levels, do: @levels

  @doc "Signal names the Manager can watch."
  def signals, do: @signals

  defp rank(level), do: Enum.find_index(@levels, &(&1 == level))
  defp at_rank(i), do: Enum.at(@levels, i)

  @doc """
  The Manager's decision for one heartbeat.

  `level` is the current level, `values` the signals measured now
  (`%{"free_ram" => bytes, "kv_tokens" => tokens, ...}`, a missing or nil
  signal is not watched), `thresholds` per signal and level:

      %{"kv_tokens" => %{"elevated" => {enter_at, exit_at}, "critical" => {enter_at, exit_at}}}

  For `free_ram` lower is worse (enter when `value <= enter_at`, leave when
  `value >= exit_at`); for the others higher is worse. Between the two
  thresholds a signal keeps the level it already had (hysteresis). Several
  signals: the highest level wins; going down is one level at a time.

  Returns `:same` or `{new_level, transition, reason}` with `transition`
  `"enter"` or `"exit"` and `reason` the contract's `reason` object.
  """
  def decide(level, values, thresholds) when level in @levels do
    current = rank(level)

    per_signal =
      for {signal, by_level} <- thresholds,
          v = values[signal],
          is_number(v) do
        held =
          Enum.filter(1..2, fn r ->
            case by_level[at_rank(r)] do
              {enter, exit} ->
                entered?(signal, v, enter) or (current >= r and not exited?(signal, v, exit))

              nil ->
                false
            end
          end)

        {signal, v, Enum.max(held, fn -> 0 end)}
      end

    top = per_signal |> Enum.map(&elem(&1, 2)) |> Enum.max(fn -> 0 end)

    cond do
      top > current ->
        {signal, v, _} = Enum.find(per_signal, fn {_, _, r} -> r == top end)
        {enter, exit} = thresholds[signal][at_rank(top)]
        {at_rank(top), "enter", reason(signal, v, enter, exit)}

      top < current and per_signal != [] ->
        # One level down. The reason is the signal that last held the level
        # left: the first that has a threshold pair for it.
        left = at_rank(current)

        {signal, v, _} =
          Enum.find(per_signal, hd(per_signal), fn {s, _, _} -> thresholds[s][left] != nil end)

        {enter, exit} = thresholds[signal][left] || {0, 0}
        {at_rank(current - 1), "exit", reason(signal, v, enter, exit)}

      true ->
        :same
    end
  end

  defp entered?("free_ram", v, enter), do: v <= enter
  defp entered?(_, v, enter), do: v >= enter
  defp exited?("free_ram", v, exit), do: v >= exit
  defp exited?(_, v, exit), do: v <= exit

  defp reason(signal, v, enter, exit),
    do: %{"signal" => signal, "value" => v, "enter_at" => enter, "exit_at" => exit}

  @doc """
  The KV ceiling of `level` for a context of `capacity` tokens:
  `targets` gives the percent of capacity per level.

      iex> LlmOs.Pressure.target("elevated", 4096, %{"elevated" => 60, "critical" => 40})
      2457
      iex> LlmOs.Pressure.target("normal", 4096, %{})
      nil
  """
  def target("normal", _capacity, _targets), do: nil
  def target(level, capacity, targets), do: div(capacity * targets[level], 100)

  # ------------------------------------------------------------------ config

  @doc """
  The Manager's settings from the kernel command line (docs/memory-pressure.ko.md
  9절). Lists are `elevated_enter,elevated_exit,critical_enter,critical_exit`.

    * `llmos.pressure=off` - no Manager
    * `llmos.pressure.free_ram=` MB, default `256,384,128,192`
    * `llmos.pressure.kv=` percent of the context, default `75,40,90,70`
    * `llmos.pressure.co_runner=` count, default off
    * `llmos.pressure.target=` KV ceiling in percent of the context for
      elevated and critical, default `60,50`
    * `llmos.pressure.hold_ms=` least time between two `hold` directives, default 30000
  """
  def config(get \\ &LlmOs.Cmdline.get/1) do
    free = quad(get.("llmos.pressure.free_ram"), [256, 384, 128, 192])
    kv = quad(get.("llmos.pressure.kv"), [75, 40, 90, 70])
    co = quad(get.("llmos.pressure.co_runner"), nil)

    [te, tc] =
      case ints(get.("llmos.pressure.target")) do
        [a, b] -> [a, b]
        _ -> [60, 50]
      end

    %{
      enabled: get.("llmos.pressure") != "off",
      # free_ram in bytes; kv in percent (converted per heartbeat, as the
      # capacity is known only from the Engine).
      free_ram: free && pairs(Enum.map(free, &(&1 * 1024 * 1024))),
      kv_percent: kv && pairs(kv),
      co_runner: co && pairs(co),
      targets: %{"elevated" => te, "critical" => tc},
      hold_ms: int(get.("llmos.pressure.hold_ms"), 30_000)
    }
  end

  defp quad(nil, default), do: default
  defp quad("off", _), do: nil

  defp quad(s, default) do
    case ints(s) do
      [_, _, _, _] = l -> l
      _ -> default
    end
  end

  defp ints(nil), do: nil

  defp ints(s) do
    parts = String.split(s, ",")
    nums = for p <- parts, {n, ""} <- [Integer.parse(String.trim(p))], do: n
    if length(nums) == length(parts), do: nums, else: nil
  end

  defp int(nil, d), do: d

  defp int(s, d) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> d
    end
  end

  defp pairs([ee, ex, ce, cx]), do: %{"elevated" => {ee, ex}, "critical" => {ce, cx}}

  @doc "Thresholds for `decide/3` from `config/1`, with the KV percentages turned into tokens."
  def thresholds(cfg, capacity) do
    kv =
      cfg.kv_percent &&
        Map.new(cfg.kv_percent, fn {l, {e, x}} ->
          {l, {div(capacity * e, 100), div(capacity * x, 100)}}
        end)

    %{"free_ram" => cfg.free_ram, "kv_tokens" => kv, "co_runner" => cfg.co_runner}
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Map.new()
  end

  # -------------------------------------------------------------- co-runners

  @doc """
  Loads sharing the CPU and memory with the model now (voice, screen
  sharing): `[{name, bytes}]`, `name` one of `asr`, `tts`, `capture`. Their
  bytes are taken off the free memory the Engine reports. Whatever starts
  such a load calls `put_co_runner/2` (and `put_co_runner(name, nil)` when
  it stops); nothing in llm-os does yet.
  """
  def co_runners, do: :persistent_term.get({__MODULE__, :co_runners}, [])

  def put_co_runner(name, bytes) when name in ["asr", "tts", "capture"] do
    rest = List.keydelete(co_runners(), name, 0)
    new = if is_integer(bytes), do: rest ++ [{name, bytes}], else: rest
    :persistent_term.put({__MODULE__, :co_runners}, new)
  end

  # ------------------------------------------------------- critical: sessions

  @doc "The level the Manager is at now (`\"normal\"` without a Manager)."
  def level, do: :persistent_term.get({__MODULE__, :level}, "normal")

  @doc false
  def put_level(level) when level in @levels,
    do: :persistent_term.put({__MODULE__, :level}, level)

  @doc """
  Whether a chat request starts a new session: it has no assistant message
  yet (the first turn of a conversation) and continues no task. At
  `critical` the router refuses these (`503`, `memory_pressure`,
  docs/memory-pressure.ko.md 9절); a conversation already going on is
  served, and its chat turns get compressed instead.

      iex> LlmOs.Pressure.new_session?(%{"messages" => [%{"role" => "user", "content" => "hi"}]})
      true
      iex> LlmOs.Pressure.new_session?(%{"messages" => [%{"role" => "user"}, %{"role" => "assistant"}, %{"role" => "user"}]})
      false
  """
  def new_session?(req) when is_map(req) do
    msgs = if is_list(req["messages"]), do: req["messages"], else: []

    not Enum.any?(msgs, &match?(%{"role" => "assistant"}, &1)) and
      not is_binary(get_in_map(req, ["llmos", "task_id"]))
  end

  def new_session?(_), do: true

  @doc "Whether a new session is refused now (`critical`)."
  def refuse_new_sessions?, do: level() == "critical"
end
