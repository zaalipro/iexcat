defmodule Iexcat.Providers.Brave do
  @moduledoc """
  Brave Search's web search API, the fallback when Tavily fails.

  Brave's own error code decides the kind, because the status alone would
  read a rejected key (422 `SUBSCRIPTION_TOKEN_INVALID`) as a bad request.
  A code not listed here falls back to `ProviderError`'s status rules.

  `RATE_LIMITED`, Brave's per-second limit, is tried again after the first
  value of `x-ratelimit-reset` (at least 1 s, and 1 s without it) plus a
  random part of up to that value × 2^attempt, so searches limited at the
  same moment don't all try again at the same moment. It is tried again
  only while the wait and 5 s for the request after it end before the
  caller's deadline, and never without a deadline. Another key wouldn't
  help: the keys on a plan share its limits.

  Brave takes at most 50 words in a query, so only the first 50 are sent.
  Redirects aren't followed: Req would take the key header along to
  another origin.

  The base URL is the `:brave_base_url` app env, read at call time, so
  tests can point it at a local endpoint.
  """

  alias Iexcat.ProviderError

  @base "https://api.search.brave.com"
  @max_words 50
  # The request after a rate-limit wait must be able to finish by the deadline.
  @request_room_ms 5_000

  @kinds %{
    "SUBSCRIPTION_TOKEN_INVALID" => :auth,
    "SUBSCRIPTION_TOKEN_INACTIVE" => :forbidden,
    "SUBSCRIPTION_TOKEN_DEACTIVATED" => :forbidden,
    "API_KEY_EXPIRED" => :forbidden,
    "API_KEY_NOT_GRANTED" => :forbidden,
    "API_KEY_PLAN_INACTIVE" => :forbidden,
    "SUBSCRIPTION_NOT_FOUND" => :forbidden,
    "OPTION_NOT_IN_PLAN" => :forbidden,
    "RATE_LIMITED" => :rate_limited,
    "QUOTA_LIMITED" => :quota,
    "CREDIT_EXHAUSTED" => :quota,
    "USAGE_LIMIT_EXCEEDED" => :quota,
    "VALIDATION" => :bad_request
  }

  @type result :: %{title: String.t(), url: String.t(), snippet: String.t()}

  @doc """
  Searches the web for the first #{@max_words} words of `query`. Each
  result's snippet is its description.

  Options: `count:` (default 5) and `deadline:`, in monotonic milliseconds,
  which allows `RATE_LIMITED` to be tried again.
  """
  @spec search(String.t(), String.t(), keyword()) ::
          {:ok, [result()]} | {:error, ProviderError.t()}
  def search(key, query, opts \\ []) do
    if sendable?(key) do
      q = query |> String.split() |> Enum.take(@max_words) |> Enum.join(" ")
      params = [q: q, count: Keyword.get(opts, :count, 5), text_decorations: false]
      fetch(key, params, Keyword.get(opts, :deadline), 0)
    else
      {:error,
       %ProviderError{
         provider: :brave,
         kind: :auth,
         detail: "the key has characters a header can't carry"
       }}
    end
  end

  @doc "Whether Brave accepts `key`: a one-result search, which is billed and never waits."
  @spec check_key(String.t()) :: {:ok, :valid} | {:error, ProviderError.t()}
  def check_key(key) do
    with {:ok, _results} <- search(key, "test", count: 1), do: {:ok, :valid}
  end

  # Mint puts a header value it can't send, key and all, into its error
  # message: such a key never gets that far.
  defp sendable?(key), do: is_binary(key) and key =~ ~r/\A[\x21-\x7E]+\z/

  defp fetch(key, params, deadline, attempt) do
    case get(key, params) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, results(body)}

      {:ok, %Req.Response{} = resp} ->
        case retry_in(resp, attempt, deadline) do
          nil ->
            {:error, error(resp)}

          ms ->
            Process.sleep(ms)
            fetch(key, params, deadline, attempt + 1)
        end

      {:error, reason} ->
        {:error, ProviderError.network(:brave, reason)}
    end
  end

  defp get(key, params) do
    Req.request(
      method: :get,
      base_url: Application.get_env(:iexcat, :brave_base_url, @base),
      url: "/res/v1/web/search",
      params: params,
      headers: [{"x-subscription-token", key}, {"accept", "application/json"}],
      retry: false,
      redirect: false,
      receive_timeout: 15_000
    )
  end

  # How long to wait before trying a RATE_LIMITED request again, or nil when
  # it isn't tried again: there is no deadline, or the wait and the request
  # after it wouldn't fit before it.
  defp retry_in(resp, attempt, deadline) do
    if code(resp.body) == "RATE_LIMITED" and is_integer(deadline) do
      reset_ms = reset_seconds(resp) * 1000
      ms = reset_ms + :rand.uniform(reset_ms * Integer.pow(2, attempt)) - 1
      if System.monotonic_time(:millisecond) + ms + @request_room_ms < deadline, do: ms
    end
  end

  # The first value of x-ratelimit-reset ("1, 1419704": the per-second
  # window, then the month's). At least 1, so a 0 never retries at once.
  defp reset_seconds(resp) do
    with [value | _] <- Req.Response.get_header(resp, "x-ratelimit-reset"),
         [first | _] <- String.split(value, ","),
         {seconds, ""} <- Integer.parse(String.trim(first)) do
      max(seconds, 1)
    else
      _ -> 1
    end
  end

  defp error(%Req.Response{status: status, body: body}) do
    case code(body) do
      nil ->
        ProviderError.from_response(:brave, status, body)

      code ->
        detail = detail(code, body["error"]["detail"])

        case Map.fetch(@kinds, code) do
          {:ok, kind} ->
            %ProviderError{provider: :brave, kind: kind, status: status, detail: detail}

          :error ->
            ProviderError.from_response(:brave, status, %{"message" => detail})
        end
    end
  end

  defp code(%{"error" => %{"code" => code}}) when is_binary(code), do: code
  defp code(_body), do: nil

  defp detail(code, detail) when is_binary(detail) and detail != "", do: "#{code}: #{detail}"
  defp detail(code, _detail), do: code

  # An answer without `web` has no web results.
  defp results(%{"web" => %{"results" => results}}) when is_list(results) do
    for %{} = r <- results,
        do: %{title: text(r["title"]), url: text(r["url"]), snippet: text(r["description"])}
  end

  defp results(_body), do: []

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""
end
