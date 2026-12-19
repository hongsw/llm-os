defmodule Hello.Router do
  @moduledoc """
  Answers under `/apps/hello/` (llm-os mounts it, docs/apps/README.md).

      GET  /apps/hello/        what the app sees: its id, its data directory, and
                               whether both ways to the API answer (the Unix
                               socket and the loopback port)
      POST /apps/hello/ask     {"question": "..."} ->
                               {"answer": "...", "followups": ["...", ...]}

  `/ask` uses the machine's model through the same OpenAI-compatible API every
  client uses, here over the Unix socket llm-os gives the app
  (`LLMOS_API_SOCKET`). The answer comes with up to three follow-up
  questions the screen shows as choices (`Hello.Llm`).
  """
  use Plug.Router

  plug(:match)
  plug(Plug.Parsers, parsers: [:json], json_decoder: JSON)
  plug(:dispatch)

  get "/" do
    env = Hello.env()

    json(conn, 200, %{
      app: env["LLMOS_APP_ID"],
      data: env["LLMOS_APP_DATA"],
      api: env["LLMOS_API_SOCKET"],
      api_url: env["LLMOS_API_URL"],
      checks: Hello.Llm.checks(),
      hello: "Hello from an app running on llm-os"
    })
  end

  post "/ask" do
    case conn.body_params do
      %{"question" => q} when is_binary(q) and q != "" ->
        case Hello.Llm.ask(q) do
          {:ok, answer, followups} -> json(conn, 200, %{answer: answer, followups: followups})
          {:error, why} -> json(conn, 502, %{error: why})
        end

      _ ->
        json(conn, 400, %{error: "send {\"question\": \"...\"}"})
    end
  end

  match _ do
    json(conn, 404, %{error: "no such route"})
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
  end
end
