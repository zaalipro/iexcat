defmodule Iexcat.Brain.SSE do
  @moduledoc """
  Incremental parser for `text/event-stream` bodies.

  Feed it the unparsed remainder plus the next chunk; it returns the complete
  events and the new remainder. Comment lines (`:`) are ignored, multiple
  `data:` lines are joined with newlines, and parsing stops at `[DONE]`.
  """

  @type event :: %{event: String.t() | nil, data: String.t()}

  @spec parse(binary()) :: {[event()], binary()}
  def parse(buffer) do
    {blocks, [rest]} =
      buffer
      |> String.replace("\r\n", "\n")
      |> String.split("\n\n")
      |> Enum.split(-1)

    events = blocks |> Enum.map(&block/1) |> Enum.reject(&is_nil/1)

    case Enum.split_while(events, &(&1.data != "[DONE]")) do
      {events, []} -> {events, rest}
      {events, _done} -> {events, ""}
    end
  end

  defp block(text) do
    {event, data} =
      text
      |> String.split("\n")
      |> Enum.reduce({nil, []}, fn
        ":" <> _comment, acc -> acc
        "event:" <> name, {_, data} -> {String.trim(name), data}
        "data:" <> value, {event, data} -> {event, [strip_space(value) | data]}
        _other, acc -> acc
      end)

    if data == [], do: nil, else: %{event: event, data: data |> Enum.reverse() |> Enum.join("\n")}
  end

  defp strip_space(" " <> value), do: value
  defp strip_space(value), do: value
end
