defmodule Iexcat.Projects.Project do
  @moduledoc "A project: a name, a filesystem-safe slug and its sessions."
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "projects" do
    field :name, :string
    field :slug, :string
    field :pinned_at, :utc_datetime_usec
    field :session_count, :integer, virtual: true, default: 0
    field :last_active_at, :naive_datetime_usec, virtual: true
    has_many :sessions, Iexcat.Sessions.Session
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(project, attrs) do
    project
    |> cast(attrs, [:name, :slug])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name, :slug])
    |> validate_length(:name, max: 200)
    |> unique_constraint(:slug)
  end
end
