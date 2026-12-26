defmodule LlmOs.LanguageTest do
  @moduledoc """
  The language chosen on the first boot (docs/language.ko.md): asked before
  anything else, saved like the time zone, kept by every other change and by
  the conversation, and what it does to `x-llmos-lang`.
  """
  use ExUnit.Case
  import ExUnit.CaptureIO
  import Plug.Test

  alias LlmOs.{Console, Setup}

  @url "http://127.0.0.1:1/v1"

  setup ctx do
    old = for v <- ["UNIAPP_DATA", "KERNEL_CMDLINE"], do: {v, System.get_env(v)}
    dir = Path.join(System.tmp_dir!(), "llmos-lang-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "llmos"))
    if ctx[:no_disk], do: System.delete_env("UNIAPP_DATA"), else: System.put_env("UNIAPP_DATA", dir)
    # A gateway, so that the console does not wait for an engine.
    cmdline("llmos.upstream=#{@url} llmos.admin_token=adm")
    Setup.reload()

    on_exit(fn ->
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      File.rm_rf!(dir)
      Setup.reload()
    end)

    %{json: Path.join(dir, "llmos/setup.json")}
  end

  defp cmdline(s), do: System.put_env("KERNEL_CMDLINE", s)

  # A boot from what is on the disk, up to the first question.
  defp boot(file, saved) do
    if saved, do: File.write!(file, JSON.encode!(saved))
    Setup.reload()
    console(%{Console.new("en") | stage: :boot}, [:go])
  end

  defp type(st, lines), do: console(st, for(l <- lines, do: {:line, l}))

  defp console(st, messages) do
    out =
      capture_io(fn ->
        st = Enum.reduce(messages, st, fn m, st -> elem(Console.handle_info(m, st), 1) end)
        send(self(), {:console, st})
      end)

    assert_received {:console, st}
    {st, out}
  end

  defp req(method, body \\ nil, opts \\ []) do
    c = conn(method, "/v1/llmos/setup", body && JSON.encode!(body))
    c = Plug.Conn.put_req_header(c, "content-type", "application/json")
    c = if opts[:net], do: c, else: Plug.Conn.put_private(c, :llmos_local, true)
    c = if t = opts[:token], do: Plug.Conn.put_req_header(c, "x-llmos-admin-token", t), else: c
    c = LlmOs.Router.call(c, [])
    {c.status, JSON.decode!(c.resp_body)}
  end

  defp on_disk(file), do: JSON.decode!(File.read!(file))

  describe "the console" do
    test "asks first, in both languages; the next questions are in the chosen one", %{json: file} do
      {st, out} = boot(file, nil)
      assert st.stage == :lang
      assert out =~ "1  한국어 (Korean)" and out =~ "2  English"
      refute out =~ "Where are you"

      {ko, out} = type(st, ["1"])
      assert {ko.stage, ko.lang} == {:tz, "ko"}
      assert out =~ "어디에 계세요?"
      assert on_disk(file) == %{"lang" => "ko"}

      File.rm!(file)
      Setup.reload()
      {en, out} = type(st, ["2"])
      assert {en.stage, en.lang} == {:tz, "en"}
      assert out =~ "Where are you?"
      assert on_disk(file) == %{"lang" => "en"}
    end

    test "words do too; an empty line or anything else asks again", %{json: file} do
      {st, _} = boot(file, nil)
      for w <- ["", "3", "?", "こんにちは"], do: assert({%{stage: :lang}, _} = type(st, [w]))
      assert Setup.lang() == nil

      for {w, l} <- [{"안녕하세요", "ko"}, {"한국어", "ko"}, {"Korean", "ko"}, {"hello", "en"}, {"English", "en"}] do
        assert {%{stage: :tz, lang: ^l}, _} = type(st, [w])
      end
    end

    test "before the backend too, and not again after the power went between the two", %{json: file} do
      cmdline("llmos.upstream_model=m")
      {st, _} = console(%{Console.new("en") | stage: :wait_engine}, [{:engine_settled, :ready}])
      assert st.stage == :lang
      assert {%{stage: :menu}, out} = type(st, ["1"])
      assert out =~ "어떻게 대답할까요?"

      Setup.reload()
      assert on_disk(file) == %{"lang" => "ko"}
      {st, out} = console(%{Console.new("en") | stage: :wait_engine}, [{:engine_settled, :ready}])
      assert {st.stage, st.lang} == {:menu, "ko"}
      refute out =~ "English"
    end

    test "a disk of an older image: a saved language is not asked for, a missing one is, once", %{json: file} do
      old = %{"backend" => "gateway", "upstream" => @url, "model" => "m", "tz" => "Asia/Seoul"}
      assert {%{stage: :chat, lang: "ko"}, out} = boot(file, Map.put(old, "lang", "ko"))
      refute out =~ "Language"

      # An older console could save what it heard in the chat.
      for m <- [old, Map.put(old, "lang", "ja")] do
        {st, _} = boot(file, m)
        assert st.stage == :lang
        assert {%{stage: :chat, lang: "en"}, _} = type(st, ["2"])
        assert on_disk(file) == Map.put(old, "lang", "en")
        assert {%{stage: :chat}, _} = boot(file, nil)
      end
    end

    test "/lang asks again; an empty line keeps it", %{json: file} do
      {st, _} = boot(file, %{"lang" => "ko", "tz" => "Asia/Seoul"})
      assert st.stage == :chat
      {st, out} = type(st, ["/lang"])
      assert st.stage == :lang
      assert out =~ "(Enter: 한국어 (Korean))"
      assert {%{stage: :chat, lang: "ko"}, _} = type(st, [""])
      assert {%{stage: :chat, lang: "en"}, out} = type(st, ["2"])
      assert out =~ "Type and press Enter."
      assert on_disk(file) == %{"lang" => "en", "tz" => "Asia/Seoul"}
    end

    test "llmos.setup=1 asks for it again, unless the command line chose the backend", %{json: file} do
      File.write!(file, JSON.encode!(%{"backend" => "gateway", "upstream" => @url, "lang" => "ko", "tz" => "UTC"}))
      cmdline("llmos.setup=1")
      assert {%{stage: :lang}, _} = boot(file, nil)
      cmdline("llmos.setup=1 llmos.upstream=#{@url}")
      assert {%{stage: :chat}, _} = boot(file, nil)
    end

    test "the language of the conversation is not saved", %{json: file} do
      {st, _} = boot(file, %{"lang" => "ko"})
      # A question in another language on the way to the chat, and in it.
      assert st.stage == :tz
      {st, _} = type(st, ["Seoul"])
      {st, _} = type(%{st | gen: nil}, ["What is the capital of France?"])
      assert st.lang == "en"
      assert on_disk(file) == %{"lang" => "ko", "tz" => "Asia/Seoul"}

      # Nor with a backend chosen while the console speaks the other one.
      cmdline("llmos.admin_token=adm")
      choice = %{"backend" => "gateway", "upstream" => @url}
      assert {:ok, :ok} = Setup.change(choice, nil, fn _ -> {:ok, "console", nil} end)
      assert on_disk(file)["lang"] == "ko"
    end

    @tag :no_disk
    test "without a data disk: this boot only", %{json: file} do
      {st, _} = boot(file, nil)
      {st, out} = type(st, ["1"])
      assert st.stage == :tz
      assert out =~ "이번 부팅에만"
      # The Flutter screen, back from an app, does not ask again.
      assert {200, %{"lang" => "ko"}} = req(:get)
      Setup.reload()
      assert Setup.lang() == nil
    end
  end

  describe "HTTP" do
    test "null until chosen; alone, with the time zone, and kept by every other change", %{json: file} do
      cmdline("llmos.admin_token=adm")
      assert {200, %{"lang" => nil, "current" => nil}} = req(:get)
      assert {200, %{"saved" => true, "current" => %{"backend" => _, "lang" => "ko"}}} = req(:post, %{"lang" => "ko"})
      # There before a backend is.
      assert {200, %{"lang" => "ko", "current" => nil, "needed" => true}} = req(:get)

      assert {200, %{"current" => %{"lang" => "ko", "upstream" => @url}}} =
               req(:post, %{"backend" => "gateway", "upstream" => @url}, token: "adm")

      assert {200, %{"current" => %{"lang" => "ko"}}} = req(:post, %{"tz" => "Asia/Seoul"})

      assert on_disk(file) ==
               %{"backend" => "gateway", "upstream" => @url, "lang" => "ko", "tz" => "Asia/Seoul"}

      assert {200, _} = req(:post, %{"lang" => "en", "tz" => "UTC"})
      assert {200, %{"current" => c}} = req(:post, %{"backend" => "gateway", "upstream" => @url})
      assert c == %{"backend" => "gateway", "upstream" => @url, "lang" => "en", "tz" => "UTC"}
      Setup.reload()
      assert {200, %{"lang" => "en"}} = req(:get)
    end

    test "with the backend on the command line", %{json: file} do
      assert {200, %{"lang" => nil, "current" => nil}} = req(:get)
      assert {200, %{"current" => %{"backend" => "gateway", "lang" => "ko"}}} = req(:post, %{"lang" => "ko"})
      Setup.reload()
      assert {200, %{"lang" => "ko", "current" => %{"backend" => "gateway", "lang" => "ko"}}} = req(:get)
      assert on_disk(file) == %{"lang" => "ko"}
    end

    test "bad ones are 400s and change nothing" do
      for b <- [%{"lang" => "fr"}, %{"lang" => 1}, %{"lang" => nil}, %{"tz" => nil}, %{"lang" => "ko", "api_key" => "k"}, %{"tz" => "UTC", "lang" => "fr"}] do
        assert {400, _} = req(:post, b)
      end

      assert {Setup.lang(), Setup.tz()} == {nil, nil}
    end

    test "over the network only with the admin token" do
      for opts <- [[net: true], [net: true, token: "wrong"]] do
        assert {403, _} = req(:post, %{"lang" => "ko"}, opts)
        assert {403, _} = req(:post, %{"lang" => "ko", "tz" => "UTC"}, opts)
      end

      assert Setup.lang() == nil
      assert {200, _} = req(:post, %{"lang" => "ko"}, net: true, token: "adm")
      assert Setup.lang() == "ko"
    end
  end

  describe "a power cut while the language is saved" do
    @before %{"backend" => "gateway", "upstream" => @url, "lang" => "en", "tz" => "Asia/Seoul"}

    for {torn, lang} <- [{:spare, "en"}, {:file, "ko"}], left <- [:empty, :half] do
      @tag torn: {torn, lang, left}
      test "in the middle of the #{torn} (#{left}): #{lang}, and nothing else lost", %{json: file, torn: {torn, lang, left}} do
        File.write!(file, JSON.encode!(@before))
        Setup.reload()
        :ok = Setup.put(%{"lang" => "ko"})
        whole = File.read!(file)
        cut = if left == :empty, do: "", else: binary_part(whole, 0, div(byte_size(whole), 2))

        if torn == :spare do
          File.write!(file <> ".new", cut)
          File.write!(file, JSON.encode!(@before))
        else
          File.write!(file, cut)
        end

        Setup.reload()
        assert Setup.lang() == lang
        assert Setup.current() == Map.put(@before, "lang", lang)
      end
    end

    test "the first save of all: chosen, or asked again", %{json: file} do
      :ok = Setup.put(%{"lang" => "ko"})
      File.write!(file, "")
      Setup.reload()
      assert Setup.lang() == "ko"

      File.rm!(file)
      File.write!(file <> ".new", "{\"la")
      assert {%{stage: :lang}, _} = boot(file, nil)
    end
  end

  test "x-llmos-lang: the chosen language only where the conversation shows none" do
    lang = fn messages ->
      c = conn(:post, "/v1/chat/completions", JSON.encode!(%{model: "m", messages: messages}))
      c = LlmOs.Router.call(Plug.Conn.put_req_header(c, "content-type", "application/json"), [])
      Plug.Conn.get_resp_header(c, "x-llmos-lang")
    end

    user = &%{role: "user", content: &1}
    assert lang.([user.("ok")]) == ["en"]
    :ok = Setup.put(%{"lang" => "ko"})
    assert lang.([user.("2+2?")]) == ["ko"]
    assert lang.([user.("What is the capital of France?"), user.("ok")]) == ["en"]
    :ok = Setup.put(%{"lang" => "en"})
    assert lang.([user.("안녕하세요"), user.("ok")]) == ["ko"]
  end
end
