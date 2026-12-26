defmodule LlmOs.SetupApi do
  @moduledoc """
  The backend choice over HTTP, for screens that are not the console
  (the Flutter screen, `LlmOs.Display`). Same data as the console's first
  screen: everything is read and written through `LlmOs.Setup`.

      GET  /v1/llmos/setup
        200 {"needed": bool, "configured_by": "cmdline" | "saved" | null,
             "current": {"backend", "upstream", "model", "lang", "tz"} | null,
             "has_api_key": bool, "models": ["/data/models/x.gguf", ...],
             "timezones": [{"id", "offset_minutes", "dst", "names"}, ...],
             "lang": "ko" | "en" | null (none chosen yet)}

      POST /v1/llmos/setup
        {"backend": "gateway", "upstream": "https://host/v1", "model": "name",
         "api_key": "..." (optional; "" deletes it, absent keeps it)}
        {"backend": "builtin", "model": "/data/models/x.gguf"}
        {"tz": "Asia/Seoul", "lang": "ko"}  (one or both; the backend choice stays)
        The forms with a backend take "tz" (one of `timezones[].id`) and
        "lang" too; absent keeps the saved one.
        200 {"saved": bool, "applies": "now", "current": {...}}
        400 bad field, or an api_key with no data volume to keep it in
        403 no admin token where one is needed (below)
        409 the kernel command line chooses the backend (not for the form without one)
        503 the change could not be written to the audit log; nothing changed

  The API key never comes back. A change applies at once
  (`LlmOs.Application.apply_backend/0`); `saved` is false when there is no
  data volume and the choice lasts for this boot only.

  Who may (docs/setup-approval.ko.md): over the network everything needs the
  admin token in `x-llmos-admin-token` (a signed token with scope `setup`, or
  the shared secret during the transition: docs/admin-token.ko.md). The
  local listeners (`LlmOs.Display.Local`) need it for a new gateway address
  or key; going back to the built-in engine, and changes of only the model,
  the language or the time zone, need none there. Every change of the
  destination is a `setup` audit entry, written before the change. A key
  stays only with the address it was entered for.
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
      timezones: LlmOs.TimeZone.all(),
      lang: Setup.lang()
    })
  end

  # Time zone and language (docs/timezone.ko.md 4절, docs/language.ko.md 4절):
  # no backend, so the command line choosing the backend does not matter.
  def post(conn, body, remote_ok)
      when not is_map_key(body, "backend") and (is_map_key(body, "tz") or is_map_key(body, "lang")) do
    with :ok <- allowed(conn, remote_ok),
         {:ok, settings} <- settings(body) do
      saved = Setup.put(settings) == :ok
      json(conn, 200, %{saved: saved, applies: "now", current: in_effect()})
    else
      {code, msg, type} -> error(conn, code, msg, type)
      {status, msg, type, code} -> json(conn, status, %{error: %{message: msg, type: type, code: code}})
    end
  end

  def post(conn, body, remote_ok) do
    with :ok <- allowed(conn, remote_ok),
         :ok <- not_cmdline(),
         {:ok, choice, api_key} <- validate(body),
         :ok <- key_storable(api_key),
         {:ok, result} <- Setup.change(choice, api_key, &authorize(conn, remote_ok, &1)) do
      apply_backend()

      json(conn, 200, %{
        saved: result == :ok,
        applies: "now",
        current: public(Setup.current())
      })
    else
      {:error, reason} -> refused(conn, reason)
      {code, msg, type} -> error(conn, code, msg, type)
      {status, msg, type, code} -> json(conn, status, %{error: %{message: msg, type: type, code: code}})
    end
  end

  # A change of the destination: the token, or, on this machine only, the way
  # back to the built-in engine.
  defp authorize(_conn, {:ok, info}, _change), do: {:ok, "admin", info}

  defp authorize(%{private: %{llmos_local: true}}, _, %{"after" => %{"backend" => "builtin"}}),
    do: {:ok, "local", nil}

  defp authorize(_conn, {:error, status, msg, type, code}, _change),
    do: {:error, {status, msg, type, code}}

  defp refused(conn, {status, msg, type, code}),
    do: json(conn, status, %{error: %{message: msg, type: type, code: code}})

  defp refused(conn, :persistence_degraded),
    do: error(conn, 503, LlmOs.Task.persistence_msg(), "persistence_degraded")

  defp refused(conn, :configured_by_cmdline) do
    {code, msg, type} = by_cmdline()
    error(conn, code, msg, type)
  end

  @doc false
  def validate(%{"backend" => "gateway"} = b) do
    with {:ok, upstream} <- url(b["upstream"]),
         {:ok, model} <- opt_string(b, "model"),
         {:ok, lang} <- lang(b["lang"]),
         {:ok, tz} <- tz(b["tz"]),
         {:ok, key} <- key(b) do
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
    if Setup.cmdline_configured?(), do: by_cmdline(), else: :ok
  end

  defp by_cmdline,
    do: {409, "the kernel command line chooses the backend", "configured_by_cmdline"}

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

  # The address is shown in the audit log, so it may carry no secret.
  defp url(u) when is_binary(u) do
    case LlmOs.Upstream.parse_url(u) do
      {:ok, _} -> {:ok, u}
      {:error, _} -> bad_url()
    end
  end

  defp url(_), do: bad_url()

  defp bad_url,
    do:
      bad(
        "upstream must be an http:// or https:// URL without user name, password, query or fragment"
      )

  # Never quoted in an error.
  defp key(b) do
    with {:ok, k} when is_binary(k) <- opt_string(b, "api_key") do
      trimmed = String.trim(k)

      if LlmOs.Upstream.valid_key?(trimmed) and (trimmed != "" or k == ""),
        do: {:ok, trimmed},
        else: bad("api_key must be printable ASCII")
    end
  end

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

  defp settings(b) do
    with {:ok, tz} <- tz(b["tz"]),
         {:ok, lang} <- lang(b["lang"]) do
      cond do
        Map.has_key?(b, "api_key") -> bad("api_key only applies to the gateway backend")
        tz == nil and lang == nil -> bad("tz or lang must be a string")
        true -> {:ok, compact(%{"tz" => tz, "lang" => lang})}
      end
    end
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

  defp public(nil), do: nil

  defp public(%{} = c) do
    c
    |> Map.take(["backend", "upstream", "model"])
    |> Map.merge(compact(%{"tz" => Setup.tz(), "lang" => Setup.lang()}))
  end

  # When the command line chose the backend and only a time zone or a language
  # is saved, `current` is the backend running now with them, so a screen
  # sees them after a reboot; otherwise the saved choice (null when none).
  defp current_for_get do
    if Setup.cmdline_configured?() and (Setup.tz() || Setup.lang()),
      do: in_effect(),
      else: public(Setup.current())
  end

  # The answer to the form without a backend: the saved choice, or, when the
  # command line chose the backend and nothing is saved, the backend running
  # now (`SetupCurrent` needs one; a bad llmos.backend= counts as gateway, as
  # in the router).
  defp in_effect do
    public(
      Setup.current() ||
        %{"backend" => if(LlmOs.Upstream.backend() == :builtin, do: "builtin", else: "gateway")}
    )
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
