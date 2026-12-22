defmodule Iexcat.Attachments.Attachment do
  @moduledoc """
  A file the user attached to a message, or, without a `message_id`, one that
  waits in the composer for the next message.

  `data` is only loaded when it is asked for. `refused_by` names the model that
  couldn't take the file (`Iexcat.Attachments.reader/1`).

  Rows are built and changed only by `Iexcat.Attachments`; no input is cast.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "attachments" do
    field :name, :string
    field :type, :string
    field :size, :integer
    field :data, :binary, load_in_query: false, redact: true
    field :refused_by, :string
    belongs_to :session, Iexcat.Sessions.Session
    belongs_to :message, Iexcat.Sessions.Message
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
