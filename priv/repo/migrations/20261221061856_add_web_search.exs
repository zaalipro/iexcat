defmodule Iexcat.Repo.Migrations.AddWebSearch do
  use Ecto.Migration

  # Background web searches, kept as rows so a waiting result survives the
  # session process stopping or a restart. `web` flags an assistant message
  # written from web results.
  def up do
    create table(:searches) do
      add :session_id, references(:sessions, on_delete: :delete_all), null: false
      add :query, :text, null: false
      add :status, :string, null: false, default: "running"
      add :provider, :string
      add :digest, :text
      add :error, :text
      add :brain_errors, :integer, null: false, default: 0
      add :finished_at, :utc_datetime_usec
      add :delivered_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:searches, [:session_id])

    alter table(:messages) do
      add :web, :boolean, null: false, default: false
    end
  end

  def down do
    # What search wrote in the conversations goes too: its tools' rows, and the
    # "event" rows deliveries write, which carry tool_name "web_search". The code
    # from before web search has no clause for that role, so a session holding
    # one can't take a turn; it would send old web results to its compactor,
    # which can save memories from them; and `searches` restarts its ids, so an
    # old search_details row could match a new search after migrating up again.
    execute "DELETE FROM messages WHERE tool_name IN ('web_search', 'search_details')"

    alter table(:messages) do
      remove :web
    end

    drop table(:searches)
  end
end
