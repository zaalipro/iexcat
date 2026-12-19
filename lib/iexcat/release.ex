defmodule Iexcat.Release do
  @moduledoc """
  Release tasks, run without Mix:

      bin/migrate
      PW=secret bin/iexcat eval 'IO.puts(Iexcat.Release.hash_password(System.get_env("PW")))'
      bin/iexcat eval 'Iexcat.Release.reset_password()'
  """
  @app :iexcat

  def migrate do
    Application.ensure_loaded(@app)
    File.mkdir_p!(Application.fetch_env!(@app, :data_dir))

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  def rollback(repo, version) do
    Application.ensure_loaded(@app)
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Makes the installer's password (`IEXCAT_PASSWORD_HASH`) the one that works
  again: drops a password changed in Settings and signs every device out.
  Works while the app runs.
  """
  def reset_password do
    Application.ensure_loaded(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, :ok, _} = Ecto.Migrator.with_repo(repo, fn _repo -> Iexcat.Auth.reset_password() end)
    end

    :ok
  end

  @doc "Argon2id hash of the password, the format `IEXCAT_PASSWORD_HASH` expects."
  def hash_password(password) when is_binary(password) and password != "" do
    Argon2.hash_pwd_salt(password)
  end
end
