defmodule Iexcat.Auth do
  @moduledoc "The single password and the session generation every cookie must match."

  alias Iexcat.Settings

  @doc "Checks `pw` against the DB hash if set, otherwise `IEXCAT_PASSWORD_HASH`."
  @spec verify_password(String.t()) :: boolean()
  def verify_password(pw) when is_binary(pw) do
    case Settings.row().password_hash || System.get_env("IEXCAT_PASSWORD_HASH") do
      hash when is_binary(hash) and hash != "" -> verify_hash(pw, hash)
      _ -> Argon2.no_user_verify()
    end
  end

  def verify_password(_), do: Argon2.no_user_verify()

  # A mangled hash (e.g. "$" eaten by shell or compose interpolation) must fail
  # sign-in, not crash the request.
  defp verify_hash(pw, hash) do
    Argon2.verify_pass(pw, hash)
  rescue
    ArgumentError ->
      require Logger
      Logger.error("IEXCAT_PASSWORD_HASH is not a valid Argon2 hash; sign-in is refused")
      Argon2.no_user_verify()
  end

  @spec change_password(String.t()) :: :ok
  def change_password(new) when is_binary(new) and new != "" do
    Settings.update!(Settings.row(), password_hash: Argon2.hash_pwd_salt(new))
    :ok
  end

  @doc """
  Drops a password set in Settings, so `IEXCAT_PASSWORD_HASH` (written by the
  installer) applies again, and then signs every device out.
  """
  @spec reset_password() :: :ok
  def reset_password do
    row = Settings.row()

    if row.password_hash,
      do: Settings.update!(row, password_hash: nil, generation: row.generation + 1)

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
