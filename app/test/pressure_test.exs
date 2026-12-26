defmodule LlmOs.PressureTest do
  # llmos-pressure v1 (docs/memory-pressure.ko.md): the Manager's decision,
  # the Engine's gate, the sliding window, and what the router does at
  # critical. Every message the code builds is checked against the schema.
  use ExUnit.Case, async: false
  import Plug.Test

  alias LlmOs.Pressure
  alias LlmOs.Pressure.{Gate, Manager, Window}

  doctest LlmOs.Pressure
  doctest LlmOs.Engine, only: [kv_bytes_per_token: 1]

  @th %{
    "kv_tokens" => %{"elevated" => {3072, 1638}, "critical" => {3686, 2867}},
    "free_ram" => %{"elevated" => {256, 384}, "critical" => {128, 192}}
  }

  defp valid!(msg) do
    assert Pressure.validate(msg) == :ok, inspect(msg, pretty: true)
    msg
  end

  # ------------------------------------------------------------ hysteresis

  describe "decide/3" do
    test "enters at the enter threshold and leaves only at the exit threshold" do
      assert {"elevated", "enter", r} = Pressure.decide("normal", %{"kv_tokens" => 3072}, @th)

      assert r == %{
               "signal" => "kv_tokens",
               "value" => 3072,
               "enter_at" => 3072,
               "exit_at" => 1638
             }

      # Between the thresholds: stays where it is, both ways.
      assert :same = Pressure.decide("normal", %{"kv_tokens" => 2500}, @th)
      assert :same = Pressure.decide("elevated", %{"kv_tokens" => 2500}, @th)
      assert {"normal", "exit", _} = Pressure.decide("elevated", %{"kv_tokens" => 1638}, @th)
    end

    test "free_ram: lower is worse" do
      assert {"critical", "enter", %{"signal" => "free_ram"}} =
               Pressure.decide("normal", %{"free_ram" => 100}, @th)

      assert :same = Pressure.decide("critical", %{"free_ram" => 150}, @th)
      assert {"elevated", "exit", _} = Pressure.decide("critical", %{"free_ram" => 200}, @th)
    end

    test "the worst signal wins; going down is one level at a time" do
      assert {"critical", "enter", %{"signal" => "free_ram"}} =
               Pressure.decide("normal", %{"kv_tokens" => 3100, "free_ram" => 100}, @th)

      assert {"elevated", "exit", _} =
               Pressure.decide("critical", %{"kv_tokens" => 0, "free_ram" => 10_000}, @th)

      assert {"normal", "exit", _} =
               Pressure.decide("elevated", %{"kv_tokens" => 0, "free_ram" => 10_000}, @th)
    end

    test "a signal that is not measured is not watched" do
      assert :same = Pressure.decide("normal", %{"free_ram" => nil}, @th)
      assert :same = Pressure.decide("elevated", %{}, @th)
    end

    test "no flapping: values moving inside the gap never change the level" do
      :rand.seed(:exsss, {ExUnit.configuration()[:seed], 7, 7})

      for start <- ["normal", "elevated"], _ <- 1..200 do
        v = 1639 + :rand.uniform(3071 - 1639 - 1)
        assert :same = Pressure.decide(start, %{"kv_tokens" => v}, Map.take(@th, ["kv_tokens"]))
      end
    end
  end

  test "config: defaults and command line lists" do
    cfg = Pressure.config(fn _ -> nil end)
    assert cfg.enabled
    assert cfg.kv_percent == %{"elevated" => {75, 40}, "critical" => {90, 70}}
    assert cfg.free_ram["elevated"] == {256 * 1_048_576, 384 * 1_048_576}
    assert cfg.co_runner == nil
    assert cfg.targets == %{"elevated" => 60, "critical" => 50}

    cfg =
      Pressure.config(fn
        "llmos.pressure" -> "off"
        "llmos.pressure.kv" -> "50,20,80,60"
        "llmos.pressure.free_ram" -> "off"
        "llmos.pressure.target" -> "30,20"
        _ -> nil
      end)

    refute cfg.enabled
    assert cfg.kv_percent["elevated"] == {50, 20}
    assert cfg.free_ram == nil

    assert Pressure.thresholds(cfg, 1000) == %{
             "kv_tokens" => %{"elevated" => {500, 200}, "critical" => {800, 600}}
           }
  end

  test "directives the Manager builds pass the schema" do
    r = %{"signal" => "kv_tokens", "value" => 3100, "enter_at" => 3072, "exit_at" => 1638}

    for {level, t, target} <- [
          {"elevated", "enter", 2457},
          {"critical", "hold", 2048},
          {"normal", "exit", nil}
        ] do
      valid!(Pressure.message("directive", 3, Pressure.directive_body(level, t, r, target)))
    end
  end

  # ------------------------------------------------------------------ gate

  defp directive(seq, level, target \\ 2000, policies \\ ["sliding_window"]) do
    r = %{"signal" => "kv_tokens", "value" => 3100, "enter_at" => 3072, "exit_at" => 1638}

    valid!(
      Pressure.message(
        "directive",
        seq,
        Pressure.directive_body(level, "enter", r, target, policies)
      )
    )
  end

  @chat %{"id" => "chatcmpl-1", "kind" => "chat"}
  @tool %{"id" => "t-1", "kind" => "tool"}
  @await %{"id" => "t-2", "kind" => "awaiting_approval"}

  defp drop_plan(before \\ 3000, after_ \\ 1900) do
    fn _target, _policies ->
      {:drop,
       %{
         policy: "sliding_window",
         before: before,
         after: after_,
         dropped: before - after_,
         prompt: "short",
         reason: nil
       }}
    end
  end

  defp audit_ok(log) do
    fn kv ->
      send(log, {:audit, kv})
      {:ok, 77}
    end
  end

  defp response(msgs) do
    [m] = msgs
    valid!(m)["response"]
  end

  describe "Gate" do
    test "a chat turn is compressed, audit entry first, and answered applied" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 3100)
      {_g, action, out} = Gate.safe_point(g, @chat, drop_plan(), audit_ok(self()), 3100)
      assert action == {:prompt, "short"}

      assert_received {:audit, kv}

      assert kv == %{
               "policy" => "sliding_window",
               "tokens_dropped" => 1100,
               "turn_id" => "chatcmpl-1",
               "tokens_before" => 3000,
               "tokens_after" => 1900,
               "directive_seq" => 5,
               "level" => "elevated"
             }

      assert %{
               "result" => "applied",
               "audit_seq" => 77,
               "directive_seq" => 5,
               "tokens_dropped" => 1100,
               "turn" => @chat,
               "policy" => "sliding_window"
             } = response(out)
    end

    test "tool and awaiting_approval turns are refused with tool_turn and nothing is dropped" do
      for turn <- [@tool, @await] do
        {g, []} = Gate.arrive(Gate.new(), directive(5, "critical"), true, 3100)
        never = fn _, _ -> flunk("planned a tool turn") end
        {_g, :as_is, out} = Gate.safe_point(g, turn, never, fn _ -> flunk("audited") end, 3100)
        assert %{"result" => "refused", "reason" => "tool_turn", "turn" => ^turn} = response(out)
      end
    end

    test "the turn is checked when applying, not when the directive arrived" do
      # Arrives during a chat turn, applied at the next turn: a tool turn.
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 3100)
      {_g, :as_is, out} = Gate.safe_point(g, @tool, drop_plan(), audit_ok(self()), 3100)
      assert %{"reason" => "tool_turn"} = response(out)
      refute_received {:audit, _}
    end

    test "no audit entry, no compression: audit_unavailable" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 3100)

      {_g, :as_is, out} =
        Gate.safe_point(g, @chat, drop_plan(), fn _ -> {:error, :persistence_degraded} end, 3100)

      assert %{"result" => "refused", "reason" => "audit_unavailable"} = response(out)
    end

    test "partial when only the protected prefix is left over the target" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "critical", 500), true, 3100)

      plan = fn _, _ ->
        {:drop,
         %{
           policy: "sliding_window",
           before: 3000,
           after: 900,
           dropped: 2100,
           prompt: "p",
           reason: "protected_prefix"
         }}
      end

      {_g, {:prompt, "p"}, out} = Gate.safe_point(g, @chat, plan, audit_ok(self()), 3100)

      assert %{"result" => "partial", "reason" => "protected_prefix", "audit_seq" => 77} =
               response(out)
    end

    test "nothing to drop, unknown policy, idle, stale, normal" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 100)

      {_, :as_is, out} =
        Gate.safe_point(g, @chat, fn _, _ -> {:nothing, 100} end, audit_ok(self()), 100)

      assert %{"reason" => "nothing_to_drop"} = response(out)

      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated", 10, ["kv_q8_0"]), true, 100)

      {_, :as_is, out} =
        Gate.safe_point(g, @chat, &Window.plan([], &1, &2, nil, nil), audit_ok(self()), 100)

      assert %{"reason" => "unsupported_policy"} = response(out)

      {g, out} = Gate.arrive(Gate.new(), directive(5, "elevated"), false, 100)
      assert %{"reason" => "no_turn"} = response(out)
      # The ceiling stays for the turns that come.
      assert Gate.policy(g) == %{"name" => "sliding_window", "budget_tokens" => 2000}

      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 100)
      {g, out} = Gate.arrive(g, directive(6, "critical"), true, 100)
      assert %{"directive_seq" => 5, "reason" => "stale_directive"} = response(out)

      {g, out} = Gate.arrive(g, directive(7, "normal", nil, []), true, 100)
      assert [stale, lift] = out
      assert valid!(stale)["response"]["directive_seq"] == 6

      assert %{"directive_seq" => 7, "result" => "refused", "reason" => "nothing_to_drop"} =
               valid!(lift)["response"]

      assert Gate.policy(g) == %{"name" => "none", "budget_tokens" => nil}
    end

    test "a turn that ends with nothing queued answers the waiting directive no_turn" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 100)
      assert {^g, []} = Gate.turn_end(g, true, 100)
      {_, out} = Gate.turn_end(g, false, 100)
      assert %{"reason" => "no_turn"} = response(out)
    end

    test "a standing ceiling compresses later chat turns with their own audit entry, and no second response" do
      {g, out} = Gate.arrive(Gate.new(), directive(5, "elevated"), false, 100)
      assert [_] = out
      {g, {:prompt, _}, []} = Gate.safe_point(g, @chat, drop_plan(), audit_ok(self()), 100)
      assert_received {:audit, %{"directive_seq" => 5}}
      {_g, :as_is, []} = Gate.safe_point(g, @tool, drop_plan(), audit_ok(self()), 100)
      refute_received {:audit, _}
    end
  end

  # -------------------------------------------------------------- window

  describe "Window (sliding_window)" do
    # One token per word, so the numbers are easy to follow.
    defp render(msgs), do: {:ok, Enum.map_join(msgs, " ", & &1["content"])}
    defp count(p), do: p |> String.split() |> length()

    defp msgs do
      [%{"role" => "system", "content" => "s s s"}] ++
        for(
          i <- 1..6,
          do: %{
            "role" => if(rem(i, 2) == 1, do: "user", else: "assistant"),
            "content" => String.duplicate("w#{i} ", 10)
          }
        ) ++
        [%{"role" => "user", "content" => "q q"}]
    end

    test "drops the oldest messages, never the system prompt or the question" do
      # 3 + 60 + 2 = 65 tokens; target 40 keeps the last 3 middle messages.
      assert {:drop, p} = Window.plan(msgs(), 40, ["sliding_window"], &render/1, &count/1)
      assert p.before == 65
      assert p.after == 35
      assert p.dropped == 30
      assert p.messages_dropped == 3
      assert p.reason == nil
      assert String.starts_with?(p.prompt, "s s s w4")
      assert String.ends_with?(p.prompt, "q q")
    end

    test "under the target: nothing; only the protected part over it: partial" do
      assert {:nothing, 65} = Window.plan(msgs(), 65, ["sliding_window"], &render/1, &count/1)

      assert {:drop, %{after: 5, reason: "protected_prefix"}} =
               Window.plan(msgs(), 3, ["sliding_window"], &render/1, &count/1)

      only = [hd(msgs()), List.last(msgs())]
      assert {:nothing, 5} = Window.plan(only, 3, ["sliding_window"], &render/1, &count/1)
    end
  end

  # ------------------------------------------------------------- manager

  test "reuse_gap: shifted turns in a row before a full evaluation" do
    assert LlmOs.Engine.reuse_gap(nil) == 4
    assert LlmOs.Engine.reuse_gap("0") == 0
    assert LlmOs.Engine.reuse_gap("8") == 8
    assert LlmOs.Engine.reuse_gap("-1") == 4
    assert LlmOs.Engine.reuse_gap("x") == 4
  end

  describe "Manager" do
    setup do
      cfg = %{Pressure.config(fn _ -> nil end) | free_ram: nil, hold_ms: 0}

      pid =
        start_supervised!(
          {Manager, name: :pressure_test_manager, config: cfg, engine: self(), publish: false}
        )

      %{m: pid}
    end

    defp hb(seq, used, extra \\ %{}) do
      body =
        Map.merge(
          %{
            "kv" => %{"used_tokens" => used, "capacity_tokens" => 4096, "bytes" => used * 12288},
            "free_ram_bytes" => 1_000_000_000,
            "tokens_per_s" => 0,
            "policy" => %{"name" => "none", "budget_tokens" => nil}
          },
          extra
        )

      valid!(Pressure.message("heartbeat", seq, body))
    end

    test "sends a directive when the level changes, holds while over the ceiling, and exits", %{
      m: m
    } do
      send(m, {:llmos_pressure, hb(1, 1000)})
      refute_receive {:llmos_pressure, _}, 50

      # 75% of 4096 = 3072: elevated, ceiling 60% = 2457.
      send(m, {:llmos_pressure, hb(2, 3100)})
      assert_receive {:llmos_pressure, %{"kind" => "directive", "seq" => 1} = d}
      valid!(d)

      assert %{"level" => "elevated", "transition" => "enter", "target_kv_tokens" => 2457} =
               d["directive"]

      # Answered, but the heartbeat says the Engine runs no ceiling (it
      # restarted): hold (hold_ms 0 here).
      resp =
        Pressure.message("response", 3, %{
          "directive_seq" => 1,
          "result" => "refused",
          "reason" => "no_turn",
          "kv_before_tokens" => 3100,
          "kv_after_tokens" => 3100
        })

      send(m, {:llmos_pressure, resp})
      send(m, {:llmos_pressure, hb(4, 3000)})

      assert_receive {:llmos_pressure,
                      %{
                        "kind" => "directive",
                        "seq" => 2,
                        "directive" => %{"transition" => "hold"}
                      }}

      # The Engine runs the ceiling now: no hold, even over it (it
      # compresses later chat turns by itself), and no exit above 40%.
      running = %{"policy" => %{"name" => "sliding_window", "budget_tokens" => 2457}}
      send(
        m,
        {:llmos_pressure,
         Map.put(resp, "response", Map.put(resp["response"], "directive_seq", 2))}
      )

      send(m, {:llmos_pressure, hb(5, 2600, running)})
      send(m, {:llmos_pressure, hb(6, 2000, running)})
      refute_receive {:llmos_pressure, _}, 50

      # 40% = 1638: exit to normal, every limit lifted.
      send(m, {:llmos_pressure, hb(7, 1500, running)})

      assert_receive {:llmos_pressure,
                      %{"directive" => %{"level" => "normal", "target_kv_tokens" => nil}}}

      assert %{level: "normal", invalid: 0} = Manager.status(m)
    end

    test "a message off the contract is counted and ignored", %{m: m} do
      send(
        m,
        {:llmos_pressure, %{"llmos_pressure" => 2, "kind" => "heartbeat", "seq" => 1, "at" => 0}}
      )

      assert %{invalid: 1, level: "normal"} = Manager.status(m)
    end
  end

  # ------------------------------------------------------- critical: router

  describe "critical" do
    setup do
      old = System.get_env("KERNEL_CMDLINE")
      System.put_env("KERNEL_CMDLINE", "console=ttyS0")

      on_exit(fn ->
        Pressure.put_level("normal")

        if old,
          do: System.put_env("KERNEL_CMDLINE", old),
          else: System.delete_env("KERNEL_CMDLINE")
      end)
    end

    defp chat(body) do
      conn(:post, "/v1/chat/completions", JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> LlmOs.Router.call(LlmOs.Router.init([]))
    end

    test "a new conversation is refused with 503 memory_pressure and Retry-After" do
      Pressure.put_level("critical")
      conn = chat(%{"messages" => [%{"role" => "user", "content" => "hi"}]})
      assert conn.status == 503
      assert Plug.Conn.get_resp_header(conn, "retry-after") == ["30"]
      assert Plug.Conn.get_resp_header(conn, "x-llmos-pressure") == ["critical"]

      assert %{"error" => %{"type" => "memory_pressure", "message" => _}} =
               JSON.decode!(conn.resp_body)
    end

    test "new_session?: a conversation already going on, or a task, is not new" do
      refute Pressure.new_session?(%{
               "messages" => [%{"role" => "user"}, %{"role" => "assistant"}, %{"role" => "user"}]
             })

      refute Pressure.new_session?(%{
               "messages" => [%{"role" => "user"}],
               "llmos" => %{"task_id" => "task_x"}
             })

      assert Pressure.new_session?(%{"messages" => [%{"role" => "system"}, %{"role" => "user"}]})
    end
  end

  test "kv_compressed audit entries go through Control and pass llmos-state" do
    LlmOs.Control.reset()

    kv = %{
      "policy" => "sliding_window",
      "tokens_dropped" => 10,
      "turn_id" => "chatcmpl-1",
      "tokens_before" => 30,
      "tokens_after" => 20,
      "directive_seq" => 1,
      "level" => "elevated"
    }

    assert {:ok, seq} = LlmOs.Control.note_kv_compressed(kv)
    entry = Enum.find(LlmOs.Control.audit().entries, &(&1["seq"] == seq))
    assert %{"change" => "kv_compressed", "kv" => ^kv} = entry
    refute LlmOs.Control.change_entry?(entry)

    state = LlmOs.Schema.load!(Path.expand("../priv/schemas/llmos-state.v1.schema.json", __DIR__))
    line = %{"llmos_state" => 1, "kind" => "audit", "prev" => String.duplicate("0", 64), "entry" => entry}
    assert LlmOs.Schema.validate(state, line) == :ok
  end

  describe "Control is not there when a chat turn is to be compressed" do
    # The call runs inside the Engine, so an exit would end the Engine and
    # with it the loaded model and every waiting request.
    @kv %{"policy" => "sliding_window", "tokens_dropped" => 10}

    setup do
      pid = Process.whereis(LlmOs.Control)
      Process.unregister(LlmOs.Control)

      on_exit(fn ->
        if Process.whereis(LlmOs.Control) == nil, do: Process.register(pid, LlmOs.Control)
      end)
    end

    test "between a crash and the restart: no entry, an error, no exit" do
      assert LlmOs.Control.note_kv_compressed(@kv) == {:error, :persistence_degraded}
    end

    test "it crashes during the call" do
      Process.register(spawn(fn -> receive(do: (_ -> exit(:shutdown))) end), LlmOs.Control)
      assert LlmOs.Control.note_kv_compressed(@kv) == {:error, :persistence_degraded}
    end

    test "the turn goes on uncompressed and the Manager is told audit_unavailable" do
      {g, []} = Gate.arrive(Gate.new(), directive(5, "elevated"), true, 3100)

      {_g, :as_is, out} =
        Gate.safe_point(g, @chat, drop_plan(), &LlmOs.Control.note_kv_compressed/1, 3100)

      assert %{"result" => "refused", "reason" => "audit_unavailable"} = response(out)
    end
  end
end
