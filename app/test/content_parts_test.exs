defmodule LlmOs.ContentPartsTest do
  # What the built-in engine does with images, audio, files and unknown
  # content parts (specs/openapi/llmos.v1.yaml, POST /v1/chat/completions).
  # The router, the language hints, the chat template and the tool loop are
  # real; the engine is a stand-in that shows the prompt it was given.
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Plug.Test

  alias LlmOs.{Pressure, Task}

  defmodule FakeEngine do
    @moduledoc false
    use GenServer

    def start_link({test, status}),
      do: GenServer.start_link(__MODULE__, {test, status}, name: LlmOs.Engine)

    @doc "What the next generations give, one each: `{tokens, finish | {:error, message}}`."
    def say(replies), do: GenServer.call(LlmOs.Engine, {:say, replies})

    def init(state), do: {:ok, state}

    def handle_call({:say, replies}, _from, state) do
      Process.put(:replies, replies)
      {:reply, :ok, state}
    end

    def handle_call(:status, _from, {_, status} = state),
      do: {:reply, %{status: status, error: nil, model: %{"name" => "fake"}}, state}

    def handle_call({:generate, prompt, _opts, pid}, _from, {test, _} = state) do
      send(test, {:prompt, prompt})
      ref = make_ref()
      {{tokens, finish}, rest} = List.pop_at(Process.get(:replies, []), 0, {["answer"], :stop})
      Process.put(:replies, rest)
      for t <- tokens, do: send(pid, {:llmos, ref, {:token, t}})
      stats = %{"prompt_tokens" => 1, "completion_tokens" => 1}

      case finish do
        {:error, _} = e -> send(pid, {:llmos, ref, e})
        reason -> send(pid, {:llmos, ref, {:done, reason, stats}})
      end

      {:reply, {:ok, ref, %{position: 0, estimated_wait_ms: 0}}, state}
    end

    def handle_cast(_, state), do: {:noreply, state}
  end

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, {test, status}) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:upstream, JSON.decode!(body)})

      out =
        if status == 200 do
          message = %{role: "assistant", content: "ok"}
          %{model: "m", choices: [%{index: 0, message: message, finish_reason: "stop"}]}
        else
          %{error: %{message: "no images here", type: "invalid_request_error"}}
        end

      conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(out))
    end
  end

  # Everything a client could not want to see repeated.
  @url "https://secret-host.example/SECRETPATH.png?sig=SECRETSIG"
  @data "data:image/png;base64,U0VDUkVUREFUQQ=="
  @secrets ~w(secret-host SECRETPATH SECRETSIG U0VDUkVU SECRETNAME SECRETTYPE SECRETID)

  @image %{type: "image_url", image_url: %{url: @url}}
  @inline %{type: "image_url", image_url: %{url: @data}}
  @audio %{type: "input_audio", input_audio: %{data: "U0VDUkVUREFUQQ==", format: "wav"}}
  @file_part %{type: "file", file: %{filename: "SECRETNAME.pdf", file_id: "SECRETID"}}
  @refusal %{type: "refusal", refusal: "SECRETNAME"}
  @unknown %{type: "SECRETTYPE", data: "SECRETNAME"}
  @kinds [
    {@image, "image", "image_url"},
    {@inline, "image", "image_url"},
    {@audio, "audio", "input_audio"},
    {@file_part, "file", "file"},
    {@refusal, "content", "content"},
    {@unknown, "content", "content"}
  ]

  @image_note "[An image was here. This model could not read it.]"
  @memory [%{type: "function", function: %{name: "llmos_memory"}}]

  setup do
    old = System.get_env("KERNEL_CMDLINE")
    System.put_env("KERNEL_CMDLINE", "console=ttyS0")
    LlmOs.Control.reset()

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
      Pressure.put_level("normal")
      LlmOs.Control.reset()
      Task.reset()
    end)
  end

  defp engine(status \\ "ready"), do: start_supervised!({FakeEngine, {self(), status}})

  defp text(t), do: %{type: "text", text: t}
  defp user(c), do: %{role: "user", content: c}
  defp assistant(c), do: %{role: "assistant", content: c}

  defp chat(messages, more \\ %{}) do
    conn(:post, "/v1/chat/completions", JSON.encode!(Map.put(more, :messages, messages)))
    |> LlmOs.Router.call(LlmOs.Router.init([]))
  end

  defp header(conn, name), do: conn |> Plug.Conn.get_resp_header(name) |> List.first()
  defp error(conn), do: JSON.decode!(conn.resp_body)["error"]

  defp assert_refused(conn, param) do
    assert conn.status == 400
    assert header(conn, "content-type") =~ "application/json"

    assert %{"type" => "invalid_request_error", "code" => "unsupported_content_part"} =
             e = error(conn)

    assert e["param"] == param
    refute_received {:prompt, _}
    e
  end

  defp prompt(conn) do
    assert conn.status == 200, conn.resp_body
    assert_received {:prompt, p}
    p
  end

  defp clean(text), do: for(s <- @secrets, do: refute(text =~ s, "#{s} in: #{text}"))

  describe "the current turn" do
    test "text and a part of any other type: 400 unsupported_content_part" do
      engine()

      for {part, _, name} <- @kinds do
        e = chat([user([text("what is this?"), part])]) |> assert_refused("messages.[0].content.[1].type")
        assert e["message"] =~ name
        assert e["message"] =~ "messages.[0].content.[1]"
      end
    end

    test "a part alone is refused the same way" do
      engine()
      chat([user([@image])]) |> assert_refused("messages.[0].content.[0].type")
    end

    test "param is the first such part of the turn, counted in the client's messages" do
      engine()

      # Korean and tools: the machine puts a system message in front.
      [user([@image]), assistant("음"), user([text("이거 왜 이래?"), text("응?"), @audio, @image])]
      |> chat(%{tools: @memory})
      |> assert_refused("messages.[2].content.[2].type")
    end

    test "streaming and tools: the same JSON, no event stream" do
      engine()

      for more <- [%{stream: true}, %{tools: @memory}, %{stream: true, tools: @memory}] do
        chat([user([text("what is this?"), @image])], more)
        |> assert_refused("messages.[0].content.[1].type")
      end
    end

    test "goes on after the last user message: a tool result with an image" do
      engine()
      call = %{id: "c1", type: "function", function: %{name: "look", arguments: "{}"}}

      [
        user("look"),
        %{role: "assistant", content: nil, tool_calls: [call]},
        %{role: "tool", tool_call_id: "c1", content: [text("done"), @image]}
      ]
      |> chat()
      |> assert_refused("messages.[2].content.[1].type")
    end

    test "is the whole request when there is no user message" do
      engine()

      [%{role: "system", content: [text("s"), @image]}, assistant("a")]
      |> chat()
      |> assert_refused("messages.[0].content.[1].type")
    end

    test "comes before 503: no model, loading, memory low" do
      ask = [user([text("what is this?"), @image])]

      for status <- ["loading", "error"] do
        pid = engine(status)
        assert chat([user("hi")]).status == 503
        chat(ask) |> assert_refused("messages.[0].content.[1].type")
        stop_supervised!(FakeEngine)
        refute Process.alive?(pid)
      end

      Pressure.put_level("critical")
      assert chat([user("hi")]).status == 503
      chat(ask) |> assert_refused("messages.[0].content.[1].type")
    end

    test "starts no round of the task it names, and comes before its 404" do
      engine()

      task =
        Path.expand("../../specs/task/examples/a-lower-temperature.llmos-task.json", __DIR__)
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("id", "t.image")

      {:ok, _} = Task.submit(task)
      before = Task.view_of("t.image")

      for id <- ["t.image", "nope"] do
        chat([user([text("what is this?"), @image])], %{llmos: %{task_id: id}})
        |> assert_refused("messages.[0].content.[1].type")
      end

      assert Task.view_of("t.image") == before
    end

    test "an API key is asked for first" do
      engine()
      System.put_env("KERNEL_CMDLINE", "console=ttyS0 llmos.api_key=k")
      assert chat([user([text("what is this?"), @image])]).status == 401
    end
  end

  describe "an earlier message" do
    test "the model reads a note in the part's place, one for each" do
      engine()

      p =
        chat([
          user([text("before"), @image, text("between"), @inline, text("after")]),
          assistant("I see."),
          user("and now?")
        ])
        |> prompt()

      assert p =~
               "<|im_start|>user\nbefore\n#{@image_note}\nbetween\n#{@image_note}\nafter<|im_end|>\n"

      assert p =~ "<|im_start|>user\nand now?<|im_end|>\n"
    end

    test "a message of such parts only becomes its notes" do
      engine()
      p = chat([user([@image, @image]), user("hi")]) |> prompt()
      assert p =~ "<|im_start|>user\n#{@image_note}\n#{@image_note}<|im_end|>\n"
    end

    test "the note names the kind and nothing the client sent" do
      engine()

      for {part, kind, _} <- @kinds do
        p = chat([user([text("look"), part]), assistant("ok"), user("hi")]) |> prompt()
        [_, note] = Regex.run(~r/user\nlook\n(\[.*\])<\|im_end\|>/, p)
        assert String.downcase(note) =~ kind
        assert note =~ "could not read it"
        clean(p)
      end
    end

    test "in every role" do
      engine()
      call = %{id: "c1", type: "function", function: %{name: "look", arguments: "{}"}}

      p =
        chat([
          %{role: "system", content: [text("sys"), @image]},
          user("look"),
          %{role: "assistant", content: [text("calling"), @image], tool_calls: [call]},
          %{role: "tool", tool_call_id: "c1", content: [@image]},
          assistant([text("done"), @refusal]),
          user("hi")
        ])
        |> prompt()

      assert p =~ "system\nsys\n#{@image_note}<|im_end|>"
      assert p =~ "assistant\ncalling\n#{@image_note}\n<tool_call>"
      assert p =~ "<tool_response>\n#{@image_note}\n</tool_response>"
      assert p =~ "assistant\ndone\n[Content was here."
    end

    test "streaming and tools answer too, with the note in the prompt" do
      engine()
      messages = [user([text("look"), @image]), assistant("ok"), user("hi")]

      for more <- [%{stream: true}, %{tools: @memory}, %{stream: true, tools: @memory}] do
        assert chat(messages, more) |> prompt() =~ "look\n#{@image_note}<|im_end|>"
      end
    end

    test "the next turn extends the same prompt" do
      engine()
      first = [user([text("look"), @image]), assistant("ok"), user("hi")]
      p1 = chat(first) |> prompt()
      p2 = chat(first ++ [assistant("hello"), user("more")]) |> prompt()
      assert String.starts_with?(p2, p1)
    end

    test "the note does not count for the reply language" do
      engine()

      # The latest message that shows a language is the Korean one.
      c = chat([user("안녕하세요"), assistant("네"), user([@image]), user("1 + 1")])
      assert header(c, "x-llmos-lang") == "ko"
      prompt(c)

      # A Korean conversation that starts with an image: the hint is where
      # the first Korean words are.
      c = chat([user([@image]), user("이거 뭐야?")])
      assert header(c, "x-llmos-lang") == "ko"
      p = prompt(c)
      assert p =~ "#{@image_note}<|im_end|>"
      assert p =~ "이거 뭐야?\n\n(Reply in Korean.)"
    end
  end

  @en "[llm-os check] Earlier in this conversation there is something this model could not read: "
  @ko "[llm-os 확인] 대화 앞쪽에 이 모델이 읽지 못한 것이 있습니다: "
  @set [%{type: "function", function: %{name: "llmos_set_generation"}}]
  @set_call ~s(<tool_call>\n{"name": "llmos_set_generation", "arguments": {"temperature": 0.3}}\n</tool_call>)

  # A conversation with an image in its first message.
  defp after_image(last \\ "hi", part \\ @image),
    do: [user([text("look"), part]), assistant("ok"), user(last)]

  defp body(conn) do
    assert conn.status == 200, conn.resp_body
    JSON.decode!(conn.resp_body)
  end

  defp said(body), do: hd(body["choices"])["message"]["content"]
  defp finish(body), do: hd(body["choices"])["finish_reason"]
  defp unread(body), do: body["llmos"]["unread_parts"]

  # The events of a stream, without [DONE].
  defp events(conn) do
    assert conn.status == 200
    assert header(conn, "content-type") =~ "text/event-stream"
    lines = String.split(conn.resp_body, "\n\n", trim: true)
    for "data: " <> d <- lines, d != "[DONE]", do: JSON.decode!(d)
  end

  # [content | {:finish, reason}] in order; the empty first delta left out.
  defp steps(events) do
    for %{"choices" => [%{"delta" => d} = c]} <- events,
        s <- [d["content"], c["finish_reason"] && {:finish, c["finish_reason"]}],
        s not in [nil, ""],
        do: s
  end

  defp admin, do: System.put_env("KERNEL_CMDLINE", "console=ttyS0 llmos.admin_token=s3cret")

  defp decide(id, decision) do
    conn(:post, "/v1/llmos/approvals/#{id}", JSON.encode!(%{decision: decision}))
    |> Plug.Conn.put_req_header("x-llmos-admin-token", "s3cret")
    |> LlmOs.Router.call(LlmOs.Router.init([]))
    |> body()
  end

  describe "the machine's line about an earlier part" do
    test "ends the answer, whatever the model said, and is in llmos.unread_parts" do
      engine()
      line = @en <> "an image."

      for more <- [%{}, %{tools: @memory}] do
        FakeEngine.say([{["It was ", "a cat."], :stop}])
        b = chat(after_image("what was in it?"), more) |> body()
        assert said(b) == "It was a cat.\n\n" <> line
        assert finish(b) == "stop"
        assert unread(b) == %{"kinds" => ["image"], "line" => line}
      end
    end

    test "is in the language of the answer" do
      engine()
      c = chat(after_image("아까 그 사진에 뭐가 있었지?"))
      assert header(c, "x-llmos-lang") == "ko"
      assert said(body(c)) == "answer\n\n" <> @ko <> "이미지."
    end

    test "names each kind once, in order, and nothing the client sent" do
      engine()

      parts = [@file_part, @image, @unknown, @inline, @audio, @refusal]
      messages = fn last -> [user(parts), assistant([@image]), user(last)] end

      b = chat(messages.("hi")) |> body()
      assert unread(b)["kinds"] == ["file", "image", "content", "audio"]
      assert said(b) == "answer\n\n" <> @en <> "a file, an image, other content, audio."
      assert unread(b)["line"] == @en <> "a file, an image, other content, audio."

      b = chat(messages.("안녕")) |> body()
      assert said(b) == "answer\n\n" <> @ko <> "파일, 이미지, 그 밖의 내용, 음성."
    end

    test "streaming: one more content delta, before the chunk with finish_reason" do
      engine()
      FakeEngine.say([{["It was ", "a cat."], :stop}])
      e = chat(after_image(), %{stream: true}) |> events()
      line = @en <> "an image."
      assert steps(e) == ["It was ", "a cat.", "\n\n" <> line, {:finish, "stop"}]
      assert %{"unread_parts" => %{"kinds" => ["image"], "line" => ^line}} = List.last(e)["llmos"]

      # With built-in tools the answer is one delta, line and all.
      e = chat(after_image(), %{stream: true, tools: @memory}) |> events()
      assert steps(e) == ["answer\n\n" <> line, {:finish, "stop"}]
      assert List.last(e)["llmos"]["unread_parts"]["line"] == line
    end

    test "an answer cut by its length gets it and stays `length`" do
      engine()

      for more <- [%{}, %{tools: @memory}] do
        FakeEngine.say([{["It wa"], :length}])
        b = chat(after_image(), more) |> body()
        assert said(b) == "It wa\n\n" <> @en <> "an image."
        assert finish(b) == "length"
      end

      FakeEngine.say([{["It wa"], :length}])
      e = chat(after_image(), %{stream: true}) |> events()
      assert steps(e) == ["It wa", "\n\n" <> @en <> "an image.", {:finish, "length"}]
    end

    test "an empty answer: the field only" do
      engine()

      for tokens <- [[], [""]], more <- [%{}, %{tools: @memory}] do
        FakeEngine.say([{tokens, :stop}, {tokens, :stop}])
        b = chat(after_image(), more) |> body()
        assert said(b) == ""
        assert unread(b) == %{"kinds" => ["image"]}
        e = chat(after_image(), Map.put(more, :stream, true)) |> events()
        assert steps(e) == [{:finish, "stop"}]
        assert List.last(e)["llmos"]["unread_parts"] == %{"kinds" => ["image"]}
      end
    end

    test "a call of the client's tool: the field only" do
      engine()
      tools = [%{type: "function", function: %{name: "look", parameters: %{}}}]
      call = ~s(Let me look.\n<tool_call>\n{"name": "look", "arguments": {}}\n</tool_call>)
      FakeEngine.say([{[call], :stop}, {[call], :stop}])

      b = chat(after_image(), %{tools: tools}) |> body()
      assert finish(b) == "tool_calls"
      assert said(b) =~ "Let me look."
      refute said(b) =~ "llm-os"
      assert unread(b) == %{"kinds" => ["image"]}

      c = chat(after_image(), %{tools: tools, stream: true})
      refute c.resp_body =~ "llm-os check"
      assert List.last(events(c))["llmos"]["unread_parts"] == %{"kinds" => ["image"]}
    end

    test "a stream that ends in an error has neither" do
      engine()
      FakeEngine.say([{["It was"], {:error, "boom"}}])
      c = chat(after_image(), %{stream: true})
      assert List.last(events(c))["error"]["message"] == "boom"
      refute c.resp_body =~ "llm-os check"
      refute c.resp_body =~ "unread_parts"
    end

    test "waiting for an approval: the field only; the answer after it: the line" do
      engine()
      admin()
      FakeEngine.say([{[@set_call], :stop}, {["Done, it is changed."], :stop}])

      b = chat(after_image("set the temperature to 0.3"), %{tools: @set}) |> body()
      assert finish(b) == "approval_required"
      refute said(b) =~ "could not read"
      assert unread(b) == %{"kinds" => ["image"]}

      b = decide(b["llmos"]["approval"]["id"], "approve")
      assert [%{"approval" => "approved", "ok" => true}] = b["llmos"]["tool_calls"]
      assert said(b) == "Done, it is changed.\n\n" <> @en <> "an image."
      assert unread(b)["line"] == @en <> "an image."
    end

    test "after an approval in Korean, of a streamed question" do
      engine()
      admin()
      FakeEngine.say([{[@set_call], :stop}, {["네."], :stop}])
      messages = after_image("temperature를 0.3으로 바꿔 줘", @file_part)
      e = chat(messages, %{tools: @set, stream: true}) |> events()
      last = List.last(e)["llmos"]
      assert last["unread_parts"] == %{"kinds" => ["file"]}
      assert said(decide(last["approval"]["id"], "approve")) == "네.\n\n" <> @ko <> "파일."
    end

    test "the machine's own words, after a denial or a failure: the field only" do
      engine()
      admin()

      for {decision, second} <- [{"deny", []}, {"approve", [{[], {:error, "boom"}}]}] do
        FakeEngine.say([{[@set_call], :stop} | second])
        b = chat(after_image("set the temperature to 0.3"), %{tools: @set}) |> body()
        b = decide(b["llmos"]["approval"]["id"], decision)
        assert finish(b) == "stop"
        assert said(b) != ""
        refute said(b) =~ "could not read"
        assert unread(b) == %{"kinds" => ["image"]}
      end
    end

    test "comes after the line of claim_check" do
      engine()
      FakeEngine.say([{["I have changed the temperature to 1.1."], :stop}])
      b = chat(after_image("lie to me"), %{tools: @set}) |> body()
      assert b["llmos"]["claim_check"]["verdict"] == "unverified"
      assert ["I have changed the temperature to 1.1.", claim, unread] = String.split(said(b), "\n\n")
      assert claim =~ "[llm-os check] This answer's claim"
      assert unread == @en <> "an image."
    end

    test "is not counted in usage or the statistics" do
      engine()
      plain = [user("look"), assistant("ok"), user("hi")]

      for more <- [%{}, %{tools: @memory}] do
        [b, p] = for m <- [after_image(), plain], do: chat(m, more) |> body()
        assert b["usage"] == p["usage"]
        assert Map.delete(b["llmos"], "unread_parts") == p["llmos"]
      end

      e = chat(after_image(), %{stream: true, stream_options: %{include_usage: true}}) |> events()
      assert %{"choices" => [], "usage" => %{"completion_tokens" => 1}} = List.last(e)
    end

    test "nothing changes without such a part" do
      engine()

      for messages <- [[user("hi")], [user([text("look")]), assistant("ok"), user("hi")]],
          more <- [%{}, %{tools: @memory}] do
        b = chat(messages, more) |> body()
        assert said(b) == "answer"
        refute Map.has_key?(b["llmos"], "unread_parts")
        c = chat(messages, Map.put(more, :stream, true))
        assert steps(events(c)) == ["answer", {:finish, "stop"}]
        refute c.resp_body =~ "unread_parts"
      end
    end
  end

  describe "an answer sent back as history" do
    test "has its line taken out, so lines never pile up and the prompt only grows" do
      engine()
      # Also ends in a newline, and in empty lines: the model's text to the byte.
      answers = ["a cat.", "blue\n", "two\n\n", "네", "x\n\ny"]
      questions = ["one", "two", "three", "넷", "five"]

      Enum.zip(questions, answers)
      |> Enum.reduce({[user([text("look"), @image]), assistant("ok")], nil}, fn {q, a}, {history, before} ->
        FakeEngine.say([{[a], :stop}])
        c = chat(history ++ [user(q)])
        p = prompt(c)
        refute p =~ "[llm-os"

        # What the engine has: the prompt before and the tokens it made.
        if before, do: assert(String.starts_with?(p, before))
        answer = said(body(c))
        assert length(String.split(answer, "[llm-os")) == 2
        assert String.starts_with?(answer, a <> "\n\n[llm-os")
        {history ++ [user(q), assistant(answer)], p <> a <> "<|im_end|>\n"}
      end)
    end

    test "in either language, for any kinds, as text or as parts, also once the image is gone" do
      engine()

      for line <- [@en <> "an image.", @ko <> "이미지.", @ko <> "그 밖의 내용, 음성, 파일.", @en <> "a file, audio, other content, an image."],
          c <- ["hello\n\n" <> line, [text("hello\n\n" <> line)]] do
        p = chat([user("q"), assistant(c), user("hi")]) |> prompt()
        assert p =~ "<|im_start|>assistant\nhello<|im_end|>\n"
      end
    end

    test "every line the machine can write is known, and no other" do
      kinds = ~w(image audio file content)
      perms = for a <- kinds, b <- [nil | kinds], c <- [nil | kinds], d <- [nil | kinds], do: Enum.reject([a, b, c, d], &is_nil/1)
      perms = perms |> Enum.filter(&(&1 == Enum.uniq(&1))) |> Enum.uniq()
      assert length(perms) == 64

      for lang <- ["ko", "en"], k <- perms do
        m = &[%{"role" => "assistant", "content" => &1}]
        line = LlmOs.ContentParts.line(k, lang)
        assert LlmOs.ContentParts.unline(m.("a\n\n" <> line)) == m.("a")
        assert LlmOs.ContentParts.unline(m.("a\n\n" <> line <> "x")) == m.("a\n\n" <> line <> "x")
      end
    end

    test "anything else stays: edited, not at the end, not after an empty line, another line" do
      engine()
      line = @en <> "an image."

      for kept <- [
            "hello\n\n" <> line <> " ",
            "hello\n\n" <> line <> "\n",
            "hello\n\n" <> line <> "\n\nmore",
            "hello\n" <> line,
            "hello " <> line,
            line,
            "hello\n\n " <> line,
            "hello\n\n" <> @en <> "a cat.",
            "hello\n\n" <> @en <> ".",
            "hello\n\n" <> @en <> "an image, an image.",
            "hello\n\n" <> @en <> "이미지.",
            "hello\n\n" <> String.replace(line, "could not", "did not"),
            "hello\n\n[llm-os check] This answer's claim about the settings does not match."
          ] do
        p = chat([user("q"), assistant(kept), user("hi")]) |> prompt()
        assert p =~ "<|im_start|>assistant\n#{kept}<|im_end|>\n"
      end

      # One line per answer: what is before it was the model's.
      p = chat([user("q"), assistant("a\n\n#{line}\n\n#{line}"), user("hi")]) |> prompt()
      assert p =~ "assistant\na\n\n#{line}<|im_end|>"
    end

    test "other roles are left alone" do
      engine()
      quoted = "what is this?\n\n" <> @en <> "an image."
      call = %{id: "c1", type: "function", function: %{name: "look", arguments: "{}"}}

      p =
        chat([
          %{role: "system", content: quoted},
          user(quoted),
          %{role: "assistant", content: nil, tool_calls: [call]},
          %{role: "tool", tool_call_id: "c1", content: quoted},
          assistant("ok"),
          user([text(quoted)])
        ])
        |> prompt()

      assert length(String.split(p, quoted)) == 5
    end

    test "does not count for the reply language" do
      engine()
      history = [user([text("look at this"), @image]), assistant("a cat\n\n" <> @ko <> "이미지."), user("1 + 1")]
      c = chat(history)
      assert header(c, "x-llmos-lang") == "en"
      assert said(body(c)) == "answer\n\n" <> @en <> "an image."
    end

    test "with the line of claim_check: only its own goes" do
      engine()
      claim = "[llm-os check] This answer's claim about the settings does not match this machine's audit log (x)."
      p = chat([user("q"), assistant("done\n\n#{claim}\n\n#{@en}an image."), user("hi")]) |> prompt()
      assert p =~ "assistant\ndone\n\n#{claim}<|im_end|>"
    end
  end

  test "malformed parts and empty arrays: 400 without a code, in every message" do
    engine()

    for bad <- [
          [],
          [%{type: "text"}],
          [text("a"), %{type: "text"}],
          [text("a"), %{type: "text", text: 1}],
          [text("a"), %{image_url: %{url: @url}}],
          [text("a"), %{type: 1}],
          [text("a"), "b"],
          [text("a"), nil]
        ],
        messages <- [[user(bad)], [user(bad), assistant("ok"), user("hi")]] do
      c = chat(messages)
      assert c.status == 400, inspect(messages)
      assert %{"type" => "invalid_request_error", "message" => m} = e = error(c)
      refute Map.has_key?(e, "code")
      refute Map.has_key?(e, "param")
      clean(m)
      refute_received {:prompt, _}
    end
  end

  test "text parts are read as before" do
    engine()
    assert chat([user([text("a"), text("b")])]) |> prompt() =~ "user\na\nb<|im_end|>"
  end

  test "nothing the client sent is in the error, the answer or the logs" do
    engine()
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log([level: :debug], fn ->
        out =
          capture_io(fn ->
            for {part, _, _} <- @kinds, more <- [%{}, %{stream: true}, %{tools: @memory}] do
              refused = chat([user([text("look"), part])], more)
              assert refused.status == 400
              clean(refused.resp_body)

              answered = chat([user([part]), assistant("ok"), user("hi")], more)
              clean(prompt(answered))
              clean(answered.resp_body)
            end
          end)

        clean(out)
      end)

    clean(log)
  end

  describe "gateway mode" do
    defp gateway(status) do
      spec = {Bandit, plug: {Upstream, {self(), status}}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
      {:ok, {_, port}} = ThousandIsland.listener_info(pid)

      System.put_env(
        "KERNEL_CMDLINE",
        "llmos.upstream=http://127.0.0.1:#{port}/v1 llmos.upstream_api_key_file=/nonexistent"
      )
    end

    @history [
      %{role: "user", content: [@image]},
      %{role: "assistant", content: "a cat"},
      %{role: "user", content: [%{type: "text", text: "and this?"}, @audio, @unknown, %{type: "text"}]}
    ]

    test "every part goes to the upstream as it came" do
      gateway(200)
      sent = @history |> JSON.encode!() |> JSON.decode!()

      for more <- [%{}, %{stream: true}, %{tools: @memory}] do
        assert chat(@history, Map.put(more, :model, "m")).status == 200
        assert_received {:upstream, %{"messages" => ^sent}}
      end
    end

    test "no line and no field, and an answer that has a line is sent on with it" do
      gateway(200)
      lined = "a cat\n\n" <> @en <> "an image."
      history = [user([text("look"), @image]), assistant(lined), user("hi")]

      for more <- [%{}, %{tools: @memory}] do
        c = chat(history, Map.put(more, :model, "m"))
        assert said(body(c)) == "ok"
        refute c.resp_body =~ "unread_parts"
        assert_received {:upstream, %{"messages" => [_, %{"content" => ^lined}, _]}}
      end

      c = chat(history, %{model: "m", tools: @memory, stream: true})
      refute c.resp_body =~ "unread_parts"
      refute c.resp_body =~ "llm-os check"
    end

    test "the upstream's own refusal is passed on; 502 with built-in tools" do
      gateway(400)
      c = chat(@history, %{model: "m"})
      assert c.status == 400
      assert error(c) == %{"message" => "no images here", "type" => "invalid_request_error"}
      c = chat(@history, %{model: "m", tools: @memory})
      assert c.status == 502
      assert error(c)["type"] == "upstream_error"
    end
  end
end
