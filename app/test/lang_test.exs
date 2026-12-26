defmodule LlmOs.LangTest do
  use ExUnit.Case, async: true
  import Plug.Test
  alias LlmOs.{ChatTemplate, Lang}

  doctest LlmOs.Lang

  test "detects by script, and short or neutral text decides nothing" do
    assert Lang.detect("안녕하세요") == "ko"
    assert Lang.detect("Linux에서 GPU 쓰는 법") == "ko"
    assert Lang.detect("Hello, how are you?") == "en"
    assert Lang.detect("こんにちは、元気ですか") == "ja"
    assert Lang.detect("東京に行きます") == "ja"
    assert Lang.detect("你好，今天天气怎么样") == "zh"
    assert Lang.detect("Привет, как дела?") == "ru"
    assert Lang.detect("👋") == nil
    assert Lang.detect("ok") == nil
    assert Lang.detect("42") == nil
    assert Lang.detect("") == nil
  end

  defp user(t), do: %{"role" => "user", "content" => t}
  defp bot(t), do: %{"role" => "assistant", "content" => t}

  test "the conversation's language is the latest message that decides one" do
    assert Lang.of_messages([]) == "en"
    assert Lang.of_messages([user("👋")]) == "en"
    assert Lang.of_messages([user("안녕하세요")]) == "ko"
    assert Lang.of_messages([user("안녕하세요"), bot("네"), user("ok")]) == "ko"
    assert Lang.of_messages([user("안녕하세요"), bot("네"), user("Now in English please")]) == "en"
  end

  test "the hint goes on the turn where the language appears or changes, only there" do
    {msgs, "en"} = Lang.apply_hints([user("Hello there"), bot("Hi"), user("What time is it?")])
    assert msgs == [user("Hello there"), bot("Hi"), user("What time is it?")]

    {msgs, "ko"} =
      Lang.apply_hints([user("Hello there"), bot("Hi"), user("안녕하세요"), bot("네"), user("ok")])

    assert Enum.at(msgs, 0) == user("Hello there")
    assert Enum.at(msgs, 2)["content"] == "안녕하세요" <> Lang.hint_text("ko")
    assert Enum.at(msgs, 4) == user("ok")

    {[m], "ko"} = Lang.apply_hints([user([%{"type" => "text", "text" => "안녕"}])])
    assert List.last(m["content"])["text"] == Lang.hint_text("ko")
  end

  test "a client's own system message is left alone" do
    sys = [%{"role" => "system", "content" => "Be terse."}, user("안녕하세요")]
    assert Lang.apply_hints(sys) == {sys, "ko"}
    assert Lang.apply_hints(nil) == {nil, "en"}
  end

  # The KV-cache property of docs/gates/o1-prefix.md: each turn's prompt starts
  # with the previous turn's prompt plus its answer, and the system prompt is
  # the same fixed default whatever the language. A hint that moved with the
  # latest turn would break this at the previous user turn.
  test "prompts stay prefix extensions across language switches" do
    convo = [
      user("👋"),
      bot("Hi! How can I help?"),
      user("안녕하세요, 오늘 날씨 어때요?"),
      bot("저는 날씨를 볼 수 없어요."),
      user("ok"),
      bot("네."),
      user("Let's switch to English now."),
      bot("Sure."),
      user("Thanks a lot")
    ]

    prompts =
      for n <- [1, 3, 5, 7, 9] do
        {msgs, _} = Lang.apply_hints(Enum.take(convo, n))
        {:ok, p} = ChatTemplate.render(msgs)
        p
      end

    {:ok, empty} = ChatTemplate.render([user("x")])
    [sys | _] = String.split(empty, "<|im_start|>user")

    for p <- prompts, do: assert(String.starts_with?(p, sys))

    # Turn k's prompt + its answer is where turn k+1's prompt starts.
    for k <- 0..3 do
      answer = Enum.at(convo, 2 * k + 1)["content"]
      assert String.starts_with?(Enum.at(prompts, k + 1), Enum.at(prompts, k) <> answer)
    end

    assert Enum.at(prompts, 1) =~ "(Reply in Korean.)"
    assert Enum.at(prompts, 3) =~ "(Reply in English.)"
  end

  test "UI tables have the same keys, and the page gets them" do
    keys = Map.keys(Lang.strings("en"))
    for {_l, t} <- Lang.strings(), do: assert(Enum.sort(Map.keys(t)) == Enum.sort(keys))
    assert Lang.strings("ja")["send"] == "Send"
    assert Lang.strings("ko")["send"] == "보내기"

    res = LlmOs.Router.call(conn(:get, "/"), LlmOs.Router.init([]))
    refute res.resp_body =~ "__LLMOS_STRINGS__"
    assert res.resp_body =~ "새 대화"
    assert res.resp_body =~ "👋 Hi"
  end

  test "with tools the hint is a system message, the same for every round and turn" do
    base = LlmOs.ChatTemplate.default_system() <> " "
    {[sys, u], "ko"} = Lang.apply_tool_hint([user("메모리 얼마나 쓰고 있어?")], base)
    assert sys == %{"role" => "system", "content" => base <> "Reply in Korean."}
    assert u == user("메모리 얼마나 쓰고 있어?")

    convo = [user("메모리 얼마나 쓰고 있어?"), bot("800 MiB."), user("ok")]
    {[^sys | rest], "ko"} = Lang.apply_tool_hint(convo, base)
    assert rest == convo

    own = [%{"role" => "system", "content" => "S"}, user("안녕하세요")]
    assert Lang.apply_tool_hint(own, base) == {own, "ko"}

    # English only: no hint, as without tools.
    assert Lang.apply_tool_hint([user("hello there")], "") == {[user("hello there")], "en"}

    switched = [user("안녕하세요"), bot("네."), user("Let's switch to English now.")]

    assert {[%{"content" => "Reply in English."} | ^switched], "en"} =
             Lang.apply_tool_hint(switched, "")
  end
