defmodule LlmOs.Lang do
  @moduledoc """
  The conversation's language follows what the person says (docs/UX.md).

  Not the browser locale, not a menu: llm-os is the chat at the OS level and
  the HTML page is only one client, so the language is decided here, from the
  messages, the same way for every client. (The menu of the first boot,
  docs/language.ko.md, is for the machine's screens until somebody writes.)

  Detection is by script, which is cheap and needs no model: Hangul is Korean,
  kana is Japanese, Han without kana is Chinese, and so on. Latin script cannot
  tell English from French cheaply, so it counts as English. A message too
  short to say anything ("ok", "👋", "42") keeps the language the conversation
  already has.

  The reply-language hint is appended to the user turn where the language
  first appears or changes, and only there. It is a pure function of the
  messages, so every re-render of the history produces the same text: the
  system prompt stays the fixed default and each turn is still a prefix
  extension of the last (the KV-cache property docs/gates/o1-prefix.md
  measures).
  """

  @default "en"

  # Script ranges, checked in order. Kana before Han so that Japanese text
  # with kanji counts as Japanese.
  @scripts [
    {"ko", [{0xAC00, 0xD7A3}, {0x1100, 0x11FF}, {0x3130, 0x318F}]},
    {"ja", [{0x3040, 0x309F}, {0x30A0, 0x30FF}]},
    {"zh", [{0x4E00, 0x9FFF}, {0x3400, 0x4DBF}]},
    {"ru", [{0x0400, 0x04FF}]},
    {"el", [{0x0370, 0x03FF}]},
    {"he", [{0x0590, 0x05FF}]},
    {"ar", [{0x0600, 0x06FF}]},
    {"hi", [{0x0900, 0x097F}]},
    {"th", [{0x0E00, 0x0E7F}]}
  ]

  @names %{
    "en" => "English",
    "ko" => "Korean",
    "ja" => "Japanese",
    "zh" => "Chinese",
    "ru" => "Russian",
    "el" => "Greek",
    "he" => "Hebrew",
    "ar" => "Arabic",
    "hi" => "Hindi",
    "th" => "Thai"
  }

  # Below these counts a message does not decide the language.
  @min_script 2
  @min_latin 6

  def default, do: @default
  def supported, do: Map.keys(@names)

  @doc """
  The language of one text, or `nil` when it is too short to say.

      iex> LlmOs.Lang.detect("안녕하세요")
      "ko"
      iex> LlmOs.Lang.detect("ok")
      nil
  """
  def detect(text) when is_binary(text) do
    counts =
      text
      |> String.to_charlist()
      |> Enum.reduce(%{}, fn cp, acc ->
        case script(cp) do
          nil -> acc
          lang -> Map.update(acc, lang, 1, &(&1 + 1))
        end
      end)

    {latin, others} = Map.pop(counts, :latin, 0)

    # Any non-Latin script wins over Latin: Korean text full of English
    # technical terms is still Korean. Kana makes Han count as Japanese.
    others =
      if Map.has_key?(others, "ja"),
        do: Map.update!(others, "ja", &(&1 + Map.get(others, "zh", 0))) |> Map.delete("zh"),
        else: others

    case Enum.max_by(others, fn {_, n} -> n end, fn -> nil end) do
      {lang, n} when n >= @min_script -> lang
      _ -> if latin >= @min_latin, do: "en", else: nil
    end
  end

  def detect(_), do: nil

  defp script(cp) when cp in ?a..?z or cp in ?A..?Z or cp in 0xC0..0x24F, do: :latin

  defp script(cp) do
    Enum.find_value(@scripts, fn {lang, ranges} ->
      if Enum.any?(ranges, fn {lo, hi} -> cp >= lo and cp <= hi end), do: lang
    end)
  end

  @doc """
  The language of a conversation: the latest user message that decides one,
  else `default` (nil: English). `messages` are OpenAI-style maps.
  """
  def of_messages(messages, default \\ nil)

  def of_messages(messages, default) when is_list(messages) do
    messages
    |> Enum.reduce(nil, fn m, lang ->
      case user_text(m) do
        nil -> lang
        t -> detect(t) || lang
      end
    end)
    |> Kernel.||(default || @default)
  end

  def of_messages(_, default), do: default || @default

  @doc """
  Adds the reply-language hint to the user turns where the conversation's
  language first appears (if it is not the default) or changes. Returns
  `{messages, lang}`.

  Requests that bring their own system message are left alone: that client
  has decided how the model should behave. So are malformed ones; the chat
  template reports those.
  """
  def apply_hints(messages) when is_list(messages) do
    if Enum.any?(messages, &match?(%{"role" => "system"}, &1)) do
      {messages, of_messages(messages)}
    else
      {out, lang} =
        Enum.map_reduce(messages, nil, fn m, lang ->
          case user_text(m) do
            nil ->
              {m, lang}

            t ->
              case detect(t) do
                nil -> {m, lang}
                ^lang -> {m, lang}
                @default when lang == nil -> {m, @default}
                new -> {hint(m, new), new}
              end
          end
        end)

      {out, lang || @default}
    end
  end

  def apply_hints(messages), do: {messages, @default}

  @doc "The hint text for a language."
  def hint_text(lang), do: "\n\n(Reply in #{Map.get(@names, lang, "the user's language")}.)"

  @doc """
  The reply-language hint for a request that offers tools: a system message
  `base <> "Reply in Korean."` in front, instead of the user-turn hint of
  `apply_hints/1`, and only where that would add one. Returns
  `{messages, lang}`.

  In the user turn the hint stopped the models calling tools: Qwen2.5-0.5B
  called `llmos_memory` for "메모리 얼마나 쓰고 있어?" 0/6 times with
  "\n\n(한국어로 답하세요.)" after it, and Qwen2.5-3B (gateway) answered
  nothing at all to it 6/6 with "\n\n(Reply in Korean.)"; with the hint in the
  system message 6/6 and 6/6 calls (docs/gates/m4-tool-change.md). The
  system message depends only on the conversation's language, so the rounds
  and turns of one conversation still extend the same prompt until the
  language changes.
  """
  def apply_tool_hint(messages, base) when is_list(messages) do
    # Only where apply_hints/1 would hint at all: an English-only
    # conversation, or one with its own system message, stays as it is.
    case apply_hints(messages) do
      {^messages, lang} ->
        {messages, lang}

      {_, lang} ->
        {[%{"role" => "system", "content" => base <> system_hint(lang)} | messages], lang}
    end
  end

  def apply_tool_hint(messages, _base), do: {messages, @default}

  @doc """
  Tells the model the current local time (docs/timezone.ko.md 1절), once a
  time zone was chosen on the first screen (`LlmOs.Setup.tz/0`): a line
  `Current local time: ...` in the system message. `original` is the
  request as the client sent it, `hinted` the messages after the language
  hint. Requests that bring their own system message are left alone, as for
  the language hint. When the language hint already put a system message in
  front (`apply_tool_hint/2`), the line goes at its end; otherwise a system
  message `base <> line` goes in front (`base`: the built-in engine's default
  system prompt, which the chat template would have used, or "" for an
  upstream).

  The line changes every minute, and with it the start of the prompt: the
  first request after the minute turns computes the conversation again
  instead of reusing the engine's cached prefix.
  """
  def apply_time(original, hinted, base, tz \\ LlmOs.Setup.tz())

  def apply_time(_original, hinted, _base, nil), do: hinted

  def apply_time(original, hinted, base, tz) when is_list(original) and is_list(hinted) do
    line = LlmOs.TimeZone.model_line(tz)

    cond do
      Enum.any?(original, &match?(%{"role" => "system"}, &1)) ->
        hinted

      match?([%{"role" => "system", "content" => c} | _] when is_binary(c), hinted) ->
        [%{"content" => c} = sys | rest] = hinted
        [%{sys | "content" => c <> " " <> line} | rest]

      true ->
        [%{"role" => "system", "content" => base <> line} | hinted]
    end
  end

  def apply_time(_original, hinted, _base, _tz), do: hinted

  defp system_hint(lang), do: "Reply in #{Map.get(@names, lang, "the user's language")}."

  defp hint(%{"content" => c} = m, lang) when is_binary(c),
    do: %{m | "content" => c <> hint_text(lang)}

  defp hint(%{"content" => parts} = m, lang) when is_list(parts),
    do: %{m | "content" => parts ++ [%{"type" => "text", "text" => hint_text(lang)}]}

  defp user_text(%{"role" => "user", "content" => c}) when is_binary(c), do: c

  defp user_text(%{"role" => "user", "content" => parts}) when is_list(parts) do
    texts = for %{"type" => "text", "text" => t} <- parts, is_binary(t), do: t
    if texts == [], do: nil, else: Enum.join(texts, "\n")
  end

  defp user_text(_), do: nil

  # ------------------------------------------------------------ UI strings

  # The built-in page's labels. English is the fallback for every language
  # without its own table. Add a language by adding a map with the same keys.
  @strings %{
    "en" => %{
      "subtitle" => "This machine has no shell. Talking is the only way in.",
      "new_chat" => "New chat",
      "new_chat_started" => "👋 New conversation.",
      "send" => "Send",
      "stop" => "Stop",
      "placeholder" => "Type a message (Enter to send, Shift+Enter for a new line)",
      "status_checking" => "Checking status…",
      "status_loading" => "Loading the model…",
      "status_no_model" => "No model: ",
      "status_offline" => "Cannot reach the server",
      "status_key" => "API key needed",
      "key_ask" => "This machine asks for its API key. It is kept in this tab only.",
      "key_wrong" => "The machine did not accept this key. It may have a new one.",
      "key_use" => "Use key",
      "key_show" => "Show",
      "key_forget" => "Forget key",
      "uptime" => "up {s} s",
      "error" => "Error: ",
      "tokens" => "{n} tokens",
      "tokens_per_s" => "{n} tokens/s",
      "prompt" => "prompt {n} tokens (cache reused {r})",
      "first_token" => "first token {ms} ms",
      "approval_needed" =>
        "This change needs an administrator's approval. Nothing has changed yet:",
      "approval_denied" => "An administrator denied this change. Nothing was changed:",
      "task_refused" => "The task's contract does not allow this change. Nothing was changed",
      "task_stopped" => "The task is over, so this change was not made. Nothing was changed",
      "approval_applied_error" =>
        "The approved change was made, but the model could not answer after it",
      "approval_needed_more" =>
        "This further change also needs an administrator's approval. The change approved before it was made; this one has not been made yet:",
      "change_not_asked" =>
        "No setting was changed, because your message does not ask for a change. To change one, say which and to what. The settings now: temperature {t}, max_tokens {m}.",
      "change_unclear" =>
        "No setting was changed, because the new value is not clear or out of range. Please say it again as one number: temperature from 0 to 2, max_tokens from 1 to 4096. The settings now: temperature {t}, max_tokens {m}.",
      "claim_unverified" =>
        "[llm-os check] This answer's claim about the settings does not match this machine's audit log (changed by this request: {done}). The settings now: temperature {t}, max_tokens {m}.",
      "revert_line" =>
        "[llm-os check] Answer \"yes\" to ask for approval to undo the last settings change: {values}. Good once, within 5 minutes. Code {code}",
      "revert_guide" =>
        "I could not verify the question you answered, so nothing was asked for and nothing was changed. To undo it, say so in your own words: \"Undo the last settings change\".",
      "revert_nothing" => "There is no settings change to undo. Nothing was asked for and nothing was changed.",
      "unread_line" =>
        "[llm-os check] Earlier in this conversation there is something this model could not read: {kinds}.",
      "unread_image" => "an image",
      "unread_audio" => "audio",
      "unread_file" => "a file",
      "unread_content" => "other content",
      "upstream_default" => "upstream default",
      "none" => "nothing",
      "tools_on" => "Tools",
      "tool_call" => "tool",
      "approve" => "Approve",
      "deny" => "Deny",
      "admin_token" => "admin token",
      "approved" => "approved",
      "denied" => "denied"
    },
    "ko" => %{
      "subtitle" => "이 머신에는 셸이 없습니다. 말을 거는 방법은 이것뿐입니다.",
      "new_chat" => "새 대화",
      "new_chat_started" => "👋 새 대화를 시작합니다.",
      "send" => "보내기",
      "stop" => "중지",
      "placeholder" => "메시지를 입력하세요 (Enter 전송, Shift+Enter 줄바꿈)",
      "status_checking" => "상태 확인 중…",
      "status_loading" => "모델을 불러오는 중…",
      "status_no_model" => "모델 없음: ",
      "status_offline" => "서버에 연결할 수 없습니다",
      "status_key" => "API 키 필요",
      "key_ask" => "이 기계의 API 키를 입력하세요. 키는 이 탭에만 남습니다.",
      "key_wrong" => "기계가 이 키를 받지 않았습니다. 키가 바뀌었을 수 있습니다.",
      "key_use" => "키 사용",
      "key_show" => "보기",
      "key_forget" => "키 지우기",
      "uptime" => "가동 {s}초",
      "error" => "오류: ",
      "tokens" => "{n} 토큰",
      "tokens_per_s" => "{n} 토큰/초",
      "prompt" => "프롬프트 {n} 토큰 (캐시 재사용 {r})",
      "first_token" => "첫 토큰 {ms} ms",
      "approval_needed" => "이 변경은 관리자 승인이 필요합니다. 아직 아무것도 바뀌지 않았습니다:",
      "approval_denied" => "관리자가 이 변경을 거절했습니다. 아무것도 바뀌지 않았습니다:",
      "task_refused" => "작업 계약이 허용하지 않는 변경입니다. 아무것도 바뀌지 않았습니다",
      "task_stopped" => "작업이 이미 끝나서 이 변경은 하지 않았습니다. 아무것도 바뀌지 않았습니다",
      "approval_applied_error" => "승인한 변경은 적용됐지만, 그 뒤 모델이 답하지 못했습니다",
      "approval_needed_more" => "이 추가 변경도 관리자 승인이 필요합니다. 앞서 승인한 변경은 적용됐고, 이 변경은 아직 적용되지 않았습니다:",
      "change_not_asked" =>
        "바꿔 달라는 말이 아닌 것으로 읽어서 설정을 바꾸지 않았습니다. 바꾸려면 무엇을 얼마로 할지 말해 주세요. 지금 설정: temperature {t}, max_tokens {m}.",
      "change_unclear" =>
        "새 값을 확실히 읽지 못했거나 범위를 벗어나서 설정을 바꾸지 않았습니다. 숫자 하나로 다시 말해 주세요. temperature는 0에서 2, max_tokens는 1에서 4096까지입니다. 지금 설정: temperature {t}, max_tokens {m}.",
      "claim_unverified" =>
        "[llm-os 확인] 이 답이 말하는 설정 변경이나 값은 이 기계의 감사 로그와 맞지 않습니다(이 요청으로 바뀐 것: {done}). 지금 설정: temperature {t}, max_tokens {m}.",
      "revert_line" =>
        "[llm-os 확인] \"네\"라고 답하면 마지막 설정 변경을 되돌리는 승인을 요청합니다: {values}. 5분 안에 한 번만 쓸 수 있습니다. 확인 번호 {code}",
      "revert_guide" =>
        "답하신 질문을 확인하지 못해 아무것도 요청하거나 바꾸지 않았습니다. 되돌리려면 \"되돌려 줘\"라고 직접 말해 주세요.",
      "revert_nothing" => "되돌릴 설정 변경이 없습니다. 아무것도 요청하거나 바꾸지 않았습니다.",
      "unread_line" => "[llm-os 확인] 대화 앞쪽에 이 모델이 읽지 못한 것이 있습니다: {kinds}.",
      "unread_image" => "이미지",
      "unread_audio" => "음성",
      "unread_file" => "파일",
      "unread_content" => "그 밖의 내용",
      "upstream_default" => "업스트림 기본값",
      "none" => "없음",
      "tools_on" => "도구",
      "tool_call" => "도구",
      "approve" => "승인",
      "deny" => "거절",
      "admin_token" => "관리 토큰",
      "approved" => "승인됨",
      "denied" => "거절됨"
    }
  }

  def strings, do: @strings

  @doc "The UI strings for a language, English where it has none."
  def strings(lang), do: Map.merge(@strings[@default], Map.get(@strings, lang, %{}))
end
