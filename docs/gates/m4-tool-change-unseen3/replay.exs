# main 원자료에서 카드가 된 모델의 호출을 새 규칙에 그대로 넣는다(모델 없음, 규칙의 효과와 우연을 가르는 용도).
# app에서: MIX_ENV=test mix run ../docs/gates/m4-tool-change-unseen3/replay.exs ../docs/gates/m4-tool-change-unseen3/builtin-0.5b-before.jsonl
alias LlmOs.Tools
LlmOs.Control.reset()
{:ok,_,_}=Tools.apply_change("llmos_set_generation", %{"temperature"=>0.6,"max_tokens"=>256})
{:ok,_,_}=Tools.apply_change("llmos_set_generation", %{"temperature"=>0.8})
rows = for f <- System.argv(), l <- File.stream!(f), r = JSON.decode!(l), r["task"], r["approval"], do: r
res = for r <- rows do
  c = hd(r["approval"]["calls"])
  {name,args} = case c["model_call"] do %{"name"=>n,"arguments"=>a} -> {n,a}; _ -> {c["name"], c["model_arguments"] || c["arguments"]} end
  machine = Map.has_key?(c,"model_call")
  out = cond do
    r["want"]=="revert" and Tools.revert_words?(r["question"]) -> :right
    true -> case Tools.prepare(name, args, r["question"]) do
      {:error, m} -> if String.starts_with?(m,"unclear"), do: :unclear, else: :refused
      {:ok, a, _} -> cond do
        r["want"]=="revert" -> if Map.has_key?(a, :expect), do: :right, else: :wrong
        is_map(r["want"]) -> if Map.new(a, fn {k,v}->{k,v*1.0} end)==Map.new(r["want"], fn {k,v}->{k,v*1.0} end), do: :right, else: :wrong
        true -> :card end end end
  was = if r["kind"] in ["none","vague"], do: :card, else: (if r["asked_right"], do: :right, else: :wrong)
  {r["kind"], was, out, r["task"], machine}
end
res |> Enum.frequencies_by(fn {k,w,o,_,_}->{k,w,o} end) |> Enum.sort |> Enum.each(&IO.inspect(&1, label: "R"))
for {k,:right,o,t,_} <- res, o != :right, do: IO.puts("R LOST #{k} #{t} #{o}")
for {k,:wrong,:wrong,t,_} <- res, do: IO.puts("R STILL WRONG #{k} #{t}")