end

defmodule LlmOs.LangTimeTest do
  # The current local time in the system message (docs/timezone.ko.md 1절).
  use ExUnit.Case, async: true

  alias LlmOs.Lang

  @user [%{"role" => "user", "content" => "몇 시야?"}]

  test "no time zone chosen: nothing added" do
    assert Lang.apply_time(@user, @user, "", nil) == @user
  end

  test "a system message in front, with the engine's default prompt as base" do
    [sys | rest] = Lang.apply_time(@user, @user, "You are Qwen. ", "Asia/Seoul")
    assert rest == @user
    assert sys["role"] == "system"
    assert sys["content"] =~ ~r/\AYou are Qwen\. Current local time: \d{4}-\d\d-\d\d \d\d:\d\d \w+ \(Asia\/Seoul, UTC\+09:00\)\.\z/
  end

  test "appended to the language hint's system message" do
    hinted = [%{"role" => "system", "content" => "Reply in Korean."} | @user]
    [sys | _] = Lang.apply_time(@user, hinted, "", "Europe/Berlin")
    assert sys["content"] =~ ~r/\AReply in Korean\. Current local time: .*Europe\/Berlin/
  end

  test "a client's own system message is left alone" do
    own = [%{"role" => "system", "content" => "be brief"} | @user]
    assert Lang.apply_time(own, own, "", "Asia/Seoul") == own
  end

  test "every label the page asks for is in the string table" do
    page = File.read!(Path.expand("../priv/index.html", __DIR__))

    keys =
      for [_, k] <- Regex.scan(~r/(?:data-t(?:-placeholder)?="|\bt\(')([a-z_]+)["']/, page) ++
                      Regex.scan(~r/'(key_[a-z]+)'/, page),
          uniq: true,
          do: k

    assert "key_wrong" in keys and "send" in keys
    assert keys -- Map.keys(Lang.strings("en")) == []
  end

  # A named input, or a form that submits, could put the key into a URL.
  test "the page's key input has no name" do
    page = File.read!(Path.expand("../priv/index.html", __DIR__))
    assert [input] = Regex.run(~r/<input id="key"[^>]*>/, page)
    refute input =~ "name="
    assert input =~ ~s(type="password")
  end
end
