defmodule LlmOs.Pressure.Window do
  @moduledoc """
  The `sliding_window` policy (docs/memory-pressure.ko.md 6절) on a chat
  turn's messages: drop the oldest conversation messages until the prompt
  fits the ceiling.

  Never dropped: the leading system messages (with the tool definitions they
  carry, the protected prefix) and the newest message (the question this
  turn answers). Whole messages are dropped, oldest first, so what the model
  still sees is the end of the conversation exactly as it was said.

  Pure: the caller passes `render` (messages -> `{:ok, prompt}`) and
  `count` (prompt -> tokens), so the tests run without the NIF.
  """

  @policy "sliding_window"

  @doc "The policy names this Engine knows."
  def policies, do: [@policy]

  @doc """
  What the ceiling `target` would do to `messages`, for `LlmOs.Pressure.Gate.safe_point/5`:
  `:unsupported`, `{:nothing, tokens}` or `{:drop, plan}`. Drops nothing itself.
  """
  def plan(messages, target, policies, render, count) do
    if @policy in policies do
      do_plan(messages, target, render, count)
    else
      :unsupported
    end
  end

  defp do_plan(messages, target, render, count) do
    {:ok, full} = render.(messages)
    before = count.(full)

    {head, middle, last} = split(messages)

    cond do
      before <= target or middle == [] ->
        {:nothing, before}

      true ->
        # The fewest dropped messages that fit (binary search: the count
        # only falls as more is dropped), else all of the middle.
        n = length(middle)
        tokens_with = fn k -> count.(prompt(head, Enum.drop(middle, k), last, render)) end
        k = least(1, n, fn k -> tokens_with.(k) <= target end)
        p = prompt(head, Enum.drop(middle, k), last, render)
        after_ = count.(p)

        {:drop,
         %{
           policy: @policy,
           before: before,
           after: after_,
           dropped: max(before - after_, 0),
           messages_dropped: k,
           prompt: p,
           reason: if(after_ <= target, do: nil, else: "protected_prefix")
         }}
    end
  end

  # Leading system messages | the rest but the last | the last.
  defp split(messages) do
    {head, rest} = Enum.split_while(messages, &match?(%{"role" => "system"}, &1))

    case rest do
      [] -> {head, [], []}
      _ -> {head, Enum.drop(rest, -1), [List.last(rest)]}
    end
  end

  defp prompt(head, middle, last, render) do
    {:ok, p} = render.(head ++ middle ++ last)
    p
  end

  # Smallest k in lo..hi with ok?(k), or hi when none.
  defp least(lo, hi, _ok?) when lo >= hi, do: hi

  defp least(lo, hi, ok?) do
    mid = div(lo + hi, 2)
    if ok?.(mid), do: least(lo, mid, ok?), else: least(mid + 1, hi, ok?)
  end
end
