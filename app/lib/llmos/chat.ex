defmodule LlmOs.Chat do
  @moduledoc """
  One streamed chat turn against whichever backend is running, for clients
  inside the machine (the text console). HTTP clients use `LlmOs.Router`.

  The reply-language hint of `LlmOs.Lang` is added here, the same way the
  router adds it, so the console and the web page behave alike.
  """
  alias LlmOs.{ChatTemplate, Engine, Lang, Upstream}

  @max_tokens 512

  @doc """
  Streams the assistant's reply to `messages` (OpenAI-style maps), calling
  `on_text.(piece)` for each piece as it arrives.

  Returns `{:ok, text, stats}` (`stats` may be empty) or `{:error, reason}`.
  Runs in the calling process; killing it cancels the generation (the engine
  monitors it, and an upstream connection dies with it).
  """
  def stream(messages, on_text, opts \\ %{}) do
    {hinted, _lang} = Lang.apply_hints(messages)
    base = if Upstream.backend() == :builtin, do: ChatTemplate.default_system() <> " ", else: ""
    hinted = Lang.apply_time(messages, hinted, base)
    max = Map.get(opts, :max_tokens, @max_tokens)

    case Upstream.backend() do
      :builtin -> builtin(hinted, on_text, max)
      :gateway -> gateway(hinted, on_text, max)
      {:error, reason} -> {:error, reason}
    end
  end

  # ---------------------------------------------------------------- builtin

  defp builtin(messages, on_text, max) do
    with :ok <- engine_ready(),
         {:ok, prompt} <- ChatTemplate.render(messages),
         {:ok, ref, _queue} <- generate(prompt, max, messages) do
      collect(ref, on_text, [])
    end
  end

  defp engine_ready do
    if Process.whereis(Engine) do
      case Engine.await_ready() do
        :ready -> :ok
        {:error, reason} -> {:error, "no model: #{reason}"}
      end
    else
      {:error, "the built-in engine is not running"}
    end
  catch
    :exit, _ -> {:error, "the built-in engine is not running"}
  end

  # llmos-pressure: a console turn is a chat turn the Engine may compress.
  defp generate(prompt, max, messages) do
    turn = %{
      id: LlmOs.Pressure.turn_id(),
      kind: LlmOs.Pressure.turn_kind(%{"messages" => messages}),
      messages: messages,
      tools: []
    }

    case Engine.generate(prompt, %{max_tokens: max, turn: turn}) do
      {:ok, ref, queue} -> {:ok, ref, queue}
      {:error, reason} -> {:error, "engine: #{inspect(reason)}"}
    end
  end

  defp collect(ref, on_text, acc) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        on_text.(t)
        collect(ref, on_text, [t | acc])

      {:llmos, ^ref, {:done, _reason, stats}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), stats}

      {:llmos, ^ref, {:error, msg}} ->
        {:error, msg}
    after
      600_000 ->
        Engine.cancel(ref)
        {:error, "generation timed out"}
    end
  end

  # ---------------------------------------------------------------- gateway

  defp gateway(messages, on_text, max) do
    with {:ok, cfg} <- Upstream.config(),
         {:ok, model} <- model(cfg) do
      body =
        JSON.encode!(%{model: model, messages: messages, stream: true, max_tokens: max})

      acc = %{status: nil, sse: "", text: [], body: [], on_text: on_text}
      t0 = System.monotonic_time(:millisecond)

      case Upstream.request(cfg, "POST", "/chat/completions", body, acc, &on_event/2) do
        {:ok, %{status: s} = a} when s in 200..299 ->
          stats = %{"pieces" => length(a.text), "ms" => System.monotonic_time(:millisecond) - t0}
          {:ok, a.text |> Enum.reverse() |> IO.iodata_to_binary(), stats}

        {:ok, %{status: s} = a} ->
          {:error, "upstream HTTP #{s}: #{error_message(a.body)}"}

        {:error, :timeout, _} ->
          {:error, "upstream timed out"}

        {:error, reason, _} ->
          {:error, "upstream: #{reason}"}
      end
    end
  end

  defp model(%{model: m}) when is_binary(m), do: {:ok, m}
  defp model(_), do: {:error, "no model name set for the upstream"}

  defp on_event({:status, s}, acc), do: {:cont, %{acc | status: s}}

  defp on_event({:data, d}, %{status: s} = acc) when s in 200..299 do
    {events, rest} = sse_split(acc.sse <> d)

    acc =
      Enum.reduce(events, %{acc | sse: rest}, fn ev, a ->
        case sse_delta(ev) do
          nil ->
            a

          piece ->
            a.on_text.(piece)
            %{a | text: [piece | a.text]}
        end
      end)

    {:cont, acc}
  end

  defp on_event({:data, d}, acc), do: {:cont, %{acc | body: [acc.body, d]}}
  defp on_event(_, acc), do: {:cont, acc}

  @doc """
  Splits buffered SSE text into complete events and the unfinished rest.

      iex> LlmOs.Chat.sse_split("data: a\\n\\ndata: b")
      {["data: a"], "data: b"}
  """
  def sse_split(buffer) do
    parts = buffer |> String.replace("\r\n", "\n") |> String.split("\n\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  @doc """
  The content text of one SSE event of a chat completion stream, or nil.

      iex> LlmOs.Chat.sse_delta(~s(data: {"choices":[{"delta":{"content":"Hi"}}]}))
      "Hi"
      iex> LlmOs.Chat.sse_delta("data: [DONE]")
      nil
  """
  def sse_delta(event) do
    data =
      event
      |> String.split("\n")
      |> Enum.flat_map(fn
        "data:" <> rest -> [String.trim_leading(rest)]
        _ -> []
      end)
      |> Enum.join("\n")

    with true <- data not in ["", "[DONE]"],
         {:ok, %{"choices" => [%{"delta" => %{"content" => c}} | _]}}
         when is_binary(c) and c != "" <-
           JSON.decode(data) do
      c
    else
      _ -> nil
    end
  end

  defp error_message(body) do
    body = IO.iodata_to_binary(body)

    case JSON.decode(body) do
      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
      {:ok, %{"error" => m}} when is_binary(m) -> m
      _ -> String.slice(body, 0, 200)
    end
  end

  @doc """
  Model ids the upstream lists at `GET /models` (first 20), for the console's
  setup. `{:ok, ids} | {:error, reason}`.
  """
  def upstream_models do
    with {:ok, cfg} <- Upstream.config() do
      fun = fn
        {:status, s}, a -> {:cont, %{a | status: s}}
        {:data, d}, a -> {:cont, %{a | body: [a.body, d]}}
        _, a -> {:cont, a}
      end

      case Upstream.request(cfg, "GET", "/models", nil, %{status: nil, body: []}, fun) do
        {:ok, %{status: s, body: b}} when s in 200..299 ->
          case JSON.decode(IO.iodata_to_binary(b)) do
            {:ok, %{"data" => list}} when is_list(list) ->
              {:ok, for(%{"id" => id} <- list, is_binary(id), do: id) |> Enum.take(20)}

            _ ->
              {:error, "unexpected /models reply"}
          end

        {:ok, %{status: s, body: b}} ->
          {:error, "HTTP #{s}: #{error_message(b)}"}

        {:error, reason, _} ->
          {:error, to_string(reason)}
      end
    end
  end
end
