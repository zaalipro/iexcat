defmodule Iexcat.Repo.Migrations.AddPinnedAt do
  use Ecto.Migration

  # When a project or session was pinned (nil: not pinned). Pinned items are
  # listed first, the most recently pinned on top.
  def change do
    alter table(:projects) do
      add :pinned_at, :utc_datetime_usec
    end

    alter table(:sessions) do
      add :pinned_at, :utc_datetime_usec
    end
  end
end
