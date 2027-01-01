defmodule LlmOs.AdminToken do
  @moduledoc """
  Checks the administrator's authority in `x-llmos-admin-token`
  (docs/admin-token.ko.md, contract PR #54).

  Two forms:

    * a signed token `llmos1.<payload>.<signature>`: `<payload>` is the
      JSON object of `priv/schemas/llmos-admin-token.v1.schema.json` as
      base64url without padding, `<signature>` an Ed25519 signature over
      the ASCII bytes `llmos1.<payload>`. The machine holds public keys
      only (`/data/llmos/admin_keys`, `llmos.admin_key=<kid>:<key>`).
    * the shared secret (deprecated, accepted during the transition):
      compared in constant time, allows every scope.

  `check/4` is pure: the router hands it the header values, the scope the
  route needs, the id in the route and `config/1`. No dependency beyond OTP
  `:crypto`, Elixir's `JSON` and `Base`.
  """

  require Logger

  @prefix "llmos1."
  @max_life 3600
  @skew 60
  # 2026-01-01T00:00:00Z: before it the clock is not set and exp means nothing.
  @clock_floor 1_767_225_600
  @scopes ~w(approve setup tasks.submit tasks.verdict devices knowledge.write)
  # When this module was compiled. The image cannot be older than that, so a
  # clock before it is certainly behind (docs/admin-token.ko.md 5절).
  @built_at System.os_time(:second)

  @schema_path Path.expand("../../priv/schemas/llmos-admin-token.v1.schema.json", __DIR__)
  @external_resource @schema_path
  @schema @schema_path |> File.read!() |> JSON.decode!()
  :ok = LlmOs.Schema.check!(@schema)

  @type info :: %{required(String.t()) => String.t()}
  @type code ::
          :admin_key_missing
          | :token_missing
          | :token_invalid
          | :token_expired
          | :token_not_yet_valid
          | :token_scope
          | :secret_disabled
          | :clock_unset

  @doc "The scopes a signed token may carry."
  def scopes, do: @scopes

  @doc "Longest lifetime (`exp - iat`) in seconds."
  def max_life, do: @max_life

  @doc """
  Checks `values` (the header's values: `[]`, `[token]`, or more) for
  `scope` on the route's `id` (`nil` when the route has none).

  `config`: `%{keys: %{kid => <<32-byte public key>>}, secret: binary | nil,
  mode: :both | :signed | :secret, now: unix seconds}`.

  `{:ok, info}` with `info` for the audit entry (`%{"method" => "signed",
  "kid", "jti"}` or `%{"method" => "secret"}`; never the token), or
  `{:error, code, message}`.
  """
  @spec check([String.t()], String.t(), String.t() | nil, map) ::
          {:ok, info} | {:error, code, String.t()}
  def check(values, scope, id, config) when scope in @scopes do
    signed? = config.mode != :secret and config.keys != %{}
    secret? = config.mode != :signed and is_binary(config.secret)

    cond do
      not signed? and not secret? ->
        {:error, :admin_key_missing,
         "this machine has no admin token (llmos.admin_token=) and no admin key (/data/llmos/admin_keys), so changes cannot be approved"}

      true ->
        case values do
          [@prefix <> _ = token] when config.mode != :secret -> signed(token, scope, id, config)
          [token] when is_binary(token) and token != "" -> secret(token, config)
          _ -> {:error, :token_missing, "missing admin token (x-llmos-admin-token)"}
        end
    end
  end

  defp secret(_token, %{mode: :signed}),
    do:
      {:error, :secret_disabled,
       "the shared admin secret is turned off (llmos.admin_auth=signed); use a signed token"}

  defp secret(token, %{secret: key}) when is_binary(key) and byte_size(token) == byte_size(key) do
    if Plug.Crypto.secure_compare(token, key),
      do: {:ok, %{"method" => "secret"}},
      else: invalid()
  end

  defp secret(_token, _config), do: invalid()

  defp signed(_token, _scope, _id, %{now: now}) when now < @clock_floor,
    do:
      {:error, :clock_unset,
       "this machine's clock is not set (before 2026-01-01), so signed admin tokens cannot be checked"}

  defp signed(token, scope, id, %{keys: keys, now: now}) do
    with {:ok, p} <- payload(token, keys),
         :ok <- times(p, now) do
      cond do
        scope not in p["scope"] ->
          {:error, :token_scope, "this admin token does not allow #{scope}"}

        Map.has_key?(p, "sub") and p["sub"] != id ->
          {:error, :token_scope,
           "this admin token is for another #{if scope == "approve", do: "approval", else: "task"}"}

        true ->
          {:ok, %{"method" => "signed", "kid" => p["kid"], "jti" => p["jti"]}}
      end
    end
  end

  # Format, payload, key and signature fail alike: the answer does not say
  # which part of a forgery was wrong.
  defp payload(token, keys) do
    with [_, b64, sig64] <- String.split(token, ".", parts: 3),
         {:ok, json} <- Base.url_decode64(b64, padding: false),
         {:ok, sig} <- Base.url_decode64(sig64, padding: false),
         64 <- byte_size(sig),
         {:ok, %{"kid" => kid} = p} when is_binary(kid) <- JSON.decode(json),
         {:ok, pub} <- Map.fetch(keys, kid),
         true <- :crypto.verify(:eddsa, :none, @prefix <> b64, sig, [pub, :ed25519]),
         :ok <- LlmOs.Schema.validate(@schema, p),
         true <- p["exp"] - p["iat"] <= @max_life do
      {:ok, p}
    else
      _ -> invalid()
    end
  end

  defp times(p, now) do
    cond do
      p["iat"] > now + @skew ->
        {:error, :token_not_yet_valid, "this admin token is not valid yet (iat is in the future)"}

      now >= p["exp"] + @skew ->
        {:error, :token_expired, "this admin token has expired"}

      true ->
        :ok
    end
  end

  defp invalid, do: {:error, :token_invalid, "invalid admin token"}

  @doc """
  What the machine can tell about its own wall clock at `now` (unix
  seconds). The guest reads the hardware clock as UTC and has no NTP
  (docs/admin-token.ko.md 5절), so this is only what the clock gives away:

    * `:unset`: before 2026-01-01. Every signed token is refused
      (`clock_unset`).
    * `{:behind, seconds}`: before this image was built, so at least that far
      behind. Tokens are still judged by it (the contract's `now`), and a
      token up to that far past its `exp` passes. Said once at boot.
    * `:ok`: nothing against it. A clock that runs ahead, or behind by less
      than the image's age, cannot be told from a right one.
  """
  def clock_state(now) do
    cond do
      now < @clock_floor -> :unset
      now < @built_at -> {:behind, @built_at - now}
      true -> :ok
    end
  end

  @doc "When this module was compiled (unix seconds)."
  def built_at, do: @built_at

  @doc "Says at boot, on the console, what `clock_state/1` found when it is not `:ok`."
  def warn_clock(now \\ System.os_time(:second)) do
    case clock_state(now) do
      :ok ->
        :ok

      :unset ->
        Logger.warning(
          "the clock is not set (before 2026-01-01): signed admin tokens are refused with clock_unset until it is"
        )

      {:behind, s} ->
        Logger.warning(
          "the clock is at least #{s} s behind (before this image was built): admin tokens up to that far past exp would pass; set the hardware clock to UTC"
        )
    end
  end

  @doc """
  The configuration `check/4` needs, from the command line and the data
  volume. `secret` is the shared secret the router already reads
  (`llmos.admin_token`, `/data/llmos/admin_token`). Read on every request,
  so adding or removing a key line takes effect at once.
  """
  def config(secret) do
    mode = mode(LlmOs.Cmdline.get("llmos.admin_auth"))

    if mode == :both and is_binary(secret) and String.starts_with?(secret, @prefix) do
      warn_once(
        :secret_prefix,
        "the shared admin secret starts with #{@prefix} and is read as a signed token; change it"
      )
    end

    %{keys: keys(), secret: secret, mode: mode, now: System.os_time(:second)}
  end

  defp mode(nil), do: :both
  defp mode("both"), do: :both
  defp mode("signed"), do: :signed
  defp mode("secret"), do: :secret

  defp mode(other) do
    warn_once(
      {:mode, other},
      "llmos.admin_auth=#{other} is not both, signed or secret; using signed"
    )

    :signed
  end

  @doc """
  The public keys the machine trusts: `llmos.admin_key=<kid>:<key>` and the
  lines `<kid> ed25519 <key>` of `llmos.admin_keys_file` (default
  `/data/llmos/admin_keys`). Keys are 32 bytes, base64url without padding.
  """
  def keys do
    file = LlmOs.Cmdline.get("llmos.admin_keys_file", "/data/llmos/admin_keys")

    from_file =
      case File.read(file) do
        {:ok, text} -> parse_keys(text)
        _ -> %{}
      end

    case LlmOs.Cmdline.get("llmos.admin_key") do
      nil ->
        from_file

      v ->
        case String.split(v, ":", parts: 2) do
          [kid, key] -> add_key(from_file, kid, key, "llmos.admin_key")
          _ -> bad_key("llmos.admin_key", from_file)
        end
    end
  end

  @doc false
  def parse_keys(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {line, n}, acc ->
      case String.split(line) do
        [] -> acc
        ["#" <> _ | _] -> acc
        [kid, "ed25519", key] -> add_key(acc, kid, key, "admin_keys line #{n}")
        _ -> bad_key("admin_keys line #{n}", acc)
      end
    end)
  end

  defp add_key(acc, kid, key, where) do
    with true <- kid =~ ~r/\A[A-Za-z0-9._-]{1,32}\z/,
         {:ok, pub} when byte_size(pub) == 32 <- Base.url_decode64(key, padding: false) do
      Map.put(acc, kid, pub)
    else
      _ -> bad_key(where, acc)
    end
  end

  defp bad_key(where, acc) do
    warn_once(
      {:bad_key, where},
      "#{where}: not `<kid> ed25519 <32-byte key, base64url>`; ignored"
    )

    acc
  end

  defp warn_once(key, msg) do
    k = {__MODULE__, :warned, key}

    unless :persistent_term.get(k, false) do
      :persistent_term.put(k, true)
      Logger.warning(msg)
    end
  end

  @doc """
  Signs a payload with an Ed25519 private key (32-byte seed). The machine
  never calls this (it has no private key); `tools/admin-token` and the
  tests do.
  """
  def sign(%{} = payload, priv) when byte_size(priv) == 32 do
    b64 = payload |> JSON.encode!() |> Base.url_encode64(padding: false)
    sig = :crypto.sign(:eddsa, :none, @prefix <> b64, [priv, :ed25519])
    @prefix <> b64 <> "." <> Base.url_encode64(sig, padding: false)
  end

  @doc "A new key pair: `{public, private}`, 32 bytes each."
  def keypair, do: :crypto.generate_key(:eddsa, :ed25519)
end
