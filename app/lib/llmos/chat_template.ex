defmodule LlmOs.ChatTemplate do
  @moduledoc """
  ChatML, the prompt format of Qwen2/Qwen2.5 instruct models:

      <|im_start|>system
      ...<|im_end|>
      <|im_start|>user
      ...<|im_end|>
      <|im_start|>assistant

  With `tools`, the format is the one Qwen2.5's own chat template produces
  (Hermes style): the definitions go at the end of the system turn inside
  `<tools></tools>`, the model answers with `<tool_call>{json}</tool_call>`,
  and results come back in a user turn as `<tool_response>` blocks.

  The rendering is a pure prefix-extension from one turn to the next, which
  is what lets the NIF reuse its KV cache across the turns of a conversation
  (and across the rounds of a tool call).
  """
  @default_system "You are Qwen, created by Alibaba Cloud. You are a helpful assistant."
  @roles ~w(system user assistant tool)

  # Qwen2.5's own template writes the example call with literal double braces
  # ({{"name": ...}}). Qwen2.5-0.5B then copies them, and its calls parse less
  # often (docs/gates/m4-tool-state.md): this is the one place where the
  # prompt differs from the template.
  @tools_head "\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\n" <>
                "You are provided with function signatures within <tools></tools> XML tags:\n<tools>"
  @tools_tail "\n</tools>\n\nFor each function call, return a json object with function name and " <>
                "arguments within <tool_call></tool_call> XML tags:\n<tool_call>\n" <>
                "{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"

  @doc "The system prompt used when the messages bring none."
  def default_system, do: @default_system

  @doc """
  Renders OpenAI-style messages, optionally with OpenAI-style tool
  definitions. `{:ok, prompt} | {:error, reason}`.
  """
  def render(messages, tools \\ [])

  def render(messages, tools) when is_list(messages) and messages != [] do
    with {:ok, msgs} <- normalize(messages) do
      msgs =
        case msgs do
          [{"system", _} | _] -> msgs
          _ -> [{"system", @default_system} | msgs]
        end

      [{"system", sys} | rest] = msgs
      head = "<|im_start|>system\n#{sys}#{tools_block(tools)}<|im_end|>\n"
      {:ok, head <> turns(rest, "") <> "<|im_start|>assistant\n"}
    end
  end

  def render(_, _), do: {:error, "messages must be a non-empty array"}

  defp tools_block([]), do: ""

  defp tools_block(tools) do
    @tools_head <> Enum.map_join(tools, &("\n" <> sanitize(pyjson(&1)))) <> @tools_tail
  end

  # Consecutive tool results share one user turn, as in Qwen's template.
  defp turns([], acc), do: acc

  defp turns([{"tool", _} | _] = msgs, acc) do
    {results, rest} = Enum.split_while(msgs, &match?({"tool", _}, &1))

    body =
      Enum.map_join(results, fn {"tool", t} -> "\n<tool_response>\n#{t}\n</tool_response>" end)

    turns(rest, acc <> "<|im_start|>user" <> body <> "<|im_end|>\n")
  end

  defp turns([{"assistant", {text, calls}} | rest], acc) do
    content = if text == "", do: "", else: "\n" <> text
    calls = Enum.map_join(calls, &call_text/1)
    turns(rest, acc <> "<|im_start|>assistant" <> content <> calls <> "<|im_end|>\n")
  end

  defp turns([{role, text} | rest], acc),
    do: turns(rest, acc <> "<|im_start|>#{role}\n#{text}<|im_end|>\n")

  defp call_text({name, args}),
    do: "\n<tool_call>\n{\"name\": #{pyjson(name)}, \"arguments\": #{args}}\n</tool_call>"

  defp normalize(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn msg, {:ok, acc} ->
      case message(msg) do
        {:ok, m} -> {:cont, {:ok, [m | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  # An assistant turn that called tools: content may be null.
  defp message(%{"role" => "assistant", "tool_calls" => calls} = m)
       when is_list(calls) and calls != [] do
    with {:ok, text} <- text_or_empty(m["content"]),
         {:ok, calls} <- calls(calls) do
      {:ok, {"assistant", {sanitize(text), calls}}}
    end
  end

  defp message(%{"role" => role, "content" => content}) when role in @roles do
    case text(content) do
      {:ok, t} -> {:ok, {role, sanitize(t)}}
      :error -> {:error, "unsupported message content"}
    end
  end

  defp message(_),
    do: {:error, "each message needs a role (system, user, assistant, tool) and content"}

  defp text_or_empty(nil), do: {:ok, ""}

  defp text_or_empty(c) do
    case text(c) do
      {:ok, t} -> {:ok, t}
      :error -> {:error, "unsupported message content"}
    end
  end

  defp calls(calls) do
    Enum.reduce_while(calls, {:ok, []}, fn
      %{"function" => %{"name" => name} = f}, {:ok, acc} when is_binary(name) ->
        case arguments(f["arguments"]) do
          {:ok, args} -> {:cont, {:ok, [{sanitize(name), sanitize(args)} | acc]}}
          :error -> {:halt, {:error, "tool call arguments must be a JSON object"}}
        end

      _, _ ->
        {:halt, {:error, "each tool call needs a function name"}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  # Re-encoded so that nothing but JSON reaches the prompt. A marker has no
  # quote or backslash, so it can only sit inside one JSON string, and
  # `sanitize/1` leaves the JSON valid.
  defp arguments(nil), do: {:ok, "{}"}
  defp arguments(%{} = m), do: {:ok, pyjson(m)}

  defp arguments(s) when is_binary(s) do
    case JSON.decode(if String.trim(s) == "", do: "{}", else: s) do
      {:ok, %{} = m} -> {:ok, pyjson(m)}
      _ -> :error
    end
  end

  defp arguments(_), do: :error

  # The template's instruction line shows the call as `{{"name": ...}}` (its
  # literal double braces), and small models copy it. Accept that form too.
  defp decode_call(json) do
    case JSON.decode(json) do
      {:ok, _} = ok ->
        ok

      {:error, _} = e ->
        if String.starts_with?(json, "{{") and String.ends_with?(json, "}}"),
          do: JSON.decode(binary_part(json, 1, byte_size(json) - 2)),
          else: e
    end
  end

  # JSON the way the template's `tojson` writes it (Python's json.dumps):
  # ", " and ": " separators, non-ASCII as is. Decoding lost the client's key
  # order, so OpenAI's own order is used for the keys it defines.
  @key_order ~w(type function name description parameters properties required)

  @doc false
  def pyjson(%{} = m) do
    keys =
      Enum.sort_by(Map.keys(m), fn k ->
        case Enum.find_index(@key_order, &(&1 == k)) do
          nil -> {1, k}
          i -> {0, i}
        end
      end)

    "{" <> Enum.map_join(keys, ", ", &(JSON.encode!(&1) <> ": " <> pyjson(m[&1]))) <> "}"
  end

  def pyjson(l) when is_list(l), do: "[" <> Enum.map_join(l, ", ", &pyjson/1) <> "]"
  def pyjson(v), do: JSON.encode!(v)

  defp text(s) when is_binary(s), do: {:ok, s}

  # OpenAI content parts, joined. A part that is not text is an error and is
  # never left out: `LlmOs.ContentParts` has dealt with those before.
  defp text([_ | _] = parts) do
    if Enum.all?(parts, &match?(%{"type" => "text", "text" => t} when is_binary(t), &1)),
      do: {:ok, Enum.map_join(parts, "\n", & &1["text"])},
      else: :error
  end

  defp text(_), do: :error

  # A message must not be able to open or close a turn, or fake a tool call
  # or result, by itself. The result contains no marker at all, also when
  # removing one brings the two halves of another together: the text is copied
  # byte by byte, and a marker is taken off the end of the copy as soon as it
  # is complete. One pass, so a long message costs no more than its length.
  # The shim relies on this (native/llama_shim/prompt_tokens.h): it makes
  # control tokens of the ChatML markers in the prompt and of nothing else.
  @markers ~w(<|im_start|> <|im_end|> <tool_call> </tool_call> <tool_response> </tool_response>)
  defp sanitize(t) do
    if String.contains?(t, @markers),
      do: t |> strip([]) |> Enum.reverse() |> :erlang.list_to_binary(),
      else: t
  end

  defp strip(<<b, rest::binary>>, copied), do: strip(rest, drop_marker([b | copied]))
  defp strip(<<>>, copied), do: copied

  for m <- @markers do
    defp drop_marker(unquote(m |> String.to_charlist() |> Enum.reverse()) ++ copied), do: copied
  end

  defp drop_marker(copied), do: copied

  @doc """
  Splits generated text into content and tool calls. Returns
  `{content, [{name, arguments_json}]}`. A `<tool_call>` block that is not
  valid JSON with a string `name` leaves the whole text as content.
  """
  def parse_tool_calls(text) do
    case String.split(text, "<tool_call>", parts: 2) do
      [_] ->
        {text, []}

      [before, after_] ->
        blocks = String.split("<tool_call>" <> after_, "<tool_call>", trim: true)

        parsed =
          Enum.reduce_while(blocks, {:ok, []}, fn b, {:ok, acc} ->
            json = b |> String.split("</tool_call>", parts: 2) |> hd() |> String.trim()

            case decode_call(json) do
              {:ok, %{"name" => name} = c} when is_binary(name) ->
                case arguments(c["arguments"]) do
                  {:ok, args} -> {:cont, {:ok, [{name, args} | acc]}}
                  :error -> {:halt, :error}
                end

              _ ->
                {:halt, :error}
            end
          end)

        case parsed do
          {:ok, calls} -> {String.trim(before), Enum.reverse(calls)}
          :error -> {text, []}
        end
    end
  end
end
