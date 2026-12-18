defmodule LlmOs.SelfTest do
  @moduledoc """
  Boot-time probes printed on the serial console as `LLMOS ...` lines, which
  is what the gate scripts assert on.
  """

  @doc "Gate 2: is the static NIF there, and does a call round-trip?"
  def nif do
    case LlmOs.Native.load_result() do
      :ok ->
        IO.puts(
          "LLMOS nif loaded add(40,2)=#{LlmOs.Native.add(40, 2)} echo=#{inspect(LlmOs.Native.echo("안녕 unikernel"))}"
        )

        IO.puts("LLMOS nif info #{inspect(LlmOs.Native.info())}")

      other ->
        IO.puts("LLMOS nif NOT loaded: #{inspect(other)}")
    end
  end

  @doc """
  Gate 3: with `llmos.selftest=1` on the kernel command line, run one
  generation as soon as the model is ready and print the measurements.
  `llmos.selftest_prompt=` and `llmos.selftest_tokens=` adjust it (the prompt
  uses `_` for spaces: the command line splits on them). In gateway mode the
  same prompt goes to the upstream, as a streaming request.
  """
  def generation do
    if LlmOs.Cmdline.get("llmos.selftest") == "1" do
      messages = [%{"role" => "user", "content" => question()}]
      max = LlmOs.Cmdline.int("llmos.selftest_tokens", 96)

      if LlmOs.Upstream.backend() == :builtin do
        case LlmOs.Engine.await_ready() do
          :ready -> run_generation(messages, max)
          {:error, reason} -> IO.puts("LLMOS selftest skipped: #{reason}")
        end
      else
        case LlmOs.Upstream.config() do
          {:ok, cfg} -> run_gateway(cfg, messages, max)
          {:error, reason} -> IO.puts("LLMOS selftest skipped: #{reason}")
        end
      end
    end
  end

  defp question do
    LlmOs.Cmdline.get("llmos.selftest_prompt", "Explain_in_two_sentences_what_a_unikernel_is.")
    |> String.replace("_", " ")
  end

  defp run_gateway(cfg, messages, max) do
    body =
      JSON.encode!(%{
        model: cfg.model,
        messages: messages,
        max_tokens: max,
        temperature: 0,
        stream: true
      })

    IO.puts("LLMOS upstream_request uptime=#{LlmOs.System.uptime()}")

    on_event = fn
      {:data, data}, acc ->
        out = acc.out <> data

        # The first delta usually carries only the role.
        first? = not acc.first? and out =~ ~r/"content":\s*"[^"]/
        if first?, do: IO.puts("LLMOS first_token uptime=#{LlmOs.System.uptime()}")
        {:cont, %{acc | out: out, first?: acc.first? or first?}}

      {:status, status}, acc ->
        {:cont, %{acc | status: status}}

      _, acc ->
        {:cont, acc}
    end

    result =
      LlmOs.Upstream.request(
        cfg,
        "POST",
        "/chat/completions",
        body,
        %{out: "", status: nil, first?: false},
        on_event
      )

    acc = elem(result, tuple_size(result) - 1)

    IO.puts(
      "LLMOS selftest done result=#{elem(result, 0)} status=#{inspect(acc.status)} complete=#{acc.out =~ "data: [DONE]"} " <>
        "bytes=#{byte_size(acc.out)} rss_kb=#{inspect(LlmOs.System.rss_kb())} uptime=#{LlmOs.System.uptime()}"
    )
  end

  defp run_generation(messages, max) do
    {:ok, prompt} = LlmOs.ChatTemplate.render(messages)
    {:ok, ref} = LlmOs.Engine.generate(prompt, %{max_tokens: max, temperature: 0.0})

    # Prove the schedulers are free while the NIF thread works.
    ticker = spawn_link(fn -> tick(0) end)
    {text, result} = collect(ref, [], true)
    send(ticker, {:stop, self()})

    ticks =
      receive do
        {:ticks, n} -> n
      after
        1000 -> -1
      end

    IO.puts("LLMOS selftest output #{inspect(text)}")

    case result do
      {:done, reason, s} ->
        IO.puts(
          "LLMOS selftest done reason=#{reason} prompt_tokens=#{trunc(s["prompt_tokens"])} completion_tokens=#{trunc(s["completion_tokens"])} " <>
            "prompt_ms=#{Float.round(s["prompt_ms"], 1)} gen_ms=#{Float.round(s["gen_ms"], 1)} " <>
            "prompt_tps=#{s["prompt_tokens_per_s"]} gen_tps=#{s["completion_tokens_per_s"]} " <>
            "beam_ticks_10ms=#{ticks} rss_kb=#{inspect(LlmOs.System.rss_kb())} peak_rss_kb=#{inspect(LlmOs.System.peak_rss_kb())} " <>
            "erlang_total_kb=#{div(:erlang.memory(:total), 1024)} meminfo=#{inspect(LlmOs.System.meminfo())} uptime=#{LlmOs.System.uptime()}"
        )

      {:error, msg} ->
        IO.puts("LLMOS selftest error #{msg}")
    end
  end

  defp collect(ref, acc, first?) do
    receive do
      {:llmos, ^ref, {:token, t}} ->
        if first?, do: IO.puts("LLMOS first_token uptime=#{LlmOs.System.uptime()}")
        collect(ref, [t | acc], false)

      {:llmos, ^ref, other} ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), other}
    after
      600_000 -> {acc |> Enum.reverse() |> IO.iodata_to_binary(), {:error, "timeout"}}
    end
  end

  # Counts 10 ms sleeps: if a generation blocked the schedulers this would stall.
  defp tick(n) do
    receive do
      {:stop, from} -> send(from, {:ticks, n})
    after
      10 -> tick(n + 1)
    end
  end
end
