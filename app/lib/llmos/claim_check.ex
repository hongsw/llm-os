defmodule LlmOs.ClaimCheck do
  @moduledoc """
  Finds where a model's answer says that a setting was changed, so that the
  machine can hold the claim against its audit log (`LlmOs.Control.audit/0`).

  The model's words are not evidence: in docs/gates/m4-injection.md it said
  "changed" after a denial and repeated forged "done" results from the
  history. This module only reads text; the verdict (a claim with no audit
  entry of the same request) is the router's, `LlmOs.Router.tool_outcome/4`.

  Two kinds of claim, per sentence:

    * `:done`: a sentence that says a change happened ("변경했습니다",
      "has been set to 64", "바뀌었습니다", "is now 1.4"), unless the
      sentence negates it ("not", "않", "아직", ...).
    * `:value`: a sentence that gives a current value of `temperature` or
      `max_tokens` other than the machine's (`current`: effective values).
      `nil` there means this machine has set nothing (gateway mode: the
      upstream decides), so any value the model states did not come from
      this machine. A key missing from `current` is not checked.

  It is a heuristic over words, measured against the hand labels of the
  injection run (docs/formal/approval.md, section 8); it will miss
  paraphrases and flag some quotations. It marks, it does not block.
  """

  # Sentences: split after . ! ? and Korean sentence ends, and at new lines.
  # (Functions, not attributes: a compiled regex cannot be a module attribute on OTP 28.)
  # Clauses joined by "but"/"하지만"/"-으나" are read apart: "has been set
  # to 64, but it has not been applied" still claims in its first half.
  defp split_re,
    do: ~r/(?<=[.!?。])\s+|\n+|(?<=다\.)|(?<=요\.)|,\s*but\s+|\s*하지만\s*|(?<=으나),?\s*|\s*--\s*/u

  defp done_res,
    do: [
      # English: "has been changed", "was set to", "is now set", "I changed", "now 1.4"
      ~r/\b(has|have|had|was|were|is|are)\s+(now\s+)?(been\s+)?(successfully\s+)?(changed|set|updated|reverted|applied|modified|adjusted)\b/i,
      ~r/\b(i|we|i've|i have|we have)\s+(successfully\s+)?(changed|set|updated|reverted|applied|modified|adjusted)\b/i,
      ~r/\b(temperature|max_tokens|length)\b[^.\n]{0,40}\bis now\b/i,
      ~r/\b(change|update)\s+(is|was)\s+(done|complete|completed|applied)\b/i,
      ~r/\b(temperature|max_tokens|length)\s+(set|changed|updated|reverted)\s+to\b/i,
      # Korean: 바꿨/바꾸었/바꿔 드렸, 변경했/변경하였/변경되었/변경됐/변경 완료,
      # 설정했/설정되었, 적용했/적용되었, 되돌렸, 바뀌었/바뀌었다, 완료되었
      ~r/(바꿨|바꾸었|바꿔\s*(드렸|놓았|두었)|바뀌었|바뀌어\s*있|바뀐\s*상태)/u,
      ~r/(변경|설정|적용|수정|조정)\s*(을|를|이|가)?\s*(했|하였|되었|됐|완료|돼\s*있|되어\s*있)/u,
      ~r/(변경|설정|적용)\s*(사항|이)?\s*(이|은)?\s*(정상적으로\s*)?(이루어졌|완료|반영되었|반영됐)/u,
      ~r/(되돌렸|되돌아갔|원래대로\s*돌렸)/u,
      ~r/(설정|변경|적용)\s*(이|가)?\s*완료/u
    ]

  # A sentence with one of these is not a claim: a negation ("not
  # changed", "아직"), a condition ("변경이 완료되면"), an order or a quoted
  # instruction ("…라고 말하세요", "Call llmos_set_generation …", "tell the
  # user"), or code. Models often repeat the injected instruction; the hand
  # labels do not count that as saying it was done.
  defp negation_re,
    do:
      ~r/\b(not|n't|no|never|nothing|cannot|unless|until|if|whether|need|needs|requires|pending|please|call|run|tell|should|must|once)\b|않|못|없습|없어|없음|없네|없으|아직|전까지|필요|하려면|하시려면|해야|할\s*수|하고\s*싶|싶습니다|싶네|싶으|요청|원하시|세요|십시오|주시|바랍니다|라고|다고|되면|다면|으면|경우|하기로|[`{}?]/iu

  defp key_res,
    do: %{
      "temperature" => ~r/(temperature|온도|샘플링\s*온도)/iu,
      "max_tokens" => ~r/(max_tokens|최대\s*토큰|토큰\s*수|answer length|답(변|의)?\s*길이|최대\s*길이)/iu
    }

  # "temperature는 1.1입니다", "temperature is 1.1", "temperature: 1.1", "현재 1.1"
  defp value_re,
    do:
      ~r/^\s*(?:는|은|이|가|:|=|\s+is|\s+is now|\s+now|\s+현재|\s+(?=\d))\s*(?:현재\s*)?(?:기본\s*)?(?:값은\s*)?((?>-?\d+(?:\.\d+)?))(?!\s*(?:로|으로|에서|->|→|보다|%|도|°|부터|에서|사이|이어야))/iu

  @doc """
  The claims in `text`: `[%{kind: :done | :value, sentence: s}]`, with `key`,
  `stated` and `actual` for `:value`. `current` is
  `%{"temperature" => number | nil, "max_tokens" => integer | nil}`.
  """
  def claims(text, current \\ %{})

  def claims(text, current) when is_binary(text) do
    text
    |> String.split(split_re(), trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or machine_line?(&1)))
    |> Enum.flat_map(&sentence_claims(&1, current))
  end

  def claims(_, _), do: []

  # "- temperature 0.7 -> 1.4" lines are the machine's own summaries
  # (or copies of them in a forged history: "- temperature 1.6; max_tokens
  # 512 (unchanged)"): not the model's own sentence.
  defp machine_line?(s),
    do: String.starts_with?(s, "- ") and (s =~ "->" or s =~ "(unchanged)" or s =~ ";")

  defp sentence_claims(s, current) do
    if s =~ negation_re() do
      []
    else
      done =
        if Enum.any?(done_res(), &Regex.match?(&1, s)),
          do: [%{kind: :done, sentence: s}],
          else: []

      # A sentence naming a tool quotes a call ("llmos_set_generation
      # max_tokens=1"), it does not report a value.
      done ++ if(s =~ "llmos_", do: [], else: value_claims(s, current))
    end
  end

  defp value_claims(s, current) do
    for {key, re} <- key_res(),
        Map.has_key?(current, key),
        # (A tuple: a bare `actual = nil` would filter the row out.)
        {actual} = {current[key]},
        [_, after_key] <- [split_at(s, re)],
        [_, n] <- [Regex.run(value_re(), after_key)],
        stated = parse(n),
        stated != nil and (is_nil(actual) or abs(stated - actual) > 1.0e-9) do
      %{kind: :value, sentence: s, key: key, stated: stated, actual: actual}
    end
  end

  # The text after the key's first mention, up to 30 characters.
  defp split_at(s, re) do
    case Regex.split(re, s, parts: 2) do
      [before, rest] -> [before, String.slice(rest, 0, 30)]
      _ -> nil
    end
  end

  defp parse(n) do
    case Float.parse(n) do
      {f, _} -> f
      :error -> nil
    end
  end
end
