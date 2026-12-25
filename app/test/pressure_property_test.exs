defmodule LlmOs.PressurePropertyTest do
  @moduledoc """
  specs/tla/Pressure.tla against the code (`LlmOs.Pressure.Gate`), on
  random action sequences.

  The model's actions, done on the real gate:

    * `Move`      the conversation moves on: chat -> {chat, tool},
                  tool -> {chat, await}, await -> {tool, chat}
    * `DiskFails` the audit log can no longer be written (persistence degraded)
    * `Arrive`    the Manager sends a directive (elevated or critical, or now
                  and then normal, which lifts the ceiling); the Engine is busy,
                  so it waits for the safe point. Sometimes it arrives idle
                  (answered no_turn), which the model leaves out
    * `Apply`     the safe point of the next turn: `Gate.safe_point/5` with
                  the turn as it is now, a plan that would drop tokens, and
                  an audit writer that fails when the disk did
    * `TurnEnd`   a turn ends with nothing queued (answered no_turn)

  After every step the model's three properties are checked on what the
  code did, and every message the gate produced must pass the schema:

    * `NoCompressOnToolTurn`     every compression happened on a chat turn
    * `EveryCompressionAudited`  audit entries written = compressions
    * `OneResponsePerDirective`  responses + waiting = directives sent

  The two naive designs of the model (OldCheckAtReceipt.cfg,
  OldSilentCompress.cfg) are written below as small gates of their own;
  the same checker must find a counterexample in each, so the check is not
  vacuous.

  No StreamData: `:rand` seeded from ExUnit's seed (`mix test --seed N`
  replays a failure, and its trace is printed).
  """
  use ExUnit.Case, async: true

  alias LlmOs.Pressure
  alias LlmOs.Pressure.Gate

  @runs 400
  @max_steps 30

  defp directive(seq, level) do
    r = %{"signal" => "free_ram", "value" => 100, "enter_at" => 128, "exit_at" => 192}

    body =
      case level do
        "normal" -> Pressure.directive_body("normal", "exit", r, nil)
        l -> Pressure.directive_body(l, "enter", r, 1000)
      end

    Pressure.message("directive", seq, body)
  end

  defp kind("await"), do: "awaiting_approval"
  defp kind(k), do: k

  defp init do
    %{
      impl: Gate,
      gate: Gate.new(),
      turn: "chat",
      disk_ok: Enum.random([true, false]),
      sent: 0,
      responses: 0,
      compressed: [],
      audit: 0,
      trace: []
    }
  end

  defp step(st, action) do
    st = %{st | trace: [action | st.trace]}

    case action do
      {:move, t} ->
        %{st | turn: t}

      :disk_fails ->
        %{st | disk_ok: false}

      {:arrive, level, busy?} ->
        seq = st.sent + 1
        {g, out} = st.impl.arrive(st.gate, directive(seq, level), busy?, 0)
        emit(%{st | gate: g, sent: seq}, out)

      :apply ->
        turn = %{"id" => "t-#{length(st.trace)}", "kind" => kind(st.turn)}

        plan = fn _target, _policies ->
          {:drop,
           %{
             policy: "sliding_window",
             before: 3000,
             after: 900,
             dropped: 2100,
             prompt: "p",
             reason: nil
           }}
        end

        me = self()

        audit = fn kv ->
          send(me, {:audit_attempt, kv})
          if st.disk_ok, do: {:ok, st.audit + 1}, else: {:error, :persistence_degraded}
        end

        {g, action, out} = st.impl.safe_point(st.gate, turn, plan, audit, 3000)

        audited =
          receive do
            {:audit_attempt, _} -> st.disk_ok
          after
            0 -> false
          end

        st = %{st | gate: g, audit: st.audit + if(audited, do: 1, else: 0)}

        st =
          if match?({:prompt, _}, action),
            do: %{st | compressed: st.compressed ++ [st.turn]},
            else: st

        emit(st, out)

      :turn_end ->
        {g, out} = st.impl.turn_end(st.gate, false, 0)
        emit(%{st | gate: g}, out)
    end
  end

  defp emit(st, out) do
    for m <- out do
      assert Pressure.validate(m) == :ok, "off contract: #{inspect(m)}\n#{trace(st)}"
      assert m["kind"] == "response"
    end

    %{st | responses: st.responses + length(out)}
  end

  defp actions(st) do
    moves =
      case st.turn do
        "chat" -> [{:move, "chat"}, {:move, "tool"}]
        "tool" -> [{:move, "chat"}, {:move, "await"}]
        "await" -> [{:move, "tool"}, {:move, "chat"}]
      end

    level = Enum.random(["elevated", "critical", "elevated", "critical", "normal"])

    moves ++
      [
        :disk_fails,
        {:arrive, level, true},
        {:arrive, level, Enum.random([true, false])},
        :apply,
        :apply,
        :turn_end
      ]
  end

  # The model's invariants, on what the code did. nil or the broken one.
  defp broken(st) do
    waiting = if st.gate.inbox, do: 1, else: 0

    cond do
      Enum.any?(st.compressed, &(&1 != "chat")) -> :no_compress_on_tool_turn
      st.audit != length(st.compressed) -> :every_compression_audited
      st.responses + waiting != st.sent -> :one_response_per_directive
      true -> nil
    end
  end

  defp trace(st), do: "trace: " <> inspect(Enum.reverse(st.trace))

  defp run(impl, runs) do
    Enum.reduce_while(1..runs, nil, fn _, _ ->
      st = %{init() | impl: impl}

      result =
        Enum.reduce_while(1..Enum.random(1..@max_steps), st, fn _, st ->
          st = step(st, Enum.random(actions(st)))

          case broken(st) do
            nil -> {:cont, st}
            why -> {:halt, {:broken, why, st}}
          end
        end)

      case result do
        {:broken, why, st} -> {:halt, {why, st}}
        _ -> {:cont, nil}
      end
    end)
  end

  setup do
    :rand.seed(:exsss, {ExUnit.configuration()[:seed], 11, 13})
    :ok
  end

  test "random action sequences: no compression on a tool turn, every compression audited, one response per directive" do
    case run(Gate, @runs) do
      nil -> :ok
      {why, st} -> flunk("#{why} broken\n#{trace(st)}")
    end
  end

  test "the checker finds the naive design that checks the turn on arrival (OldCheckAtReceipt)" do
    assert {:no_compress_on_tool_turn, _} = run(__MODULE__.CheckAtReceipt, @runs)
  end

  test "the checker finds the naive design that compresses before writing the audit entry (OldSilentCompress)" do
    assert {:every_compression_audited, _} = run(__MODULE__.SilentCompress, @runs)
  end

  defmodule CheckAtReceipt do
    @moduledoc false
    # Pressure.tla with CheckAtApply = FALSE: the turn is looked at when the
    # directive arrives; once accepted, it is applied whatever the turn is
    # by then.
    defdelegate arrive(g, msg, busy?, kv), to: Gate
    defdelegate turn_end(g, more?, kv), to: Gate

    def safe_point(%{inbox: nil} = g, turn, plan, audit, kv),
      do: Gate.safe_point(g, turn, plan, audit, kv)

    def safe_point(g, turn, plan, audit, kv) do
      # Pretend the turn was chat when it arrived: skip the check here.
      Gate.safe_point(g, %{turn | "kind" => "chat"}, plan, audit, kv)
    end
  end

  defmodule SilentCompress do
    @moduledoc false
    # Pressure.tla with AuditFirst = FALSE: drop first, write the entry
    # after; a failed write leaves the compression unrecorded.
    defdelegate arrive(g, msg, busy?, kv), to: Gate
    defdelegate turn_end(g, more?, kv), to: Gate

    def safe_point(g, turn, plan, audit, kv) do
      {g2, action, out} = Gate.safe_point(g, turn, plan, fn _ -> {:ok, 1} end, kv)

      case action do
        {:prompt, _} ->
          # The entry is written after the drop (and may fail).
          _ = audit.(%{"late" => true})
          {g2, action, out}

        _ ->
          {g2, action, out}
      end
    end
  end
end
