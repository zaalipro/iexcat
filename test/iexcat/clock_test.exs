defmodule Iexcat.ClockTest do
  use ExUnit.Case, async: true

  alias Iexcat.Clock

  test "the zones are UTC and one or more for each country" do
    assert ["UTC" | places] = Clock.zones()
    for zone <- ["Asia/Tbilisi", "Europe/Berlin", "America/New_York"], do: assert(zone in places)
    assert places == Enum.sort(places)
  end

  test "a browser's older name is the zone's name today" do
    assert Clock.zone("Asia/Tbilisi") == "Asia/Tbilisi"
    assert Clock.zone("Asia/Calcutta") == "Asia/Kolkata"
    assert Clock.zone("Europe/Kiev") == "Europe/Kyiv"
    for name <- ["Mars/Olympus", "", ".*", "Asia"], do: assert(Clock.zone(name) == nil)
  end

  # Neither has daylight saving time, so their distance from UTC is fixed.
  test "now is the local date and time" do
    for {zone, hours} <- [{nil, 0}, {"UTC", 0}, {"Asia/Tbilisi", 4}, {"Pacific/Honolulu", -10}] do
      local = fn -> DateTime.utc_now() |> DateTime.add(hours, :hour) |> written(zone || "UTC") end
      # The minute may change in between.
      before = local.()
      assert Clock.now(zone) in [before, local.()]
    end
  end

  defp written(time, zone), do: Calendar.strftime(time, "%A, %Y-%m-%d, %H:%M") <> " (#{zone})"
end
