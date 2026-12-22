defmodule Iexcat.Mcp.Paste do
  @moduledoc """
  Reads the Tavily server the user pastes into Settings: its entry in
  `~/.claude.json`, where Claude Code keeps it as

      "tavily": {"type": "http", "url": "https://…/mcp", "headers": {"Authorization": "Bearer …"}}

  The entry may come alone as above (with the comma after it, if copied
  along), in braces, bare, as just its object, or inside
  `{"mcpServers": {…}}`, as in the whole file. Only its URL and token are kept.

  A paste can hold other secrets, so every error is a fixed sentence.
  `Jason.decode/1`'s error carries the whole input, so it is never passed on.
  """

  alias Iexcat.Mcp

  @unreadable "That isn't JSON. Copy the tavily entry from ~/.claude.json again."
  @no_entry "Couldn't find a tavily entry in that. Copy it from ~/.claude.json again."
  @not_http ~s(That isn't an http server. Its entry needs "type": "http".)
  @no_bearer "The entry has no Authorization header with a Bearer token."
  @bad_url "The entry needs the server's http or https URL."
  @key_in_url "Put the key in the Authorization header, not in the URL."
  @no_token ~s(There's no token after "Bearer".)
  @bad_token ~s(The token after "Bearer" can't contain spaces or accented letters.)

  @doc "The URL and token of the pasted entry, both trimmed. Never raises."
  @spec parse(String.t()) :: {:ok, %{url: String.t(), token: String.t()}} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    with {:ok, json} <- decode(text),
         {:ok, entry} <- entry(json),
         :ok <- http(entry),
         {:ok, token} <- bearer(entry["headers"]),
         {:ok, url} <- url(entry["url"]),
         :ok <- token(token) do
      {:ok, %{url: url, token: token}}
    end
  end

  # An entry alone ("tavily": {…}) gets the braces that make it an object.
  defp decode(text) do
    text = text |> String.trim() |> String.trim_trailing(",")
    json = if String.starts_with?(text, "{"), do: text, else: "{" <> text <> "}"

    case Jason.decode(json) do
      {:ok, json} -> {:ok, json}
      _ -> {:error, @unreadable}
    end
  end

  defp entry(%{"mcpServers" => %{"tavily" => %{} = entry}}), do: {:ok, entry}
  defp entry(%{"tavily" => %{} = entry}), do: {:ok, entry}
  defp entry(%{"type" => _} = entry), do: {:ok, entry}
  defp entry(_json), do: {:error, @no_entry}

  defp http(%{"type" => "http"}), do: :ok
  defp http(_entry), do: {:error, @not_http}

  # The pattern's \s takes only ASCII whitespace, so the token is trimmed too:
  # the sign-in password check then sees the token that gets saved.
  defp bearer(%{} = headers) do
    value =
      Enum.find_value(headers, fn {name, value} ->
        String.downcase(name) == "authorization" && value
      end)

    with value when is_binary(value) <- value,
         [_, token] <- Regex.run(~r/\Abearer\b\s*(.*)\z/i, String.trim(value)) do
      {:ok, String.trim(token)}
    else
      _ -> {:error, @no_bearer}
    end
  end

  defp bearer(_headers), do: {:error, @no_bearer}

  # The URL is saved as a plain setting, so it can't carry a key: Tavily's own
  # URLs have one in the query string, and user info (`user:secret@`) is one.
  defp url(url) when is_binary(url) do
    url = String.trim(url)

    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        if uri.query || uri.userinfo, do: {:error, @key_in_url}, else: {:ok, url}

      _ ->
        {:error, @bad_url}
    end
  end

  defp url(_url), do: {:error, @bad_url}

  defp token(""), do: {:error, @no_token}
  defp token(token), do: if(Mcp.sendable?(token), do: :ok, else: {:error, @bad_token})
end
