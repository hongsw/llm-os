defmodule LlmOs.TimeZoneTest do
  # The machine's own time zone table (docs/timezone.ko.md 5절): offsets,
  # the five daylight saving rules at their 2026 and 2027 switches, finding
  # a place by what a person types, and the line the model is told.
  use ExUnit.Case, async: true

  alias LlmOs.TimeZone, as: T

  defp u(iso) do
    {:ok, dt, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(dt)
  end

  # Each switch: one second before, at it (in UTC), and the offsets.
  @switches [
    {"Europe/Berlin", "2026-03-29T01:00:00Z", 60, 120},
    {"Europe/Berlin", "2026-10-25T01:00:00Z", 120, 60},
    {"Europe/London", "2027-03-28T01:00:00Z", 0, 60},
    {"Europe/London", "2027-10-31T01:00:00Z", 60, 0},
    {"America/New_York", "2026-03-08T07:00:00Z", -300, -240},
    {"America/New_York", "2026-11-01T06:00:00Z", -240, -300},
    {"America/Los_Angeles", "2027-03-14T10:00:00Z", -480, -420},
    {"America/Los_Angeles", "2027-11-07T09:00:00Z", -420, -480},
    {"Australia/Sydney", "2026-04-04T16:00:00Z", 660, 600},
    {"Australia/Sydney", "2026-10-03T16:00:00Z", 600, 660},
    {"Australia/Adelaide", "2027-04-03T16:30:00Z", 630, 570},
    {"Pacific/Auckland", "2026-04-04T14:00:00Z", 780, 720},
    {"Pacific/Auckland", "2026-09-26T14:00:00Z", 720, 780}
  ]

  test "daylight saving switches at the right second" do
    for {zone, at, before, later} <- @switches do
      t = u(at)
      assert T.offset_minutes(zone, t - 1) == before, "#{zone} before #{at}"
      assert T.offset_minutes(zone, t) == later, "#{zone} at #{at}"
    end
  end

  test "zones without daylight saving keep their offset all year" do
    for zone <- ["Asia/Seoul", "Asia/Kolkata", "Asia/Kathmandu", "America/Phoenix", "UTC"],
        month <- 1..12 do
      t = u("2026-#{String.pad_leading("#{month}", 2, "0")}-15T12:00:00Z")
      assert T.offset_minutes(zone, t) == T.get(zone)["offset_minutes"]
    end
  end

  test "finding a place by country, city, id or offset, in English or Korean" do
    ids = fn q -> q |> T.find(u("2026-07-01T00:00:00Z")) |> Enum.map(& &1["id"]) end
    assert ids.("서울") == ["Asia/Seoul"]
    assert ids.("대한민국") == ["Asia/Seoul"]
    assert ids.("korea") == ["Asia/Seoul"]
    assert ids.("New York") == ["America/New_York"]
    assert ids.("asia/tokyo") == ["Asia/Tokyo"]
    assert ids.("독일") == ["Europe/Berlin"]
    assert ids.("berl") == ["Europe/Berlin"]
    assert "America/Chicago" in ids.("미국")
    assert length(ids.("미국")) == 7
    assert ids.("+9") == ["Asia/Seoul", "Asia/Tokyo"]
    assert ids.("UTC+5:45") == ["Asia/Kathmandu"]
    # Berlin is UTC+02:00 in July.
    assert "Europe/Berlin" in ids.("+2")
    assert ids.("Atlantis") == []
    assert ids.("") == []
  end

  test "the table has the OpenAPI TimeZone shape" do
    for z <- T.all() do
      assert Map.keys(z) |> Enum.sort() == ~w(dst id names offset_minutes)
      assert z["dst"] in ~w(none eu us au nz)
      assert z["id"] =~ ~r/\A(UTC|[A-Za-z]+(\/[A-Za-z0-9_+-]+){1,2})\z/
      assert [_ | _] = z["names"]["en"]
      assert [_ | _] = z["names"]["ko"]
    end

    assert T.all() |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == length(T.all())
  end

  test "offsets, local time and the model's line" do
    assert T.format_offset(540) == "UTC+09:00"
    assert T.format_offset(-300) == "UTC-05:00"
    assert T.format_offset(345) == "UTC+05:45"
    assert T.format_offset(0) == "UTC+00:00"
    t = u("2026-12-25T09:30:12Z")
    assert T.local_string("Asia/Seoul", t) == "2026-12-25 18:30"
    assert T.local_string("America/New_York", t) == "2026-12-25 04:30"

    assert T.model_line("Asia/Seoul", t) ==
             "Current local time: 2026-12-25 18:30 Friday (Asia/Seoul, UTC+09:00)."

    assert T.names_text("Asia/Seoul", "ko") == "한국, 대한민국, 서울"
    assert T.names_text("Asia/Seoul", "fr") == "Korea, South Korea, Seoul"
  end
end
