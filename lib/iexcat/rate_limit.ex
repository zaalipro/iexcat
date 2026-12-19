defmodule Iexcat.RateLimit do
  @moduledoc "Sign-in throttling per client IP."
  use Hammer, backend: :ets

  @doc "Allows 5 tries per minute and 20 per hour per IP. Each call counts as a try."
  @spec login_allowed?(String.t()) :: boolean()
  def login_allowed?(ip) when is_binary(ip) do
    with {:allow, _} <- hit("login:minute:" <> ip, :timer.minutes(1), 5),
         {:allow, _} <- hit("login:hour:" <> ip, :timer.hours(1), 20) do
      true
    else
      {:deny, _} -> false
    end
  end
end
