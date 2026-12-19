defmodule Iexcat.Repo.Migrations.CreateCore do
  use Ecto.Migration

  def change do
    create table(:settings) do
      add :data, :map, null: false, default: %{}
      add :secrets, :map, null: false, default: %{}
      add :password_hash, :string
      add :generation, :integer, null: false, default: 0
      timestamps(type: :utc_datetime)
    end

    create table(:projects) do
      add :name, :string, null: false
      add :slug, :string, null: false
      timestamps(type: :utc_datetime)
    end

    create unique_index(:projects, [:slug])

    create table(:sessions) do
      add :project_id, references(:projects, on_delete: :delete_all), null: false
      add :title, :string
      add :summary, :text
      timestamps(type: :utc_datetime)
    end

    create index(:sessions, [:project_id])

    create table(:messages) do
      add :session_id, references(:sessions, on_delete: :delete_all), null: false
      add :role, :string, null: false
      add :content, :text
      add :tool_name, :string
      add :tool_args, :map
      add :tool_call_id, :string
      add :interrupted, :boolean, null: false, default: false
      add :compacted, :boolean, null: false, default: false
      timestamps(type: :utc_datetime)
    end

    create index(:messages, [:session_id])
  end
end
