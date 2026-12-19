defmodule Iexcat.Voice.Sentences do
  @moduledoc """
  Cuts streamed Brain text into pieces the Mouth can speak.

  A sentence ends at `.`, `!`, `?` or `…` followed by whitespace, or at a
  newline. Any piece longer than `max` characters is cut at the last space
  before `max`, or exactly at `max` when there is none. Unpunctuated text that
  grows past `max` is cut the same way while streaming, so the rest kept for
  the next delta is never longer than `max`. Empty pieces are never returned.
  """

  @boundary ~r/[.!?…]+["'”’)\]]*\s+|\n+/u

  @spec split(String.t(), pos_integer()) :: {[String.t()], String.t()}
  def split(buffer, max) when is_binary(buffer) and max > 0 do
    {sentences, rest} = take_sentences(buffer, [])
    {pieces, rest} = cut_rest(rest, max, [])
    {Enum.flat_map(sentences, &chunk(&1, max)) ++ pieces, rest}
  end

  @spec flush(String.t(), pos_integer()) :: [String.t()]
  def flush(rest, max) when is_binary(rest) and max > 0, do: chunk(rest, max)

  defp take_sentences(buffer, acc) do
    case Regex.run(@boundary, buffer, return: :index) do
      [{start, len}] ->
        <<sentence::binary-size(start + len), rest::binary>> = buffer
        take_sentences(rest, [sentence | acc])

      nil ->
        {Enum.reverse(acc), buffer}
    end
  end

  defp cut_rest(rest, max, acc) do
    if String.length(rest) > max do
      {piece, rest} = cut(rest, max)
      cut_rest(rest, max, [piece | acc])
    else
      {acc |> Enum.reverse() |> Enum.reject(&(&1 == "")), rest}
    end
  end

  defp chunk(text, max) do
    text = String.trim(text)

    cond do
      text == "" ->
        []

      String.length(text) <= max ->
        [text]

      true ->
        {piece, rest} = cut(text, max)
        Enum.reject([piece], &(&1 == "")) ++ chunk(rest, max)
    end
  end

  # Cuts the first piece of at most `max` characters off `text`, at the last
  # space when there is one. The returned rest keeps its trailing whitespace
  # so a following streamed delta still joins correctly.
  defp cut(text, max) do
    text = String.trim_leading(text)
    window = String.slice(text, 0, max + 1)

    case :binary.matches(window, " ") |> List.last() do
      {pos, 1} when pos > 0 ->
        <<piece::binary-size(pos), " ", rest::binary>> = text
        {String.trim(piece), String.trim_leading(rest)}

      _ ->
        {String.slice(text, 0, max) |> String.trim(), String.slice(text, max..-1//1)}
    end
  end
end
