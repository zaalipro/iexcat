defmodule IexcatWeb.AttachmentController do
  @moduledoc """
  Serves an attached file to the signed-in user, with the type
  `Iexcat.Attachments` found in it. Safari plays a video only from a server
  that sends the byte range it asks for.
  """
  use IexcatWeb, :controller

  alias Iexcat.Attachments

  # SQLite's integer range.
  @max_id 9_223_372_036_854_775_807

  def show(conn, %{"id" => id}) do
    with {id, ""} when id in 1..@max_id <- Integer.parse(id),
         %{data: data} = file <- Attachments.get(id) do
      name = URI.encode(file.name, &URI.char_unreserved?/1)

      conn
      |> put_resp_content_type(file.type)
      |> put_resp_header("content-disposition", "inline; filename*=UTF-8''#{name}")
      |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
      |> put_resp_header("accept-ranges", "bytes")
      |> send_range(data, get_req_header(conn, "range"))
    else
      _ -> conn |> put_status(:not_found) |> text("This file is gone.")
    end
  end

  defp send_range(conn, data, ["bytes=" <> range]) do
    size = byte_size(data)

    case range(String.split(range, "-"), size) do
      {first, last} when first <= last and first < size ->
        last = min(last, size - 1)

        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_resp(206, binary_part(data, first, last - first + 1))

      # Several ranges, or one that makes no sense: the whole file is a valid answer.
      _ ->
        send_resp(conn, 200, data)
    end
  end

  defp send_range(conn, data, _no_range), do: send_resp(conn, 200, data)

  defp range([first, ""], size), do: range([first, "#{size - 1}"], size)

  defp range(["", count], size) do
    with {count, ""} <- Integer.parse(count), do: {max(size - count, 0), size - 1}
  end

  defp range([first, last], _size) do
    with {first, ""} <- Integer.parse(first), {last, ""} <- Integer.parse(last), do: {first, last}
  end

  defp range(_other, _size), do: nil
end
