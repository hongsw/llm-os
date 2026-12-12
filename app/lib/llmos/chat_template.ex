defmodule LlmOs.ChatTemplate do
  @moduledoc """
  ChatML, the prompt format of Qwen2/Qwen2.5 instruct models:

      <|im_start|>system
      ...<|im_end|>
      <|im_start|>user
      ...<|im_end|>
      <|im_start|>assistant

  The rendering is a pure prefix-extension from one turn to the next, which
  is what lets the NIF reuse its KV cache across the turns of a conversation.
  """
  @default_system "You are Qwen, created by Alibaba Cloud. You are a helpful assistant."
  @roles ~w(system user assistant)

  @doc "Renders OpenAI-style messages. `{:ok, prompt} | {:error, reason}`."
  def render(messages) when is_list(messages) and messages != [] do
    with {:ok, msgs} <- normalize(messages) do
      msgs =
        case msgs do
          [{"system", _} | _] -> msgs
          _ -> [{"system", @default_system} | msgs]
        end

      body = Enum.map_join(msgs, fn {role, text} -> "<|im_start|>#{role}\n#{text}<|im_end|>\n" end)
      {:ok, body <> "<|im_start|>assistant\n"}
    end
  end

  def render(_), do: {:error, "messages must be a non-empty array"}

  defp normalize(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn msg, {:ok, acc} ->
      case msg do
        %{"role" => role, "content" => content} when role in @roles ->
          case text(content) do
            {:ok, t} -> {:cont, {:ok, [{role, sanitize(t)} | acc]}}
            :error -> {:halt, {:error, "unsupported message content"}}
          end

        _ ->
          {:halt, {:error, "each message needs a role (system, user, assistant) and content"}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp text(s) when is_binary(s), do: {:ok, s}

  # OpenAI content parts: keep the text parts.
  defp text(parts) when is_list(parts) do
    texts = for %{"type" => "text", "text" => t} <- parts, is_binary(t), do: t
    if texts == [], do: :error, else: {:ok, Enum.join(texts, "\n")}
  end

  defp text(_), do: :error

  # A message must not be able to open or close a turn by itself.
  defp sanitize(t), do: t |> String.replace("<|im_start|>", "") |> String.replace("<|im_end|>", "")
end
