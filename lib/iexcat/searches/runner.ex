defmodule Iexcat.Searches.Runner do
  @moduledoc """
  Runs one web search with the providers that are set up, Tavily first,
  then Brave Search, and turns the first success into a digest.

  Each provider tries its keys in turn (`Iexcat.Keys`, never waiting out a
  rate limit there). When they all fail, the next provider runs. A raise or
  an exit in a provider call counts as that provider's network failure, so
  the fallback still runs.

  The digest is the web text the Brain reads. In every field, HTML tags are
  stripped and whitespace, line breaks included, collapses to one space, so
  web text can't bring markup or start a line of its own.
  """

  alias Iexcat.{Keys, ProviderError, Settings}
  alias Iexcat.Providers.{Brave, Tavily}

  @max_results 5
  @max_snippet 300
  @max_digest 3_000

  @typedoc "The providers that are set up, with their plaintext keys: keep it out of GenServer state."
  @type snapshot :: %{
          enabled: boolean(),
          tavily: nil | %{url: String.t(), tokens: [String.t()]},
          brave: nil | %{keys: [String.t()]}
        }

  @type result :: %{title: String.t(), url: String.t(), snippet: String.t()}

  @doc """
  What `run/3` needs, from `settings` (as `Settings.get/0` gives them) and
  the stored keys. Tavily is set up when its URL isn't blank and it has a
  token, Brave when it has a key.

  It reads the database, so call it only in the session process or the LiveView.
  """
  @spec snapshot(map()) :: snapshot()
  def snapshot(settings) do
    search = settings["search"] || %{}
    url = search["tavily_url"]
    tokens = Settings.keys("tavily")
    keys = Settings.keys("brave")

    %{
      enabled: search["enabled"] == true,
      tavily: if(present?(url) and tokens != [], do: %{url: url, tokens: tokens}),
      brave: if(keys != [], do: %{keys: keys})
    }
  end

  defp present?(text), do: is_binary(text) and String.trim(text) != ""

  @doc "Whether search is offered: it is on, and at least one provider is set up."
  @spec offered?(snapshot()) :: boolean()
  def offered?(snapshot), do: snapshot.enabled and providers(snapshot) != []

  @doc """
  Searches for `query` with each provider that is set up, in turn, until
  one succeeds. `deadline` is in monotonic milliseconds: Brave may wait out
  its rate limit until then. When every provider fails, the error names
  each one's failure.
  """
  @spec run(String.t(), snapshot(), integer()) ::
          {:ok, %{provider: String.t(), digest: String.t()}} | {:error, String.t()}
  def run(query, snapshot, deadline) do
    case providers(snapshot) do
      [] -> {:error, "Web search isn't set up."}
      providers -> first(providers, query, deadline, [])
    end
  end

  defp providers(snapshot) do
    for {name, config} <- [tavily: snapshot[:tavily], brave: snapshot[:brave]],
        config != nil,
        do: {name, config}
  end

  defp first([], _query, _deadline, errors),
    do: {:error, errors |> Enum.reverse() |> Enum.map_join(" ", &ProviderError.message/1)}

  defp first([provider | rest], query, deadline, errors) do
    case search(provider, query, deadline) do
      {:ok, found} -> {:ok, found}
      {:error, error} -> first(rest, query, deadline, [error | errors])
    end
  end

  defp search({:tavily, %{url: url, tokens: tokens}}, query, _deadline) do
    guarded(:tavily, fn ->
      with {:ok, %{answer: answer, results: results}} <-
             Keys.with_rotation("tavily", tokens, &Tavily.search(url, &1, query), max_wait_ms: 0),
           do: {:ok, %{provider: "tavily", digest: digest(answer, results)}}
    end)
  end

  defp search({:brave, %{keys: keys}}, query, deadline) do
    guarded(:brave, fn ->
      brave = &Brave.search(&1, query, count: 5, deadline: deadline)

      with {:ok, results} <- Keys.with_rotation("brave", keys, brave, max_wait_ms: 0),
           do: {:ok, %{provider: "brave", digest: digest(nil, results)}}
    end)
  end

  defp guarded(provider, fun) do
    fun.()
  rescue
    e -> {:error, ProviderError.network(provider, e)}
  catch
    :exit, reason -> {:error, ProviderError.network(provider, reason)}
  end

  @doc """
  The text the Brain reads: `"Answer: …"` when there is an answer, then up
  to #{@max_results} numbered results, each `"title (url)"` with its snippet,
  if it has one, on the next line. In every field, HTML tags are stripped
  and whitespace is collapsed. A snippet is cut to #{@max_snippet}
  characters, the digest to #{@max_digest}. With neither an answer nor
  results it is "No results.".
  """
  @spec digest(String.t() | nil, [result()]) :: String.t()
  def digest(answer, results) do
    answer = clean(answer)

    items =
      results
      |> Enum.take(@max_results)
      |> Enum.with_index(1)
      |> Enum.map(fn {r, i} ->
        item = "#{i}. #{clean(r.title)} (#{clean(r.url)})"

        case cut(clean(r.snippet), @max_snippet) do
          "" -> item
          snippet -> item <> "\n" <> snippet
        end
      end)

    case if(answer == "", do: items, else: ["Answer: " <> answer | items]) do
      [] -> "No results."
      parts -> parts |> Enum.join("\n\n") |> cut(@max_digest)
    end
  end

  # A tag becomes a space, so "a<br>b" stays two words. Then each run of
  # whitespace becomes one space.
  defp clean(text) when is_binary(text) do
    text
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp clean(_text), do: ""

  defp cut(text, max), do: text |> String.slice(0, max) |> String.trim_trailing()
end
