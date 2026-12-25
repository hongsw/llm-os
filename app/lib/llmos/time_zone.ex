defmodule LlmOs.TimeZone do
  @moduledoc """
  The time zone the person chose on the first screen, without tzdata
  (docs/timezone.ko.md).

  The guest has no zoneinfo and Elixir brings only UTC, so the machine
  carries its own small table, `priv/timezones.json`: an IANA id, the
  standard-time offset, one of five daylight saving rules and the names a
  person may type (country and city, per language). That is enough for the
  one thing local time is used for: what the screen shows and the current
  time the model is told. The machine's clock, audit times and admin token
  checks stay UTC (docs/admin-token.ko.md 5절).

  Rules (`dst`), all +1 hour:

    * `none`
    * `eu`: last Sunday of March 01:00 UTC to last Sunday of October 01:00 UTC
    * `us`: second Sunday of March 02:00 standard time to first Sunday of
      November 02:00 daylight time (01:00 standard)
    * `au`: first Sunday of October 02:00 standard time to first Sunday of
      April 03:00 daylight time (02:00 standard)
    * `nz`: last Sunday of September 02:00 standard time to first Sunday of
      April 03:00 daylight time (02:00 standard)
  """

  @path Path.expand("../../priv/timezones.json", __DIR__)
  @external_resource @path
  @zones @path |> File.read!() |> JSON.decode!() |> Map.fetch!("zones")
  @by_id Map.new(@zones, &{&1["id"], &1})
  @rules ~w(none eu us au nz)

  for z <- @zones do
    unless z["dst"] in @rules and is_integer(z["offset_minutes"]) and
             is_list(z["names"]["en"]) and
             z["id"] =~ ~r/\A(UTC|[A-Za-z]+(\/[A-Za-z0-9_+-]+){1,2})\z/,
           do: raise("priv/timezones.json: bad zone #{inspect(z)}")
  end

  @doc "Every zone of the table (the shape of OpenAPI `TimeZone`)."
  def all, do: @zones

  @doc "The zone with this id, or nil."
  def get(id), do: Map.get(@by_id, id)

  @doc "Is `id` a zone of the table?"
  def valid?(id), do: Map.has_key?(@by_id, id)

  @doc """
  Zones matching what the person typed: a name in any language (exactly,
  ignoring case and spaces; else, from two letters on, a name that contains
  it), the id or its last part, or an offset (`+9`, `UTC+09:00`, `-5`,
  `+5:30`) compared with the offset in force at `utc` (unix seconds).
  In table order, each zone once.
  """
  def find(query, utc \\ System.os_time(:second)) do
    q = norm(query)

    cond do
      q == "" ->
        []

      offset = parse_offset(q) ->
        Enum.filter(@zones, &(offset_minutes(&1, utc) == offset))

      true ->
        exact = Enum.filter(@zones, &(q in keys(&1)))

        if exact != [] or String.length(q) < 2,
          do: exact,
          else: Enum.filter(@zones, fn z -> Enum.any?(keys(z), &String.contains?(&1, q)) end)
    end
  end

  defp keys(z) do
    last = z["id"] |> String.split("/") |> List.last()
    names = for {_lang, list} <- z["names"], n <- list, do: n
    Enum.map([z["id"], last | names], &norm/1)
  end

  defp norm(s), do: s |> String.downcase() |> String.replace(~r/[\s_]+/u, "")

  defp parse_offset(q) do
    case Regex.run(~r/\A(?:utc|gmt)?([+-])(\d{1,2})(?::?(\d{2}))?\z/, q) do
      [_, sign, h | m] ->
        mins = String.to_integer(h) * 60 + String.to_integer(List.first(m) || "0")
        if sign == "-", do: -mins, else: mins

      _ ->
        nil
    end
  end

  @doc "The offset from UTC in minutes in force at `utc` (unix seconds), daylight saving included."
  def offset_minutes(zone, utc \\ System.os_time(:second))

  def offset_minutes(id, utc) when is_binary(id), do: offset_minutes(get(id) || get("UTC"), utc)

  def offset_minutes(%{"offset_minutes" => std, "dst" => rule}, utc) do
    if dst?(rule, std, utc), do: std + 60, else: std
  end

  defp dst?("none", _std, _utc), do: false

  defp dst?("eu", std, utc) do
    y = year(utc, std)
    utc >= at(last_sunday(y, 3), 60, 0) and utc < at(last_sunday(y, 10), 60, 0)
  end

  defp dst?("us", std, utc) do
    y = year(utc, std)
    utc >= at(nth_sunday(y, 3, 2), 120, std) and utc < at(nth_sunday(y, 11, 1), 60, std)
  end

  defp dst?("au", std, utc) do
    y = year(utc, std)
    utc >= at(nth_sunday(y, 10, 1), 120, std) or utc < at(nth_sunday(y, 4, 1), 120, std)
  end

  defp dst?("nz", std, utc) do
    y = year(utc, std)
    utc >= at(last_sunday(y, 9), 120, std) or utc < at(nth_sunday(y, 4, 1), 120, std)
  end

  # The year of the zone's standard time at `utc`.
  defp year(utc, std), do: DateTime.from_unix!(utc + std * 60).year

  # Unix seconds of `minutes` past midnight on `date` in a clock `std`
  # minutes ahead of UTC.
  defp at(date, minutes, std) do
    {:ok, dt} = DateTime.new(date, ~T[00:00:00], "Etc/UTC")
    DateTime.to_unix(dt) + (minutes - std) * 60
  end

  defp nth_sunday(y, m, n) do
    first = Date.new!(y, m, 1)
    Date.add(first, rem(7 - Date.day_of_week(first), 7) + 7 * (n - 1))
  end

  defp last_sunday(y, m) do
    last = Date.new!(y, m, Date.days_in_month(Date.new!(y, m, 1)))
    Date.add(last, -rem(Date.day_of_week(last), 7))
  end

  @doc "`UTC+09:00`, `UTC-05:00`, `UTC+05:45`, `UTC+00:00`."
  def format_offset(mins) do
    sign = if mins < 0, do: "-", else: "+"
    a = abs(mins)
    "UTC#{sign}#{pad(div(a, 60))}:#{pad(rem(a, 60))}"
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc "Local wall time in zone `id` at `utc`, as a NaiveDateTime (seconds dropped)."
  def local(id, utc \\ System.os_time(:second)) do
    off = offset_minutes(id, utc)
    (utc + off * 60) |> DateTime.from_unix!() |> DateTime.to_naive() |> Map.put(:second, 0)
  end

  @doc "`2026-12-25 18:30`: the local time in zone `id` at `utc`."
  def local_string(id, utc \\ System.os_time(:second)) do
    n = local(id, utc)
    "#{Date.to_iso8601(n)} #{pad(n.hour)}:#{pad(n.minute)}"
  end

  @doc """
  The line the model is told (docs/timezone.ko.md 1절), e.g.
  `Current local time: 2026-12-25 18:30 Thursday (Asia/Seoul, UTC+09:00).`
  """
  def model_line(id, utc \\ System.os_time(:second)) do
    day = local(id, utc) |> NaiveDateTime.to_date() |> Calendar.strftime("%A")

    "Current local time: #{local_string(id, utc)} #{day} " <>
      "(#{id}, #{format_offset(offset_minutes(id, utc))})."
  end

  @doc "A few of the zone's names in `lang` (English when the table has none): `서울, 한국`."
  def names_text(id, lang) do
    case get(id) do
      %{"names" => names} -> (names[lang] || names["en"]) |> Enum.take(3) |> Enum.join(", ")
      nil -> id
    end
  end
end
