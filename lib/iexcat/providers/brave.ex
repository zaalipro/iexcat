defmodule Iexcat.Providers.Brave do
  @moduledoc """
  Brave Search's web search API, the fallback when Tavily fails.

  Five of Brave's error codes decide the kind themselves, because their
  status would mislead: a rejected key is a 422, which reads as a bad
  request. `ProviderError`'s status rules handle every other error.

  With a deadline, `RATE_LIMITED` (Brave's per-second limit) is tried again
  after 1 to 3 s, at random so that searches limited together don't retry
  together. Another key wouldn't help: the keys on a plan share its limits.

  Brave takes at most 50 words in a query, so only the first 50 are sent.
  Redirects aren't followed: Req would take the key header along to
  another origin.

  The base URL is the `:brave_base_url` app env, read at call time, so
  tests can point it at a local endpoint.
  """

  alias Iexcat.ProviderError

  @base "https://api.search.brave.com"
  @max_words 50
  # The longest wait plus 5 s for the request after it.
  @retry_room_ms 8_000

  @kinds %{
    "SUBSCRIPTION_TOKEN_INVALID" => :auth,
    "SUBSCRIPTION_NOT_FOUND" => :forbidden,
    "OPTION_NOT_IN_PLAN" => :forbidden,
    "QUOTA_LIMITED" => :quota,
    "USAGE_LIMIT_EXCEEDED" => :quota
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
    q = query |> String.split() |> Enum.take(@max_words) |> Enum.join(" ")
    params = [q: q, count: Keyword.get(opts, :count, 5), text_decorations: false]
    fetch(key, params, Keyword.get(opts, :deadline))
  end

  @doc "Whether Brave accepts `key`: a one-result search, which is billed and never waits."
  @spec check_key(String.t()) :: {:ok, :valid} | {:error, ProviderError.t()}
  def check_key(key) do
    with {:ok, _results} <- search(key, "test", count: 1), do: {:ok, :valid}
  end

  defp fetch(key, params, deadline) do
    case get(key, params) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, results(body)}

      {:ok, %Req.Response{status: status, body: body}} ->
        if code(body) == "RATE_LIMITED" and time_to_retry?(deadline) do
          Process.sleep(1_000 + :rand.uniform(2_000))
          fetch(key, params, deadline)
        else
          {:error, error(status, body)}
        end

      {:error, reason} ->
        {:error, ProviderError.network(:brave, reason)}
    end
  end

  defp time_to_retry?(nil), do: false

  defp time_to_retry?(deadline),
    do: deadline - System.monotonic_time(:millisecond) > @retry_room_ms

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

  defp error(status, body) do
    case code(body) do
      nil ->
        ProviderError.from_response(:brave, status, body)

      code ->
        message = %{"message" => detail(code, body["error"]["detail"])}
        error = ProviderError.from_response(:brave, status, message)
        %{error | kind: Map.get(@kinds, code, error.kind)}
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
