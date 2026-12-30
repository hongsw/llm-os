defmodule Hello.Llm do
  @moduledoc """
  One question to the machine's model, through `POST /v1/chat/completions`
  on the Unix socket llm-os gives every app. Two calls, which even the
  built-in 0.5B model follows: a short answer, then three follow-up questions
  as a numbered list.
  """

  def ask(question) do
    answer = [%{role: "user", content: question <> "\nAnswer in two or three sentences."}]

    followups = [
      %{role: "system", content: "You suggest follow-up questions."},
      %{
        role: "user",
        content: "The user asked: \"#{question}\"\nList 3 short follow-up questions they could ask next:\n1."
      }
    ]

    with {:ok, a} <- complete(answer, 120),
         {:ok, f} <- complete(followups, 70) do
      {:ok, String.trim(a), questions("1." <> f)}
    end
  end

  @doc ~S"""
  The questions in a numbered or bulleted list: at most three, numbering and
  bullets removed.

      iex> Hello.Llm.questions("1. Why?\n   2) How so?\n- And then?\nnot a question")
      ["Why?", "How so?", "And then?"]
  """
  def questions(text) do
    text
    |> String.split("\n")
    |> Enum.map(&(&1 |> String.trim() |> String.replace(~r/^(\d+[.)]|[-*>])\s*/, "")))
    |> Enum.filter(&String.ends_with?(&1, "?"))
    |> Enum.reject(&(&1 == "?"))
    |> Enum.take(3)
  end

  defp complete(messages, max_tokens) do
    body = JSON.encode!(%{messages: messages, max_tokens: max_tokens})

    with {:ok, 200, text} <- post("/v1/chat/completions", body),
         {:ok, %{"choices" => [%{"message" => %{"content" => content}} | _]}} <- JSON.decode(text) do
      {:ok, content}
    else
      {:ok, status, text} -> {:error, "llm-os answered #{status}: #{String.slice(text, 0, 200)}"}
      {:error, reason} -> {:error, "llm-os API: #{inspect(reason)}"}
      _ -> {:error, "unexpected answer from llm-os"}
    end
  end

  @doc """
  Does the API answer on both ways llm-os gives an app? `GET /healthz` on the
  Unix socket and on `LLMOS_API_URL` (the loopback port).
  """
  def checks do
    url = URI.parse(Hello.env()["LLMOS_API_URL"] || "http://127.0.0.1:8081")

    %{
      socket: match?({:ok, 200, _}, request(socket(), "GET", "/healthz", "")),
      loopback: match?({:ok, 200, _}, request({url.host, url.port}, "GET", "/healthz", ""))
    }
  end

  defp socket, do: {:local, Hello.env()["LLMOS_API_SOCKET"] || "/tmp/llmos.sock"}

  defp post(path, body), do: request(socket(), "POST", path, body)

  # Who asks: llm-os answers an app on the local API only with its token.
  defp headers do
    [{"content-type", "application/json"}, {"authorization", "Bearer #{Hello.env()["LLMOS_APP_TOKEN"]}"}]
  end

  defp request(to, method, path, body) do
    {host, port} = if match?({:local, _}, to), do: {to, 0}, else: to

    with {:ok, conn} <- Mint.HTTP.connect(:http, host, port, hostname: "localhost", mode: :passive, timeout: 3_000),
         {:ok, conn, ref} <-
           Mint.HTTP.request(conn, method, path, headers(), body) do
      collect(conn, ref, nil, [])
    end
  end

  defp collect(conn, ref, status, acc) do
    case Mint.HTTP.recv(conn, 0, 600_000) do
      {:ok, conn, responses} ->
        {status, acc, done} =
          Enum.reduce(responses, {status, acc, false}, fn
            {:status, ^ref, s}, {_, a, d} -> {s, a, d}
            {:data, ^ref, data}, {s, a, d} -> {s, [a | data], d}
            {:done, ^ref}, {s, a, _} -> {s, a, true}
            _, x -> x
          end)

        if done do
          Mint.HTTP.close(conn)
          {:ok, status, IO.iodata_to_binary(acc)}
        else
          collect(conn, ref, status, acc)
        end

      {:error, conn, reason, _} ->
        Mint.HTTP.close(conn)
        {:error, reason}
    end
  end
end
