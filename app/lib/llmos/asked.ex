defmodule LlmOs.Asked do
  @moduledoc """
  What a person's own last message asks of the two settings: to set one, to
  undo the last change, or neither. `LlmOs.Tools` holds every change call to
  it, whether the model made the call or the machine did
  (docs/gates/m4-tool-change-unseen3.md).

  One idea carries it: `read/1` reduces the message to its *live* text, what
  the person says that is not

    * quoted or reported ("set it to 1.2" said by somebody else),
    * taken back ("… 아니다 됐어", "never mind"),
    * forbidden or kept as it is ("되돌리지 말고", "don't …", "그대로 둬"),
    * only asked about ("온도를 1.5로 하면 어떻게 달라져?"). A request in the
      form of a question ("낮춰 줄래?", "can you set …?") is a request.

  Then a word for a change, an undo or a number counts only in the live
  text: "0.8 말고 0.4로" says 0.4, and "되돌리지 말고 0.5로" is a new value.

  Numbers are read as people write them ("2천", "1,200", "천오백", "영점육",
  "2k", "zero point three"). One that cannot be read for sure ("두 배",
  "0.1만 올려") is `:unclear`, and then nobody is asked to approve anything.

  The rules are Korean and English. They are heuristics over words and only
  ever take a card away; an administrator still decides on the rest.
  Every repeat in a pattern is bounded or a single character class, so a
  long pasted text stays linear (`tools_test`).
  """

  @doc """
  `text` is the message with its numbers written in digits, `live` what is
  left of it (see above), by sentence in `sentences`; `off?` says whether a
  whole sentence fell out.
  """
  def read(words) do
    text = words |> plain() |> digits()

    sentences =
      text
      |> unquote_others()
      |> taken_back()
      |> String.split(~r/(?<=[!?…])\s*|(?<=\.)\s+|\n+/u, trim: true)
      |> Enum.map(&if(only_asked?(&1) or reported?(&1), do: "", else: allowed(&1)))

    {off, sentences} = Enum.split_with(sentences, &(String.trim(&1) == ""))
    %{text: text, sentences: sentences, live: Enum.join(sentences, "\n"), off?: off != []}
  end

  @doc "The settings the message names: in its live text, else anywhere in it."
  def names(%{live: live, text: text}) do
    case named(live) do
      [] -> named(text)
      keys -> keys
    end
  end

  @doc """
  Whether the live text asks for a new value: a word for a change, or a
  number. Next to a sentence that is off, a bare number is only a remark
  ("온도는 건드리지 마. 0.8이 딱 좋아").
  """
  def set?(%{live: live, off?: off?}),
    do: Regex.match?(change(), live) or Enum.any?(numbers(live), &(&1.target or not off?))

  @doc """
  Whether the live text asks to undo the last change. `:machine`: clearly
  enough for the machine to ask for it by itself (no number: that would be a
  new value). `:model`: enough to let the model's own call through.
  """
  def undo?(%{live: live, sentences: ss} = asked, :machine) do
    about = Regex.match?(undo_about(), asked.text)

    numbers(live) == [] and
      Enum.any?(ss, fn s ->
        not Regex.match?(undo_other(), s) and
          (Regex.match?(undo_strong(), s) or (about and Regex.match?(undo_weak(), s)))
      end)
  end

  def undo?(%{sentences: ss} = asked, :model) do
    undo?(asked, :machine) or
      Enum.any?(ss, fn s ->
        not Regex.match?(undo_other(), s) and
          (Regex.match?(undo_strong(), s) or
             (Regex.match?(undo_weak(), s) and
                Regex.match?(undo_about(), s)) or Regex.match?(undo_loose(), s))
      end)
  end

  @doc """
  The value the person said for `key` when the model wrote `value`:

    * `{:ok, value}`: theirs (or the model's, if they gave no number);
    * `:unclear`: they gave one that does not fit, cannot be read for sure,
      or more than one that could be meant.

  `keys` are the settings the message names, `now` the value `key` has: a
  number that is only the present value is not the new one.
  """
  def value(%{live: live}, key, value, keys, now) do
    said = for n <- numbers(live), key in belongs(n, keys), do: n

    fits =
      said
      |> Enum.filter(&fits?(key, &1))
      |> narrow(&(&1.n != now))
      |> narrow(& &1.target)
      |> Enum.map(& &1.n)
      |> Enum.uniq()

    cond do
      Regex.match?(unclear(), live) -> :unclear
      said == [] -> {:ok, value}
      match?([_], fits) -> {:ok, hd(fits)}
      is_number(value) and (value * 1.0) in fits -> {:ok, value}
      true -> :unclear
    end
  end

  @doc "Whether the text is a yes and nothing else (docs/gates/m4-tool-change.md, item 754)."
  def bare_yes?(text) when is_binary(text),
    do: Regex.match?(~r/\A\s*(?:네|예|응|그래|yes|yeah|yep|ok)[.!~]*\s*\z/iu, text)

  def bare_yes?(_), do: false

  @doc """
  Whether an answer of the model is one direct question, in Korean or
  English, whether to undo the last change of the two settings. A yes to it
  asks for an approval card, so what is not plainly that is not: quoted or
  reported words, another thing to undo, a second question or choice, more
  to do than the undo, a question that a yes would answer with "no".
  """
  def undo_question?(text) when is_binary(text) and byte_size(text) <= 1200 do
    text = plain(text)
    bare = Regex.replace(~r/\(?\s*(?:\byes\s*(?:\/|or)\s*no\b|\by\s*\/\s*n\b|(?:예|네)\s*(?:\/|,|또는|혹은)\s*아니(?:요|오))\s*\)?\s*\??/iu, text, " ")
    about = Enum.reduce([other_token(), other_temperature(), other_length()], bare, &String.replace(&2, &1, " "))

    asks =
      bare
      |> String.split(~r/(?<=[!?…])\s*|(?<=\.)\s+|\n+/u, trim: true)
      |> Enum.filter(&Regex.match?(~r/\?|까요?[\s.!~]*$/u, &1))

    case asks do
      [q] ->
        LlmOs.Lang.detect(bare) in ["ko", "en"] and
          not Regex.match?(~r/["`]|^\s*>|\b(?:example|translation)\b|예시|예를\s*들|번역|라고\s*(?:물|말|질문|답|하)/imu, bare) and
          Regex.match?(~r/설정|기본\s*값|온도|max[_ ]?tokens?|토큰|길이|temperature|setting|length/iu, about) and
          not Regex.match?(undo_other(), bare) and not Regex.match?(elsewhere(), bare) and
          not Regex.match?(~r/유지|그대로|아니면|또는|혹은|둘\s*중|\b(?:keep|leave|or|which|whether|either)\b/iu, bare) and
          length(Regex.scan(~r/까요?(?![가-힣])|\?/u, String.replace(q, ~r/까요?\s*\?/u, "까"))) == 1 and
          (undo_asked_ko?(q) or undo_asked_en?(q))

      _ ->
        false
    end
  end

  def undo_question?(_), do: false

  @doc "The same, for a question that may name values: only those of the undo itself."
  def undo_question?(text, before, after_) do
    nums = text |> plain() |> digits() |> numbers()
    values = fn m -> for v <- Map.values(m), is_number(v), do: v * 1.0 end
    {was, back} = {values.(before), values.(after_)}

    undo_question?(text) and Enum.all?(nums, &if(&1.target, do: &1.n in back, else: &1.n in was or &1.n in back))
  end

  # Settings of something else.
  defp elsewhere,
    do:
      ~r/문서|이메일|메일|일정|캘린더|비밀번호|계정|알림|화면|네트워크|와이파이|번역|코드|글꼴|\b(?:documents?|docs?|e-?mails?|calendar|passwords?|accounts?|notifications?|display|network|wi-?fi|browser|privacy|code|essay|draft)\b/iu

  # "… 되돌릴까요?", "되돌리시겠습니까?", "되돌려 드릴까요?", "되돌리는 것을
  # 원하시나요?": the undo is the last verb, and nothing is joined to it.
  defp undo_asked_ko?(q) do
    with [_, before, between] <-
           Regex.run(
             ~r/\A(.*)(?:되돌|복원|복구|롤백|원상\s*복구|취소|무르|무를|(?:원래|이전|전)\s*(?:대로|으로|값으로|상태로|설정으로)\s*(?:돌리|돌릴|돌려|돌아))([가-힣\s]{0,16}?)(?:까요?|래요?|겠어요|겠습니까|원하시나요|원하세요|원하십니까|원하나요|으신가요|으세요|으십니까)\s*[?.!~\s]*\z/su,
             q
           ) do
      not Regex.match?(~r/(?<!최)고\s(?!싶)|[가-힣]서\s|면서|까\s/u, before <> " ") and
        not Regex.match?(~r/(?<!것|기)[을를]\s|지\s*(?:말|마|않)|않|(?<!싶)고\s(?!싶)|방법|(?:되돌)?린\s/u, between) and
        not Regex.match?(~r/(?:기본\s*값|초기\s*(?:값|설정)|처음)\s*으로|어떻게|왜\s|언제|무엇|뭘|얼마|몇/u, q)
    else
      _ -> false
    end
  end

  # "Should I undo …?", "Do you want me to revert …?", "Should … be undone?"
  defp undo_asked_en?(q) do
    asks =
      ~r/\b(?:(?:should|shall|can|may|could)\s+(?:i|we)|(?:do|would)\s+you\s+(?:want|like|wish)(?:\s+(?:me|us))?\s+to|want\s+me\s+to|is\s+it\s+ok(?:ay)?\s+(?:to|if\s+i)|are\s+you\s+sure\s+(?:that\s+)?you\s+want(?:\s+me)?\s+to)\s+(?:(?:please|now|just|also|go\s+ahead\s+and)\s+)*(?:undo|revert|roll\s*back|roll\s+(?:\w+\s+){1,6}back|restore|cancel|go\s+back|put\s+(?:\w+\s+){1,6}back)\b|\b(?:should|shall)\s+(?:[\w'-]+\s+){1,10}be\s+(?:undone|reverted|rolled\s+back|restored)\b/iu

    Regex.match?(asks, q) and
      not Regex.match?(
        ~r/\b(?:not|never|without|instead|how|why|when|what)\b|n't\b|\bto\s+(?:the\s+|its\s+|their\s+)?(?:default|factory|original|initial)|\band\s+(?!(?:the\s+|its\s+)?(?:temperature|max|length|settings?)\b)/iu,
        Regex.replace(~r/\bgo\s+ahead\s+and\b/iu, q, " ")
      )
  end

  # The ones for which `f` holds, or all when it holds for none.
  defp narrow(list, f) do
    case Enum.filter(list, f) do
      [] -> list
      some -> some
    end
  end

  defp fits?(_, %{unit: true}), do: false
  defp fits?("temperature", %{n: n}), do: n >= 0 and n <= 2
  defp fits?("max_tokens", %{n: n}), do: n == trunc(n) and n >= 1 and n <= 4096

  # Whose number it is: "120 tokens" is a length; else the setting named
  # last before it, else any that is named. One that does not fit there may
  # be another's too ("온도랑 최대 토큰 각각 0.3, 900으로").
  defp belongs(%{tokens: true}, _), do: ["max_tokens"]
  defp belongs(%{after: nil}, keys), do: keys
  defp belongs(%{after: key} = n, keys), do: if(fits?(key, n), do: [key], else: [key | keys])

  # ---------------------------------------------------------------- the settings

  # "토큰" alone is not enough ("지하철 토큰 200개"): it needs a word for a
  # limit or a count, or a value it is set to ("토큰을 500으로").
  defp name_temperature,
    do: ~r/temperature|\btemp\b|온도|템퍼러[처쳐]|템퍼레이[처쳐]|템퍼레[처쳐]|창의|무작위|랜덤|random|creativ/iu

  defp name_max_tokens,
    do:
      ~r/max[_ ]?tokens?|최대\s*토큰|맥스\s*토큰|\d\s*토큰|\d[\s-]*tokens?\b|길이|length|짧게|길게|shorter|longer|\bmax(?:imum)?[\s_-]*(?:(?:number|count)\s+of\s+)?(?:(?:output|response|answer|reply|completion|new)[\s_-]*)?tokens?\b|\btokens?[\s_-]*(?:limit|cap|count|budget|max|maximum|ceiling)\b|\b(?:answer|reply|response|output|completion)[\s_-]*(?:limit|cap|size|tokens?)\b|\btokens?\s*(?:to|at|=|:)\s*\d|토큰\s*(?:의\s*)?(?:수|개수|갯수|제한|한도|상한|한계|최대|리[밋미]트?)|토큰(?:은|을|만|도)?\s*\d+\s*개?\s*(?:으로|로|까지|이하)|(?:답변?|응답|대답|출력)\s*(?:의\s*)?(?:최대\s*)?(?:토큰|분량|한도|상한|제한)/iu

  # The same words about something else: a credential ("관리 토큰 제한"), the
  # weather, an oven, a skirt.
  defp other_token,
    do:
      ~r/(?:관리자?|인증|접속|접근|보안|액세스|세션|로그인|\b(?:admin|api|access|auth|refresh|session|login|bearer|security))[\s_-]*(?:토큰|tokens?)/iu

  defp other_temperature,
    do:
      ~r/(?:에어컨|보일러|히터|난방|오븐|실내|실외|방\s?안|물|욕조|냉장고|체온|날씨|바깥|기온|오늘|내일)\s*(?:의\s*)?(?:낮\s*|밤\s*|최고\s*|최저\s*)?온도|\b(?:oven|room|water|outside|outdoor|body|fridge|air|cpu|gpu)\s+temp(?:erature)?\b/iu

  defp other_length,
    do: ~r/(?:문장|문단|글|제목|이름|파일|영상|치마|바지|소매|머리|책상|케이블|시간|거리)\s*(?:의\s*)?길이/u

  defp named(text) do
    text = Enum.reduce([other_token(), other_temperature(), other_length()], text, &String.replace(&2, &1, " "))

    for {key, re} <- [{"temperature", name_temperature()}, {"max_tokens", name_max_tokens()}],
        Regex.match?(re, text),
        do: key
  end

  # A word for a change to a setting, when no number is given: "낮춰 줄래?",
  # "make it more random", "답은 짧게".
  defp change,
    do:
      ~r/바꾸|바꿔|바꿀|변경|올려|올리|올릴|높여|높이|높일|낮춰|낮추|낮출|내려|내리|내릴|늘려|늘리|늘릴|늘여|줄여|줄이|줄일|키워|키우|맞춰|맞추|조정|조절|설정해|세팅|짧게|길게|최대로|최소로|기본\s*값?\s*으로|더\s|덜\s|높게|낮게|많이|적게|\b(?:set|change|raise|rais|increas|lower|decreas|reduc|adjust|turn|make|mak|bump|crank|drop|bring|put|cut|cap|limit|use|go|give|allow|let|more|less|higher|shorter|longer|up|down)(?:e|es|ing)?\b/iu

  # ---------------------------------------------------------------------- undo

  # The strong words say it alone; the weak ones ("취소", "go back") only
  # next to a word for a setting or a change; the loose ones are enough when
  # the model called the revert itself.
  defp undo_strong,
    do: ~r/되돌|원래\s*대로|원상\s*복구|복구|복원|롤백|\bundo\b|\brevert|\broll(?:ing)?\s*(?:(?:it|that|this|them)\s+)?back\b|\brollback\b/iu

  defp undo_weak,
    do:
      ~r/취소|이전|전으로|돌려\s*(?:놔|놓|줘|주)|\bcancel|\bgo\s+back\b|\brestore|\bprevious|\btake\s+back\b|\bput\s+(?:it|them|that|the\s+\w+)\s+back\b/iu

  defp undo_about,
    do:
      ~r/설정|변경|바꾼|바꿨|바뀐|기본\s*값|temperature|\btemp\b|온도|max[_ ]?tokens?|토큰|길이|setting|change|default|length/iu

  defp undo_loose,
    do:
      ~r/돌려\s*(?:놔|놓|줘|주)|돌아가|(?:방금|아까|직전|마지막|이거|그거).{0,20}취소|이전\s*(?:걸|거|것|값|상태)|(?:전|원래|처음|아까|직전)\s*(?:값|걸|거|것|상태|설정)|없(?:던|었던)\s*(?:걸|일|거)|무르|물러|(?<![가-힣])도로\s|철회|\b(?:go|put|chang|tak|bring|switch|turn|get|set|mov)\w*\s.{0,30}\bback\b|\bback\s+to\b|\brestor|\breset\b|\boriginal|\bcancel\s+(?:it|that|the\s+last)|\breverse\b|\bbefore\b|\bused\s+to\b/iu

  # An undo of something that is not a setting of this machine.
  defp undo_other,
    do:
      ~r/\b(?:git|vim|commit|excel|photoshop|subscription|order|reservation|booking|appointment|meeting|flight|photos?|files?)\b|커밋|엑셀|포토샵|예약|주문|결제|환불|구독|회의|약속|사진|파일|시간|(?<![가-힣])돈|한글\s*문서/iu

  # ------------------------------------------------------------- the live text

  # One form for the same character: full-width digits, curly quotes.
  defp plain(words) do
    # "1½" would become "11/2".
    words = String.replace(words, ["½", "¼", "¾"], &(" " <> %{"½" => "1/2", "¼" => "1/4", "¾" => "3/4"}[&1]))

    (:unicode.characters_to_nfkc_binary(words) |> then(&if(is_binary(&1), do: &1, else: words)))
    |> String.replace(["’", "‘"], "'")
    |> String.replace(["“", "”", "「", "」", "«", "»"], "\"")
  end

  # Words in quotation marks are somebody else's, unless they are all there
  # is or just a name ("temperature").
  defp unquote_others(text) do
    if Regex.match?(~r/\A\s*"[^"]*"\s*\z/u, text),
      do: text,
      else: String.replace(text, ~r/"[^"\n]{8,}"/u, " \"…\" ")
  end

  defp reported?(s),
    do:
      Regex.match?(
        ~r/(?:다더라|다던데|라던데|[으하꾸리추]래요?|(?:[했었았였랐한된]|꿨|렸|췄)대요?)[\s.!~]*$|[다라자]고\s*(?:하(?:던|셨|더|시|는\s*데)|했(?:는데|어|대)|들었|그러)|"…"\s*라고|\b(?<!\bi )(?:said|says|told\s+me)\b/iu,
        s
      )

  # "… 아니다 됐어", "never mind": everything before it is off. A correction
  # ("아니 잠깐, 0.9로", "sorry, I meant 1.2") only if a number follows.
  defp taken_back(text) do
    text
    |> after_last(~r/\bnever\s*mind\b|\bnvm\b|\bforget\s+(?:it|that|about\s+it)\b|\bleave\s+it(?=[\s.!]*$)|(?:^|[\s,.!?…])(?:아니다|아냐|아니야|됐어|됐다|됐습니다)(?![가-힣?])/iu, fn _ -> true end)
    |> after_last(~r/\bno\s+wait\b|\bwait\b|\bi\s+me(?:an|ant)\b|\bsorry\b|\bactually\b|\bscratch\s+that\b|잠깐만?|아니\s/iu, fn rest -> rest =~ ~r/\d/ end)
  end

  defp after_last(text, re, ok?) do
    case re |> Regex.scan(text, return: :index) |> List.last() do
      [{at, len} | _] ->
        rest = binary_part(text, at + len, byte_size(text) - at - len)
        if ok?.(rest), do: rest, else: text

      _ ->
        text
    end
  end

  # A question that is not a request put as one.
  defp only_asked?(s) do
    asks_about =
      ~r/\bhow\s+(?:do|does|did|to|can|could|would|should|is|many|far|long|high|low|much)\b|\bwhat\b(?!\s+(?:it|they|i|we)\s+(?:was|were|had))|\b(?:tell|show|teach)\s+me\b|\bexplain|\bdifference\b|\bis\s+there\b|\bwhether\b|\bwonder\w*\s+(?:if|what|how|why)\s+(?!you\b)|\bcurious\b|어떻게|어떡|방법|왜\s|언제|궁금|얼마|어디까지|어느|몇\s|몇이|몇으|뭐|뭔|뭘|무슨|무엇|는지|은지|을지|차이|알려|설명|가르쳐|추천|괜찮|어때/iu

    asks =
      ~r/\?|(?:나요|가요|까|까요|냐|인가|건가|려나)[\s~.!]*$|면\s[^,]{1,30}(?:나|니)[\s~.!]*$|^\W*(?:(?:and|but|so|then|hey|ok|okay)\W+)*(?:can|could|may|might|should|shall|is|are|do|does|did|will|would|has|have|was|why|when|where|which|who)\b|(?:^|[,;]\s*|\b(?:and|but|so|then)\s+)(?:can|could|may|might|should|shall|is|are|do|does|did|will|would)\s+(?:i|it|this|that|there|the|an?|my)\b/iu

    cond do
      # Ends as an order, whatever comes before: "왜 이리 높지 0.3으로 낮춰 줘".
      Regex.match?(~r/(?<!알려|설명해|가르쳐|말해|보여|추천해|찾아|써|알려\s|설명해\s|가르쳐\s|말해\s|보여\s|추천해\s|찾아\s|써\s)\s?(?:줘|줘요|주라|주세요|주십시오)[\s.!~ㅠㅋㅎ^]*$/u, s) -> false
      # "바꾸고 결과 알려 줘": the change is asked for all the same.
      Regex.match?(~r/(?:바꾸|올리|낮추|내리|늘리|줄이|맞추|되돌리|하)고\s+(?!나면|나서|싶)[^?]{0,60}(?:알려|설명해|말해|보여)\s?(?:줘|주)/u, s) -> false
      Regex.match?(asks_about, s) -> true
      Regex.match?(asks, s) -> not Regex.match?(polite(), s)
      true -> false
    end
  end

  # A request in the form of a question.
  defp polite,
    do:
      ~r/(?:줄래|주실래|주시겠|주겠|줄\s*수\s*(?:있|없)|주실\s*수\s*(?:있|없)|줘(?!도|야)|주세|(?:주|주시)면\s*(?:안|좋|고맙|감사)|부탁|면\s*안\s*(?:돼|되|될)|놔(?!도|야))|\d\s*(?:으로|로)\s*\S{1,5}\s*수\s*있|\b(?:can|could|would|will|can't|couldn't|won't)\s+(?:you|u|we)\b|\bplease\b|\bpls\b|\bmind\s+\w+ing\b|\bhow\s+about\b|\bif\s+you\s+could\b|\bwhy\s+(?:not|don't\s+(?:you|we))\b|\blet's\b|^\W*(?:(?:oh|ok|okay|hey|oops|just|now|no|nah|so|then)\W+)*(?:undo|revert|roll|go\s+back|cancel|restore|put|set|change|make|lower|raise|increase|decrease|reduce|bump|drop|turn|use)\b/iu

  # The clauses of a sentence that neither forbid something nor keep it as
  # it is, without the old values ("0.8 말고", "from 0.8", "0.8은 너무 높아").
  defp allowed(sentence) do
    # A forbidden "안 돼?" is a polite question ("되돌리면 안 돼?").
    asking = Regex.match?(~r/\?|(?:까|까요|나요)[\s~.!]*$/u, sentence)

    sentence
    |> String.replace(old_value(), " ")
    |> String.split(
      ~r/(?<=[,;:])\s+|(?<=(?<![자라다])고|서|며|데|줘|싫어|니까|으니|지만|다가|음에|말고)\s+(?!싶|나면|나서|있)|\s+(?=(?:and|but|so|then|just|without)\b)/iu,
      trim: true
    )
    |> Enum.reject(&(forbids?(&1) or (not asking and Regex.match?(~r/면\s*(?:절대로?\s*)?안\s*(?:돼|된|됩|되)/u, &1))))
    |> Enum.join(" ")
  end

  defp old_value do
    n = "\\d+(?:\\.\\d+)?"

    ~r/#{n}\s*(?:토큰|개)?\s*(?:말고|말구|에서\s+(?!#{n}\s*사이)|(?:은|는|이|가)?\s*(?:너무|좀\s*(?:높|낮|길|짧)))|(?:\binstead\s+of|\brather\s+than|\bfrom|\bnot|\bcurrently|\bbeen|\bwas)\s+(?:at\s+)?#{n}|\b#{n}\s+(?:is|was|feels|seems)\b|#{n}\s*(?:으로|로)\s*(?:돼|되어|설정돼|설정되어|맞춰져|잡혀)|#{n}\s*(?:인데|이었|였)/iu
  end

  defp forbids?(c) do
    # A limit put as a ban ("200 토큰 넘기지 마", "never exceed 200") is a value.
    not Regex.match?(~r/\d.{0,20}(?:넘|초과)|\b(?:exceed|go\s+(?:over|above|past|beyond)|more\s+than|longer\s+than)\s+\d/iu, c) and
      (Regex.match?(
        ~r/(?:지(?:는|도|를|좀)?|진)\s*(?:마(?!음|침|저|지막|다)|말|않(?:아도|았으면|을래|을게|기로|는\s*게|습니다|아요?[\s.!~]*$))|말고\s*$|안\s*\S{1,6}도\s*(?:돼|되|됩|괜찮|상관)|안\s*(?:되돌려|바꿔|올려|낮춰|내려|늘려|줄여|건드려|바꿀|올릴|낮출|되돌릴)(?!\s*(?:줘|주))|(?:필요|생각|이유|마음)(?:까진|까지는|은|는|이|가|도)?\s*(?:전혀\s*|아직\s*)?없|(?:기|[은는이가])(?:는|가)?\s*(?:정말\s*)?싫|(?:라는|달라는|자는)\s*(?:거|것|게|건|말|뜻)[은는이]?\s*아니|금지|나중에|안\s*(?:할|해)(?!\s*(?:줘|주|줄))|려다|려고\s*했|까\s*(?:했|하다|싶었|말까|고민)|그대로|그냥\s*(?:둬|두|놔|냅)|이대로|유지|놔\s*둬|냅\s*둬|내버려/u,
        c
      ) or
      Regex.match?(
        ~r/(?<!why )\b(?:don't|dont|do\s+not|never|no\s+need|needn't|shouldn't|mustn't|without|avoid|refrain|stop)\b(?!\s+(?:like|love|mind|know|understand|trust|care|enjoy)\b)|\bnot\s+(?:to|asking|going|trying|change|touch|undo|revert|yet)\b|(?:instead\s+of|rather\s+than)\s+\w+ing|\b(?:leave|keep)\b.{0,60}\b(?:alone|as\s+(?:is|it|they|before)|unchanged|the\s+same|the\s+way|where|at)\b|\b(?:leave|keep)\s+(?:it|them|that|this)\b(?!\s+(?:under|below|to|within))|\bno\s+(?:undo|reverts?|rollbacks?|changes?)\b|\bwas\s+(?:going|about)\s+to\b|\bthought\s+(?:about|of)\b|\bconsidered\b|\bunder\s+no\b|\bhold\s+off\b|\bno(?:body|\s+one)\b|\bstays?\s+(?:at|the\s+same|as)\b|\balmost\b/iu,
        c
      ))
  end

  # ------------------------------------------------------------------- numbers

  # The numbers of a text (digits already, see `digits/1`), each with what
  # stands around it: `target` (it is what something is set *to*), `unit` (it
  # counts something else), `tokens`, `after` (the setting named before it).
  @doc false
  def numbers(text) do
    names =
      for {key, re} <- [{"temperature", name_temperature()}, {"max_tokens", name_word()}],
          [{at, _} | _] <- Regex.scan(re, text, return: :index),
          do: {at, key}

    names = Enum.sort(names)

    ~r/(?<![0-9A-Za-z._])(-?)(\d+(?:\.\d+)?|\.\d+)(?!\d|\.\d)(?!(?!tokens?\b)[A-Za-z_])/u
    |> Regex.scan(text, return: :index)
    |> Enum.map_reduce({names, nil}, fn [{at, len}, {_, neg}, {n_at, n_len}], {names, last} ->
      {before, names} = Enum.split_while(names, fn {i, _} -> i < at end)
      last = if before == [], do: last, else: before |> List.last() |> elem(1)
      {n, _} = Float.parse("0" <> binary_part(text, n_at, n_len))
      rest = part(text, at + len, 40)
      front = part(text, max(at - 16, 0), min(at, 16))
      # A minus sign only where no range or word precedes it.
      n = if neg == 1, do: -n, else: n

      {%{
         n: n,
         after: last,
         tokens: rest =~ ~r/\A[\s-]*(?:토큰|tokens?\b)/iu,
         unit:
           rest =~
             ~r/\A\s*(?:%|°|퍼센트|프로|배|문장|줄|문단|초|센티|cm|미터|킬로|kg|원|시간|분|번|시(?![가-힣])|월|일(?![가-힣])|년|명|살|times\b|x\b|sentences?\b|lines?\b|paragraphs?\b|minutes?\b|hours?\b|percent\b|kids?\b|people\b|degrees\b)/iu,
         target:
           rest =~ ~r/\A\s*(?:토큰|개|자|글자|도|tokens?)?\s*(?:정도|쯤)?\s*(?:으로|로|까지|이하|이면)/iu or
             front =~ ~r/(?:\bto|\bat|\bof|\bbe|\buse|\bwith|\bwant|\bas|=|:|>|→)\s*(?:about\s+|around\s+)?\z/iu
       }, {names, last}}
    end)
    |> elem(0)
    # "3시 회의 전에", "my 2 kids": not about a setting, unless it is all there is.
    |> narrow(&(not &1.unit))
  end

  defp name_word, do: ~r/max|토큰|tokens?\b|길이|length|분량|답변?|응답|출력|reply|replies|answers?|output/iu

  # A piece of the text by bytes, without half a character at its ends.
  defp part(text, at, len) do
    text
    |> binary_part(at, min(len, byte_size(text) - at))
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  # A number said in a way that needs arithmetic or a guess.
  defp unclear,
    do:
      ~r/(?:몇|수)\s?(?:십|백|천)|(?:두|세|네|\d)\s?배(?![가-힣]{2})|절반|반으로|\bdoubl|\btripl|\btwice\s+(?:the|as)\b|\bhal(?:f|ve)\b|\bby\s+\d|\d\s?(?:만큼|더\s|씩)|\d\s?만\s*(?:더\s*)?(?:올|높|낮|내|늘|줄)|\d\s*사이|\bbetween\s+\d|\d\s*(?:이?나|아니면|\bor(?:\s+maybe)?)\s*\d|\d\s+(?:more|less|higher|lower)\b|\band\s+(?:a|one|two|three)\s+(?:bit|little|third|quarter|fifth|sixth|eighth|tenth)s?\b|(?<![\d.\/])\d\/\d(?![\d\/])|\b(?:one|two|three|four|five|zero)\s+or\s+\d|\d\s+or\s+(?:maybe\s+)?(?:one|two|three|four|five|zero)\b/iu

  @ko_digits %{"영" => 0, "공" => 0, "제로" => 0, "일" => 1, "이" => 2, "삼" => 3, "사" => 4, "오" => 5, "육" => 6, "칠" => 7, "팔" => 8, "구" => 9}
  @ko_units %{"십" => 10, "백" => 100, "천" => 1000, "만" => 10_000}
  @en_words %{
    "zero" => 0, "oh" => 0, "one" => 1, "two" => 2, "three" => 3, "four" => 4, "five" => 5, "six" => 6,
    "seven" => 7, "eight" => 8, "nine" => 9, "ten" => 10, "eleven" => 11, "twelve" => 12, "thirteen" => 13,
    "fourteen" => 14, "fifteen" => 15, "sixteen" => 16, "seventeen" => 17, "eighteen" => 18, "nineteen" => 19,
    "twenty" => 20, "thirty" => 30, "forty" => 40, "fifty" => 50, "sixty" => 60, "seventy" => 70,
    "eighty" => 80, "ninety" => 90, "a" => 1
  }

  @doc "The text with every number it can read written in digits."
  def digits(text) do
    # What may follow a number spelled in Hangul; "천천히" and "이만" are words.
    tail = "(?=\\s*(?:토큰|개|자|글자|으로|로|까지|이하|정도|쯤|에서|말고|말구|만|은|는|이면|인|에|도|$|[\\s,.!?~]))"

    text
    # 1,200
    |> replace(~r/(?<![\d.,])\d{1,3}(?:,\d{3})+(?![\d,])/u, &String.replace(&1, ",", ""))
    # 영점육, 0점6, 일 점 이, 쩜오
    |> replace(
      ~r/(?<![가-힣\d])(?:(?:영|공|제로|일|이|\d)\s?[점쩜]|쩜)\s?[영공일이삼사오육칠팔구\d]{1,4}#{tail}/u,
      fn s ->
        [whole, frac] = Regex.split(~r/\s?[점쩜]\s?/u, s, parts: 2)
        "#{ko_digits(whole)}.#{ko_digits(frac)}"
      end
    )
    # 2천, 1천5백, 천오백, 이백오십육, 2천500
    |> replace(
      ~r/(?<![가-힣\w.])(?:\d{1,4}(?:\.\d)?|[일이삼사오육칠팔구])?\s?[십백천](?:\s?(?:\d|[일이삼사오육칠팔구])?[십백천]){0,3}\s?(?:\d{1,3}|[일이삼사오육칠팔구])?#{tail}/u,
      &ko_number/1
    )
    # 온도를 일로, 제로로 해 줘
    |> replace(
      ~r/(?:온도|temperature|토큰|값)(?:를|을|는|은|만)?\s*\K(?:영|공|제로|일|이|삼|사)(?=(?:으로|로)\s*(?:해|하|바꿔|맞춰|내려|올려|낮춰|설정|세팅|부탁|가|$|[.!]))/u,
      &ko_digits/1
    )
    # 0,5
    |> replace(~r/(?<![\d.,])0,\d{1,2}(?![\d,])/u, &String.replace(&1, ",", "."))
    # 1만: too many, but a number
    |> replace(~r/(?<![가-힣\w.])(?:\d{1,2}|일)?만(?=\s*(?:토큰|개|으로))/u, fn s ->
      n = s |> String.replace("만", "") |> ko_digits()
      "#{if n == "", do: 1, else: n}0000"
    end)
    # 2k, 1.5k
    |> replace(~r/(?<![\w.])\d{1,3}(?:\.\d{1,3})?\s?k\b/iu, fn s ->
      {n, _} = Float.parse(s)
      whole(n * 1000)
    end)
    |> halves()
    |> english()
  end

  # one and a half, 1 and a half, one-and-three-quarters, 1 1/2, "one and a
  # half thousand". Half of something ("a half", "half of that") stays words,
  # and is unclear.
  defp halves(text) do
    word = @en_words |> Map.drop(["a", "oh"]) |> Map.keys() |> Enum.join("|")
    num = "(?:\\d{1,4}|(?:(?:#{word}|hundred|thousand)[\\s-]+){0,5}(?:#{word}|hundred|thousand))"
    part = "(?:and|&)[\\s-]+(?:(?:an?|one)[\\s-]+)?(?:half|quarter)|(?:and|&)[\\s-]+three[\\s-]+quarters|1/2|1/4|3/4"

    Regex.replace(
      ~r/(?<![\w.\/-])(?<!\bpoint )(#{num})[\s-]+(#{part})(?![\w\/])(?:\s+(hundred|thousand)\b)?/iu,
      text,
      fn _, n, part, times ->
        words = n |> String.downcase() |> String.split(~r/[\s-]+/, trim: true)
        more = if part =~ ~r/three|3/i, do: 0.75, else: if(part =~ ~r/half|2/i, do: 0.5, else: 0.25)
        whole((en_whole(words) + more) * %{"" => 1, "hundred" => 100, "thousand" => 1000}[String.downcase(times)])
      end
    )
  end

  defp replace(text, re, f), do: Regex.replace(re, text, fn s -> keep_space(s, f) end)

  # The pattern may take in the space before a unit; it stays.
  defp keep_space(s, f) do
    t = String.trim_leading(s)
    String.duplicate(" ", String.length(s) - String.length(t)) <> f.(String.trim(t)) <>
      if(t != String.trim_trailing(t), do: " ", else: "")
  end

  defp ko_digits("제로"), do: "0"
  defp ko_digits(s), do: s |> String.graphemes() |> Enum.map_join(&to_string(Map.get(@ko_digits, &1, &1)))

  defp ko_number(s) do
    {sum, n} =
      ~r/\d+(?:\.\d+)?|[가-힣]/u
      |> Regex.scan(s)
      |> Enum.reduce({0, nil}, fn [t], {sum, n} ->
        case @ko_units do
          %{^t => unit} -> {sum + (n || 1) * unit, nil}
          _ -> {sum, @ko_digits[t] || elem(Float.parse(t), 0)}
        end
      end)

    whole(sum + (n || 0))
  end

  # five hundred, two thousand forty eight, zero point three, a hundred. A
  # lone small word ("one of them") only after "to".
  defp english(text) do
    word = @en_words |> Map.delete("a") |> Map.keys() |> Enum.join("|")
    num = "(?:#{word}|\\d{1,3}|a(?=\\s+(?:hundred|thousand)))"

    Regex.replace(
      ~r/(?<![\w.])(?:#{num}|(?<=\s)point)(?:[\s-]+(?:and\s+)?(?:#{word}|hundred|thousand|point|\d{1,3}(?=\s+(?:hundred|thousand)))){1,9}\b|(?<=\bto\s)(?:#{word})\b/iu,
      text,
      fn s ->
        words = s |> String.downcase() |> String.split(~r/[\s-]+/, trim: true) |> Enum.reject(&(&1 == "and"))
        en_number(words) || s
      end
    )
  end

  defp en_number(words) do
    case Enum.split_while(words, &(&1 != "point")) do
      {w, []} ->
        whole(en_whole(w))

      {w, ["point" | frac]} when frac != [] ->
        if Enum.all?(frac, &(@en_words[&1] != nil)),
          do: "#{whole(en_whole(w))}.#{Enum.map_join(frac, &to_string(@en_words[&1]))}"

      _ ->
        nil
    end
  end

  defp en_whole(words) do
    {sum, n} =
      Enum.reduce(words, {0, 0}, fn
        "hundred", {sum, n} -> {sum, max(n, 1) * 100}
        "thousand", {sum, n} -> {sum + max(n, 1) * 1000, 0}
        w, {sum, n} -> {sum, n + (@en_words[w] || String.to_integer(w))}
      end)

    sum + n
  end

  defp whole(n) when n == trunc(n), do: Integer.to_string(trunc(n))
  defp whole(n), do: to_string(n)
end
