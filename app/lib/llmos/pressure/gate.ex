defmodule LlmOs.Pressure.Gate do
  @moduledoc """
  The Engine's side of `llmos-pressure` v1, as a pure state machine that
  `LlmOs.Engine` drives (and `test/pressure_property_test.exs` drives against
  `specs/tla/Pressure.tla`).

  A directive is a ceiling, not an order. When one arrives:

    * `normal` lifts the ceiling at once (answered `refused` /
      `nothing_to_drop`: nothing was dropped, and the schema allows no other
      answer without a turn and an audit entry)
    * otherwise the ceiling is kept (`ceiling`) and the directive waits in
      `inbox` for the next safe point, or is answered `refused` / `no_turn`
      at once when no turn runs or waits
    * a directive still waiting when a newer one arrives is answered
      `refused` / `stale_directive`

  The safe point is the start of a turn, before its prompt is evaluated: the
  one place where the Engine still holds the messages of the turn and the
  prompt is not yet in the KV cache. There the turn is looked at (**when
  applying, not when the directive arrived**: the turn that arrived as chat
  may have been followed by a tool turn):

    * `tool` or `awaiting_approval`: never compressed; a waiting directive is
      answered `refused` / `tool_turn`
    * `chat`: the ceiling is applied. The `kv_compressed` audit entry is
      written **first**; if it cannot be written nothing is dropped
      (`refused` / `audit_unavailable`)

  A ceiling stays after its directive was answered: later chat turns that
  are over it are compressed under the same rules (turn checked when
  applying, audit entry first), each with its own audit entry naming that
  directive. They get no second response (one per directive).

  A turn that ends while a directive waits and no other turn is queued
  answers it `refused` / `no_turn`.
  """

  alias LlmOs.Pressure

  defstruct seq: 0, inbox: nil, ceiling: nil

  @type t :: %__MODULE__{}

  def new, do: %__MODULE__{}

  @doc """
  A directive arrives. `busy?`: a turn runs or waits in the queue.
  `{gate, messages}`, messages to send to the Manager.
  """
  def arrive(%__MODULE__{} = g, %{"kind" => "directive"} = msg, busy?, kv_tokens) do
    {g, out} = drop_stale(g, kv_tokens)
    d = msg["directive"]

    case d["level"] do
      "normal" ->
        {g, r} =
          respond(%{g | ceiling: nil}, msg["seq"], "refused", kv_tokens,
            reason: "nothing_to_drop"
          )

        {g, out ++ [r]}

      level ->
        ceiling = %{
          level: level,
          target: d["target_kv_tokens"],
          policies: d["allowed_policies"],
          directive_seq: msg["seq"]
        }

        g = %{g | ceiling: ceiling}

        if busy? do
          {%{g | inbox: msg}, out}
        else
          {g, r} = respond(g, msg["seq"], "refused", kv_tokens, reason: "no_turn")
          {g, out ++ [r]}
        end
    end
  end

  defp drop_stale(%{inbox: nil} = g, _kv), do: {g, []}

  defp drop_stale(%{inbox: old} = g, kv) do
    {g, r} = respond(%{g | inbox: nil}, old["seq"], "refused", kv, reason: "stale_directive")
    {g, [r]}
  end

  @doc """
  The safe point at the start of a turn.

  `turn` is `%{"id", "kind"}`. `plan.(target, policies)` says what the
  ceiling would do to this turn's prompt and must not drop anything itself:
  `:unsupported` (no known policy), `{:nothing, tokens}` (already under, or
  only the protected prefix is left) or `{:drop, plan}` with `plan`
  `%{policy, before, after, dropped, prompt, reason}` (`reason` nil when the
  target is reached, `"protected_prefix"` when not). `audit.(kv)` writes the
  `kv_compressed` entry: `{:ok, seq}` or `{:error, reason}`.

  `{gate, action, messages}`: `action` is `:as_is` or `{:prompt, prompt}`
  (the compressed prompt to evaluate), `messages` go to the Manager.
  """
  def safe_point(%__MODULE__{ceiling: nil} = g, _turn, _plan, _audit, _kv), do: {g, :as_is, []}

  def safe_point(%__MODULE__{} = g, %{"kind" => kind} = turn, _plan, _audit, kv)
      when kind in ["tool", "awaiting_approval"] do
    answer(g, turn, kv, :as_is, "refused", reason: "tool_turn")
  end

  def safe_point(%__MODULE__{ceiling: c} = g, %{"kind" => "chat"} = turn, plan, audit, kv) do
    case plan.(c.target, c.policies) do
      :unsupported ->
        answer(g, turn, kv, :as_is, "refused", reason: "unsupported_policy")

      {:nothing, tokens} ->
        answer(g, turn, tokens, :as_is, "refused", reason: "nothing_to_drop")

      {:drop, p} ->
        entry = %{
          "policy" => p.policy,
          "tokens_dropped" => p.dropped,
          "turn_id" => turn["id"],
          "tokens_before" => p.before,
          "tokens_after" => p.after,
          "directive_seq" => c.directive_seq,
          "level" => c.level
        }

        case audit.(entry) do
          {:ok, seq} ->
            result = if p.reason, do: "partial", else: "applied"

            opts =
              [
                turn: turn,
                policy: p.policy,
                after: p.after,
                tokens_dropped: p.dropped,
                audit_seq: seq
              ] ++ if(p.reason, do: [reason: p.reason], else: [])

            answer(g, turn, p.before, {:prompt, p.prompt}, result, opts)

          {:error, _} ->
            answer(g, turn, p.before, :as_is, "refused", reason: "audit_unavailable")
        end
    end
  end

  # Answers the waiting directive if there is one; a standing ceiling alone
  # gets no response.
  defp answer(%{inbox: nil} = g, _turn, _kv, action, _result, _opts), do: {g, action, []}

  defp answer(%{inbox: d} = g, turn, kv, action, result, opts) do
    {g, r} = respond(%{g | inbox: nil}, d["seq"], result, kv, Keyword.put_new(opts, :turn, turn))
    {g, action, [r]}
  end

  @doc "A turn ended. `more?`: another turn is queued (it is the next safe point)."
  def turn_end(%__MODULE__{inbox: nil} = g, _more?, _kv), do: {g, []}
  def turn_end(%__MODULE__{} = g, true, _kv), do: {g, []}

  def turn_end(%__MODULE__{inbox: d} = g, false, kv) do
    {g, r} = respond(%{g | inbox: nil}, d["seq"], "refused", kv, reason: "no_turn")
    {g, [r]}
  end

  @doc "The Engine's policy now, for the heartbeat."
  def policy(%__MODULE__{ceiling: nil}), do: %{"name" => "none", "budget_tokens" => nil}

  def policy(%__MODULE__{ceiling: c}),
    do: %{"name" => "sliding_window", "budget_tokens" => c.target}

  @doc "Numbers the next message of the Engine (heartbeats and responses share one sequence)."
  def next_seq(%__MODULE__{seq: s} = g), do: {%{g | seq: s + 1}, s + 1}

  defp respond(g, directive_seq, result, kv_before, opts) do
    {g, seq} = next_seq(g)

    body =
      %{
        "directive_seq" => directive_seq,
        "result" => result,
        "kv_before_tokens" => kv_before,
        "kv_after_tokens" => Keyword.get(opts, :after, kv_before)
      }
      |> put("reason", opts[:reason])
      |> put("turn", opts[:turn] && Map.take(opts[:turn], ["id", "kind"]))
      |> put("policy", opts[:policy])
      |> put("tokens_dropped", opts[:tokens_dropped])
      |> put("audit_seq", opts[:audit_seq])

    {g, Pressure.message("response", seq, body)}
  end

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)
end
