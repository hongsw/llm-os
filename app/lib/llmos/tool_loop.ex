defmodule LlmOs.ToolLoop do
  @moduledoc """
  The "system call layer" of docs/LAYERS.md section 3.3 for one request.

  Asks the model (through `backend`), runs the built-in tools it calls inside
  the BEAM, hands the results back, and repeats until the model answers in
  words or calls a tool that belongs to the client. The same loop serves the
  built-in engine and gateway mode; only `backend` differs:

      backend.(messages, tools) ::
        {:ok, %{content: binary, calls: [{id, name, arguments_json}],
                usage: map, extra: map}}
        | {:error, http_status, message, type}

  A turn that mixes built-in and client tools goes back to the client whole:
  the built-in calls are then the client's to answer (`GET /v1/llmos/status`
  has the same numbers).
  """
  alias LlmOs.Tools

  @max_rounds 4

  def max_rounds, do: @max_rounds

  @doc """
  Returns `{:ok, result}` with `result.message` (OpenAI assistant message),
  `result.finish_reason`, `result.usage` (summed over rounds), `result.executed`
  (what ran here, for the `llmos` field) and `result.extra` (the last round's
  backend extras), or the backend's `{:error, ...}`.
  """
  def run(messages, builtin, client_tools, backend, ctx \\ %{}) do
    tools = Tools.definitions(builtin) ++ client_tools
    loop(messages, tools, backend, ctx, 1, [], %{})
  end

  defp loop(messages, tools, backend, ctx, round, executed, usage) do
    case backend.(messages, tools) do
      {:ok, %{calls: []} = r} ->
        done(
          %{"role" => "assistant", "content" => r.content},
          r[:finish] || "stop",
          r,
          executed,
          usage
        )

      {:ok, %{calls: calls} = r} ->
        cond do
          not Enum.all?(calls, fn {_, name, _} -> Tools.builtin?(name) end) ->
            done(assistant(r.content, calls), "tool_calls", r, executed, usage)

          round >= @max_rounds ->
            {:error, 500, "the model was still calling tools after #{@max_rounds} rounds",
             "server_error"}

          true ->
            results =
              for {id, name, args} <- calls do
                {status, value} = Tools.run(name, args, ctx)
                pairs = if status == :ok, do: value, else: [{"error", value}]

                {id,
                 %{
                   round: round,
                   name: name,
                   arguments: args,
                   ok: status == :ok,
                   result: Map.new(pairs),
                   text: Tools.encode(pairs)
                 }}
              end

            messages =
              messages ++
                [assistant(r.content, calls)] ++
                for {id, rec} <- results,
                    do: %{
                      "role" => "tool",
                      "tool_call_id" => id,
                      "content" => rec.text
                    }

            loop(
              messages,
              tools,
              backend,
              ctx,
              round + 1,
              executed ++ Enum.map(results, &(&1 |> elem(1) |> Map.delete(:text))),
              add_usage(usage, r.usage)
            )
        end

      {:error, _, _, _} = e ->
        e
    end
  end

  defp done(message, finish, r, executed, usage) do
    {:ok,
     %{
       message: message,
       finish_reason: finish,
       usage: add_usage(usage, r.usage),
       executed: executed,
       extra: r[:extra] || %{}
     }}
  end

  defp assistant(content, calls) do
    %{
      "role" => "assistant",
      "content" => if(content == "", do: nil, else: content),
      "tool_calls" =>
        for {id, name, args} <- calls do
          %{
            "id" => id,
            "type" => "function",
            "function" => %{"name" => name, "arguments" => args}
          }
        end
    }
  end

  defp add_usage(acc, nil), do: acc

  defp add_usage(acc, u) do
    p = (acc["prompt_tokens"] || 0) + num(u["prompt_tokens"])
    c = (acc["completion_tokens"] || 0) + num(u["completion_tokens"])
    %{"prompt_tokens" => p, "completion_tokens" => c, "total_tokens" => p + c}
  end

  defp num(n) when is_number(n), do: trunc(n)
  defp num(_), do: 0

  @doc "A fresh OpenAI-style tool call id."
  def call_id, do: "call_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
