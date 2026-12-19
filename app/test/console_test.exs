defmodule LlmOs.ConsoleTest do
  use ExUnit.Case, async: true

  alias LlmOs.Console.LineEditor, as: E

  defp feed(bytes, secret \\ false), do: E.feed(E.new(), bytes, secret)

  test "a line, with echo" do
    assert {%E{buf: ""}, echo, [{:line, "hi there"}]} = feed("hi there\r")
    assert IO.iodata_to_binary(echo) == "hi there\n"
  end

  test "CR LF is one Enter; LF alone too" do
    assert {_, _, [{:line, "a"}, {:line, "b"}]} = feed("a\r\nb\n")
  end

  test "UTF-8 that arrives split across reads is echoed once complete" do
    <<a, b, c, rest::binary>> = "안녕"
    {ed, echo1, []} = E.feed(E.new(), <<a, b>>)
    assert IO.iodata_to_binary(echo1) == ""
    {ed, echo2, []} = E.feed(ed, <<c>> <> rest)
    assert IO.iodata_to_binary(echo2) == "안녕"
    assert {_, _, [{:line, "안녕"}]} = E.feed(ed, "\r")
  end

  test "backspace removes a whole character, two cells for Hangul" do
    {_, echo, [{:line, "ca"}]} = feed("caf\x7f\r")
    assert IO.iodata_to_binary(echo) == "caf\b \b\n"
    {_, echo, [{:line, "가"}]} = feed("가나\x7f\r")
    assert IO.iodata_to_binary(echo) == "가나\b \b\b \b\n"
    assert {_, _, [{:line, "é"}]} = feed("éx\x08\r")
  end

  test "Ctrl-U clears, Ctrl-C interrupts, escape sequences are skipped" do
    assert {_, _, [{:line, "b"}]} = feed("aaa\x15b\r")
    assert {_, echo, [:interrupt, {:line, "x"}]} = feed("abc\x03x\r")
    assert IO.iodata_to_binary(echo) =~ "^C\n"
    assert {_, _, [{:line, "ok"}]} = feed("o\e[Ak\e[3~\r")
  end

  test "step stops at the first event, so typed-ahead bytes wait for the next prompt" do
    {ed, echo, {:line, "http://x/v1"}, rest} = E.step(E.new(), "http://x/v1\rsk-123\r", false)
    assert IO.iodata_to_binary(echo) == "http://x/v1\n"
    {_, echo, {:line, "sk-123"}, ""} = E.step(ed, rest, true)
    assert IO.iodata_to_binary(echo) == "******\n"
  end

  test "secret input echoes stars, one per character" do
    {_, echo, [{:line, "sk-é"}]} = feed("sk-é\r", true)
    assert IO.iodata_to_binary(echo) == "****\n"
  end

  test "console strings: every language has the English keys" do
    en = LlmOs.Console.strings()["en"] |> Map.keys() |> Enum.sort()

    for {lang, table} <- LlmOs.Console.strings() do
      assert table |> Map.keys() |> Enum.sort() == en, "#{lang} keys differ"
    end
  end

  test "boot lines are aligned and wrap within the screen" do
    line = LlmOs.System.boot_line("listening", port: 8080, uptime: "4.74")
    assert line == "LLMOS listening    port=8080  uptime=4.74"

    long = LlmOs.System.boot_line("selftest", for(i <- 1..20, do: {"field#{i}", "value#{i}"}))
    lines = String.split(long, "\n")
    assert length(lines) > 1
    assert Enum.all?(lines, &(String.length(&1) <= LlmOs.System.columns()))
    assert Enum.all?(tl(lines), &String.starts_with?(&1, String.duplicate(" ", 19)))
  end

  doctest LlmOs.Chat
end
