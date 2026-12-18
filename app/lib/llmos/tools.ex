defmodule LlmOs.Tools do
  @moduledoc """
  Built-in, read-only tools that the machine runs itself (the "driver table"
  of docs/LAYERS.md section 3: built-in drivers are plain Elixir functions).

  A client asks for one by listing it in `tools` with only its name:

      {"type": "function", "function": {"name": "llmos_memory"}}

  The definition the model sees is always the one below, whatever the client
  sent: a description cannot be swapped for a prompt by the caller. The
  order of `definitions/0` is fixed so that the prompt prefix stays the same.

  None of these tools changes state, and none takes arguments.
  """

  @tools [
    {"llmos_memory",
     "Memory of this machine right now: total, used and available RAM, and the resident memory of the server process. Use it for any question about memory or RAM usage."},
    {"llmos_uptime",
     "How long this machine has been running since boot, right now. Use it for any question about uptime or when the machine started."},
    {"llmos_model",
     "The language model serving this conversation: its name, how it is served (built-in engine or upstream gateway), its context window and load status."}
  ]

  @names for {n, _} <- @tools, do: n

  @doc "Names of the built-in tools, in their fixed order."
  def names, do: @names

  def builtin?(name), do: name in @names

  @doc "OpenAI-style definitions of `names` (default: all), in the fixed order."
  def definitions(names \\ @names) do
    for {name, desc} <- @tools, name in names do
      %{
        "type" => "function",
        "function" => %{
          "name" => name,
          "description" => desc,
          "parameters" => %{"type" => "object", "properties" => %{}, "required" => []}
        }
      }
    end
  end

  @doc """
  Splits a request's `tools` into the built-in names it asks for and the
  client's own tool definitions. `{:ok, builtin_names, client_tools}` or
  `{:error, msg}`.
  """
  def split(nil), do: {:ok, [], []}

  def split(tools) when is_list(tools) do
    Enum.reduce_while(tools, {:ok, [], []}, fn
      %{"type" => "function", "function" => %{"name" => name}} = t, {:ok, b, c}
      when is_binary(name) ->
        if builtin?(name),
          do: {:cont, {:ok, [name | b], c}},
          else: {:cont, {:ok, b, [t | c]}}

      _, _ ->
        {:halt,
         {:error, "each tool must be {\"type\": \"function\", \"function\": {\"name\": ...}}"}}
    end)
    |> case do
      {:ok, b, c} -> {:ok, Enum.filter(@names, &(&1 in b)), Enum.reverse(c)}
      err -> err
    end
  end

  def split(_), do: {:error, "tools must be an array"}

  @doc """
  Runs a built-in tool. `arguments` is the JSON text the model produced.
  Returns `{:ok, map}` or `{:error, message}`; either way the caller hands
  the result back to the model as JSON.
  """
  def run(name, arguments, ctx \\ %{}) do
    with :ok <- check_args(arguments) do
      case name do
        "llmos_memory" -> {:ok, memory()}
        "llmos_uptime" -> {:ok, uptime()}
        "llmos_model" -> {:ok, model(ctx)}
        _ -> {:error, "no such built-in tool: #{name}"}
      end
    end
  end

  # The tools take no arguments; an empty object (or nothing) is fine, a
  # malformed or non-object value is reported to the model rather than ignored.
  defp check_args(nil), do: :ok
  defp check_args(""), do: :ok
  defp check_args(%{}), do: :ok

  defp check_args(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, %{}} -> :ok
      _ -> {:error, "arguments must be a JSON object"}
    end
  end

  defp check_args(_), do: {:error, "arguments must be a JSON object"}

  # ------------------------------------------------------------------ tools

  @doc false
  def memory(meminfo \\ LlmOs.System.meminfo(), rss_kb \\ LlmOs.System.rss_kb()) do
    total = meminfo["MemTotal"]
    avail = meminfo["MemAvailable"] || meminfo["MemFree"]

    base =
      if total && avail do
        used = total - avail

        %{
          "total_mib" => mib(total),
          "used_mib" => mib(used),
          "available_mib" => mib(avail),
          "used_percent" => Float.round(used * 100 / total, 1),
          "used_definition" => "MemTotal - MemAvailable of the whole machine"
        }
      else
        %{"error" => "/proc/meminfo is not available"}
      end

    if rss_kb, do: Map.put(base, "server_process_rss_mib", mib(rss_kb)), else: base
  end

  @doc false
  def uptime(raw \\ LlmOs.System.uptime()) do
    case Float.parse(raw) do
      {s, _} ->
        total = trunc(s)

        %{
          "uptime_seconds" => Float.round(s, 1),
          "uptime_text" =>
            "#{div(total, 3600)} h #{rem(div(total, 60), 60)} min #{rem(total, 60)} s"
        }

      :error ->
        %{"error" => "/proc/uptime is not available"}
    end
  end

  @doc false
  def model(ctx \\ %{}) do
    case LlmOs.Upstream.backend() do
      :builtin ->
        st = LlmOs.Engine.status()
        m = st.model || %{}

        %{
          "served_by" => "built-in engine (inside this machine)",
          "status" => st.status,
          "name" => m["name"],
          "engine" => m["engine"],
          "context_length" => int(m["context_length"]),
          "trained_context_length" => int(m["trained_context_length"]),
          "file_type" => m["file_type"]
        }
        |> Map.reject(fn {_, v} -> v in [nil, ""] end)

      _ ->
        st = LlmOs.Gateway.status()

        %{
          "served_by" => "upstream server (gateway mode)",
          "status" => st.status,
          "name" => ctx[:model] || st.model["name"],
          "upstream" => st.model["upstream"],
          "context_length" => "not reported by the upstream"
        }
        |> Map.reject(fn {_, v} -> v in [nil, ""] end)
    end
  end

  defp mib(kb), do: Float.round(kb / 1024, 1)

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp int(_), do: nil
end
