defmodule LlmOs.RevertQuestion do
  @moduledoc """
  "네" to "되돌릴까요?" (docs/gates/m4-tool-change.md, item 754).

  When an answer of the model asks whether to undo the last settings change,
  `issue/4` records the question in `LlmOs.Control` and returns the line the
  machine ends the answer with: what a yes asks for, the values, a one-time
  code. `answer/2` looks at the next request: a bare yes right after that
  answer is good only if the machine's own record has the code, for this
  conversation and this caller. What the client sends as history finds the
  record and proves nothing. A yes asks for the approval card; it approves
  nothing.

  `messages` are the client's own, before the machine adds its hints.
  """
  alias LlmOs.{Asked, Control, Lang}

  @doc "`{:ok, line}` when `text` is such a question and is now on record, else `:none`."
  def issue(messages, text, caller, lang) when is_list(messages) and is_binary(text) do
    with true <- Asked.undo_question?(text),
         {:ok, before, after_, expect} <- Control.revert_preview(),
         true <- Asked.undo_question?(text, before, after_),
         code = code(),
         line = line(lang, LlmOs.Tools.describe(before, after_), code),
         said = %{"role" => "assistant", "content" => text <> gap() <> line},
         :ok <- Control.ask_revert(code, fingerprint(messages ++ [said]), caller, expect) do
      {:ok, line}
    else
      _ -> :none
    end
  end

  def issue(_, _, _, _), do: :none

  @doc """
  What a request's last message is: `{:verified, revert}` (a yes to a
  question on record, which is used up now; `revert` as in
  `Control.revert_preview/0`), `:unverified` (a yes to what looks like one)
  or `:pass` (anything else).
  """
  def answer(messages, caller) when is_list(messages) do
    with [%{"role" => "assistant"} = asked, %{"role" => "user"} = yes] <- Enum.take(messages, -2),
         true <- Asked.bare_yes?(text(yes)),
         said when is_binary(said) <- text(asked) do
      case split(said) do
        {_, code} ->
          case Control.take_revert(code, fingerprint(Enum.drop(messages, -1)), caller) do
            {:ok, before, after_, expect} -> {:verified, {before, after_, expect}}
            :error -> :unverified
          end

        nil ->
          if Asked.undo_question?(said), do: :unverified, else: :pass
      end
    else
      _ -> :pass
    end
  end

  def answer(_, _), do: :pass

  @doc "What goes between the model's text and the line."
  def gap, do: "\n\n"

  @doc "The messages as the model reads them: without the line at the end of `assistant` messages."
  def unline(messages) when is_list(messages) do
    Enum.map(messages, fn
      %{"role" => "assistant", "content" => c} = m when is_binary(c) ->
        %{m | "content" => cut(c)}

      %{"role" => "assistant", "content" => [_ | _] = parts} = m ->
        %{m | "content" => List.update_at(parts, -1, &cut_part/1)}

      m ->
        m
    end)
  end

  def unline(messages), do: messages

  defp cut_part(%{"type" => "text", "text" => t} = p) when is_binary(t), do: %{p | "text" => cut(t)}
  defp cut_part(p), do: p

  defp cut(text) do
    case split(text) do
      {own, _} -> own
      nil -> text
    end
  end

  # 40 random bits, in letters and digits that are not taken for each other.
  defp code, do: Base.encode32(:crypto.strong_rand_bytes(5))

  defp line(lang, values, code) do
    Lang.strings(lang)["revert_line"]
    |> String.replace("{values}", values)
    |> String.replace("{code}", code)
  end

  # `{the model's own text, code}` when the text ends with the line.
  defp split(text) do
    last = text |> String.split("\n") |> List.last()

    with true <- String.ends_with?(text, gap() <> last),
         code when is_binary(code) <- Enum.find_value(Lang.strings(), fn {_, t} -> code_of(last, t["revert_line"]) end) do
      {binary_part(text, 0, byte_size(text) - byte_size(gap() <> last)), code}
    else
      _ -> nil
    end
  end

  defp code_of(last, template) do
    [head, rest] = String.split(template, "{values}")
    [middle, tail] = String.split(rest, "{code}")
    re = "\\A#{Regex.escape(head)}.{1,200}#{Regex.escape(middle)}([A-Z2-7]{8})#{Regex.escape(tail)}\\z"
    with [_, code] <- Regex.run(Regex.compile!(re, "u"), last), do: code
  end

  # The conversation, `system` and `developer` messages left out: clients put
  # the time there. No other tidying, so an edited history does not match.
  defp fingerprint(messages) do
    kept = for m <- messages, not match?(%{"role" => r} when r in ["system", "developer"], m), do: plain(m)
    :crypto.hash(:sha256, :erlang.term_to_binary(kept, [:deterministic]))
  end

  defp plain(%{} = m) do
    more = for k <- ["name", "tool_call_id", "tool_calls"], m[k] not in [nil, "", []], do: {k, m[k]}
    {m["role"], text(m) || m["content"], more}
  end

  defp plain(m), do: m

  # Content that is one text, as a string or as one part.
  defp text(%{"content" => c}) when is_binary(c), do: c

  defp text(%{"content" => [%{"type" => "text", "text" => t} = p]}) when is_binary(t) and map_size(p) == 2,
    do: t

  defp text(_), do: nil
end
