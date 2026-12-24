defmodule LlmOs.Task.Judge do
  @moduledoc """
  The completion judge inside llm-os (docs/task-judge.ko.md).

  It decides whether a task is done; the agent's words never do. It reads
  the sealed contract (`seal/1`), never the agent's copy, and evaluates only
  what the machine can see by itself:

    * `setting`: `LlmOs.Control.status/0`
    * `audit`: `LlmOs.Control.audit/0`
    * `http`: GET or HEAD on one of the machine's own paths, served
      in-process by `LlmOs.Router` as a local request

  Everything else (files, commands, computer or browser use) is for a judge
  outside llm-os (`judge: "external"`): it stays in the contract and in the
  report as pending, and a task with such a predicate is never reported
  done here. A predicate that cannot be evaluated is false (fail closed).

  Instructions are checked against `priv/schemas/llmos-task.v1.schema.json`
  (the contract file itself, read at compile time) and then linted for what
  a schema cannot say (`lint/1`).
  """

  alias LlmOs.{Control, Schema, Tools}

  @schema_path Path.expand("../../../priv/schemas/llmos-task.v1.schema.json", __DIR__)
  @external_resource @schema_path
  @schema Schema.load!(@schema_path)

  @local_kinds ~w(setting audit http)

  def schema, do: @schema

  # ------------------------------------------------------------------ seal

  @doc """
  Checks an instruction and seals it: `{:ok, sealed}` or `{:error, messages}`.
  `sealed` holds the instruction as issued, the sha256 of its sealed fields,
  the baseline values (`eq_baseline`), where the audit log stood, and when
  it started. Invariants due at `start` must hold now.
  """
  def seal(instruction) do
    with :ok <- validate(instruction),
         [] <- lint(instruction) do
      sealed = %{
        id: instruction["id"],
        instruction: instruction,
        sha256: contract_sha256(instruction),
        baseline: baseline(instruction),
        audit_start: audit_mark(),
        started_ms: System.monotonic_time(:millisecond),
        started_at: System.os_time(:second)
      }

      start = for p <- instruction["invariants"] || [], "start" in p["at"], do: p
      {results, ok, _ext} = evaluate_all(sealed, start)

      if ok,
        do: {:ok, sealed},
        else:
          {:error,
           for(%{"ok" => false} = r <- results, do: "invariant #{r["id"]} is false at start")}
    else
      {:error, msgs} -> {:error, List.wrap(msgs)}
      msgs when is_list(msgs) -> {:error, msgs}
    end
  end

  def validate(instruction) do
    case Schema.validate(@schema, instruction) do
      :ok -> :ok
      {:error, errs} -> {:error, errs}
    end
  end

  @doc """
  What the schema cannot say. Built-in tool names must be in the tool table
  and their `args` a schema this machine understands; a change tool in
  `allow` gets its administrator approval whether listed or not (added by
  `approvals/1`, never removed); predicates judged here must be of a kind
  this machine evaluates; `eq_baseline` only on settings; ids unique.
  """
  def lint(i) do
    tools = get_in(i, ["tools", "allow"]) || []
    allowed = for %{"source" => "llmos-tools.v1", "name" => n} <- tools, do: n
    preds = predicates(i)
    ids = Enum.map(preds, & &1["id"])

    Enum.concat([
      for(n <- allowed, not Tools.builtin?(n), do: "tools.allow: #{n} is not a built-in tool"),
      for(
        %{"source" => "llmos-tools.v1", "args" => a, "name" => n} <- tools,
        msg = schema_error(a),
        do: "tools.allow: #{n}: args #{msg}"
      ),
      for(p <- preds, msg = local_error(p), do: "#{p["id"]}: #{msg}"),
      for({id, n} <- Enum.frequencies(ids), n > 1, do: "predicate id #{id} is used #{n} times"),
      case i["rollback"] do
        %{"strategy" => "undo_tool", "tool" => t} ->
          if t in allowed, do: [], else: ["rollback.tool #{t} is not in tools.allow"]

        _ ->
          []
      end
    ])
  end

  defp schema_error(a) do
    Schema.check!(a)
    nil
  rescue
    e in ArgumentError -> Exception.message(e)
  end

  defp local_error(p) do
    cond do
      judge(p) == "external" ->
        nil

      p["check"] not in @local_kinds ->
        "llm-os judges only setting, audit and http; mark it \"judge\": \"external\""

      p["check"] == "http" and not local_url?(p["request"]) ->
        "llm-os judges only GET or HEAD on its own paths (\"/...\"), without a body; mark it \"judge\": \"external\""

      p["check"] != "setting" and uses_baseline?(p) ->
        "eq_baseline is for setting predicates only"

      true ->
        nil
    end
  end

  defp local_url?(%{"method" => m, "url" => "/" <> rest} = r),
    do: m in ["GET", "HEAD"] and not String.starts_with?(rest, "/") and not Map.has_key?(r, "body")

  defp local_url?(_), do: false

  defp uses_baseline?(p) do
    assertions = (p["where"] || []) ++ (get_in(p, ["expect", "json"]) || [])
    Enum.any?(assertions, &(&1["op"] == "eq_baseline"))
  end

  @doc "Every predicate of an instruction: done_when, invariants, rollback.verify."
  def predicates(i),
    do: (i["done_when"] || []) ++ (i["invariants"] || []) ++ (get_in(i, ["rollback", "verify"]) || [])

  @doc "Who evaluates a predicate (its `judge`, or the default for its kind)."
  def judge(%{"judge" => j}), do: j
  def judge(%{"check" => c}) when c in ["setting", "audit"], do: "llmos"
  def judge(%{"check" => "http", "request" => r}), do: if(local_url?(r), do: "llmos", else: "external")
  def judge(_), do: "external"

  @doc "The approval points, with an administrator before every change tool in `allow`."
  def approvals(i) do
    listed = i["approvals"] || []
    have = for %{"before" => %{"tool" => t}, "who" => "admin"} <- listed, do: t

    added =
      for %{"source" => "llmos-tools.v1", "name" => n} <- get_in(i, ["tools", "allow"]) || [],
          Tools.changes_state?(n),
          n not in have,
          do: %{
            "id" => "admin_" <> n,
            "before" => %{"tool" => n},
            "who" => "admin",
            "channel" => "llmos_admin_token",
            "added_by" => "tool table"
          }

    listed ++ added
  end

  @sealed_default ~w(done_when invariants budget)

  @doc "sha256 of the sealed fields as canonical JSON (keys sorted), hex."
  def contract_sha256(i) do
    fields = get_in(i, ["contract", "sealed"]) || @sealed_default

    i
    |> Map.take(fields)
    |> canonical()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "JSON with object keys sorted, no spaces."
  def canonical(%{} = m),
    do:
      "{" <>
        (m
         |> Enum.sort_by(fn {k, _} -> to_string(k) end)
         |> Enum.map_join(",", fn {k, v} -> JSON.encode!(to_string(k)) <> ":" <> canonical(v) end)) <>
        "}"

  def canonical(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &canonical/1) <> "]"
  def canonical(v), do: JSON.encode!(v)

  defp baseline(i) do
    for %{"check" => "setting", "op" => "eq_baseline", "key" => k, "id" => id} <- predicates(i),
        into: %{},
        do: {id, Control.status()[k]}
  end

  defp audit_mark do
    %{entries: e, dropped: d} = Control.audit()
    %{seq: e |> List.last() |> then(&((&1 && &1["seq"]) || 0)), dropped: d}
  end

  # ------------------------------------------------------- tool call rules

  @doc """
  Whether the contract forbids a built-in tool call: `nil` or the reason.
  Not in `allow`, a `deny` pattern over `name <canonical args>`, or outside
  the `args` schema that narrows it.
  """
  def forbidden(sealed, name, args) do
    i = sealed.instruction
    allow = for %{"source" => "llmos-tools.v1"} = t <- get_in(i, ["tools", "allow"]) || [], do: t
    line = name <> " " <> canonical(args)

    case Enum.find(allow, &(&1["name"] == name)) do
      nil ->
        "#{name} is not allowed by task #{i["id"]}"

      t ->
        deny =
          Enum.find(get_in(i, ["tools", "deny"]) || [], fn d ->
            is_binary(d["match"]) and Regex.match?(Regex.compile!(d["match"], [:unicode]), line)
          end)

        cond do
          deny ->
            "task #{i["id"]} forbids it (#{deny["id"]}: #{deny["desc"]})"

          is_map(t["args"]) and Schema.validate(t["args"], args) != :ok ->
            {:error, msg} = Schema.validate_text(t["args"], args)
            "task #{i["id"]} allows #{name} only with other arguments (#{msg})"

          true ->
            nil
        end
    end
  end

  # ------------------------------------------------------------- evaluate

  @doc """
  Evaluates predicates: `{results, all_local_true, external_ids}`. Results
  are `%{"id", "ok", "observed", "at", "judge"}`; external predicates are
  not evaluated and only listed.
  """
  def evaluate_all(sealed, preds) do
    {ext, local} = Enum.split_with(preds, &(judge(&1) == "external"))
    results = Enum.map(local, &evaluate(sealed, &1))
    {results, Enum.all?(results, & &1["ok"]), Enum.map(ext, & &1["id"])}
  end

  @doc "One predicate. Anything that cannot be evaluated is false."
  def evaluate(sealed, p) do
    {ok, observed} =
      try do
        eval(sealed, p)
      rescue
        e -> {false, %{"error" => Exception.message(e)}}
      end

    %{
      "id" => p["id"],
      "ok" => ok == true,
      "observed" => observed,
      "at" => System.os_time(:second),
      "judge" => "llmos"
    }
  end

  defp eval(sealed, %{"check" => "setting", "key" => k, "op" => op} = p) do
    v = Control.status()[k]

    expected =
      if op == "eq_baseline", do: Map.get(sealed.baseline, p["id"]), else: p["value"]

    op = if op == "eq_baseline", do: "eq", else: op
    {compare(op, v, expected, %{}), v}
  end

  defp eval(sealed, %{"check" => "audit", "scope" => scope} = p) do
    %{entries: all, dropped: dropped} = Control.audit()
    start = sealed.audit_start
    oldest = all |> List.first() |> then(&(&1 && &1["seq"]))
    # Only changes: the record of an external verdict is not one.
    entries = Enum.filter(all, &Control.change_entry?/1)

    # Entries after the baseline were dropped: the count cannot be trusted.
    if dropped > start.dropped and oldest && oldest > start.seq + 1 do
      {false, %{"error" => "the audit log dropped entries of this task's span"}}
    else
      in_scope =
        case scope do
          "this_task" -> Enum.filter(entries, &(&1["task_id"] == sealed.id))
          "since_start" -> Enum.filter(entries, &(&1["seq"] > start.seq))
        end

      where = p["where"] || []
      meets = Enum.filter(in_scope, fn e -> Enum.all?(where, &assert(&1, e)) end)

      n =
        if p["all"] == true,
          do: if(length(meets) == length(in_scope), do: length(in_scope), else: -1),
          else: length(meets)

      %{"op" => op, "value" => want} = p["count"]

      {n >= 0 and compare(op, n, want, %{}),
       %{"count" => max(n, 0), "in_scope" => length(in_scope), "seq" => Enum.map(meets, & &1["seq"])}}
    end
  end

  defp eval(_sealed, %{"check" => "http", "request" => r, "expect" => x}) do
    conn =
      Plug.Test.conn(r["method"], r["url"])
      |> Plug.Conn.put_private(:llmos_local, true)
      |> LlmOs.Router.call(LlmOs.Router.init([]))

    body = conn.resp_body || ""

    json =
      case JSON.decode(body) do
        {:ok, v} -> v
        _ -> nil
      end

    ok =
      Enum.all?([
        is_nil(x["status"]) or conn.status == x["status"],
        is_nil(x["body_matches"]) or Regex.match?(Regex.compile!(x["body_matches"], [:unicode]), body),
        Enum.all?(x["json"] || [], &assert(&1, json))
      ])

    {ok, %{"status" => conn.status}}
  end

  defp eval(_sealed, p), do: {false, %{"error" => "#{p["check"]} is not judged inside llm-os"}}

  @doc "One assertion (`pointer`, `op`, `value`) on a JSON document."
  def assert(%{"pointer" => ptr, "op" => op} = a, doc) do
    case {op, pointer(doc, ptr)} do
      {"exists", r} -> r != :absent
      {"absent", r} -> r == :absent
      {_, :absent} -> false
      {"same_as", {:ok, v}} -> pointer(doc, a["value"]) == {:ok, v}
      {op, {:ok, v}} -> compare(op, v, a["value"], doc)
    end
  end

  defp compare("eq", a, b, _), do: equal?(a, b)
  defp compare("ne", a, b, _), do: not equal?(a, b)
  defp compare("lt", a, b, _) when is_number(a) and is_number(b), do: a < b
  defp compare("le", a, b, _) when is_number(a) and is_number(b), do: a <= b
  defp compare("gt", a, b, _) when is_number(a) and is_number(b), do: a > b
  defp compare("ge", a, b, _) when is_number(a) and is_number(b), do: a >= b
  defp compare("in", a, l, _) when is_list(l), do: Enum.any?(l, &equal?(a, &1))

  defp compare("matches", a, re, _) when is_binary(a) and is_binary(re),
    do: Regex.match?(Regex.compile!(re, [:unicode]), a)

  defp compare("exists", a, _, _), do: not is_nil(a)
  defp compare("absent", a, _, _), do: is_nil(a)
  defp compare(_, _, _, _), do: false

  # 1 and 1.0 are the same JSON number.
  defp equal?(a, b) when is_number(a) and is_number(b), do: a == b
  defp equal?(a, b), do: a === b

  @doc "RFC 6901: `{:ok, value}` or `:absent`."
  def pointer(doc, ""), do: {:ok, doc}

  def pointer(doc, "/" <> path) do
    path
    |> String.split("/")
    |> Enum.map(&(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))
    |> Enum.reduce_while({:ok, doc}, fn key, {:ok, d} ->
      case d do
        %{} -> if Map.has_key?(d, key), do: {:cont, {:ok, d[key]}}, else: {:halt, :absent}
        l when is_list(l) -> index(l, key)
        _ -> {:halt, :absent}
      end
    end)
  end

  def pointer(_, _), do: :absent

  defp index(l, key) do
    case Integer.parse(key) do
      {i, ""} when i >= 0 and i < length(l) -> {:cont, {:ok, Enum.at(l, i)}}
      _ -> {:halt, :absent}
    end
  end

  # ----------------------------------------------------- derive from table

  @doc """
  The instruction the machine writes for an approved turn of change tools
  when no task was given: its done_when comes from the postconditions in the
  tool table (`llmos-tools.v1.json`), never from the model. `changes` is
  `[{name, args}]` as prepared (`LlmOs.ToolLoop.changes/1`); `goal` is the
  person's words.
  """
  def derive(changes, goal) do
    id = "task_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    keys = Control.keys()

    {final, touched, audit_preds} =
      changes
      |> Enum.with_index(1)
      |> Enum.reduce({Control.overrides(), [], []}, fn {{name, args}, i}, {ov, touched, preds} ->
        post = Tools.postcondition(name)
        change = post["audit"]["change"]

        {ov, keys_set, where} =
          case post["settings"] do
            "arguments" ->
              set = Map.take(args, keys)

              others =
                if post["others"] == "unchanged",
                  do:
                    for(k <- keys -- Map.keys(set), do: assertion("/before/#{k}", "same_as", "/after/#{k}")),
                  else: []

              {Map.merge(ov, set), Map.keys(set),
               for({k, v} <- Enum.sort(set), do: assertion("/after/#{k}", "eq", v)) ++ others}

            "revert_target" ->
              to = args.expect.to
              {to, keys, for(k <- keys, do: assertion("/after/#{k}", "eq", to[k]))}
          end

        pred = %{
          "id" => "audit_#{i}",
          "desc" => "#{name}: its audit entry (#{change}) has the values asked for",
          "check" => "audit",
          "scope" => "this_task",
          "where" => [assertion("/change", "eq", change) | where],
          "count" => %{"op" => "ge", "value" => 1}
        }

        {ov, Enum.uniq(touched ++ keys_set), preds ++ [pred]}
      end)

    eff = Control.effective(final)
    names = changes |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    undo = names |> Enum.map(&Tools.postcondition(&1)["undo"]) |> Enum.uniq()

    settings =
      for k <- keys, k in touched do
        %{
          "id" => "#{k}_is_set",
          "desc" => "#{k} is #{inspect(eff[k])} now",
          "check" => "setting",
          "key" => k,
          "op" => "eq",
          "value" => eff[k]
        }
      end

    count = %{
      "id" => "audit_count",
      "desc" => "this task wrote exactly #{length(changes)} audit entries",
      "check" => "audit",
      "scope" => "this_task",
      "count" => %{"op" => "eq", "value" => length(changes)}
    }

    %{
      "llmos_task" => 1,
      "id" => id,
      "title" => "approved change: " <> Enum.join(names, ", "),
      "goal" => goal,
      "issuer" => %{"kind" => "user"},
      "assignee" => %{"kind" => "llmos_model"},
      "done_when" => settings ++ audit_preds ++ [count],
      "invariants" => [],
      "tools" => %{"allow" => for(n <- names, do: %{"name" => n, "source" => "llmos-tools.v1"})},
      "approvals" =>
        for(
          n <- names,
          do: %{
            "id" => "admin_" <> n,
            "before" => %{"tool" => n},
            "who" => "admin",
            "channel" => "llmos_admin_token"
          }
        ),
      "budget" => %{
        "attempts" => 1,
        "tool_calls" => 1,
        "wall_s" => div(Control.ttl_ms(), 1000) + 60
      },
      "rollback" =>
        case undo do
          [t] when is_binary(t) ->
            %{
              "strategy" => "undo_tool",
              "tool" => t,
              "verify" =>
                for(
                  k <- touched,
                  do: %{
                    "id" => "#{k}_restored",
                    "desc" => "#{k} is back to its value before the task",
                    "check" => "setting",
                    "key" => k,
                    "op" => "eq_baseline"
                  }
                )
            }

          _ ->
            %{"strategy" => "none"}
        end,
      "report" => %{"to" => "chat"},
      "contract" => %{
        "sealed" => ~w(goal done_when invariants tools approvals budget rollback),
        "weakening" => "forbidden",
        "on_open_goal" => "report_open",
        "amend_by" => "issuer"
      }
    }
    |> then(fn i ->
      # The undo tool must be allowed for the rollback to be possible.
      case i["rollback"] do
        %{"tool" => t} ->
          if t in names,
            do: i,
            else: update_in(i, ["tools", "allow"], &(&1 ++ [%{"name" => t, "source" => "llmos-tools.v1"}]))

        _ ->
          i
      end
    end)
  end

  defp assertion(ptr, op, v), do: %{"pointer" => ptr, "op" => op, "value" => v}
end
