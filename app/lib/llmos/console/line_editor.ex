defmodule LlmOs.Console.LineEditor do
  @moduledoc """
  A one-line editor over raw terminal bytes, for the console's two inputs
  (the serial console and the keyboard's `/dev/tty1`, both in
  non-canonical mode without kernel echo).

  Why not the kernel's canonical mode: Asterinas's line discipline keeps
  only ASCII in a canonical line (`is_printable_char` is `0x20..0x7f`), so
  UTF-8 such as "안녕하세요" or "café" never reaches the reader. In
  non-canonical mode every byte arrives, and this module does what the line
  discipline would: echo, backspace, Ctrl-U, Enter, and Ctrl-C.

  `feed/3` takes bytes and returns the new editor, what to echo, and the
  events: `{:line, text}` for each Enter and `:interrupt` for Ctrl-C.
  """

  # buf: the line so far, always valid UTF-8. pend: the first bytes of a
  # UTF-8 character still arriving (it is echoed once it is complete).
  defstruct buf: "", pend: "", esc: false

  @type t :: %__MODULE__{buf: binary, pend: binary, esc: boolean}

  def new, do: %__MODULE__{}

  @spec feed(t, binary, boolean) :: {t, iodata, [{:line, binary} | :interrupt]}
  def feed(ed, bytes, secret \\ false) do
    {ed, echo, event, rest} = step(ed, bytes, secret)
    events = if event, do: [event], else: []

    if rest == "" do
      {ed, echo, events}
    else
      {ed, echo2, events2} = feed(ed, rest, secret)
      {ed, [echo, echo2], events ++ events2}
    end
  end

  @doc """
  Like `feed/3`, but stops after the first event and returns the bytes not
  yet looked at: `{editor, echo, event | nil, rest}`. The caller handles the
  event before feeding the rest, so that bytes typed ahead of a prompt are
  echoed the way that prompt wants (an API key after its URL: as stars).
  """
  def step(ed, bytes, secret), do: feed(ed, bytes, secret, [], [])

  defp feed(ed, <<>>, _secret, echo, []), do: {ed, Enum.reverse(echo), nil, ""}
  defp feed(ed, rest, _secret, echo, [event]), do: {ed, Enum.reverse(echo), event, rest}

  # Escape sequences (arrow and function keys) are skipped up to their final
  # letter or tilde.
  defp feed(%{esc: true} = ed, <<c, rest::binary>>, s, echo, ev) do
    done = c in ?A..?Z or c in ?a..?z or c == ?~
    feed(%{ed | esc: not done}, rest, s, echo, ev)
  end

  defp feed(ed, <<27, rest::binary>>, s, echo, ev), do: feed(%{ed | esc: true}, rest, s, echo, ev)

  # Ctrl-C.
  defp feed(ed, <<3, rest::binary>>, s, echo, ev),
    do: feed(%{ed | buf: ""}, rest, s, ["^C\n" | echo], [:interrupt | ev])

  defp feed(ed, <<c, rest::binary>>, s, echo, ev) when c in [?\r, ?\n] do
    line = ed.buf
    # A CR LF pair (a terminal that sends both) is one Enter.
    rest = if c == ?\r, do: drop_lf(rest), else: rest
    feed(%{ed | buf: "", pend: ""}, rest, s, ["\n" | echo], [{:line, line} | ev])
  end

  # Backspace (DEL or ^H): one character (grapheme), however many bytes.
  defp feed(ed, <<c, rest::binary>>, s, echo, ev) when c in [8, 127] do
    case String.last(ed.buf) do
      nil ->
        feed(%{ed | pend: ""}, rest, s, echo, ev)

      ch ->
        keep = binary_part(ed.buf, 0, byte_size(ed.buf) - byte_size(ch))
        feed(%{ed | buf: keep, pend: ""}, rest, s, [rub(ch, s) | echo], ev)
    end
  end

  # Ctrl-U: the whole line.
  defp feed(ed, <<21, rest::binary>>, s, echo, ev) do
    rub = ed.buf |> String.codepoints() |> Enum.map(&rub(&1, s))
    feed(%{ed | buf: "", pend: ""}, rest, s, [rub | echo], ev)
  end

  # Printable ASCII.
  defp feed(ed, <<c, rest::binary>>, s, echo, ev) when c >= 32 and c < 127 do
    shown = if s, do: "*", else: <<c>>
    feed(%{ed | buf: ed.buf <> <<c>>, pend: ""}, rest, s, [shown | echo], ev)
  end

  # A byte of a UTF-8 character: collect until the character is complete.
  defp feed(ed, <<c, rest::binary>>, s, echo, ev) when c >= 0x80 do
    pend = if c >= 0xC0, do: <<c>>, else: ed.pend <> <<c>>

    cond do
      String.valid?(pend) ->
        shown = if s, do: "*", else: pend
        feed(%{ed | buf: ed.buf <> pend, pend: ""}, rest, s, [shown | echo], ev)

      byte_size(pend) >= 4 ->
        feed(%{ed | pend: ""}, rest, s, echo, ev)

      true ->
        feed(%{ed | pend: pend}, rest, s, echo, ev)
    end
  end

  # Other control characters are ignored.
  defp feed(ed, <<_, rest::binary>>, s, echo, ev), do: feed(ed, rest, s, echo, ev)

  defp drop_lf(<<?\n, rest::binary>>), do: rest
  defp drop_lf(rest), do: rest

  # Erases one character on the terminal (a wide one takes two cells).
  defp rub(_ch, true), do: "\b \b"
  defp rub(ch, false), do: String.duplicate("\b \b", width(ch))

  @doc "Terminal cells a character takes: 2 for Hangul and CJK, else 1."
  def width(<<cp::utf8, _::binary>>)
      when cp in 0x1100..0x115F or cp in 0x2E80..0xA4CF or cp in 0xAC00..0xD7A3 or
             cp in 0xF900..0xFAFF or cp in 0xFE30..0xFE4F or cp in 0xFF00..0xFF60 or
             cp in 0xFFE0..0xFFE6,
      do: 2

  def width(_), do: 1
end
