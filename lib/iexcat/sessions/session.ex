defmodule Iexcat.Sessions.Session do
  @moduledoc "A voice session inside a project."
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "sessions" do
    field :title, :string, default: "New session"
    field :summary, :string
    field :pinned_at, :utc_datetime_usec
    belongs_to :project, Iexcat.Projects.Project
    has_many :messages, Iexcat.Sessions.Message
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(session, attrs) do
    session
    |> cast(attrs, [:title, :summary])
    |> update_change(:title, &(&1 && String.trim(&1)))
    |> validate_required([:title])
    |> validate_length(:title, max: 200)
  end
end
