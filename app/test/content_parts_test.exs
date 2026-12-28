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

    def init(state), do: {:ok, state}

    def handle_call(:status, _from, {_, status} = state),
      do: {:reply, %{status: status, error: nil, model: %{"name" => "fake"}}, state}

    def handle_call({:generate, prompt, _opts, pid}, _from, {test, _} = state) do
      send(test, {:prompt, prompt})
      ref = make_ref()
      send(pid, {:llmos, ref, {:token, "answer"}})
      stats = %{"prompt_tokens" => 1, "completion_tokens" => 1}
      send(pid, {:llmos, ref, {:done, :stop, stats}})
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

    test "the answer does not say so" do
      engine()
      c = chat([user([text("look"), @image]), assistant("ok"), user("hi")])
      prompt(c)
      plain = chat([user("look"), assistant("ok"), user("hi")])
      keys = &(&1.resp_body |> JSON.decode!() |> Map.fetch!("llmos") |> Map.keys())
      assert keys.(c) == keys.(plain)
      names = &(&1.resp_headers |> Enum.map(fn {k, _} -> k end) |> Enum.sort())
      assert names.(c) == names.(plain)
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
