defmodule Iexcat.Attachments do
  @moduledoc """
  Files the user attaches: images, videos, PDFs and text files, kept in the
  database with their session.

  A new file waits in the composer (`pending/1`) until the next message the
  user types or says takes it (`claim/1`). `Iexcat.Voice.Prompt` sends the
  files of the latest messages to the Brain (`contents/2`).

  What a file is comes from its first bytes, never from its name or from what
  the browser says, since the page serves it again (`IexcatWeb.AttachmentController`).
  """
  import Ecto.Query

  alias Iexcat.Attachments.Attachment
  alias Iexcat.Repo
  alias Iexcat.Sessions.Message

  # Base64 makes a file a third larger, and endpoints take requests of up to 50 MB.
  @max_size 35_000_000
  @max_files 10
  # Files stay in the request for this many messages of the user.
  @max_messages 6

  @doc "The largest file, in bytes."
  def max_size, do: @max_size

  @doc "How many files one message takes."
  def max_files, do: @max_files

  @doc "Saves a file for the session's next message, or says why it can't be."
  @spec add(integer(), String.t(), binary()) :: {:ok, Attachment.t()} | {:error, String.t()}
  def add(session_id, name, data) do
    name = name |> Path.basename() |> String.slice(0, 120)
    type = type(data)

    cond do
      type == nil ->
        {:error, "#{name} can't be sent. Attach an image, a video, a PDF or a text file."}

      length(pending(session_id)) >= @max_files ->
        {:error, "One message takes up to #{@max_files} files."}

      true ->
        attachment =
          Repo.insert!(
            %Attachment{
              session_id: session_id,
              name: name,
              type: type,
              size: byte_size(data),
              data: data
            },
            log: false
          )

        broadcast(session_id)
        {:ok, attachment}
    end
  end

  @doc "The files waiting for the session's next message, oldest first."
  @spec pending(integer()) :: [Attachment.t()]
  def pending(session_id), do: session_id |> waiting() |> order_by(:id) |> Repo.all()

  @doc "Removes a file that still waits."
  @spec remove(integer(), integer()) :: :ok
  def remove(session_id, id) do
    session_id |> waiting() |> where(id: ^id) |> Repo.delete_all()
    broadcast(session_id)
  end

  @doc "Gives the waiting files to the user's message, which was just saved."
  @spec claim(Message.t()) :: :ok
  def claim(%Message{id: id, session_id: session_id}) do
    {count, _} = session_id |> waiting() |> Repo.update_all(set: [message_id: id])
    if count > 0, do: broadcast(session_id)
    :ok
  end

  defp waiting(session_id),
    do: from(a in Attachment, where: a.session_id == ^session_id and is_nil(a.message_id))

  @doc "The file with its data, or nil."
  @spec get(integer()) :: Attachment.t() | nil
  def get(id), do: Repo.one(from(a in Attachment, where: a.id == ^id, select_merge: [:data]))

  @doc """
  The data of the files that a request with these messages (oldest first)
  carries, by file id: the latest ones that `reader` hasn't refused, as many
  as fit in one request.
  """
  @spec contents([Message.t()], String.t()) :: %{integer() => binary()}
  def contents(messages, reader) do
    {ids, _size} =
      messages
      |> Enum.filter(&(&1.role == "user"))
      |> Enum.take(-@max_messages)
      |> Enum.flat_map(& &1.attachments)
      |> Enum.reject(&(&1.refused_by == reader))
      |> Enum.reverse()
      |> Enum.take(@max_files)
      |> Enum.reduce({[], 0}, fn %{id: id, size: size}, {ids, total} ->
        if total + size <= @max_size, do: {[id | ids], total + size}, else: {ids, total}
      end)

    from(a in Attachment, where: a.id in ^ids, select: {a.id, a.data}) |> Repo.all() |> Map.new()
  end

  @doc "The Brain model as `refused_by` names it, from `Settings.brain/2`."
  @spec reader(map()) :: String.t()
  def reader(brain), do: "#{brain["base_url"]} #{brain["model"]}"

  @doc "Notes that `reader` couldn't take these files, so it isn't sent them again. Another model is."
  @spec refuse([integer()], String.t()) :: :ok
  def refuse(ids, reader) do
    Repo.update_all(from(a in Attachment, where: a.id in ^ids), set: [refused_by: reader])
    :ok
  end

  @doc "What kind of file it is."
  @spec kind(Attachment.t() | map()) :: :image | :video | :pdf | :text
  def kind(%{type: "image/" <> _}), do: :image
  def kind(%{type: "video/" <> _}), do: :video
  def kind(%{type: "application/pdf"}), do: :pdf
  def kind(%{type: "text/plain"}), do: :text

  defp type(<<0x89, "PNG\r\n", _::binary>>), do: "image/png"
  defp type(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  defp type(<<"GIF8", _::binary>>), do: "image/gif"
  defp type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  defp type(<<"%PDF-", _::binary>>), do: "application/pdf"
  defp type(<<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: "video/webm"
  defp type(<<_::32, "ftypqt  ", _::binary>>), do: "video/quicktime"

  # Photos of an iPhone or a camera, which models can't read.
  defp type(<<_::32, "ftyp", brand::binary-size(4), _::binary>>)
       when brand in ~w(heic heix heim heis hevc hevx mif1 msf1 avif avis),
       do: nil

  defp type(<<_::32, "ftyp", _::binary>>), do: "video/mp4"
  defp type(""), do: nil

  defp type(data) do
    if String.valid?(data) and not String.contains?(data, <<0>>), do: "text/plain"
  end

  defp broadcast(session_id) do
    event = {:attachments_changed, session_id}
    Phoenix.PubSub.broadcast(Iexcat.PubSub, "session:#{session_id}", event)
  end
end
