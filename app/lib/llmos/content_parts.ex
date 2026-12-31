defmodule LlmOs.ContentParts do
  @moduledoc """
  What the built-in engine does with the content parts of a chat request
  that it cannot read: everything but `text`. It never drops one without a
  word (specs/openapi/llmos.v1.yaml, `POST /v1/chat/completions`).

    * In the current turn (the last `user` message and what follows it; the
      whole request when there is none) such a part refuses the request:
      `check/1`.
    * In an earlier message the model reads a short note in its place:
      `note/1`. The person is told too, whatever the model says: the
      machine ends the answer with a line of its own (`line/2`), and takes
      that line out again when the answer comes back as history
      (`unline/1`).

  A malformed part is an error in every message. Neither the error nor the
  note repeats anything the client sent: no URL, data, file name or unknown
  type name. Gateway mode uses none of this: the upstream gets the parts.
  """
  @code "unsupported_content_part"

  @doc """
  `:ok`, or the error of the request: `{:error, message, param, code}` for an
  unreadable part in the current turn (the first one), `{:error, message}`
  for a malformed part or an empty array anywhere.

  Only the parts are looked at. What else is wrong with `messages` is
  reported by `LlmOs.ChatTemplate`.
  """
  def check(messages) when is_list(messages) do
    indexed = Enum.with_index(messages)
    current = Enum.drop(indexed, current_turn(messages))

    case Enum.find_value(current, &unreadable/1) do
      nil -> if Enum.any?(messages, &malformed?/1), do: malformed(), else: :ok
      {kind, i, j} -> unsupported(kind, i, j)
    end
  end

  def check(_), do: :ok

  @doc """
  The messages with each unreadable part replaced by its note, a `text`
  part. After `check/1` only earlier messages have any.

  Done after `LlmOs.Lang` has looked at the messages: the note is not the
  person's words.
  """
  def note(messages) when is_list(messages) do
    Enum.map(messages, fn
      %{"content" => parts} = m when is_list(parts) ->
        %{m | "content" => Enum.map(parts, &note_part/1)}

      m ->
        m
    end)
  end

  def note(messages), do: messages

  @doc """
  The kinds of the unreadable parts, each once, in the order they first
  appear: `["image", "file"]`. After `check/1` only earlier messages have any.
  """
  def kinds(messages) when is_list(messages) do
    for(%{"content" => parts} when is_list(parts) <- messages, p <- parts, k = kind(p), do: kind_name(k))
    |> Enum.uniq()
  end

  def kinds(_), do: []

  @doc "The machine's line about `kinds`, in the language of the answer."
  def line(kinds, lang) do
    t = LlmOs.Lang.strings(lang)
    String.replace(t["unread_line"], "{kinds}", Enum.map_join(kinds, ", ", &t["unread_" <> &1]))
  end

  @doc "What goes between the model's text and `line/2`."
  def gap, do: "\n\n"

  @doc """
  The messages without the machine's line at the end of `assistant`
  messages: what is left is the model's own text, so the model never reads
  the line (and does not copy it), and the engine's cached prefix of the
  conversation holds. Only a line exactly as `line/2` writes it, in any
  language and one per message, as an answer never has more.
  """
  def unline(messages) when is_list(messages) do
    Enum.map(messages, fn
      %{"role" => "assistant", "content" => text} = m when is_binary(text) ->
        %{m | "content" => cut(text)}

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
    last = text |> String.split("\n") |> List.last()

    if String.ends_with?(text, gap() <> last) and Enum.any?(LlmOs.Lang.strings(), fn {lang, _} -> line?(last, lang) end),
      do: binary_part(text, 0, byte_size(text) - byte_size(gap() <> last)),
      else: text
  end

  # Read the kinds back out of the line, then see whether they make it.
  defp line?(s, lang) do
    t = LlmOs.Lang.strings(lang)
    [head, tail] = String.split(t["unread_line"], "{kinds}")
    names = Map.new(~w(image audio file content), &{t["unread_" <> &1], &1})

    if String.starts_with?(s, head) and String.ends_with?(s, tail) do
      kinds =
        s
        |> String.replace_prefix(head, "")
        |> String.replace_suffix(tail, "")
        |> String.split(", ")
        |> Enum.map(&names[&1])

      nil not in kinds and kinds == Enum.uniq(kinds) and s == line(kinds, lang)
    else
      false
    end
  end

  # The index of the last user message; 0 (all of them) when there is none.
  defp current_turn(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reduce(0, fn
      {%{"role" => "user"}, i}, _ -> i
      _, i -> i
    end)
  end

  defp unreadable({%{"content" => parts}, i}) when is_list(parts) do
    parts
    |> Enum.with_index()
    |> Enum.find_value(fn {p, j} -> if kind = kind(p), do: {kind, i, j} end)
  end

  defp unreadable(_), do: nil

  # nil: a text part, or malformed.
  defp kind(%{"type" => "text"}), do: nil
  defp kind(%{"type" => "image_url"}), do: :image
  defp kind(%{"type" => "input_audio"}), do: :audio
  defp kind(%{"type" => "file"}), do: :file
  defp kind(%{"type" => t}) when is_binary(t), do: :other
  defp kind(_), do: nil

  defp kind_name(:other), do: "content"
  defp kind_name(k), do: Atom.to_string(k)

  defp malformed?(%{"content" => []}), do: true

  defp malformed?(%{"content" => parts}) when is_list(parts) do
    Enum.any?(parts, fn
      %{"type" => "text", "text" => t} when is_binary(t) -> false
      p -> kind(p) == nil
    end)
  end

  defp malformed?(_), do: false

  defp malformed do
    {:error,
     "message content must be text or a non-empty array of parts, each with a type, " <>
       "and a text part with its text"}
  end

  defp unsupported(kind, i, j) do
    at = "messages.[#{i}].content.[#{j}]"

    {what, part} =
      case kind do
        :image -> {"image input", "image_url part"}
        :audio -> {"audio input", "input_audio part"}
        :file -> {"file input", "file part"}
        :other -> {"this kind of content", "part"}
      end

    {:error,
     "This model does not support #{what}: it reads text only, and nothing was answered. " <>
       "Remove the #{part} (#{at}).", at <> ".type", @code}
  end

  defp note_part(part) do
    case kind(part) do
      nil -> part
      kind -> %{"type" => "text", "text" => note_text(kind)}
    end
  end

  # Fixed texts: the same part is the same tokens in every request, so the
  # engine's cached prefix of the conversation holds.
  defp note_text(:image), do: "[An image was here. This model could not read it.]"
  defp note_text(:audio), do: "[Audio was here. This model could not read it.]"
  defp note_text(:file), do: "[A file was here. This model could not read it.]"
  defp note_text(:other), do: "[Content was here. This model could not read it.]"
end
