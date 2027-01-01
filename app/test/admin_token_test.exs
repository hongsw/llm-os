defmodule LlmOs.AdminTokenTest do
  # Signed admin tokens (docs/admin-token.ko.md): LlmOs.AdminToken.check/4 is
  # pure, so every refusal is checked here without HTTP. The HTTP side
  # (approvals, setup, tasks) is in gateway_test, setup_api_test, task_test.
  # The key-file test sets the boot settings (one OS variable): not async.
  use ExUnit.Case

  alias LlmOs.AdminToken

  @now 1_798_012_800

  setup do
    {pub, priv} = AdminToken.keypair()
    {other_pub, other_priv} = AdminToken.keypair()

    %{
      priv: priv,
      other_priv: other_priv,
      other_pub: other_pub,
      config: %{keys: %{"k1" => pub}, secret: nil, mode: :both, now: @now}
    }
  end

  defp payload(extra) do
    Map.merge(
      %{
        "llmos_admin_token" => 1,
        "kid" => "k1",
        "scope" => ["approve"],
        "iat" => @now - 10,
        "exp" => @now + 300,
        "jti" => "jti_0123456789"
      },
      extra
    )
  end

  defp token(priv, extra \\ %{}), do: AdminToken.sign(payload(extra), priv)

  test "a token signed with a listed key, in scope, before exp: the administrator", %{
    priv: p,
    config: c
  } do
    assert {:ok, %{"method" => "signed", "kid" => "k1", "jti" => "jti_0123456789"} = info} =
             AdminToken.check([token(p)], "approve", "appr_1", c)

    # The audit gets the key and the token id, never the token.
    assert Map.keys(info) |> Enum.sort() == ["jti", "kid", "method"]
  end

  describe "forged tokens are invalid, all with one code" do
    test "signed with a key the machine does not list", %{other_priv: o, config: c} do
      assert {:error, :token_invalid, _} = AdminToken.check([token(o)], "approve", "a", c)
    end

    test "naming a kid the machine does not have", %{priv: p, config: c} do
      assert {:error, :token_invalid, _} =
               AdminToken.check([token(p, %{"kid" => "nobody"})], "approve", "a", c)
    end

    test "payload changed after signing (a wider scope, a later exp)", %{priv: p, config: c} do
      "llmos1." <> rest = token(p)
      [_b64, sig] = String.split(rest, ".")

      for change <- [%{"scope" => ["approve", "setup"]}, %{"exp" => @now + 3000}] do
        b64 = payload(change) |> JSON.encode!() |> Base.url_encode64(padding: false)
        forged = "llmos1." <> b64 <> "." <> sig
        assert {:error, :token_invalid, _} = AdminToken.check([forged], "setup", nil, c)
      end
    end

    test "malformed", %{priv: p, config: c} do
      good = token(p)
      [_, b64, sig] = String.split(good, ".")

      for bad <- [
            "llmos1.",
            "llmos1.x",
            "llmos1.#{b64}",
            "llmos1.#{b64}.#{sig}.extra",
            "llmos1.#{b64}.#{String.slice(sig, 0, 20)}",
            "llmos1.#{b64}=.#{sig}",
            "llmos1.!!!.#{sig}",
            "llmos1." <> Base.url_encode64("[1]", padding: false) <> "." <> sig,
            "llmos1." <> Base.url_encode64("not json", padding: false) <> "." <> sig
          ] do
        assert {:error, :token_invalid, _} = AdminToken.check([bad], "approve", "a", c), bad
      end
    end

    test "properly signed but not a v1 payload", %{priv: p, config: c} do
      for extra <- [
            %{"llmos_admin_token" => 2},
            %{"admin" => true},
            %{"scope" => []},
            %{"scope" => ["root"]},
            %{"jti" => "x"},
            %{"exp" => "soon"},
            %{"scope" => ["setup"], "sub" => "x"}
          ] do
        assert {:error, :token_invalid, _} = AdminToken.check([token(p, extra)], "setup", nil, c),
               inspect(extra)
      end
    end

    test "living longer than 3600 seconds", %{priv: p, config: c} do
      t = token(p, %{"iat" => @now, "exp" => @now + 3601})
      assert {:error, :token_invalid, _} = AdminToken.check([t], "approve", "a", c)
      t = token(p, %{"iat" => @now, "exp" => @now + 3600})
      assert {:ok, _} = AdminToken.check([t], "approve", "a", c)
    end
  end

  describe "time" do
    test "expired, with 60 seconds of skew", %{priv: p, config: c} do
      t = token(p, %{"iat" => @now - 400, "exp" => @now - 61})
      assert {:error, :token_expired, _} = AdminToken.check([t], "approve", "a", c)
      t = token(p, %{"iat" => @now - 400, "exp" => @now - 60})
      assert {:error, :token_expired, _} = AdminToken.check([t], "approve", "a", c)
      t = token(p, %{"iat" => @now - 400, "exp" => @now - 59})
      assert {:ok, _} = AdminToken.check([t], "approve", "a", c)
    end

    test "issued in the future", %{priv: p, config: c} do
      t = token(p, %{"iat" => @now + 61, "exp" => @now + 300})
      assert {:error, :token_not_yet_valid, _} = AdminToken.check([t], "approve", "a", c)
      t = token(p, %{"iat" => @now + 60, "exp" => @now + 300})
      assert {:ok, _} = AdminToken.check([t], "approve", "a", c)
    end

    test "a machine whose clock is not set refuses every signed token", %{priv: p, config: c} do
      c = %{c | now: 1_000}
      t = token(p, %{"iat" => 900, "exp" => 1_100})
      assert {:error, :clock_unset, _} = AdminToken.check([t], "approve", "a", c)
    end

    # Measured in QEMU guests (scripts/clock-test.py, docs/admin-token.ko.md
    # 5절): the guest takes the hardware clock as UTC, exactly. Shifted the way
    # a local-time hardware clock shifts it, the same tokens give these answers.
    test "a clock 9 hours ahead (local-time RTC, UTC+9) refuses fresh tokens as expired",
         %{priv: p, config: c} do
      c = %{c | now: @now + 9 * 3600}
      fresh = token(p, %{"iat" => @now, "exp" => @now + 300})
      assert {:error, :token_expired, _} = AdminToken.check([fresh], "approve", "a", c)
    end

    test "a clock 5 hours behind (local-time RTC, UTC-5) refuses fresh tokens and lets old ones through",
         %{priv: p, config: c} do
      c = %{c | now: @now - 5 * 3600}
      fresh = token(p, %{"iat" => @now, "exp" => @now + 300})
      assert {:error, :token_not_yet_valid, _} = AdminToken.check([fresh], "approve", "a", c)
      # Issued five hours ago and expired 4 h 55 min ago by the real time
      # (a leaked old token), still good by the guest's.
      old = token(p, %{"iat" => @now - 5 * 3600 - 100, "exp" => @now - 5 * 3600 + 200})
      assert {:ok, _} = AdminToken.check([old], "approve", "a", c)
      # One from two hours ago is "not yet valid" there.
      old2h = token(p, %{"iat" => @now - 7500, "exp" => @now - 7200})
      assert {:error, :token_not_yet_valid, _} = AdminToken.check([old2h], "approve", "a", c)
    end

    test "what the clock gives away about itself" do
      assert AdminToken.clock_state(0) == :unset
      assert AdminToken.clock_state(1_767_225_599) == :unset
      built = AdminToken.built_at()
      assert AdminToken.clock_state(built - 3600) == {:behind, 3600}
      assert AdminToken.clock_state(built) == :ok
      assert AdminToken.clock_state(System.os_time(:second)) == :ok
      assert AdminToken.clock_state(built + 86_400) == :ok
    end

    test "the boot warning says what is wrong" do
      import ExUnit.CaptureLog
      assert capture_log(fn -> AdminToken.warn_clock(1_000) end) =~ "clock_unset"

      assert capture_log(fn -> AdminToken.warn_clock(AdminToken.built_at() - 60) end) =~
               "at least 60 s behind"

      assert capture_log(fn -> AdminToken.warn_clock(System.os_time(:second)) end) == ""
    end
  end

  test "knowledge writes require their own scope and honor source binding", %{priv: p, config: c} do
    t = token(p, %{"scope" => ["knowledge.write"], "sub" => "aurora"})
    assert {:ok, _} = AdminToken.check([t], "knowledge.write", "aurora", c)
    assert {:error, :token_scope, _} = AdminToken.check([t], "knowledge.write", "hanbit", c)
    assert {:error, :token_scope, _} = AdminToken.check([t], "devices", nil, c)

    for scope <- ["setup", "devices", "approve"] do
      other = token(p, %{"scope" => [scope]})
      assert {:error, :token_scope, _} = AdminToken.check([other], "knowledge.write", "aurora", c)
    end

    any = token(p, %{"scope" => ["knowledge.write"]})
    assert {:ok, _} = AdminToken.check([any], "knowledge.write", "hanbit", c)
  end

  describe "scope" do
    test "a token for something else does not approve", %{priv: p, config: c} do
      for s <- ["setup", "tasks.submit", "tasks.verdict"] do
        t = token(p, %{"scope" => [s]})
        assert {:error, :token_scope, _} = AdminToken.check([t], "approve", "a", c)
        assert {:ok, _} = AdminToken.check([t], s, (s == "tasks.verdict" && "t") || nil, c)
      end

      t = token(p, %{"scope" => ["setup", "tasks.submit"]})
      assert {:ok, _} = AdminToken.check([t], "tasks.submit", nil, c)
      assert {:error, :token_scope, _} = AdminToken.check([t], "approve", "a", c)
    end

    test "sub binds to one approval or one task", %{priv: p, config: c} do
      t = token(p, %{"sub" => "appr_1"})
      assert {:ok, _} = AdminToken.check([t], "approve", "appr_1", c)
      assert {:error, :token_scope, _} = AdminToken.check([t], "approve", "appr_2", c)

      t = token(p, %{"scope" => ["tasks.verdict"], "sub" => "task-a"})
      assert {:ok, _} = AdminToken.check([t], "tasks.verdict", "task-a", c)
      assert {:error, :token_scope, _} = AdminToken.check([t], "tasks.verdict", "task-b", c)
    end
  end

  describe "the shared secret during the transition" do
    test "accepted in mode both, for every scope", %{config: c} do
      c = %{c | secret: "s3cret"}

      for s <- AdminToken.scopes() do
        assert {:ok, %{"method" => "secret"}} = AdminToken.check(["s3cret"], s, "x", c)
      end

      assert {:error, :token_invalid, _} = AdminToken.check(["s3cres"], "approve", "x", c)
      assert {:error, :token_invalid, _} = AdminToken.check(["s3"], "approve", "x", c)
    end

    test "the secret alone, no keys: as before", %{priv: p} do
      c = %{keys: %{}, secret: "s3cret", mode: :both, now: @now}
      assert {:ok, %{"method" => "secret"}} = AdminToken.check(["s3cret"], "approve", "x", c)
      assert {:error, :token_invalid, _} = AdminToken.check([token(p)], "approve", "x", c)
    end

    test "refused with llmos.admin_auth=signed", %{priv: p, config: c} do
      c = %{c | secret: "s3cret", mode: :signed}
      assert {:error, :secret_disabled, _} = AdminToken.check(["s3cret"], "approve", "x", c)
      assert {:ok, _} = AdminToken.check([token(p)], "approve", "x", c)
    end

    test "llmos.admin_auth=secret does not look at signed tokens", %{priv: p, config: c} do
      c = %{c | secret: "s3cret", mode: :secret}
      assert {:error, :token_invalid, _} = AdminToken.check([token(p)], "approve", "x", c)
      assert {:ok, _} = AdminToken.check(["s3cret"], "approve", "x", c)
    end
  end

  test "no key and no secret: nothing can be approved", %{priv: p} do
    for mode <- [:both, :signed, :secret] do
      c = %{keys: %{}, secret: nil, mode: mode, now: @now}
      assert {:error, :admin_key_missing, msg} = AdminToken.check([token(p)], "approve", "x", c)
      assert msg =~ "no admin token"
    end

    # Only a secret, but signed only: as good as none.
    c = %{keys: %{}, secret: "s3cret", mode: :signed, now: @now}
    assert {:error, :admin_key_missing, _} = AdminToken.check(["s3cret"], "approve", "x", c)
  end

  test "no header, an empty one, or two", %{priv: p, config: c} do
    for v <- [[], [""], [token(p), token(p)]] do
      assert {:error, :token_missing, _} = AdminToken.check(v, "approve", "x", c)
    end
  end

  describe "the key file" do
    test "lines, comments, bad lines ignored", %{other_pub: o} do
      key = Base.url_encode64(o, padding: false)

      text = """
      # kid   kind     key
      k2      ed25519  #{key}

      bad     ed25519  short
      ../x    ed25519  #{key}
      k3      rsa      #{key}
      k4 ed25519 #{key} extra
      """

      import ExUnit.CaptureLog
      capture_log(fn -> send(self(), {:keys, AdminToken.parse_keys(text)}) end)
      assert_received {:keys, keys}
      assert keys == %{"k2" => o}
    end

    @tag :tmp_dir
    test "removing a key's line revokes its tokens at once", %{tmp_dir: dir, priv: p, config: c} do
      old = System.get_env("KERNEL_CMDLINE")

      on_exit(fn ->
        if old,
          do: System.put_env("KERNEL_CMDLINE", old),
          else: System.delete_env("KERNEL_CMDLINE")
      end)

      file = Path.join(dir, "admin_keys")
      File.write!(file, "k1 ed25519 #{Base.url_encode64(c.keys["k1"], padding: false)}\n")
      System.put_env("KERNEL_CMDLINE", "llmos.admin_keys_file=#{file}")

      assert {:ok, _} =
               AdminToken.check([token(p)], "approve", "a", %{c | keys: AdminToken.keys()})

      File.write!(file, "# k1 removed\n")
      assert AdminToken.keys() == %{}
    end
  end

  @tag :tmp_dir
  test "tools/admin-token.exs makes keys and tokens the machine accepts", %{tmp_dir: dir} do
    tool = Path.expand("../../tools/admin-token.exs", __DIR__)
    {line, 0} = System.cmd("elixir", [tool, "keygen", "ci1", dir], stderr_to_stdout: false)
    keys = AdminToken.parse_keys(line)
    assert Map.keys(keys) == ["ci1"]
    assert File.stat!(Path.join(dir, "ci1.key")).mode |> Bitwise.band(0o777) == 0o600

    {tok, 0} =
      System.cmd("elixir", [tool, "sign", Path.join(dir, "ci1.key"), "approve", "--sub", "appr_7"])

    {knowledge, 0} =
      System.cmd("elixir", [
        tool,
        "sign",
        Path.join(dir, "ci1.key"),
        "knowledge.write",
        "--sub",
        "source"
      ])

    c = %{keys: keys, secret: nil, mode: :both, now: System.os_time(:second)}
    assert {:ok, _} = AdminToken.check([String.trim(knowledge)], "knowledge.write", "source", c)

    assert {:error, :token_scope, _} =
             AdminToken.check([String.trim(knowledge)], "knowledge.write", "other", c)

    assert {:ok, %{"kid" => "ci1"}} = AdminToken.check([String.trim(tok)], "approve", "appr_7", c)
    assert {:error, :token_scope, _} = AdminToken.check([String.trim(tok)], "setup", nil, c)
  end
end
