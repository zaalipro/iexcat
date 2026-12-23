defmodule Iexcat.Clock do
  @moduledoc """
  The user's date and time, in the time zone set in Settings.

  Elixir knows only UTC without another dependency, so the system's `date`
  reads the clock: it knows each zone's daylight saving time.
  """

  @files "/usr/share/zoneinfo"

  @doc "The time zones to choose from: UTC, then those of every country."
  @spec zones() :: [String.t()]
  def zones do
    case File.read(Path.join(@files, "zone.tab")) do
      {:ok, table} ->
        # A line is a country, coordinates, the zone and maybe a comment.
        zones =
          for line <- String.split(table, "\n", trim: true),
              not String.starts_with?(line, "#"),
              do: line |> String.split("\t") |> Enum.at(2)

        ["UTC" | Enum.sort(zones)]

      {:error, _reason} ->
        ["UTC"]
    end
  end

  @doc """
  The zone in `zones/0` that a browser calls `name`, or nil. Chrome still says
  `Asia/Calcutta`, which is listed as another name of `Asia/Kolkata`.
  """
  @spec zone(String.t()) :: String.t() | nil
  def zone(name) do
    with false <- name in zones(),
         {:ok, table} <- File.read(Path.join(@files, "tzdata.zi")),
         [_, zone] <- Regex.run(~r/^L (\S+) #{Regex.escape(name)}$/m, table) do
      Enum.find(zones(), &(&1 == zone))
    else
      true -> name
      _unknown -> nil
    end
  end

  @doc "The date and time in `zone`, such as `Wednesday, 2026-12-23, 17:49 (Asia/Tbilisi)`."
  @spec now(String.t() | nil) :: String.t()
  def now(zone) do
    zone = zone || "UTC"
    env = [{"TZ", zone}, {"LC_ALL", "C"}]
    {now, 0} = System.cmd("date", ["+%A, %Y-%m-%d, %H:%M"], env: env)
    "#{String.trim(now)} (#{zone})"
  end
end
