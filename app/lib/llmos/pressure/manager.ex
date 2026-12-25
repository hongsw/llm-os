defmodule LlmOs.Pressure.Manager do
  @moduledoc """
  The resource Manager of `llmos-pressure` v1 (docs/memory-pressure.ko.md 3절).

  Reads the Engine's heartbeats (`{:llmos_pressure, heartbeat}`, about one a
  second), decides the pressure level with enter/exit thresholds per signal
  (`LlmOs.Pressure.decide/3`), and sends the Engine a directive when the
  level changes (`enter`, `exit`) or, at the same level, when the Engine's
  heartbeat shows it does not run this level's ceiling and `hold_ms` has
  passed since the last directive (`hold`). Every response is checked against the schema and logged.

  The level is published with `LlmOs.Pressure.put_level/1`; at `critical`
  the router refuses new sessions.

  Each decision prints one line, for measurements:

      LLMOS pressure level=elevated transition=enter signal=kv_tokens value=3104 enter_at=3072 exit_at=1638 target=2457
      LLMOS pressure_response directive=3 result=applied reason=- turn=chatcmpl-... before=3310 after=2401 dropped=909 audit=12
  """
  use GenServer
  require Logger

  alias LlmOs.Pressure

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "What the Manager knows now (for tests and the status line)."
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    cfg = Keyword.get_lazy(opts, :config, &Pressure.config/0)
    engine = Keyword.get(opts, :engine, LlmOs.Engine)
    publish? = Keyword.get(opts, :publish, true)
    if publish?, do: Pressure.put_level("normal")

    {:ok,
     %{
       cfg: cfg,
       engine: engine,
       publish: publish?,
       level: "normal",
       seq: 0,
       last_directive_at: nil,
       last_heartbeat: nil,
       outstanding: %{},
       responses: [],
       invalid: 0
     }}
  end

  @impl true
  def handle_call(:status, _from, s) do
    {:reply,
     %{
       level: s.level,
       last_heartbeat: s.last_heartbeat,
       outstanding: Map.keys(s.outstanding),
       responses: Enum.reverse(s.responses),
       invalid: s.invalid,
       directives_sent: s.seq
     }, s}
  end

  @impl true
  def handle_info({:llmos_pressure, %{"kind" => kind} = msg}, s) do
    case Pressure.validate(msg) do
      :ok ->
        {:noreply, handle(kind, msg, s)}

      {:error, errs} ->
        Logger.warning("pressure: message off contract: #{Enum.join(errs, "; ")}")
        {:noreply, %{s | invalid: s.invalid + 1}}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  defp handle("heartbeat", msg, s) do
    hb = msg["heartbeat"]
    s = %{s | last_heartbeat: msg}
    capacity = hb["kv"]["capacity_tokens"]
    used = hb["kv"]["used_tokens"]

    values = %{
      "free_ram" => hb["free_ram_bytes"],
      "kv_tokens" => used,
      "co_runner" => length(hb["co_runners"] || [])
    }

    case Pressure.decide(s.level, values, Pressure.thresholds(s.cfg, capacity)) do
      {level, transition, reason} ->
        send_directive(s, level, transition, reason, capacity)

      :same ->
        maybe_hold(s, hb, capacity, values)
    end
  end

  defp handle("response", msg, s) do
    r = msg["response"]

    IO.puts(
      "LLMOS pressure_response directive=#{r["directive_seq"]} result=#{r["result"]} reason=#{r["reason"] || "-"} " <>
        "turn=#{get_in(r, ["turn", "id"]) || "-"} kind=#{get_in(r, ["turn", "kind"]) || "-"} " <>
        "before=#{r["kv_before_tokens"]} after=#{r["kv_after_tokens"]} dropped=#{r["tokens_dropped"] || 0} audit=#{r["audit_seq"] || "-"}"
    )

    %{
      s
      | outstanding: Map.delete(s.outstanding, r["directive_seq"]),
        responses: Enum.take([msg | s.responses], 64)
    }
  end

  defp handle(_other, _msg, s), do: s

  # Same level: renew the budget (`hold`) when the Engine does not run the
  # ceiling of this level (it restarted and lost it, or a directive was
  # lost), at most every hold_ms. A ceiling the Engine already runs needs
  # no renewal: it keeps compressing later chat turns by itself
  # (LlmOs.Pressure.Gate), so a long chat that stays over it costs no
  # directive per turn.
  defp maybe_hold(%{level: "normal"} = s, _hb, _capacity, _values), do: s

  defp maybe_hold(s, hb, capacity, values) do
    target = Pressure.target(s.level, capacity, s.cfg.targets)
    now = Pressure.uptime_ms()
    since = if s.last_directive_at, do: now - s.last_directive_at, else: s.cfg.hold_ms
    # An answer that never came (the Engine restarted) blocks no longer than 4 holds.
    waiting? = map_size(s.outstanding) > 0 and since < 4 * s.cfg.hold_ms
    running? = hb["policy"]["budget_tokens"] == target

    if not running? and not waiting? and since >= s.cfg.hold_ms do
      reason = hold_reason(s, values, capacity)
      send_directive(s, s.level, "hold", reason, capacity)
    else
      s
    end
  end

  defp hold_reason(s, values, capacity) do
    th = Pressure.thresholds(s.cfg, capacity)

    {signal, {enter, exit}} =
      Enum.find_value(["kv_tokens", "free_ram", "co_runner"], {"kv_tokens", {0, 0}}, fn sig ->
        case th[sig] do
          %{} = by when is_map_key(by, s.level) -> {sig, by[s.level]}
          _ -> nil
        end
      end)

    %{"signal" => signal, "value" => values[signal] || 0, "enter_at" => enter, "exit_at" => exit}
  end

  defp send_directive(s, level, transition, reason, capacity) do
    target = Pressure.target(level, capacity, s.cfg.targets)
    seq = s.seq + 1
    body = Pressure.directive_body(level, transition, reason, target)
    msg = Pressure.message("directive", seq, body)

    IO.puts(
      "LLMOS pressure level=#{level} transition=#{transition} signal=#{reason["signal"]} value=#{reason["value"]} " <>
        "enter_at=#{reason["enter_at"]} exit_at=#{reason["exit_at"]} target=#{target || "-"}"
    )

    if s.publish, do: Pressure.put_level(level)
    engine = s.engine
    if is_pid(engine) or Process.whereis(engine), do: send(engine, {:llmos_pressure, msg})

    %{
      s
      | level: level,
        seq: seq,
        last_directive_at: Pressure.uptime_ms(),
        outstanding: Map.put(s.outstanding, seq, msg)
    }
  end
end
