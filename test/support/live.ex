defmodule Iexcat.Live do
  @moduledoc """
  Helpers for live provider tests.

  Groq's free tier allows about 10 requests a minute per model, shared by every
  live test on the key. `retrying/2` waits out a 429 and returns any other
  result unchanged, so assertions still see real failures.
  """

  def retrying(fun, attempts \\ 6) do
    case fun.() do
      {:error, %{kind: :rate_limited}} when attempts > 1 ->
        Process.sleep(10_000)
        retrying(fun, attempts - 1)

      result ->
        result
    end
  end
end
