defmodule Iexcat.Sessions.Message do
  @moduledoc "One message in a session: user, assistant or tool."
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "messages" do
    field :role, :string
    field :content, :string
    field :tool_name, :string
    field :tool_args, :map
    field :tool_call_id, :string
    field :interrupted, :boolean, default: false
    field :compacted, :boolean, default: false
    belongs_to :session, Iexcat.Sessions.Session
    timestamps(type: :utc_datetime_usec)
  end

  @fields [:role, :content, :tool_name, :tool_args, :tool_call_id, :interrupted, :compacted]

  def changeset(message, attrs) do
    message
    |> cast(attrs, @fields)
    |> validate_required([:role])
    |> validate_inclusion(:role, ~w(user assistant tool))
  end
end
