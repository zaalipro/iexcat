defmodule Iexcat.Providers.Tavily do
  @moduledoc """
  Tavily search through an MCP server that offers `tavily_search`, such as
  the user's hikari proxy, via `Iexcat.Mcp`.

  A search asks for 5 results and Tavily's short answer
  (`include_answer: "basic"`, which costs no extra credit). It reads the
  JSON in the first content block's text, or `structuredContent` when that
  text isn't a JSON object.
  """

  alias Iexcat.{Mcp, ProviderError}

  @tool "tavily_search"

  @type result :: %{title: String.t(), url: String.t(), snippet: String.t()}

  @doc """
  Searches the web for `query` with the server's `tavily_search`. The
  answer is nil when Tavily gives none, and each result's snippet is its
  content.
  """
  @spec search(String.t(), String.t(), String.t()) ::
          {:ok, %{answer: String.t() | nil, results: [result()]}} | {:error, ProviderError.t()}
  def search(url, token, query) do
    args = %{"query" => query, "max_results" => 5, "include_answer" => "basic"}

    with {:ok, result} <- Mcp.call_tool(url, token, @tool, args, provider: :tavily) do
      case payload(result) do
        %{} = payload ->
          {:ok, %{answer: answer(payload["answer"]), results: results(payload["results"])}}

        nil ->
          {:error,
           %ProviderError{
             provider: :tavily,
             kind: :unknown,
             detail: "unexpected tavily_search result"
           }}
      end
    end
  end

  @doc "Checks that the server offers `tavily_search`."
  @spec check(String.t(), String.t()) :: {:ok, :ready} | {:error, ProviderError.t()}
  def check(url, token) do
    with {:ok, tools} <- Mcp.list_tools(url, token, provider: :tavily) do
      if Enum.any?(tools, &match?(%{"name" => @tool}, &1)) do
        {:ok, :ready}
      else
        {:error,
         %ProviderError{
           provider: :tavily,
           kind: :not_found,
           detail: "tavily_search isn't offered by this server"
         }}
      end
    end
  end

  defp payload(result) do
    with [%{"text" => text} | _] when is_binary(text) <- result["content"],
         {:ok, %{} = payload} <- Jason.decode(text) do
      payload
    else
      _ ->
        case result["structuredContent"] do
          %{} = payload -> payload
          _ -> nil
        end
    end
  end

  defp answer(answer) when is_binary(answer),
    do: if(String.trim(answer) == "", do: nil, else: answer)

  defp answer(_answer), do: nil

  defp results(results) when is_list(results) do
    for %{} = r <- results do
      %{title: text(r["title"]), url: text(r["url"]), snippet: text(r["content"])}
    end
  end

  defp results(_results), do: []

  defp text(value) when is_binary(value), do: value
  defp text(_value), do: ""
end
