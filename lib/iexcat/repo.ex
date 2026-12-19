defmodule Iexcat.Repo do
  use Ecto.Repo,
    otp_app: :iexcat,
    adapter: Ecto.Adapters.SQLite3
end
