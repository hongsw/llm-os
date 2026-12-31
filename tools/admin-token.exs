# Signed admin tokens for llm-os (docs/admin-token.ko.md). Run on the
# administrator's computer or in CI, never on the machine: the machine holds
# the public key only. Needs Elixir 1.18+ (JSON) and OTP crypto; nothing else.
#
#   elixir tools/admin-token.exs keygen <kid> <dir>
#       writes <dir>/<kid>.key (private key, mode 0600) and prints the line
#       for the machine's /data/llmos/admin_keys
#   elixir tools/admin-token.exs sign <dir>/<kid>.key <scope>[,<scope>] [--sub ID] [--ttl SECONDS]
#       prints a token for the x-llmos-admin-token header. Scopes: approve,
#       setup, tasks.submit, tasks.verdict, devices, knowledge.write. --ttl defaults to 300, at most 3600.
#       The kid is the key file's name without .key.
#
# Example:
#   curl -H "x-llmos-admin-token: $(elixir tools/admin-token.exs sign ~/.llmos/2026-12a.key approve --sub appr_1)" ...

defmodule AdminTokenTool do
  @scopes ~w(approve setup tasks.submit tasks.verdict devices knowledge.write)

  def main(["keygen", kid, dir]) do
    unless kid =~ ~r/\A[A-Za-z0-9._-]{1,32}\z/, do: die("kid must match [A-Za-z0-9._-]{1,32}")
    path = Path.join(dir, kid <> ".key")
    if File.exists?(path), do: die("#{path} exists; not overwriting")
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    File.mkdir_p!(dir)
    File.write!(path, b64(priv) <> "\n")
    File.chmod!(path, 0o600)
    IO.puts(:stderr, "private key: #{path} (keep it off the machine)")
    IO.puts("#{kid} ed25519 #{b64(pub)}")
  end

  def main(["sign", key_path, scopes | opts]) do
    {flags, rest, bad} = OptionParser.parse(opts, strict: [sub: :string, ttl: :integer])
    if rest != [] or bad != [], do: usage()
    scope = String.split(scopes, ",", trim: true)
    if scope == [] or Enum.any?(scope, &(&1 not in @scopes)), do: die("scopes: " <> Enum.join(@scopes, ", "))
    ttl = flags[:ttl] || 300
    if ttl < 1 or ttl > 3600, do: die("--ttl must be 1..3600")

    priv =
      case key_path |> File.read!() |> String.trim() |> Base.url_decode64(padding: false) do
        {:ok, k} when byte_size(k) == 32 -> k
        _ -> die("#{key_path} is not a key written by keygen")
      end

    now = System.os_time(:second)

    payload =
      %{
        "llmos_admin_token" => 1,
        "kid" => Path.basename(key_path, ".key"),
        "scope" => scope,
        "iat" => now,
        "exp" => now + ttl,
        "jti" => b64(:crypto.strong_rand_bytes(12))
      }
      |> then(fn p -> if flags[:sub], do: Map.put(p, "sub", flags[:sub]), else: p end)

    if payload["sub"] && (length(scope) != 1 or hd(scope) not in ~w(approve tasks.verdict knowledge.write)),
      do: die("--sub needs exactly one scope: approve, tasks.verdict or knowledge.write")

    body = "llmos1." <> b64(JSON.encode!(payload))
    IO.puts(body <> "." <> b64(:crypto.sign(:eddsa, :none, body, [priv, :ed25519])))
  end

  def main(_), do: usage()

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
  defp usage, do: die("usage: see the head of tools/admin-token.exs")

  defp die(msg) do
    IO.puts(:stderr, msg)
    System.halt(2)
  end
end

AdminTokenTool.main(System.argv())
