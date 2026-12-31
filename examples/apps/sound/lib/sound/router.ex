defmodule Sound.Router do
  @moduledoc """
  Answers under `/apps/sound/`:

      GET  /apps/sound/                          the devices and permissions
      GET  /apps/sound/processes                 what the sound processes of llm-os may do
      POST /apps/sound/play?ms=1000&hz=440       a tone; &rate=24000 &name=USB
      POST /apps/sound/listen?ms=1000            how loud and how high it is
      POST /apps/sound/stop?kind=audio.input     stops this app's use
      POST /apps/sound/revoke?kind=audio.input   gives the permission back

  The last two answer with when they asked and when they were answered, on
  the clock of `last_at` of `listen`.
  """
  use Plug.Router
  alias Sound.Api

  plug(:match)
  plug(:fetch_query_params)
  plug(:dispatch)

  get "/" do
    {_, devices} = Api.call("GET", "/v1/llmos/devices")
    {_, grants} = Api.call("GET", "/v1/llmos/devices/grants")
    json(conn, 200, %{devices: devices["data"], grants: grants["data"]})
  end

  get "/processes" do
    json(conn, 200, %{processes: Sound.Processes.list()})
  end

  post "/play" do
    with_device(
      conn,
      "audio.output",
      &Api.play(&1, int(conn, "ms", 1000), int(conn, "hz", 440), int(conn, "rate", 24_000))
    )
  end

  post "/listen" do
    with_device(conn, "audio.input", &Api.listen(&1, int(conn, "ms", 1000)))
  end

  post "/stop" do
    with_device(conn, kind(conn), fn id ->
      timed(fn -> Api.call("POST", "/v1/llmos/devices/#{id}/stop") end)
    end)
  end

  post "/revoke" do
    grant = %{app: "sound", permission: kind(conn), granted: false}
    answer(conn, timed(fn -> Api.call("POST", "/v1/llmos/devices/grants", grant) end))
  end

  match _ do
    json(conn, 404, %{error: "no such route"})
  end

  defp timed(f) do
    asked = Api.now()
    {status, body} = f.()
    {status, %{asked_at: asked, answered_at: Api.now(), answer: body}}
  end

  defp with_device(conn, kind, f) do
    case Api.device(kind, conn.query_params["name"]) do
      nil -> json(conn, 404, %{error: "no #{kind}"})
      id -> answer(conn, f.(id))
    end
  end

  defp kind(conn), do: conn.query_params["kind"] || "audio.output"

  defp int(conn, name, default) do
    case Integer.parse(conn.query_params[name] || "") do
      {n, ""} when n in 1..60_000 -> n
      _ -> default
    end
  end

  defp answer(conn, {status, body}), do: json(conn, status, body)

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(if(status == 0, do: 502, else: status), JSON.encode!(body))
  end
end
