defmodule Iexcat.Repo.Migrations.AddSessionChoices do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :choices, :map, null: false, default: %{}
    end
  end
end
