defmodule Test.FakeBrave do
  @moduledoc """
  A fake Brave Search web search API on `Test.FakeHttp`.

  Start it from the test process of an `async: false` module. Besides
  returning its base URL, it points `:brave_base_url` at itself and puts the
  old value back (or deletes it, when there was none) when the test exits.
  The test process gets FakeHttp's `{:http_request, name, req}` messages.

  It answers `GET /res/v1/web/search`. Every error has Brave's JSON error
  body, with the detail "Refused by the fake Brave.". Options:

    * `keys:` `%{key => :ok | {status, code} | {status, raw_body}}`. A key
      mapped to `{status, code}`, a code in capitals like Brave's, gets that
      status and Brave's error with that code. Any other binary is a raw
      body, sent as given with `content-type: text/html`, like a proxy's
      error page. A 3xx also gets a `location` back to the search, so a
      client that followed redirects would ask again. Any other key works.
      A request without a key gets 422 `VALIDATION`.
    * `results:` `fn query -> [map] end` gives `web.results`, each map with
      `:title`, `:url` and `:description`. An empty list leaves out the
      `web` key. The default gives one result about the query.
    * `rate_limit_once:` answers the first request with a working key with
      429 `RATE_LIMITED`.
    * `one_per_second:` answers a request with a working key with 429
      `RATE_LIMITED` when it answered another less than a second before.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  alias Test.FakeHttp

  @spec start(term(), keyword()) :: String.t()
  def start(name, opts) do
    limit =
      cond do
        opts[:rate_limit_once] -> :once
        opts[:one_per_second] -> {:last, nil}
        true -> nil
      end

    limit = start_supervised!({Agent, fn -> limit end}, id: {__MODULE__, name})

    server = %{
      keys: Keyword.get(opts, :keys, %{}),
      results: Keyword.get(opts, :results, &default_results/1),
      limit: limit
    }

    url = FakeHttp.start(name, &handle(&1, server))
    previous = Application.fetch_env(:iexcat, :brave_base_url)
    on_exit(fn -> restore(previous) end)
    Application.put_env(:iexcat, :brave_base_url, url)
    url
  end

  defp restore({:ok, value}), do: Application.put_env(:iexcat, :brave_base_url, value)
  defp restore(:error), do: Application.delete_env(:iexcat, :brave_base_url)

  defp default_results(query),
    do: [%{title: "About #{query}", url: "https://example.com/", description: "On #{query}."}]

  defp handle(%{method: "GET", path: "/res/v1/web/search"} = req, server) do
    case req.headers["x-subscription-token"] do
      nil ->
        error(422, "VALIDATION")

      key ->
        case Map.get(server.keys, key, :ok) do
          :ok ->
            search(server, req.query["q"])

          {status, answer} ->
            if code?(answer), do: error(status, answer), else: raw(status, answer)
        end
    end
  end

  defp handle(_req, _server), do: {404, [], ""}

  # Brave's error codes are capitals and underscores, such as RATE_LIMITED.
  defp code?(answer), do: answer =~ ~r/\A[A-Z][A-Z_]*\z/

  defp raw(status, body) when status in 300..399,
    do: {status, [{"content-type", "text/html"}, {"location", "/res/v1/web/search"}], body}

  defp raw(status, body), do: {status, [{"content-type", "text/html"}], body}

  defp search(server, query) do
    if Agent.get_and_update(server.limit, &limited/1) do
      error(429, "RATE_LIMITED")
    else
      body = %{"type" => "search", "query" => %{"original" => query}}

      body =
        case server.results.(query) do
          [] -> body
          results -> Map.put(body, "web", %{"type" => "search", "results" => results})
        end

      {200, [{"content-type", "application/json"}], Jason.encode!(body)}
    end
  end

  # Whether to refuse this request, and the limit's next state.
  defp limited(:once), do: {true, nil}
  defp limited(nil), do: {false, nil}

  defp limited({:last, at}) do
    now = System.monotonic_time(:millisecond)
    if at != nil and now - at < 1_000, do: {true, {:last, at}}, else: {false, {:last, now}}
  end

  defp error(status, code) do
    error = %{"code" => code, "status" => status, "detail" => "Refused by the fake Brave."}
    body = Jason.encode!(%{"type" => "ErrorResponse", "error" => error})
    {status, [{"content-type", "application/json"}], body}
  end
end
