defmodule LlmOs.Console do
  @moduledoc """
  The text console: the first screen after boot, then a chat.

  First screen: which language, Korean or English (docs/language.ko.md),
  unless one is saved. Then say hi, and ask how this machine should answer, (1) through
  an external OpenAI-compatible API (URL, model, API key) or (2) with a
  model on the data disk. Then: where are you? A country or a city picks the
  time zone (`LlmOs.TimeZone`, docs/timezone.ko.md), used only for showing
  local time and telling the model the current time; the clock stays UTC.
  All are saved there (`LlmOs.Setup`), so the next boot goes straight to
  the chat. `/lang` and `/tz` in the chat ask for the language and the time
  zone again. `/setup` in the chat, `llmos.setup=1`
  on the kernel command line, or deleting `/data/llmos/setup.json` asks
  again. `llmos.console=off` turns the console off.

  A choice that changes where conversations go (backend, address, key) is
  shown first, without the key, and made only when the person confirms it:
  at the console that is the approval, also on a machine that has no
  administrator yet (docs/setup-approval.ko.md).

  On a machine that makes its own network API key (unless `llmos.api_key_auto=0`,
  docs/first-boot-key.ko.md) the boot that made it starts with the key, on
  the machine's screen only (`LlmOs.KeyScreen`), until Enter; `/key` shows it
  again and `/key new` makes another. The serial console never gets the key.

  Language starts as chosen and follows what the person types (docs/UX.md):
  a line in another script ("안녕하세요") switches the console's own words and,
  through `LlmOs.Lang`, the replies. That is for this boot: only the choice
  is saved.

  Input comes from two places, and either works at any time:

    * the serial console (`beam.smp`'s stdin), line by line; the kernel
      echoes what is typed there;
    * the keyboard (PS/2 i8042 or virtio-input), which the kernel delivers to
      the virtual terminal `/dev/tty1`. That terminal is put in
      non-canonical mode without echo (`LlmOs.Native.tty_mode/3`) and read
      here; this module echoes the keys itself, so that the one cursor on the
      screen is the serial console's mirror (kernel patch 9006).

  Output goes to stdout, which is the serial console and, mirrored, the
  framebuffer.
  """
  use GenServer
  require Logger

  alias LlmOs.{ApiKey, Apps, Chat, Devices, Engine, KeyScreen, Lang, Setup, TimeZone, Upstream}
  alias LlmOs.Console.LineEditor

  @keyboard "/dev/tty1"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Called once the boot lines are out (`LlmOs.Application`)."
  def go, do: send(__MODULE__, :go)

  @doc "Shows the API key as soon as the person is not in the middle of something (`LlmOs.Display`)."
  def show_key, do: send(__MODULE__, :show_key)

  # ------------------------------------------------------------------ state

  @impl true
  def init(_opts) do
    me = self()
    serial = start_serial(me)
    keyboard = start_keyboard(me)
    lang = Setup.lang() || Lang.default()
    {:ok, %{new(lang) | serial: serial, keyboard: keyboard}}
  end

  @doc false
  def new(lang) do
    %{
      stage: :boot,
      lang: lang,
      serial: nil,
      keyboard: nil,
      editors: %{},
      secret: false,
      history: [],
      gen: nil,
      form: %{},
      models: [],
      resume: nil,
      after_lang: nil
    }
  end

  # A crash report prints the state and the last message: an API key may be
  # in either.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :hidden)
    |> Map.replace(:message, :hidden)
    |> Map.replace(:log, [])
  end

  @impl true
  def handle_info(:go, %{stage: :boot} = st) do
    if LlmOs.ApiKey.show_at_boot?() and not flutter?() and KeyScreen.available?(),
      do: {:noreply, key_page(st, &begin/1)},
      else: {:noreply, begin(st)}
  end

  def handle_info(:go, st), do: {:noreply, st}

  # The Flutter screen gave up before it could show the key.
  def handle_info(:show_key, %{stage: stage} = st) do
    cond do
      not KeyScreen.available?() or stage == :key ->
        {:noreply, st}

      st.gen != nil or stage in [:boot, :wait_engine, :wait_model] ->
        Process.send_after(self(), :show_key, 1_000)
        {:noreply, st}

      true ->
        {:noreply, key_page(st, &prompt(%{&1 | stage: stage}))}
    end
  end

  def handle_info({:engine_settled, _}, %{stage: :wait_engine} = st),
    do: {:noreply, start_screen(st)}

  def handle_info({:engine_settled, result}, %{stage: :wait_model} = st) do
    case result do
      :ready ->
        say(st, "local_ready")
        {:noreply, after_backend(st)}

      {:error, reason} ->
        out(["\n", t(st, "local_failed"), reason, "\n"])
        {:noreply, menu(st)}
    end
  end

  def handle_info({:engine_settled, _}, st), do: {:noreply, st}

  # Input -----------------------------------------------------------------

  def handle_info({:line, line}, st), do: {:noreply, input(st, String.trim(line))}

  def handle_info({:keys, source, bytes}, st), do: {:noreply, keys(st, source, bytes)}

  def handle_info({:gen_done, pid, result}, %{gen: {pid, _}} = st) do
    {_, user_messages} = st.gen

    st =
      case result do
        {:ok, text, stats} ->
          out(["\n", stats_line(stats), "\n"])
          %{st | history: user_messages ++ [%{"role" => "assistant", "content" => text}]}

        {:error, reason} ->
          out(["\n", t(st, "error"), to_string(reason), "\n\n"])
          # Forget the unanswered turn so the next one is not two user turns.
          %{st | history: Enum.drop(user_messages, -1)}
      end

    {:noreply, prompt(%{st | gen: nil})}
  end

  def handle_info({:gen_done, _, _}, st), do: {:noreply, st}
  def handle_info(_, st), do: {:noreply, st}

  defp begin(st) do
    # A model that is still loading would print its ready line into the
    # middle of the first screen: let it finish first.
    if Upstream.backend() == :builtin and Process.whereis(Engine) do
      me = self()
      spawn_link(fn -> send(me, {:engine_settled, safe_await()}) end)
      %{st | stage: :wait_engine}
    else
      start_screen(st)
    end
  end

  defp safe_await do
    Engine.await_ready()
  catch
    :exit, _ -> {:error, "engine stopped"}
  end

  # ---------------------------------------------------------------- screens

  defp start_screen(st) do
    st = %{st | lang: Setup.lang() || Lang.default()}
    again? = Setup.needed?() and LlmOs.Cmdline.get("llmos.setup") == "1"

    if Setup.lang() == nil or again?,
      do: lang_ask(%{st | after_lang: &first_question/1}),
      else: first_question(st)
  end

  # In both languages: whoever is here may read only one of them. The
  # framebuffer's font has no Hangul, hence "(Korean)".
  defp lang_ask(st) do
    keep = if l = Setup.lang(), do: "  (Enter: #{lang_name(l)})", else: ""

    out([
      "\nLanguage / 언어\n\n  1  ",
      lang_name("ko"),
      "\n  2  ",
      lang_name("en"),
      "\n\n1, 2 + Enter",
      keep,
      "\n"
    ])

    prompt(%{st | stage: :lang})
  end

  defp lang_name("ko"), do: "한국어 (Korean)"
  defp lang_name("en"), do: "English"

  defp lang_choose(st, lang) do
    st = %{st | lang: lang}
    result = Setup.put(%{"lang" => lang})
    if result != :ok, do: saved_note(st, result)
    st.after_lang.(%{st | after_lang: nil})
  end

  defp first_question(st) do
    if Setup.needed?() do
      menu(st, :first)
    else
      out(["\n", t(st, if(Setup.current(), do: "welcome_back", else: "hi")), "\n"])
      after_backend(st)
    end
  end

  defp menu(st, kind \\ :again) do
    if kind == :first, do: out(["\n", t(st, "hi"), "\n"])

    out([
      "\n",
      t(st, "menu_question"),
      "\n\n  1  ",
      t(st, "menu_api"),
      "\n  2  ",
      t(st, "menu_local"),
      "\n\n",
      t(st, "menu_hint"),
      "\n"
    ])

    prompt(%{st | stage: :menu, form: %{}})
  end

  defp chat_intro(st) do
    out(["\n", t(st, "backend"), backend_label(), "\n", tz_label(st), t(st, "chat_help"), "\n", key_help(st)])
    prompt(%{st | stage: :chat})
  end

  # The backend is chosen (or the command line chose it): the time zone next,
  # once, then the chat.
  defp after_backend(st) do
    if Setup.tz(), do: chat_intro(st), else: tz_ask(st)
  end

  defp tz_label(st) do
    case Setup.tz() do
      nil -> ""
      tz -> [t(st, "tz_now"), tz_line(tz), "\n"]
    end
  end

  # `Asia/Seoul (UTC+09:00) 2026-12-25 18:30`
  defp tz_line(tz) do
    "#{tz} (#{TimeZone.format_offset(TimeZone.offset_minutes(tz))})  #{TimeZone.local_string(tz)}"
  end

  defp tz_ask(st) do
    keep = if Setup.tz(), do: [" ", t(st, "tz_keep"), Setup.tz()], else: [" ", t(st, "tz_utc")]
    out(["\n", t(st, "tz_question"), keep, "\n"])
    prompt(%{st | stage: :tz, models: []})
  end

  defp tz_choose(st, tz) do
    result = Setup.put(%{"tz" => tz})
    out(["\n", t(st, "tz_set"), tz_line(tz), "\n"])
    if result != :ok, do: saved_note(st, result)
    chat_intro(%{st | models: []})
  end

  defp backend_label do
    case Upstream.backend() do
      :builtin ->
        name =
          try do
            Engine.status().model["name"]
          catch
            :exit, _ -> nil
          end

        "built-in  " <> (name || "?")

      :gateway ->
        case Upstream.config() do
          {:ok, cfg} -> "API  #{cfg.url}  #{cfg.model || "?"}"
          {:error, r} -> "API  (#{r})"
        end

      {:error, r} ->
        r
    end
  end

  defp prompt(st) do
    out(prompt_text(st))
    st
  end

  defp prompt_text(%{stage: :chat}), do: "\n> "
  defp prompt_text(_), do: "> "

  # ------------------------------------------------------------------ input

  # One complete line, from either source.
  defp input(%{gen: {_, _}} = st, _line), do: st

  defp input(st, line) do
    st = follow_language(st, line)
    handle_line(st.stage, line, st)
  end

  # Only what the person says counts: a URL, an API key or a model name is
  # not a choice of language.
  defp follow_language(%{stage: stage} = st, _line) when stage not in [:menu, :chat, :tz],
    do: st
  defp follow_language(st, "/" <> _command), do: st

  defp follow_language(st, line) do
    case Lang.detect(line) do
      nil ->
        st

      lang when lang == st.lang ->
        st

      # A place name in Latin letters ("Germany") is not a switch back to
      # English.
      lang when st.stage == :tz and lang == "en" ->
        st

      lang ->
        # Not saved: what the person chose stays (docs/language.ko.md 3절).
        %{st | lang: lang}
    end
  end

  defp handle_line(:lang, line, st) do
    case String.downcase(line) do
      # The Flutter screen may have asked, and saved, in the meantime.
      "" -> if l = Setup.lang(), do: lang_choose(st, l), else: lang_ask(st)
      c when c in ["1", "ko", "korean"] -> lang_choose(st, "ko")
      c when c in ["2", "en", "hi", "hello"] -> lang_choose(st, "en")
      _ -> if (l = Lang.detect(line)) in ["ko", "en"], do: lang_choose(st, l), else: lang_ask(st)
    end
  end

  defp handle_line(:menu, line, st) do
    case String.downcase(line) do
      c when c in ["1", "api"] ->
        out(["\n", t(st, "api_url"), "\n"])
        prompt(%{st | stage: :api_url})

      c when c in ["2", "local"] ->
        local(st)

      "" ->
        prompt(st)

      _ ->
        # Not a choice: most likely a greeting. Answer in its language
        # (follow_language already switched) and ask again.
        out([t(st, "hi"), "\n"])
        menu(st)
    end
  end

  defp handle_line(:api_url, "", st), do: menu(st)

  defp handle_line(:api_url, line, st) do
    case Upstream.parse_url(line) do
      {:ok, cfg} ->
        # Echo off before the prompt appears, so nothing typed after it shows.
        st = secret(st, true)
        out(["\n", t(st, "api_key"), "\n"])
        prompt(%{st | stage: :api_key, form: %{url: cfg.url}})

      {:error, reason} ->
        out([t(st, "error"), reason, "\n"])
        prompt(st)
    end
  end

  defp handle_line(:api_key, line, st) do
    st = secret(st, false)

    if Upstream.valid_key?(line) do
      if line != "" and Setup.key_path() == nil, do: say(st, "key_not_kept")

      url = st.form.url

      # Saved without a model, so that /models can be asked with this key.
      propose(
        st,
        %{"backend" => "gateway", "upstream" => url},
        line,
        fn st, _saved -> ask_model(st, url) end
      )
    else
      out(["\n", t(st, "bad_key"), "\n", t(st, "api_key"), "\n"])
      prompt(secret(st, true))
    end
  end

  defp handle_line(:confirm, line, st) do
    case String.downcase(line) do
      a when a in ["y", "yes", "예", "네", "ㅛ"] -> commit(st)
      a when a in ["", "n", "no", "아니오", "아니요", "ㅜ"] -> menu(st)
      _ -> ask_confirm(st)
    end
  end

  defp handle_line(:api_model, line, st) do
    model = if line == "", do: List.first(st.models), else: line

    if model in [nil, ""] do
      out([t(st, "api_model"), "\n"])
      prompt(st)
    else
      propose(
        st,
        %{
          "backend" => "gateway",
          "upstream" => st.form.url,
          "model" => model
        },
        nil,
        fn st, result ->
          saved_note(st, result)
          after_backend(%{st | history: [], form: %{}})
        end
      )
    end
  end

  defp handle_line(:pick_model, line, st) do
    case Integer.parse(line) do
      {n, ""} when n >= 1 and n <= length(st.models) -> use_model(st, Enum.at(st.models, n - 1))
      _ when line == "" -> menu(st)
      _ -> prompt(st)
    end
  end

  defp handle_line(:tz, "", st), do: tz_choose(st, Setup.tz() || "UTC")

  defp handle_line(:tz, line, st) do
    case TimeZone.find(line) do
      [one] ->
        tz_choose(st, one["id"])

      [] ->
        out([t(st, "tz_none"), "\n", tz_offsets(st), t(st, "tz_question"), "\n"])
        prompt(st)

      many ->
        lines =
          many
          |> Enum.with_index(1)
          |> Enum.map(fn {z, i} ->
            off = TimeZone.format_offset(TimeZone.offset_minutes(z))
            "  #{i}  #{z["id"]}  #{off}  #{TimeZone.names_text(z["id"], st.lang)}\n"
          end)

        out(["\n", t(st, "tz_pick"), "\n", lines])
        prompt(%{st | stage: :tz_pick, models: Enum.map(many, & &1["id"])})
    end
  end

  defp handle_line(:tz_pick, line, st) do
    case Integer.parse(line) do
      {n, ""} when n >= 1 and n <= length(st.models) -> tz_choose(st, Enum.at(st.models, n - 1))
      _ when line == "" -> tz_ask(st)
      {_, _} -> prompt(st)
      :error -> handle_line(:tz, line, %{st | stage: :tz})
    end
  end

  defp handle_line(:key, _line, st) do
    KeyScreen.hide()
    out("\n")
    st.resume.(%{st | resume: nil})
  end

  defp handle_line(:key_new, line, st) do
    st = %{st | stage: :chat}

    if String.downcase(line) in ["y", "yes", "예", "네", "ㅛ"] do
      case ApiKey.replace() do
        :ok -> show_key(st)
        {:error, reason} -> key_refused(st, reason)
      end
    else
      say(st, "key_kept")
      prompt(st)
    end
  end

  defp handle_line({:allow, id}, line, st) do
    st = %{st | stage: :chat}

    if String.downcase(line) in ["y", "yes", "예", "네", "ㅛ"],
      do: set_unconfined(id, true, st),
      else: said(st, "app_kept")
  end

  defp handle_line(:chat, "", st), do: prompt(st)

  defp handle_line(:chat, "/" <> cmd, st) do
    words = String.split(cmd)

    case List.first(words) do
      "key" ->
        key_command(tl(words), ApiKey.info(), st)

      "apps" ->
        apps(st)

      c when c in ["allow", "disallow"] and length(words) == 2 ->
        unconfined(c, List.last(words), st)

      c when c in ["setup", "backend"] ->
        if Setup.cmdline_configured?() do
          out([t(st, "cmdline_set"), "\n"])
          prompt(st)
        else
          menu(st)
        end

      c when c in ["tz", "timezone"] ->
        tz_ask(st)

      c when c in ["lang", "language"] ->
        lang_ask(%{st | after_lang: &chat_intro/1})

      c when c in ["new", "reset"] ->
        out([t(st, "new_chat"), "\n"])
        prompt(%{st | history: []})

      _ ->
        help(st)
    end
  end

  defp handle_line(:chat, line, st) do
    messages = st.history ++ [%{"role" => "user", "content" => line}]
    me = self()
    out("\n")

    {pid, _} =
      spawn_monitor(fn ->
        result = Chat.stream(messages, &out/1)
        send(me, {:gen_done, self(), result})
      end)

    %{st | gen: {pid, messages}}
  end

  # Waiting for something (the engine): typing does nothing yet.
  defp handle_line(_stage, _line, st), do: st

  # `/key` and `/key new` are there only where the machine makes its own key.
  defp key_command(_, nil, st), do: help(st)
  defp key_command([], _info, st), do: show_key(st)
  defp key_command(["new"], %{source: :cmdline}, st), do: key_refused(st, :cmdline)

  defp key_command(["new"], _info, st) do
    say(st, "key_new_ask")
    prompt(%{st | stage: :key_new})
  end

  defp key_command(_, _info, st), do: help(st)

  # ------------------------------------------------------------------ apps

  # What runs and what holds it. Never "safe": only whether it is confined.
  defp apps(st) do
    case Apps.list() do
      [] ->
        said(st, "apps_none")

      list ->
        ask = for %{"permission" => "unconfined", "app" => id} = g <- Devices.grants(), into: %{}, do: {id, g["granted"]}

        for a <- list do
          held = if a.state == :running, do: t(st, "app_" <> a.isolation.level), else: a.error || ""

          todo =
            case ask[a.id] do
              false -> "    /allow #{a.id}\n"
              true -> "    /disallow #{a.id}\n"
              nil -> ""
            end

          out(["\n", a.id, "  ", printable(a.name), "  ", to_string(a.state), "  ", held, "\n", todo])
        end

        prompt(st)
    end
  end

  # The person at the machine, and nobody else, lets an app run unconfined
  # (docs/security-layers.ko.md 5). The app's name is what the app says of
  # itself: its id is there too, and the rest of the words are ours.
  defp unconfined(command, id, st) do
    asked? = Enum.any?(Devices.grants(), &match?(%{"app" => ^id, "permission" => "unconfined"}, &1))
    name = Enum.find_value(Apps.list(), "", &(&1.id == id && &1.name))

    cond do
      not asked? ->
        said(st, "app_not_asked")

      command == "disallow" ->
        set_unconfined(id, false, st)

      true ->
        out(["\n", id, "  ", printable(name), "\n", t(st, "app_allow_ask"), "\n"])
        prompt(%{st | stage: {:allow, id}})
    end
  end

  defp set_unconfined(id, granted, st) do
    by = if granted, do: {"console", nil}, else: {"none", nil}

    case Devices.set_grant(id, "unconfined", granted, by) do
      {:ok, _} -> said(st, if(granted, do: "app_allowed", else: "app_taken_back"))
      {:error, :not_found} -> said(st, "app_not_asked")
      {:error, _} -> said(st, if(granted, do: "app_not_recorded", else: "app_back_not_recorded"))
    end
  end

  defp said(st, key) do
    say(st, key)
    prompt(st)
  end

  defp printable(text), do: text |> String.replace(~r/[^[:print:]]+/u, " ") |> String.slice(0, 60)

  # On the screen of the machine, whichever of the two draws it.
  defp show_key(st) do
    case LlmOs.Display.show_key() do
      :ok ->
        say(st, "key_on_ui")
        prompt(st)

      {:error, :app} ->
        say(st, "key_app_screen")
        prompt(st)

      {:error, :no_screen} ->
        if KeyScreen.available?() do
          key_page(st, &prompt(%{&1 | stage: :chat}))
        else
          say(st, "key_no_screen")
          prompt(st)
        end
    end
  end

  defp key_refused(st, reason) do
    say(
      st,
      case reason do
        :cmdline -> "key_cmdline"
        :persistence_degraded -> "key_not_recorded"
        :no_randomness -> "key_no_random"
        _ -> "key_kept"
      end
    )

    prompt(st)
  end

  # The key's own page until Enter, then `resume.(st)`.
  defp key_page(st, resume) do
    say(st, "key_on_screen")
    KeyScreen.show()
    %{st | stage: :key, resume: resume}
  end

  defp help(st) do
    out([t(st, "chat_help"), "\n", key_help(st), apps_help(st)])
    prompt(st)
  end

  defp apps_help(st), do: if(Process.whereis(Apps), do: [t(st, "apps_help"), "\n"], else: [])

  defp key_help(st), do: if(ApiKey.auto?(), do: [t(st, "key_help"), "\n"], else: [])

  defp flutter?, do: Process.whereis(LlmOs.Display) != nil

  defp local(st) do
    case Engine.list_models() do
      [] ->
        out(["\n", t(st, "local_none"), "\n"])
        menu(st)

      [one] ->
        use_model(st, one)

      many ->
        lines =
          many |> Enum.with_index(1) |> Enum.map(fn {p, i} -> "  #{i}  #{Path.basename(p)}\n" end)

        out(["\n", t(st, "local_pick"), "\n", lines])
        prompt(%{st | stage: :pick_model, models: many})
    end
  end

  defp use_model(st, path) do
    propose(
      st,
      %{"backend" => "builtin", "model" => path},
      nil,
      fn st, result ->
        saved_note(st, result)
        out([t(st, "local_loading"), Path.basename(path), "\n"])
        me = self()
        spawn_link(fn -> send(me, {:engine_settled, safe_await()}) end)
        %{st | stage: :wait_model, history: [], form: %{}}
      end
    )
  end

  # Applies a choice and goes on with `next.(st, saved)`. One that changes
  # where conversations go is shown and waits for the person's yes.
  defp propose(st, choice, key, next) do
    change = Setup.preview(choice, key)
    st = %{st | form: %{choice: choice, key: key, change: change, next: next}}
    if change, do: ask_confirm(st), else: commit(st)
  end

  defp ask_confirm(st) do
    out(["\n", change_line(st, st.form.change), "\n", t(st, "confirm"), "\n"])
    prompt(%{st | stage: :confirm})
  end

  defp commit(%{form: %{choice: choice, key: key, change: shown, next: next}} = st) do
    # Only what was shown: the settings may have changed over HTTP meanwhile.
    authorize = fn change ->
      cond do
        change != shown -> {:error, :not_what_was_shown}
        Setup.current() -> {:ok, "console", nil}
        true -> {:ok, "first_setup", nil}
      end
    end

    case Setup.change(choice, key, authorize) do
      {:ok, saved} ->
        LlmOs.Application.apply_backend()
        next.(%{st | form: %{}}, saved)

      {:error, :not_what_was_shown} ->
        propose(st, choice, key, next)

      {:error, :persistence_degraded} ->
        say(st, "not_recorded")
        menu(st)

      {:error, :configured_by_cmdline} ->
        say(st, "cmdline_set")
        after_backend(%{st | form: %{}})

      {:error, {:upstream, reason}} ->
        out([t(st, "error"), reason, "\n"])
        menu(st)
    end
  end

  # `built-in engine → http://10.0.2.2:11434/v1, key set`; never the key.
  defp change_line(st, %{"before" => b, "after" => a, "key_replaced" => replaced}) do
    new = if replaced and b["api_key"] == "set", do: [" ", t(st, "key_new")], else: []
    [place(st, b), " → ", place(st, a), new]
  end

  defp place(st, %{"backend" => "builtin"}), do: t(st, "builtin")

  defp place(st, %{"upstream" => url, "api_key" => key}),
    do: [url, ", ", t(st, if(key == "set", do: "key_set", else: "key_unset"))]

  # The address and key are in effect: which of its models?
  defp ask_model(st, url) do
    out(["\n", t(st, "api_checking"), "\n"])

    task = Task.async(&Chat.upstream_models/0)

    models =
      case Task.yield(task, 15_000) || Task.shutdown(task, :brutal_kill) ||
             {:ok, {:error, "no answer in 15 s"}} do
        {:ok, result} -> result
        {:exit, reason} -> {:error, inspect(reason)}
      end
      |> case do
        {:ok, ids} ->
          if ids != [],
            do: out([t(st, "api_models"), Enum.join(Enum.take(ids, 8), "  "), "\n"])

          ids

        {:error, reason} ->
          out([t(st, "api_no_models"), reason, "\n"])
          []
      end

    default = List.first(models)
    out(["\n", t(st, "api_model"), if(default, do: " [#{default}]", else: ""), "\n"])
    prompt(%{st | stage: :api_model, form: %{url: url}, models: models})
  end

  defp saved_note(st, :ok), do: out([t(st, "saved"), "\n"])
  defp saved_note(st, {:error, :no_data_volume}), do: out([t(st, "not_saved"), "\n"])
  defp saved_note(st, {:error, r}), do: out([t(st, "not_saved"), " (", inspect(r), ")\n"])

  # Every offset in force now, with the cities that have it.
  defp tz_offsets(st) do
    TimeZone.all()
    |> Enum.group_by(&TimeZone.offset_minutes/1)
    |> Enum.sort()
    |> Enum.map(fn {off, zones} ->
      cities = zones |> Enum.map(&List.last((&1["names"][st.lang] || &1["names"]["en"]))) |> Enum.take(4)
      "  #{TimeZone.format_offset(off)}  #{Enum.join(cities, ", ")}\n"
    end)
  end

  defp stats_line(%{"completion_tokens" => n, "completion_tokens_per_s" => tps})
       when is_number(n),
       do: "\n  (#{trunc(n)} tokens, #{tps} tok/s)"

  defp stats_line(%{"pieces" => n, "ms" => ms}),
    do: "\n  (#{n} pieces in #{Float.round(ms / 1000, 1)} s)"

  defp stats_line(_), do: ""

  # ------------------------------------------------------------- terminals

  # Raw bytes from one input: line-edit them, echo, and act on each line
  # before looking at the bytes after it (see `LineEditor.step/3`).
  defp keys(st, _source, ""), do: st

  defp keys(st, source, bytes) do
    ed = Map.get(st.editors, source, LineEditor.new())
    {ed, echo, event, rest} = LineEditor.step(ed, bytes, st.secret)
    # While an answer streams, typing is not echoed into it.
    # Nor into the page with the API key.
    if st.gen == nil and st.stage != :key, do: out(echo)
    # Nor kept: it would come before the next line, unseen.
    ed = if st.stage == :key, do: %{ed | buf: ""}, else: ed
    st = %{st | editors: Map.put(st.editors, source, ed)}

    st =
      case event do
        {:line, line} -> input(st, String.trim(line))
        :interrupt -> interrupt(st)
        nil -> st
      end

    keys(st, source, rest)
  end

  # Ctrl-C: stop a running answer, or drop the line being typed.
  defp interrupt(%{gen: {pid, _}} = st) do
    Process.exit(pid, :kill)
    send(self(), {:gen_done, pid, {:error, t(st, "stopped")}})
    st
  end

  defp interrupt(%{stage: :key} = st), do: st
  defp interrupt(st), do: prompt(st)

  # While an API key is typed the editors echo "*" (the kernel echoes
  # nothing: both terminals are in non-canonical mode without echo). On a
  # stdin that is still canonical (no NIF), at least turn its echo off.
  defp secret(st, on) do
    if st.serial == :lines, do: LlmOs.Native.tty_mode_safe("", true, not on)
    %{st | secret: on}
  end

  # ---------------------------------------------------------------- readers

  # The serial console (stdin) in non-canonical mode, read by the NIF; or,
  # where that is not possible (no NIF, not a terminal), line by line
  # through the standard I/O server with the kernel's echo.
  defp start_serial(console) do
    with :ok <- LlmOs.Native.tty_mode_safe("", false, false) do
      spawn_link(fn -> raw_loop(console, :serial, 0) end)
      :raw
    else
      {:error, reason} ->
        Logger.debug("console: serial stays canonical: #{reason}")
        spawn_link(fn -> lines_loop(console) end)
        :lines
    end
  end

  defp lines_loop(console) do
    case IO.gets(:stdio, "") do
      line when is_binary(line) ->
        send(console, {:line, line})
        lines_loop(console)

      _eof_or_error ->
        :ok
    end
  end

  defp start_keyboard(console) do
    with :ok <- LlmOs.Native.tty_mode_safe(@keyboard, false, false),
         {:ok, fd} <- LlmOs.Native.tty_open_safe(@keyboard) do
      LlmOs.System.say("keyboard", [@keyboard, "raw", "echo=console"])
      spawn_link(fn -> raw_loop(console, :keyboard, fd) end)
    else
      {:error, reason} ->
        LlmOs.System.say("keyboard", ["none", reason])
        nil
    end
  end

  defp raw_loop(console, source, fd) do
    case LlmOs.Native.tty_read(fd, 256) do
      {:ok, bytes} when byte_size(bytes) > 0 ->
        send(console, {:keys, source, bytes})
        raw_loop(console, source, fd)

      other ->
        Logger.warning("console: #{source} read stopped: #{inspect(other)}")
    end
  end

  # ---------------------------------------------------------------- output

  defp out(iodata), do: IO.write(iodata)

  defp say(st, key), do: out(["\n", t(st, key), "\n"])

  # ---------------------------------------------------------------- strings

  # The console's own words. English is the fallback for every language
  # without a table (docs/UX.md); add a language by adding a map.
  @strings %{
    "en" => %{
      "hi" => "hi.",
      "welcome_back" => "hi again.",
      "menu_question" => "This machine boots into an LLM. How should it answer you?",
      "menu_api" => "Connect to an AI API      (OpenAI-compatible: URL, model, API key)",
      "menu_local" => "Run a model on this machine (from the data disk)",
      "menu_hint" => "Type 1 or 2 and press Enter. Or just say hello in your language.",
      "api_url" => "API base URL (for example https://api.openai.com/v1). Empty line: back.",
      "api_key" => "API key (not shown; empty if the server needs none):",
      "bad_key" => "An API key has only English letters, digits and symbols. Type it again.",
      "key_not_kept" => "No data disk: the key cannot be kept, so it will not be used.",
      "confirm" => "Conversations will go there. Type y and press Enter to change it. Empty line: back.",
      "builtin" => "built-in engine",
      "key_set" => "key set",
      "key_unset" => "no key",
      "key_new" => "(new key)",
      "not_recorded" => "Nothing changed: the change could not be recorded on the data disk.",
      "api_checking" => "Asking the server for its models...",
      "api_models" => "Models: ",
      "api_no_models" => "Could not list models: ",
      "api_model" => "Model name (Enter takes the one in brackets):",
      "local_none" =>
        "There is no model on the data disk (/data/models/*.gguf).\n" <>
          "Models this image runs (GGUF Q4_K_M, llama.cpp):\n" <>
          "  Qwen2.5-0.5B-Instruct   398 MB    3 GB of memory is enough\n" <>
          "  Qwen2.5-7B-Instruct     4.7 GB   needs 10 GB of memory\n" <>
          "Make a data disk on the build host with `make model model-volume`\n" <>
          "(or `make model-7b model-volume-7b`), attach it and boot again.\n" <>
          "Or choose 1 and use an AI API.",
      "local_pick" => "Models on the data disk (type a number):",
      "local_loading" => "Loading ",
      "local_ready" => "The model is ready.",
      "local_failed" => "The model did not load: ",
      "saved" => "Saved on the data disk; the next boot goes straight to the chat.",
      "not_saved" => "No data disk: this choice lasts until the next boot.",
      "backend" => "Answering with: ",
      "chat_help" =>
        "Type and press Enter.  /new new chat  /setup change  /lang language  /tz time zone  Ctrl-C stop",
      "cmdline_set" => "The kernel command line sets the backend (llmos.backend/llmos.upstream).",
      "tz_question" =>
        "Where are you? Type a country or a city (for example Seoul, Germany, New York) or an offset (+9).",
      "tz_utc" => "Enter: UTC.",
      "tz_keep" => "Enter keeps ",
      "tz_pick" => "Which one? (type a number; Enter: ask again)",
      "tz_none" => "Not in this machine's list. Pick a place with the same offset:",
      "tz_set" => "Time zone: ",
      "tz_now" => "Local time: ",
      "key_on_screen" => "The API key of this machine is on its screen. Press Enter here or there to go on.",
      "key_on_ui" => "The API key is on this machine's screen.",
      "key_app_screen" => "An app has the screen. Close it first: only the home screen shows the key.",
      "key_no_screen" => "This machine has no screen to show the key on, and it is not sent over the serial port.",
      "key_new_ask" => "Make a new API key? The old one stops working at once, for every device that uses it.\nType y and press Enter to make it. Empty line: back.",
      "key_kept" => "The API key was not changed.",
      "key_cmdline" => "The kernel command line sets the API key (llmos.api_key); it cannot be changed here.",
      "key_not_recorded" => "The API key was not changed: the change could not be recorded on the data disk.",
      "key_no_random" => "No new key: this machine has nothing to make a random key from.",
      "key_help" => "/key API key   /key new new API key",
      "apps_help" => "/apps apps",
      "apps_none" => "There are no apps on this machine.",
      "app_isolated" => "confined",
      "app_partial" => "partly confined: no boundary",
      "app_none" => "not confined: it can reach everything on this machine",
      "app_allow_ask" =>
        "This app can reach everything on this machine, including the microphone, the keys and your conversations.\n" <>
          "It keeps this permission until you take it back with /disallow.\n" <>
          "Type y and press Enter to let it run. Empty line: back.",
      "app_allowed" => "Allowed. The app is starting; /apps shows how it goes.",
      "app_taken_back" =>
        "Taken back. The app was told to stop and will not start again.\n" <>
          "It was not confined, so restart the machine to be sure that it is gone.",
      "app_kept" => "Not allowed. The app does not run.",
      "app_not_asked" => "No app with that id asks to run unconfined.",
      "app_not_recorded" => "Not allowed: it could not be recorded on the data disk.",
      "app_back_not_recorded" =>
        "The app was told to stop, but this could not be recorded on the data disk: after a restart it may be allowed again.",
      "new_chat" => "New conversation.",
      "stopped" => "stopped",
      "error" => "Error: "
    },
    "ko" => %{
      "hi" => "안녕하세요.",
      "welcome_back" => "다시 만나서 반가워요.",
      "menu_question" => "이 기계는 LLM으로 부팅합니다. 어떻게 대답할까요?",
      "menu_api" => "외부 AI API에 연결       (OpenAI 호환: URL, 모델, API 키)",
      "menu_local" => "이 기계에서 모델 실행     (데이터 디스크의 모델)",
      "menu_hint" => "1 또는 2를 입력하고 Enter를 누르세요.",
      "api_url" => "API 주소 (예: https://api.openai.com/v1). 빈 줄이면 뒤로.",
      "api_key" => "API 키 (화면에 보이지 않음, 필요 없으면 빈 줄):",
      "bad_key" => "API 키는 영문자, 숫자, 기호로만 되어 있습니다. 다시 입력하세요.",
      "key_not_kept" => "데이터 디스크가 없어 키를 보관할 수 없습니다. 키 없이 연결합니다.",
      "confirm" => "대화가 이곳으로 갑니다. 바꾸려면 y를 입력하고 Enter를 누르세요. 빈 줄이면 뒤로.",
      "builtin" => "내장 엔진",
      "key_set" => "키 있음",
      "key_unset" => "키 없음",
      "key_new" => "(새 키)",
      "not_recorded" => "바꾸지 않았습니다. 바꾼 기록을 데이터 디스크에 남길 수 없습니다.",
      "api_checking" => "서버에 모델 목록을 묻는 중...",
      "api_models" => "모델: ",
      "api_no_models" => "모델 목록을 받지 못했습니다: ",
      "api_model" => "모델 이름 (Enter는 괄호 안의 모델):",
      "local_none" =>
        "데이터 디스크에 모델이 없습니다 (/data/models/*.gguf).\n" <>
          "이 이미지가 실행하는 모델 (GGUF Q4_K_M, llama.cpp):\n" <>
          "  Qwen2.5-0.5B-Instruct   398 MB    메모리 3 GB면 충분\n" <>
          "  Qwen2.5-7B-Instruct     4.7 GB   메모리 10 GB 필요\n" <>
          "빌드 호스트에서 `make model model-volume`(또는 `make model-7b model-volume-7b`)로\n" <>
          "데이터 디스크를 만들어 붙이고 다시 부팅하세요. 1을 골라 AI API를 써도 됩니다.",
      "local_pick" => "데이터 디스크의 모델 (번호를 입력하세요):",
      "local_loading" => "불러오는 중: ",
      "local_ready" => "모델이 준비됐습니다.",
      "local_failed" => "모델을 불러오지 못했습니다: ",
      "saved" => "데이터 디스크에 저장했습니다. 다음 부팅부터 바로 채팅으로 갑니다.",
      "not_saved" => "데이터 디스크가 없어 이번 부팅에만 적용됩니다.",
      "backend" => "대답하는 쪽: ",
      "chat_help" => "메시지를 입력하고 Enter.  /new 새 대화  /setup 바꾸기  /lang 언어  /tz 시간대  Ctrl-C 중지",
      "cmdline_set" => "커널 명령줄(llmos.backend/llmos.upstream)이 백엔드를 정하고 있습니다.",
      "tz_question" => "어디에 계세요? 나라나 도시를 입력하세요 (예: 서울, 독일, 뉴욕). 오프셋(+9)도 됩니다.",
      "tz_utc" => "Enter는 UTC.",
      "tz_keep" => "Enter는 그대로: ",
      "tz_pick" => "어느 곳인가요? (번호를 입력하세요. Enter는 다시 묻기)",
      "tz_none" => "이 기계의 목록에 없습니다. 같은 오프셋의 곳을 고르세요:",
      "tz_set" => "시간대: ",
      "tz_now" => "현지 시각: ",
      "key_on_screen" => "이 기계의 API 키를 화면에 띄웠습니다. 여기서나 기계에서 Enter를 누르면 계속합니다.",
      "key_on_ui" => "이 기계의 화면에 API 키를 띄웠습니다.",
      "key_app_screen" => "앱이 화면을 쓰고 있습니다. 먼저 앱을 닫으세요. 키는 홈 화면에만 나옵니다.",
      "key_no_screen" => "이 기계에는 키를 보여 줄 화면이 없습니다. 직렬 포트로는 보내지 않습니다.",
      "key_new_ask" => "새 API 키를 만들까요? 옛 키는 그것을 쓰던 모든 기기에서 바로 멈춥니다.\n만들려면 y를 입력하고 Enter를 누르세요. 빈 줄이면 뒤로.",
      "key_kept" => "API 키를 바꾸지 않았습니다.",
      "key_cmdline" => "커널 명령줄(llmos.api_key)이 API 키를 정하고 있어 여기서는 바꿀 수 없습니다.",
      "key_not_recorded" => "API 키를 바꾸지 않았습니다. 바꾼 기록을 데이터 디스크에 남길 수 없습니다.",
      "key_no_random" => "새 키를 만들지 못했습니다. 이 기계에는 무작위 키를 만들 재료가 없습니다.",
      "key_help" => "/key API 키 보기   /key new 새 API 키",
      "apps_help" => "/apps 앱 보기",
      "apps_none" => "이 기계에는 앱이 없습니다.",
      "app_isolated" => "가두고 있음",
      "app_partial" => "일부만 가둠: 경계가 아님",
      "app_none" => "가두지 않음: 이 기계의 모든 것에 닿을 수 있음",
      "app_allow_ask" =>
        "이 앱은 마이크, 키, 대화를 포함해 이 기계의 모든 것에 닿을 수 있습니다.\n" <>
          "/disallow로 거둘 때까지 이 허락이 남습니다.\n" <>
          "띄우려면 y를 입력하고 Enter를 누르세요. 빈 줄이면 뒤로.",
      "app_allowed" => "허락했습니다. 앱을 띄우는 중입니다. /apps로 볼 수 있습니다.",
      "app_taken_back" =>
        "허락을 거뒀습니다. 앱에 멈추라고 했고 다시 뜨지 않습니다.\n" <>
          "가두지 않은 앱이라, 확실히 끝내려면 기계를 다시 켜세요.",
      "app_kept" => "허락하지 않았습니다. 앱은 뜨지 않습니다.",
      "app_not_asked" => "가두지 않고 돌겠다고 요청한 앱 가운데 그런 id가 없습니다.",
      "app_not_recorded" => "허락하지 않았습니다. 데이터 디스크에 기록할 수 없습니다.",
      "app_back_not_recorded" =>
        "앱에 멈추라고 했지만 데이터 디스크에 기록하지 못했습니다. 다시 켜면 허락된 채일 수 있습니다.",
      "new_chat" => "새 대화를 시작합니다.",
      "stopped" => "중지됨",
      "error" => "오류: "
    }
  }

  def strings, do: @strings

  @doc false
  def t(%{lang: lang}, key), do: get_in(@strings, [lang, key]) || @strings["en"][key]
end
