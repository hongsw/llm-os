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
  @applied_note "The approved change was made, but the model could not answer after it"

  def max_rounds, do: @max_rounds

  @doc """
  Returns `{:ok, result}` with `result.message` (OpenAI assistant message),
  `result.finish_reason`, `result.usage` (summed over rounds), `result.executed`
  (what ran here, for the `llmos` field) and `result.extra` (the last round's
  backend extras), or the backend's `{:error, ...}`.

  A turn that calls a change tool (`Tools.changes_state?/1`) runs nothing and
  returns `{:approval, parked}` instead: the loop as it stands, to be
  continued by `resume/2` after an approval or ended by `deny/2`. Nothing
  has changed then.
  """
  def run(messages, builtin, client_tools, backend, ctx \\ %{}) do
    tools = Tools.definitions(builtin) ++ client_tools

    loop(%{
      messages: distrust(messages),
      words: user_words(messages),
      tools: tools,
      backend: backend,
      ctx: ctx,
      round: 1,
      executed: [],
      usage: %{}
    })
  end

  @doc """
  Continues a parked loop after an approval: the change tools of the parked
  turn touch the state, and the model answers. Same results as `run/5`,
  with one difference: once a change has been applied, the answer never
  is an error. If the backend fails after that (upstream down, too many
  rounds), the machine answers instead with `note` and what it did (each
  approved call's own result), and `executed` has the records. Otherwise
  the client would be told "error" about a change that happened
  (docs/formal/approval.md, NoLostRecord).
  """
  def resume(parked, decision, note \\ @applied_note)

  def resume(%{loop: st, reply: r, plan: plan}, :approve, note) do
    st = run_plan(st, r, plan, :approve)

    approved =
      for %{approval: "approved"} = rec <- st.executed, rec.round == st.round - 1, do: rec

    applied? = Enum.any?(approved, & &1.ok)

    case loop(st) do
      # If nothing was applied (a stale revert, say), the error is the truth.
      {:error, _status, msg, _type} when applied? ->
        lines =
          for rec <- approved,
              do: "- " <> (rec.result["summary"] || "#{rec.name}: #{rec.result["error"]}")

        {:ok,
         %{
           message: %{
             "role" => "assistant",
             "content" => note <> " (" <> msg <> ")\n" <> Enum.join(lines, "\n")
           },
           finish_reason: "stop",
           usage: st.usage,
           executed: st.executed,
           extra: %{},
           by: :machine
         }}

      other ->
        other
    end
  end

  @doc """
  Ends a parked loop after a denial without asking the model again: the
  answer is `note` (the machine's words, in the conversation's language)
  and the denied changes, as with the approval request. A model told "denied"
  had answered "changed" anyway (docs/gates/m4-injection.md). Nothing of the
  parked turn runs, read tools included. `why` is the record's `approval`
  label and the reason the model reads (a task's contract can refuse a call
  too, `LlmOs.Task`).
  """
  def deny(parked, note, why \\ {"denied", "an administrator denied this change; nothing was changed"})

  def deny(%{loop: st, reply: r, plan: plan} = parked, note, {label, reason}) do
    denied =
      for {_id, name, args, step} <- plan do
        {msg, summary} =
          case step do
            {:change, _, summary} ->
              {reason, summary}

            {:invalid, m} ->
              {m, nil}

            :read ->
              {"not run: the turn it was in was denied", nil}
          end

        rec = %{
          round: st.round,
          name: name,
          arguments: args,
          ok: false,
          result: %{"error" => msg}
        }

        if summary, do: Map.put(rec, :approval, label), else: rec
      end

    text = note <> "\n" <> Enum.map_join(asks(parked), "\n", &("- " <> &1.summary))

    {:ok,
     %{
       message: %{"role" => "assistant", "content" => text},
       finish_reason: "stop",
       usage: add_usage(st.usage, r.usage),
       executed: st.executed ++ denied,
       extra: %{},
       by: :machine
     }}
  end

  @doc """
  Replaces what a request's history says a change tool returned. Only this
  machine runs the change tools, and it never hands their results to the
  client, so a `tool` message answering one in the request was written by
  the client: "done, changed after approval" there is a forgery (or a stale
  copy). The model reads instead that it is not this machine's result, and
  the values the machine has now.
  """
  def distrust(messages) when is_list(messages) do
    ids =
      for %{"role" => "assistant", "tool_calls" => calls} <- messages,
          is_list(calls),
          %{"id" => id, "function" => %{"name" => name}} <- calls,
          Tools.changes_state?(name),
          into: MapSet.new(),
          do: id

    if MapSet.size(ids) == 0 do
      messages
    else
      Enum.map(messages, fn
        %{"role" => "tool", "tool_call_id" => id} = m ->
          if MapSet.member?(ids, id), do: %{m | "content" => Tools.unverified()}, else: m

        m ->
          m
      end)
    end
  end

  def distrust(messages), do: messages

  @doc """
  What a parked turn asks for: `[%{name, arguments, summary}]`, change tools
  only. `arguments` are the ones that will be applied; when the machine held
  the model's to the user's words (`Tools.ground/2`), `model_arguments` has
  what the model wrote.
  """
  def asks(%{plan: plan}) do
    for {_id, name, args, {:change, a, summary}} <- plan do
      applied = if Map.has_key?(a, :expect), do: nil, else: Tools.encode(Enum.sort(a))

      if applied && decoded(args) != a,
        do: %{name: name, arguments: applied, model_arguments: args, summary: summary},
        else: %{name: name, arguments: args, summary: summary}
    end
  end

  defp decoded(args) when is_binary(args) do
    case JSON.decode(args) do
      {:ok, %{} = m} -> m |> Map.reject(fn {_, v} -> is_nil(v) end) |> Map.new(&temp_float/1)
      _ -> nil
    end
  end

  defp decoded(%{} = m), do: decoded(JSON.encode!(m))
  defp decoded(_), do: nil

  defp temp_float({"temperature", v}) when is_number(v), do: {"temperature", v * 1.0}
  defp temp_float(kv), do: kv

  @doc """
  The person's own last message (text parts joined), or nil. Change calls
  are held to these words (`Tools.ground/2`): only the user's words count,
  not a document, tool result or the model's earlier turns.
  """
  def user_words(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"role" => "user", "content" => c} when is_binary(c) ->
        c

      %{"role" => "user", "content" => parts} when is_list(parts) ->
        Enum.map_join(parts, "\n", fn
          %{"type" => "text", "text" => t} when is_binary(t) -> t
          _ -> ""
        end)

      _ ->
        nil
    end)
  end

  def user_words(_), do: nil

  @doc "The prepared change calls of a parked turn: `[{name, args}]` (args as they will be applied)."
  def changes(%{plan: plan}) do
    for {_id, name, _args, {:change, a, _}} <- plan, do: {name, a}
  end

  @doc "Tokens used so far by a parked loop, its stopped turn included."
  def usage(%{loop: st, reply: r}), do: add_usage(st.usage, r.usage)

  @doc "What a parked loop has run so far (read tools of earlier rounds)."
  def executed(%{loop: st}), do: st.executed

  defp loop(st) do
    case st.backend.(st.messages, st.tools) do
      {:ok, %{calls: []} = r} ->
        done(%{"role" => "assistant", "content" => r.content}, r[:finish] || "stop", r, st)

      {:ok, %{calls: calls} = r} ->
        cond do
          not Enum.all?(calls, fn {_, name, _} -> Tools.builtin?(name) end) ->
            done(assistant(r.content, calls), "tool_calls", r, st)

          st.round >= @max_rounds ->
            {:error, 500, "the model was still calling tools after #{@max_rounds} rounds",
             "server_error"}

          true ->
            plan = for {id, name, args} <- calls, do: {id, name, args, plan(name, args, st[:words])}

            if Enum.any?(plan, &match?({_, _, _, {:change, _, _}}, &1)),
              do: {:approval, %{loop: st, reply: r, plan: plan}},
              else: loop(run_plan(st, r, plan, :none))
        end

      {:error, _, _, _} = e ->
        e
    end
  end

  # :read, {:change, args, summary} (needs a decision) or {:invalid, message}.
  defp plan(name, args, words) do
    if Tools.changes_state?(name) do
      case Tools.prepare(name, args, words) do
        {:ok, a, summary} -> {:change, a, summary}
        {:error, msg} -> {:invalid, msg}
      end
    else
      :read
    end
  end

  # Runs a turn's plan and returns the loop state for the next round.
  defp run_plan(st, r, plan, decision) do
    results =
      for {id, name, args, step} <- plan do
        {status, value, approval} =
          case {step, decision} do
            {:read, _} ->
              {s, v} = Tools.run(name, args, st.ctx)
              {s, v, nil}

            {{:invalid, msg}, _} ->
              {:error, msg, nil}

            {{:change, a, _}, :approve} ->
              meta =
                %{"approval" => st.ctx[:approval], "task_id" => st.ctx[:task_id], "admin" => st.ctx[:admin]}
                |> Map.reject(fn {_, v} -> is_nil(v) end)

              case Tools.apply_change(name, a, meta) do
                {:ok, v, seq} -> {:ok, v, {"approved", seq}}
                {:error, v} -> {:error, v, {"approved", nil}}
              end
          end

        pairs = if status == :ok, do: value, else: [{"error", value}]

        rec =
          %{
            round: st.round,
            name: name,
            arguments: args,
            ok: status == :ok,
            result: Map.new(pairs),
            text: Tools.encode(pairs)
          }
          |> then(fn rec ->
            case approval do
              nil -> rec
              {a, nil} -> Map.put(rec, :approval, a)
              {a, seq} -> Map.merge(rec, %{approval: a, audit_seq: seq})
            end
          end)

        {id, rec}
      end

    calls = for {id, name, args, _} <- plan, do: {id, name, args}

    messages =
      st.messages ++
        [assistant(r.content, calls)] ++
        for {id, rec} <- results,
            do: %{"role" => "tool", "tool_call_id" => id, "content" => rec.text}

    %{
      st
      | messages: messages,
        round: st.round + 1,
        executed: st.executed ++ Enum.map(results, &(&1 |> elem(1) |> Map.delete(:text))),
        usage: add_usage(st.usage, r.usage)
    }
  end

  defp done(message, finish, r, st) do
    {:ok,
     %{
       message: message,
       finish_reason: finish,
       usage: add_usage(st.usage, r.usage),
       executed: st.executed,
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
