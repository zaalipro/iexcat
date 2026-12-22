defmodule Iexcat.Repo.Migrations.AddAttachments do
  use Ecto.Migration

  # Files the user attached. One without a message still waits in the composer.
  def change do
    create table(:attachments) do
      add :session_id, references(:sessions, on_delete: :delete_all), null: false
      add :message_id, references(:messages, on_delete: :delete_all)
      add :name, :string, null: false
      add :type, :string, null: false
      add :size, :integer, null: false
      add :data, :binary, null: false
      add :refused_by, :string
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:attachments, [:session_id])
    create index(:attachments, [:message_id])
  end
end
