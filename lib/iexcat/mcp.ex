defmodule Iexcat.Mcp do
  @moduledoc """
  A small MCP client over Streamable HTTP, for `tools/call` and `tools/list`.

  Each call is one stateless 2026-07-28 request, answered as JSON or SSE. A
  server that wants the older `initialize` handshake gives an error.

  A JSON-RPC error or an `isError: true` result becomes a `ProviderError`
  whose kind comes from its text, so key rotation and the fallback provider
  still work when a failure arrives inside a 200.
  """

  alias Iexcat.ProviderError

  @protocol "2026-07-28"

  @doc "Calls the tool `name` with `args` and returns the JSON-RPC `result`."
  @spec call_tool(String.t(), String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, ProviderError.t()}
  def call_tool(url, token, name, args) do
    params = %{"name" => name, "arguments" => args}
    request(url, token, "tools/call", params, [{"mcp-name", name}])
  end

  @doc "The tools the server lists (the first page only)."
  @spec list_tools(String.t(), String.t()) :: {:ok, [map()]} | {:error, ProviderError.t()}
  def list_tools(url, token) do
    case request(url, token, "tools/list", %{}, []) do
      {:ok, %{"tools" => tools}} when is_list(tools) -> {:ok, tools}
      {:ok, _result} -> error(:unknown, "tools/list gave no tool list")
      {:error, _} = error -> error
    end
  end

  # Mint puts a header value it can't send, key and all, into its error
  # message, so such a key must never be saved.
  @doc """
  Whether a header can carry `token`: visible ASCII only, so no spaces.
  Checked wherever a Tavily token or a Brave key is saved.
  """
  @spec sendable?(term()) :: boolean()
  def sendable?(token), do: is_binary(token) and token =~ ~r/\A[\x21-\x7E]+\z/

  defp request(url, token, method, params, headers) do
    id = System.unique_integer([:positive])

    message = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => Map.put(params, "_meta", meta())
    }

    # Redirects aren't followed: Req would drop the token on the way to
    # another host, and the 401 would look like a rejected token.
    options = [
      method: :post,
      url: url,
      headers: [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", @protocol},
        {"mcp-method", method} | headers
      ],
      auth: {:bearer, token},
      json: message,
      decode_body: false,
      retry: false,
      redirect: false,
      receive_timeout: 20_000
    ]

    case post(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        body |> messages() |> Enum.find(&match?(%{"id" => ^id}, &1)) |> result()

      {:ok, %{status: status, body: body}} ->
        body = List.first(messages(body), body)
        {:error, ProviderError.from_response(:tavily, status, body)}

      {:error, reason} ->
        {:error, ProviderError.network(:tavily, reason)}
    end
  end

  # Some wrong addresses, such as one with port 99999, raise or exit.
  defp post(options) do
    Req.request(options)
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, reason}
  end

  defp meta do
    %{
      "io.modelcontextprotocol/protocolVersion" => @protocol,
      "io.modelcontextprotocol/clientInfo" => %{
        "name" => "iexcat",
        "version" => to_string(Application.spec(:iexcat, :vsn))
      },
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }
  end

  # The JSON-RPC messages in a body: the body itself, or one on each `data:`
  # line of an SSE stream.
  defp messages(body) do
    case Jason.decode(body) do
      {:ok, message} ->
        [message]

      {:error, _} ->
        for "data:" <> json <- String.split(body, ["\n", "\r"]),
            {:ok, message} <- [Jason.decode(json)],
            do: message
    end
  end

  defp result(%{"error" => %{"message" => text}}) when is_binary(text), do: failure(text)
  defp result(%{"error" => _}), do: failure("JSON-RPC error")

  defp result(%{"result" => %{"isError" => true} = result}) do
    texts = for %{"text" => text} when is_binary(text) <- List.wrap(result["content"]), do: text
    failure(Enum.join(texts, "\n"))
  end

  defp result(%{"result" => %{} = result}), do: {:ok, result}
  defp result(_message), do: error(:unknown, "no response")

  # A failure reported inside a 200 gets its kind from its text.
  defp failure(text) do
    lower = String.downcase(text)

    cond do
      String.contains?(lower, ["rate limit", "too many requests"]) -> error(:rate_limited, text)
      String.contains?(lower, ["quota", "credit", "limit"]) -> error(:quota, text)
      true -> error(:unknown, text)
    end
  end

  defp error(kind, detail),
    do: {:error, %ProviderError{provider: :tavily, kind: kind, detail: detail}}
end
