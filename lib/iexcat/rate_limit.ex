defmodule Iexcat.RateLimit do
  @moduledoc "Temporary per-IP sign-in bans, based on consecutive password failures."
  use Hammer, backend: :ets, algorithm: :fix_window_per_key

  @limit 5
  @failure_ttl :timer.hours(1)
  @ban :timer.minutes(15)

  @spec verify_login(String.t(), term()) :: :ok | :invalid | {:blocked, pos_integer()}
  def verify_login(ip, password) do
    # Admit one password check per IP at a time, without queueing expensive hashes.
    case :global.trans({{__MODULE__, ip}, self()}, fn -> verify(ip, password) end, [node()], 0) do
      :aborted -> {:blocked, 1}
      result -> result
    end
  end

  defp verify(ip, password) do
    failures = get(ip, @failure_ttl)

    cond do
      failures >= @limit ->
        remaining = expires_at(ip, @ban) - System.system_time(:millisecond)
        {:blocked, max(1, ceil(remaining / 1000))}

      Iexcat.Auth.verify_password(password) ->
        set(ip, @failure_ttl, 0)
        :ok

      failures + 1 == @limit ->
        set(ip, @ban, @limit)
        {:blocked, div(@ban, 1000)}

      true ->
        set(ip, @failure_ttl, failures + 1)
        :invalid
    end
  end
end
