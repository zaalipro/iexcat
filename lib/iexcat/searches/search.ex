defmodule Iexcat.Searches.Search do
  @moduledoc """
  A background web search of a session.

  Its status is `running`, then `ready` with a digest or `failed` with an
  error. A search cut off by a restart becomes `lost`. Once its answer was
  heard it is `delivered`, and a search the user dropped is `cancelled`.
  A delivered row with an `error` was a failure notice.

  Rows are built and changed only by `Iexcat.Searches`; no input is cast.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "searches" do
    field :query, :string
    field :status, :string
    field :provider, :string
    field :digest, :string
    field :error, :string
    field :brain_errors, :integer, default: 0
    field :finished_at, :utc_datetime_usec
    field :delivered_at, :utc_datetime_usec
    belongs_to :session, Iexcat.Sessions.Session
    timestamps(type: :utc_datetime_usec)
  end
end
