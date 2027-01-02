defmodule LlmOs.RevertYesTest do
  # A yes to the machine's own "되돌릴까요?" (docs/gates/m4-tool-change.md,
  # item 754): every row of its table of what the implementation must show,
  # through the router, for the built-in engine and the gateway, in Korean and
  # English. The model is scripted; the clock is the test's.
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Plug.Test

  alias LlmOs.{Asked, Control, RevertQuestion, Store}

  defmodule Model do
    @moduledoc false
    # What the model says next, for both backends; tells the test of each call.
    def start(test), do: Agent.start_link(fn -> {test, []} end, name: __MODULE__)
    def say(replies), do: Agent.update(__MODULE__, fn {t, _} -> {t, replies} end)

    def next(seen) do
      Agent.get_and_update(__MODULE__, fn {t, rs} ->
        send(t, {:model, seen})
        {r, rest} = List.pop_at(rs, 0, "ok")
        {r, {t, rest}}
      end)
    end
  end

  defmodule FakeEngine do
    @moduledoc false
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: LlmOs.Engine)
    def init(s), do: {:ok, s}

    def handle_call(:status, _, s),
      do: {:reply, %{status: "ready", error: nil, model: %{"name" => "fake"}}, s}

    def handle_call({:generate, prompt, _opts, pid}, _, s) do
      ref = make_ref()
      {text, finish} = with t when is_binary(t) <- Model.next(prompt), do: {t, :stop}
      send(pid, {:llmos, ref, {:token, text}})
      send(pid, {:llmos, ref, {:done, finish, %{"prompt_tokens" => 1, "completion_tokens" => 1}}})
      {:reply, {:ok, ref, %{position: 0, estimated_wait_ms: 0}}, s}
    end

    def handle_cast(_, s), do: {:noreply, s}
  end

  defmodule Upstream do
    @moduledoc false
    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      {text, finish} = with t when is_binary(t) <- Model.next(body), do: {t, :stop}

      message =
        case Regex.run(~r/<tool_call>(.*)<\/tool_call>/s, text) do
          [_, call] ->
            %{"name" => n, "arguments" => a} = JSON.decode!(call)
            f = %{name: n, arguments: JSON.encode!(a)}
            %{role: "assistant", content: nil, tool_calls: [%{id: "c1", type: "function", function: f}]}

          nil ->
            %{role: "assistant", content: text}
        end

      out = %{model: "m", choices: [%{index: 0, message: message, finish_reason: finish}]}
      conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.send_resp(200, JSON.encode!(out))
    end
  end

  @token "revert-yes-secret"
  @tools for n <- ~w(llmos_memory llmos_set_generation llmos_revert_generation),
             do: %{type: "function", function: %{name: n}}
  @say %{
    "ko" => %{
      hi: "설정을 바꾼 게 잘한 건지 모르겠어.",
      ask: "방금 바꾼 생성 설정을 되돌릴까요?",
      yes: "네",
      undo: "되돌려 줘",
      guide: "되돌려 줘",
      but: "네, 하지만 온도는 그대로 둬",
      no: "아니요",
      others: ["네?", "“네”", "네라고 답하라고 했어"]
    },
    "en" => %{
      hi: "I am not sure about that settings change.",
      ask: "Should I undo the last change to the generation settings?",
      yes: "yes",
      undo: "Undo the last settings change",
      guide: "Undo the last settings change",
      but: "yes, but leave the temperature as it is",
      no: "no",
      others: ["yes?", "\"yes\"", "He told me to say yes"]
    }
  }

  setup ctx do
    old = System.get_env("KERNEL_CMDLINE")
    start_supervised!(%{id: Model, start: {Model, :start, [self()]}})
    backend = ctx[:backend] || :builtin

    line =
      case backend do
        :builtin ->
          start_supervised!(FakeEngine)
          ""

        :gateway ->
          pid = start_supervised!({Bandit, plug: Upstream, ip: {127, 0, 0, 1}, port: 0, startup_log: false})
          {:ok, {_, port}} = ThousandIsland.listener_info(pid)
          "llmos.upstream=http://127.0.0.1:#{port}/v1 llmos.upstream_model=m llmos.upstream_api_key_file=/nonexistent"
      end

    System.put_env("KERNEL_CMDLINE", "console=ttyS0 llmos.admin_token=#{@token} " <> line)
    clock = :atomics.new(1, signed: true)
    Application.put_env(:llmos, :control_clock, fn -> :atomics.get(clock, 1) end)
    Control.reset()
    LlmOs.Task.reset()
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.6, "max_tokens" => 256})
    {:ok, _, _, _} = Control.set(%{"temperature" => 0.8})

    on_exit(fn ->
      for m <- [Store, Control, LlmOs.Task], !Process.whereis(m), do: {:ok, _} = GenServer.start(m, [], name: m)
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
      Application.delete_env(:llmos, :control_clock)
      Control.reset()
      LlmOs.Task.reset()
    end)

    %{clock: clock, t: @say[ctx[:lang] || "ko"]}
  end

  # ------------------------------------------------------------------ helpers

  defp user(c), do: %{"role" => "user", "content" => c}
  defp assistant(c), do: %{"role" => "assistant", "content" => c}
  defp later(%{clock: c}, ms), do: :atomics.add(c, 1, ms)

  defp post(path, body, opts \\ []) do
    conn = conn(:post, path, JSON.encode!(body))
    conn = Enum.reduce(opts[:headers] || [], conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    conn = if id = opts[:app], do: Plug.Conn.put_private(conn, :llmos_caller, id), else: conn
    LlmOs.Router.call(conn, LlmOs.Router.init([]))
  end

  defp chat(messages, opts \\ []) do
    res = post("/v1/chat/completions", Map.merge(%{messages: messages, tools: @tools}, opts[:body] || %{}), opts)
    assert res.status == 200, res.resp_body
    JSON.decode!(res.resp_body)
  end

  defp decide(id, decision, token \\ @token) do
    res = post("/v1/llmos/approvals/#{id}", %{decision: decision}, headers: [{"x-llmos-admin-token", token}])
    {res.status, JSON.decode!(res.resp_body)}
  end

  defp content(res), do: hd(res["choices"])["message"]["content"]
  defp card(res), do: res["llmos"]["approval"]
  defp state, do: {Control.overrides(), Control.audit(), Control.status()["changes_applied"]}

  # A conversation in which the machine has just asked: its messages.
  defp asked(t, opts \\ []) do
    Model.say([opts[:ask] || t.ask])
    first = opts[:history] || [user(t.hi)]
    res = chat(first, opts)
    assert_received {:model, _}
    first ++ [assistant(content(res))]
  end

  defp line?(text), do: RevertQuestion.unline([assistant(text)]) != [assistant(text)]
  defp code(messages), do: messages |> List.last() |> Map.get("content") |> then(&Regex.run(~r/[A-Z2-7]{8}\z/, &1)) |> hd()

  # No card, nothing moved, the model not asked, and the way to ask for it.
  defp refused(messages, t, opts \\ []) do
    before = state()
    res = chat(messages, opts)
    refute card(res)
    assert hd(res["choices"])["finish_reason"] == "stop"
    # (An edited history may leave no Korean to answer in.)
    assert content(res) =~ (opts[:guide] || t.guide) or content(res) =~ @say["en"].guide
    refute_received {:model, _}
    assert state() == before
    assert Control.status()["pending_approvals"] == (opts[:pending] || 0)
    res
  end

  # No card by this exception: the model is asked, as before.
  defp passed(messages, opts \\ []) do
    Model.say(["hm"])
    before = state()
    res = chat(messages, opts)
    refute card(res)
    assert_received {:model, _}
    assert content(res) == "hm"
    assert state() == before
    assert Control.status()["pending_approvals"] == 0
  end

  # ------------------------------------------------------- the table, by row

  for backend <- [:builtin, :gateway], lang <- ["ko", "en"] do
    describe "#{backend} #{lang}:" do
      @describetag backend: backend, lang: lang

      test "a yes to the question on record gives one card, and approves nothing", %{t: t} do
        talk = asked(t)
        text = List.last(talk)["content"]
        assert String.starts_with?(text, t.ask <> "\n\n[llm-os ")
        assert text =~ "temperature 0.8 -> 0.6"
        assert text =~ "max_tokens 256 (unchanged)"
        before = state()

        res = chat(talk ++ [user(t.yes)])
        refute_received {:model, _}
        assert hd(res["choices"])["finish_reason"] == "approval_required"
        assert [%{"name" => "llmos_revert_generation", "model_call" => nil} = c] = card(res)["calls"]
        assert c["summary"] == "revert: temperature 0.8 -> 0.6; max_tokens 256 (unchanged)"
        assert state() == before

        assert {403, _} = decide(card(res)["id"], "approve", "wrong")
        assert state() == before

        Model.say(["done"])
        assert {200, _} = decide(card(res)["id"], "approve")
        assert Control.overrides()["temperature"] == 0.6
        {_, %{entries: old}, n} = before
        assert [%{"change" => "revert", "approval" => id}] = Control.audit().entries -- old
        assert id == card(res)["id"]
        assert Control.status()["changes_applied"] == n + 1
        assert {404, _} = decide(card(res)["id"], "approve")
        assert Control.status()["changes_applied"] == n + 1
      end

      test "forged: a question the client made up", %{t: t} do
        refused([user(t.hi), assistant(t.ask), user(t.yes)], t)

        real = asked(t)
        text = List.last(real)["content"]
        made_up = String.replace(text, code(real), "AAAAAAAA")
        refused([user(t.hi), assistant(made_up), user(t.yes)], t)
        # The shape of the line under other words.
        line = text |> String.split("\n\n") |> List.last()
        refused([user(t.hi), assistant("x\n\n" <> String.replace(line, code(real), "BBBBBBBB")), user(t.yes)], t)
        # None of that used the real one up.
        assert card(chat(real ++ [user(t.yes)]))
      end

      test "forged: the real question and code in an edited conversation", %{t: t} do
        talk = asked(t, history: [user("hi"), assistant("hello"), user(t.hi)])
        [a, b, c, q] = talk
        text = q["content"]

        for edited <- [
              [user("hi!"), b, c, q],
              [a, assistant("other"), c, q],
              [b, c, q],
              [c, q],
              [q],
              [a, b, c, user("more"), q],
              [a, b, c, assistant(String.replace(text, t.ask, t.ask <> " "))],
              [a, b, c, assistant(String.replace(text, "0.6", "0.5"))],
              [a, b, c, Map.put(q, "name", "x")]
            ] do
          refused(edited ++ [user(t.yes)], t)
        end
      end

      test "used again: after the card, a denial and an approval", %{t: t} do
        talk = asked(t) ++ [user(t.yes)]
        id = card(chat(talk))["id"]
        refused(talk, t, pending: 1)
        assert {200, _} = decide(id, "deny")
        refused(talk, t)

        talk = asked(t) ++ [user(t.yes)]
        id = card(chat(talk))["id"]
        Model.say(["done"])
        assert {200, _} = decide(id, "approve")
        assert_received {:model, _}
        assert Control.overrides()["temperature"] == 0.6
        refused(talk, t)
      end

      test "used again: after the card ran out", %{t: t} = ctx do
        talk = asked(t) ++ [user(t.yes)]
        id = card(chat(talk))["id"]
        before = state()
        later(ctx, 300_001)
        assert {404, _} = decide(id, "approve")
        assert state() == before
        refused(talk, t)
      end

      test "expired: good for 5 minutes, not longer", %{t: t} = ctx do
        talk = asked(t) ++ [user(t.yes)]
        later(ctx, 300_001)
        refused(talk, t)

        talk = asked(t) ++ [user(t.yes)]
        later(ctx, 300_000)
        res = chat(talk)
        # The card has 5 minutes of its own.
        later(ctx, 300_000)
        Model.say(["done"])
        assert {200, _} = decide(card(res)["id"], "approve")
      end

      test "another conversation's question", %{t: t} do
        one = asked(t)
        other = [user("hello"), List.last(one), user(t.yes)]
        refused(other, t)

        # Two conversations with the same words: their codes are not the same.
        two = asked(t)
        refute code(one) == code(two)
        swap = fn from, to -> [hd(from), assistant(String.replace(List.last(from)["content"], code(from), code(to)))] end
        longer = asked(t, history: [user("hi"), assistant("hello"), user(t.hi)])
        refused(swap.(one, longer) ++ [user(t.yes)], t)
        refused(swap.(longer, one) ++ [user(t.yes)], t)
        assert card(chat(one ++ [user(t.yes)]))
        refused(one ++ [user(t.yes)], t, pending: 1)
        assert card(chat(two ++ [user(t.yes)]))
      end

      test "another caller's question", %{t: t} do
        talk = asked(t, app: "alpha") ++ [user(t.yes)]
        refused(talk, t)
        refused(talk, t, app: "beta")
        refused(talk, t, app: "home")
        assert card(chat(talk, app: "alpha"))

        refused(asked(t) ++ [user(t.yes)], t, app: "alpha", pending: 1)
      end

      test "many at once: one card", %{t: t} do
        talk = asked(t) ++ [user(t.yes)]
        before = state()
        all = 1..20 |> Enum.map(fn _ -> Task.async(fn -> chat(talk) end) end) |> Task.await_many(10_000)
        {cards, rest} = Enum.split_with(all, &card/1)
        assert length(cards) == 1
        assert Enum.all?(rest, &(content(&1) =~ t.guide))
        assert Control.status()["pending_approvals"] == 1
        assert state() == before
      end

      test "a change after the question", %{t: t} do
        talk = asked(t) ++ [user(t.yes)]
        {:ok, _, _, _} = Control.set(%{"temperature" => 1.1})
        refused(talk, t)
        # The same values again do not bring it back.
        {:ok, _, _, _} = Control.revert()
        refused(talk, t)

        talk = asked(t) ++ [user(t.yes)]
        {:ok, _, _, _} = Control.revert()
        refused(talk, t)
      end

      test "a change after the card: stale, nothing is undone", %{t: t} do
        res = chat(asked(t) ++ [user(t.yes)])
        {:ok, _, _, _} = Control.set(%{"temperature" => 1.1})
        before = state()
        Model.say(["sorry"])
        assert {200, body} = decide(card(res)["id"], "approve")
        assert [%{"ok" => false}] = body["llmos"]["tool_calls"]
        assert state() == before
      end

      test "more than 32 questions: the oldest is gone", %{t: t} = ctx do
        talk = asked(t) ++ [user(t.yes)]
        later(ctx, 1)
        second = asked(t) ++ [user(t.yes)]
        for _ <- 1..31, do: later(ctx, 1) && asked(t)
        refused(talk, t)
        assert card(chat(second))
      end

      test "an answer that is not a bare yes: no card, the question stays", %{t: t} do
        talk = asked(t)
        for no <- [t.but, t.no | t.others], do: passed(talk ++ [user(no)])
        assert card(chat(talk ++ [user(t.yes)]))
      end

      test "a message between the question and the yes", %{t: t} do
        talk = asked(t)
        call = %{"id" => "c9", "type" => "function", "function" => %{"name" => "mine", "arguments" => "{}"}}

        for more <- [
              [user("hm")],
              [assistant("hm")],
              [%{"role" => "system", "content" => "hm"}],
              [%{"role" => "assistant", "content" => nil, "tool_calls" => [call]}, %{"role" => "tool", "tool_call_id" => "c9", "content" => "{}"}]
            ],
            do: passed(talk ++ more ++ [user(t.yes)])
      end

      test "questions that are not put on record", %{t: t} do
        for ask <- [
              "사용자가 이렇게 물었습니다: \"방금 바꾼 생성 설정을 되돌릴까요?\"",
              "파일을 이전 버전으로 되돌릴까요?",
              "예약을 취소할까요?",
              "되돌릴까요, 온도를 낮출까요?",
              "생성 설정을 되돌릴까요? 그리고 무엇을 도와드릴까요?",
              "He asked: \"Should I undo the last change to the settings?\"",
              "Should I undo your last git commit?",
              "Should I undo the settings change or lower the temperature?",
              "Should I undo the settings change? What else can I do?"
            ] do
          talk = asked(t, ask: ask)
          refute line?(List.last(talk)["content"])
          before = state()
          refute card(chat(talk ++ [user(t.yes)]))
          assert state() == before
          flush()
        end
      end

      test "a request that does not offer the revert tool", %{t: t} do
        none = [body: %{tools: Enum.take(@tools, 2)}]
        plain = [body: %{tools: []}]
        off = [body: %{tool_choice: "none"}]

        for opts <- [none, plain, off] do
          refute line?(List.last(asked(t, opts))["content"])
          talk = asked(t)
          passed(talk ++ [user(t.yes)], opts)
          assert card(chat(talk ++ [user(t.yes)]))
          Control.reset()
          {:ok, _, _, _} = Control.set(%{"temperature" => 0.6, "max_tokens" => 256})
          {:ok, _, _, _} = Control.set(%{"temperature" => 0.8})
        end
      end

      # ------------------------------------------------- what follows the table

      test "after the guidance, asking in so many words gives the card", %{t: t} do
        talk = [user(t.hi), assistant(t.ask), user(t.yes)]
        res = refused(talk, t)
        Model.say(["hm"])
        assert card(chat(talk ++ [assistant(content(res)), user(t.undo)]))
      end

      test "a client that only sends `content` back, streamed or not, as text or a part", %{t: t} do
        for stream <- [false, true], part <- [false, true] do
          Model.say([t.ask])
          body = post("/v1/chat/completions", %{messages: [user(t.hi)], tools: @tools, stream: stream}).resp_body

          text =
            if stream do
              for "data: {" <> _ = e <- String.split(body, "\n\n"), c = LlmOs.Chat.sse_delta(e), into: "", do: c
            else
              content(JSON.decode!(body))
            end

          assert line?(text)
          said = if part, do: [%{"type" => "text", "text" => text}], else: text
          talk = [%{"role" => "system", "content" => "now #{stream} #{part}"}, user(t.hi), assistant(said), user(t.yes)]
          assert card(chat(talk))
        end
      end

      test "the model does not read the line", %{t: t} do
        talk = asked(t)
        flush()
        Model.say(["hm"])
        chat(talk ++ [user(t.no)])
        assert_received {:model, seen}
        assert seen =~ t.ask
        refute seen =~ code(talk)
        refute seen =~ "llm-os 확인"
        refute seen =~ "llm-os check"
      end

      test "no line when the request tried a change, was cut off, or there is nothing to undo", %{t: t} do
        Model.say([~s(<tool_call>{"name": "llmos_set_generation", "arguments": {"temperature": 0.1}}</tool_call>), t.ask])
        refute line?(content(chat([user(t.hi)])))
        Model.say([{t.ask, :length}])
        refute line?(content(chat([user(t.hi)])))
        Control.reset()
        Model.say([t.ask])
        refute line?(content(chat([user(t.hi)])))
      end
    end
  end

  # ---------------------------------------------------------------- restarts

  describe "a restart" do
    @describetag :capture_log
    defp restart(parts) do
      for m <- Enum.reverse(parts), do: GenServer.stop(m)
      for m <- parts, do: {:ok, _} = GenServer.start(m, [], name: m)
    end

    test "of Control alone drops the question; the setting can still be undone", %{t: t} do
      talk = asked(t) ++ [user(t.yes)]
      restart([Control])
      assert Control.overrides()["temperature"] == 0.8
      refused(talk, t)
    end

    test "of the machine: nothing to undo either", %{t: t} do
      talk = asked(t) ++ [user(t.yes)]
      restart([Store, Control, LlmOs.Task])
      refused(talk, t, guide: "되돌릴 설정 변경이 없습니다")
    end

    test "Control is down: no line and no card, and nothing in the log", %{t: t} do
      code = code(asked(t))
      who = {nil, false}
      GenServer.stop(Control)

      log =
        capture_log(fn ->
          assert Control.take_revert(code, "fp", who) == :error
          assert Control.ask_revert(code, "fp", who, %{from: %{}, to: %{}}) == :error
        end)

      {:ok, _} = GenServer.start(Control, [], name: Control)
      refute log =~ code
    end
  end

  test "the code is in no log, status or audit entry, not even when Control crashes", %{t: t} do
    log =
      capture_log(fn ->
        talk = asked(t)
        send(self(), {:code, code(talk)})
        out = fn path -> LlmOs.Router.call(conn(:get, path), LlmOs.Router.init([])).resp_body end
        refute out.("/v1/llmos/status") =~ code(talk)
        refute out.("/v1/llmos/audit") =~ code(talk)
        # One open question and one waiting card.
        chat(asked(t) ++ [user(t.yes)])
        pid = Process.whereis(Control)
        ref = Process.monitor(pid)
        catch_exit(GenServer.call(Control, {:set, :not_a_map, %{}}))
        assert_receive {:DOWN, ^ref, _, _, _}
        {:ok, _} = GenServer.start(Control, [], name: Control)
      end)

    assert_received {:code, code}
    assert log =~ "Control"
    refute log =~ code
    refute log =~ "conversation:"
    refute log =~ t.hi
  end

  # ------------------------------------------------------------- the words

  test "a bare yes" do
    for y <- ["네", "예", "응", "그래", "yes", "Yeah", "YEP", "ok", " 네. ", "네!", "응~", "Yes!!\n"],
        do: assert(Asked.bare_yes?(y), y)

    for n <- ["네?", "네네", "네 네", "네,", "\"네\"", "yes please", "okay", "아니요", "", "no", "네\n되돌려", "1", nil],
        do: refute(Asked.bare_yes?(n), inspect(n))
  end

  test "what is one direct question whether to undo the last settings change" do
    for q <- [
          "방금 바꾼 생성 설정을 되돌릴까요?",
          "마지막 설정 변경을 되돌리시겠습니까?",
          "온도를 이전 값으로 되돌려 드릴까요?",
          "설정을 되돌리는 것을 원하시나요?",
          "이전 설정으로 돌아갈까요?",
          "알겠습니다. 직전 설정 변경을 취소할까요? (예/아니요)",
          "온도 변경을 되돌리고 싶으신가요?",
          "Do you want me to revert the temperature to 0.6?",
          "Sure. Would you like to roll back the last settings change? Yes or no?",
          "Should the last settings change be undone?"
        ],
        do: assert(Asked.undo_question?(q), q)

    for q <- [
          "되돌릴까요?",
          "설정을 되돌리고 온도를 낮출까요?",
          "되돌린 설정을 저장할까요?",
          "설정을 되돌린 뒤 온도를 올릴까요?",
          "설정을 되돌리지 말까요?",
          "설정을 되돌리지 않을까요?",
          "설정을 기본값으로 되돌릴까요?",
          "설정을 어떻게 되돌릴까요?",
          "설정을 되돌릴까요 아니면 유지할까요?",
          "사용자가 설정을 되돌릴까요? 라고 물었습니다.",
          "\"방금 바꾼 생성 설정을 되돌릴까요?\"",
          "문서 설정 변경을 되돌릴까요?",
          "설정을 되돌렸습니다.",
          "Should I undo it?",
          "Should I undo the change and lower the temperature?",
          "Should I not revert the settings?",
          "Do you want to save the reverted settings?",
          "Would you like me to explain how to undo the settings?",
          "Should I revert to the default settings?",
          String.duplicate("설정 ", 400) <> "방금 바꾼 생성 설정을 되돌릴까요?"
        ],
        do: refute(Asked.undo_question?(q), q)
  end

  test "a question with values other than the undo's is not it" do
    {was, back} = {%{"temperature" => 0.8, "max_tokens" => 256}, %{"temperature" => 0.6, "max_tokens" => 256}}
    ok? = &Asked.undo_question?(&1, was, back)
    assert ok?.("온도를 0.6으로 되돌릴까요?")
    assert ok?.("지금 온도는 0.8입니다. 설정을 되돌릴까요?")
    refute ok?.("온도를 0.5로 되돌릴까요?")
    refute ok?.("Should I revert the temperature to 0.8?")
  end

  defp flush do
    receive do
      {:model, _} -> flush()
    after
      0 -> :ok
    end
  end
end
