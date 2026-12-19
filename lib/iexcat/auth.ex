defmodule Iexcat.Auth do
  @moduledoc "The single password and the session generation every cookie must match."

  alias Iexcat.Settings

  @doc "Checks `pw` against the DB hash if set, otherwise `IEXCAT_PASSWORD_HASH`."
  @spec verify_password(String.t()) :: boolean()
  def verify_password(pw) when is_binary(pw) do
    case Settings.row().password_hash || System.get_env("IEXCAT_PASSWORD_HASH") do
      hash when is_binary(hash) and hash != "" -> Argon2.verify_pass(pw, hash)
      _ -> Argon2.no_user_verify()
    end
  end

  def verify_password(_), do: Argon2.no_user_verify()

  @spec change_password(String.t()) :: :ok
  def change_password(new) when is_binary(new) and new != "" do
    Settings.update!(Settings.row(), password_hash: Argon2.hash_pwd_salt(new))
    :ok
  end

  @spec generation() :: integer()
  def generation, do: Settings.row().generation

  @doc "Invalidates every existing session cookie."
  @spec rotate_generation() :: :ok
  def rotate_generation do
    row = Settings.row()
    Settings.update!(row, generation: row.generation + 1)
    :ok
  end
end
