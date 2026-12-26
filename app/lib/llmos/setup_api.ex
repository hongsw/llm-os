defmodule LlmOs.SetupApi do
  @moduledoc """
  The backend choice over HTTP, for screens that are not the console
  (the Flutter screen, `LlmOs.Display`). Same data as the console's first
  screen: everything is read and written through `LlmOs.Setup`.

      GET  /v1/llmos/setup
        200 {"needed": bool, "configured_by": "cmdline" | "saved" | null,
             "current": {"backend", "upstream", "model", "lang", "tz"} | null,
             "has_api_key": bool, "models": ["/data/models/x.gguf", ...],
             "timezones": [{"id", "offset_minutes", "dst", "names"}, ...]}

      POST /v1/llmos/setup
        {"backend": "gateway", "upstream": "https://host/v1", "model": "name",
         "api_key": "..." (optional; "" deletes it, absent keeps it), "lang": "ko"}
        {"backend": "builtin", "model": "/data/models/x.gguf"}
        {"tz": "Asia/Seoul"}  (time zone only; the backend choice stays)
        Every form takes an optional "tz" (one of `timezones[].id`).
        200 {"saved": bool, "applies": "now", "current": {...}}
        400 bad field, or an api_key with no data volume to keep it in
        403 asked over the network without the admin token
        409 the kernel command line chooses the backend (not for the tz-only form)

  The API key never comes back. A change applies at once
  (`LlmOs.Application.apply_backend/0`); `saved` is false when there is no
  data volume and the choice lasts for this boot only.

  Changing the upstream URL and key is allowed from the screen's Unix socket
  (`LlmOs.Display.Local`), or over the network with the admin token in
  `x-llmos-admin-token` (a signed token with scope `setup`, or the shared
  secret during the transition: docs/admin-token.ko.md; none set means
  network requests get 403), so an open port cannot redirect the machine.
  """
  import Plug.Conn

  alias LlmOs.Setup

  def get(conn) do
    configured_by =
      cond do
        Setup.cmdline_configured?() -> "cmdline"
        Setup.current() != nil -> "saved"
        true -> nil
      end

    json(conn, 200, %{
      needed: Setup.needed?(),
      configured_by: configured_by,
      current: current_for_get(),
      has_api_key: has_api_key?(Setup.key_path()),
      models: models(),
      timezones: LlmOs.TimeZone.all()
    })
  end

  # Time zone only (docs/timezone.ko.md 4절): no backend, so the command line
  # choosing the backend does not matter.
  def post(conn, %{"tz" => _} = body, remote_ok) when not is_map_key(body, "backend") do
    with :ok <- allowed(conn, remote_ok),
         :ok <- only_tz(body),
         {:ok, tz} <- tz(body["tz"]) do
      saved = Setup.put_tz(tz) == :ok
      json(conn, 200, %{saved: saved, applies: "now", current: in_effect(tz)})
    else
      {code, msg, type} -> error(conn, code, msg, type)
      {status, msg, type, code} -> json(conn, status, %{error: %{message: msg, type: type, code: code}})
    end
  end

  def post(conn, body, remote_ok) do
    with :ok <- allowed(conn, remote_ok),
         :ok <- not_cmdline(),
         {:ok, choice, api_key} <- validate(body),
         :ok <- key_storable(api_key) do
      saved =
        case Setup.save(choice, api_key) do
          :ok -> true
          {:error, _} -> false
        end

      apply_backend()
      json(conn, 200, %{saved: saved, applies: "now", current: public(Setup.current(), Setup.tz())})
    else
      {code, msg, type} -> error(conn, code, msg, type)
      {status, msg, type, code} -> json(conn, status, %{error: %{message: msg, type: type, code: code}})
    end
  end

  @doc false
  def validate(%{"backend" => "gateway"} = b) do
    with {:ok, upstream} <- url(b["upstream"]),
         {:ok, model} <- opt_string(b, "model"),
         {:ok, lang} <- lang(b["lang"]),
         {:ok, tz} <- tz(b["tz"]),
         {:ok, key} <- opt_string(b, "api_key") do
      {:ok,
       compact(%{
         "backend" => "gateway",
         "upstream" => upstream,
         "model" => model,
         "lang" => lang,
         "tz" => tz
       }), key}
    end
  end

  def validate(%{"backend" => "builtin"} = b) do
    with {:ok, model} <- builtin_model(b["model"]),
         {:ok, lang} <- lang(b["lang"]),
         {:ok, tz} <- tz(b["tz"]) do
      if Map.has_key?(b, "api_key"),
        do: bad("api_key only applies to the gateway backend"),
        else:
          {:ok,
           compact(%{"backend" => "builtin", "model" => model, "lang" => lang, "tz" => tz}),
           nil}
    end
  end

  def validate(%{}), do: bad(~s(backend must be "builtin" or "gateway"))
  def validate(_), do: bad("request body must be a JSON object")

  # `remote_ok` is the router's admin-token check for scope `setup`:
  # {:ok, info} or {:error, status, msg, type, code}.
  defp allowed(%{private: %{llmos_local: true}}, _), do: :ok
  defp allowed(_conn, {:ok, _info}), do: :ok
  defp allowed(_conn, {:error, status, msg, type, code}), do: {status, msg, type, code}

  defp not_cmdline do
    if Setup.cmdline_configured?(),
      do: {409, "the kernel command line chooses the backend", "configured_by_cmdline"},
      else: :ok
  end

  # Without a data volume the key could not be read back (LlmOs.Upstream reads
  # it from the file), so refuse rather than drop it silently.
  defp key_storable(key) when is_binary(key) and key != "" do
    if Setup.data_dir(),
      do: :ok,
      else: {400, "no data volume to keep the API key on", "invalid_request_error"}
  end

  defp key_storable(_key), do: :ok

  defp apply_backend do
    LlmOs.Application.apply_backend()
    :ok
  end

  defp url(u) when is_binary(u) do
    case URI.parse(u) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, u}

      _ ->
        bad("upstream must be an http:// or https:// URL")
    end
  end

  defp url(_), do: bad("upstream must be an http:// or https:// URL")

  defp builtin_model(nil), do: {:ok, nil}

  defp builtin_model(m) when is_binary(m) do
    if m in models(), do: {:ok, m}, else: bad("model must be one of the GGUF files in models")
  end

  defp builtin_model(_), do: bad("model must be a string")

  defp lang(nil), do: {:ok, nil}
  defp lang(l) when l in ["ko", "en"], do: {:ok, l}
  defp lang(_), do: bad(~s(lang must be "ko" or "en"))

  defp tz(nil), do: {:ok, nil}

  defp tz(t) when is_binary(t) do
    if LlmOs.TimeZone.valid?(t), do: {:ok, t}, else: bad("tz must be one of the ids in timezones")
  end

  defp tz(_), do: bad("tz must be a string")

  defp only_tz(b) do
    if Map.has_key?(b, "api_key"),
      do: bad("api_key only applies to the gateway backend"),
      else: :ok
  end

  defp opt_string(b, k) do
    case b[k] do
      nil -> {:ok, nil}
      v when is_binary(v) -> {:ok, v}
      _ -> bad("#{k} must be a string")
    end
  end

  defp bad(msg), do: {400, msg, "invalid_request_error"}

  defp compact(m), do: for({k, v} <- m, v != nil, into: %{}, do: {k, v})

  defp public(nil, _tz), do: nil

  defp public(%{} = c, tz) do
    c |> Map.take(["backend", "upstream", "model", "lang"]) |> then(&if(tz, do: Map.put(&1, "tz", tz), else: &1))
  end

  # When the command line chose the backend and only a time zone is saved,
  # `current` is the backend running now with that zone, so a screen sees the
  # zone after a reboot; otherwise the saved choice (null when none).
  defp current_for_get do
    case {Setup.current(), Setup.tz()} do
      {nil, tz} when is_binary(tz) -> if Setup.cmdline_configured?(), do: in_effect(tz)
      {c, tz} -> public(c, tz)
    end
  end

  # The answer to the tz-only form: the saved choice, or, when the command
  # line chose the backend and nothing is saved, the backend running now
  # (`SetupCurrent` needs one; a bad llmos.backend= counts as gateway, as in
  # the router).
  defp in_effect(tz) do
    public(Setup.current(), tz) ||
      %{"backend" => if(LlmOs.Upstream.backend() == :builtin, do: "builtin", else: "gateway"), "tz" => tz}
  end

  defp has_api_key?(p) when is_binary(p) do
    case File.stat(p) do
      {:ok, %File.Stat{size: s}} when s > 0 -> true
      _ -> false
    end
  end

  defp has_api_key?(_), do: false

  defp models, do: LlmOs.Engine.list_models()

  defp json(conn, code, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(code, JSON.encode!(body))
  end

  defp error(conn, code, msg, type) do
    json(conn, code, %{error: %{message: msg, type: type}})
  end
end
