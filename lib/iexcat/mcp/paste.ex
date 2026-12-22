defmodule Iexcat.Mcp.Paste do
  @moduledoc """
  Reads the Tavily server the user pastes into Settings: its entry in
  `~/.claude.json`, where Claude Code keeps it as

      "tavily": {"type": "http", "url": "https://…/mcp", "headers": {"Authorization": "Bearer …"}}

  The entry may come alone as above (with the comma after it, if copied
  along), in braces, inside `{"mcpServers": {…}}` (there also under another
  name, if it is the only server) or bare, as just its object. The whole
  file works too: its `tavily` entry is taken from the top-level
  `mcpServers`, or else from its projects' `mcpServers`, unless projects
  have different ones. Only its URL and token are kept.

  A paste can hold other secrets, so it never goes into an error message:
  every error is a fixed sentence. `Jason.decode/1`'s error would carry the
  whole input, so it is never passed on.
  """

  alias Iexcat.Mcp

  @unreadable "That isn't JSON. Copy the tavily entry from ~/.claude.json again."
  @no_entry "Couldn't find a tavily entry in that. Copy it from ~/.claude.json again."
  @not_http ~s(That isn't an http server. Its entry needs "type": "http".)
  @no_bearer "The entry has no Authorization header with a Bearer token."

  @bad_url "Enter the server's http or https URL."
  @key_in_url "Put the key in the token field, not in the URL."
  @no_token "Enter the token."
  @only_token ~s(Enter only the token, without "Bearer" or spaces.)

  @doc """
  The URL and token of the pasted entry, both trimmed. It must be an http
  server with an `Authorization: Bearer <token>` header (the header's name
  in any case), and its URL and token must pass `validate/2`. Never raises.
  """
  @spec parse(String.t()) :: {:ok, %{url: String.t(), token: String.t()}} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    with {:ok, json} <- decode(text),
         {:ok, entry} <- entry(json),
         :ok <- http(entry),
         {:ok, token} <- bearer(entry["headers"]),
         url = if(is_binary(entry["url"]), do: String.trim(entry["url"]), else: ""),
         :ok <- validate(url, token) do
      {:ok, %{url: url, token: token}}
    end
  end

  def parse(_text), do: {:error, @unreadable}

  @doc """
  Checks a server's URL and token, for the paste box and the URL and token
  fields alike. The URL must be http or https with a host, and have no
  query string, where Tavily's own URLs carry the key, and no user info
  (`user:secret@`): the URL is saved as a plain setting. The token must be
  one a header can carry (`Iexcat.Mcp.sendable?/1`).
  """
  @spec validate(String.t(), String.t()) :: :ok | {:error, String.t()}
  def validate(url, token) when is_binary(url) and is_binary(token) do
    # URI.new/1 raises on a binary that isn't UTF-8.
    with true <- String.valid?(url),
         {:ok, %URI{scheme: scheme, host: host, query: query, userinfo: userinfo}}
         when scheme in ["http", "https"] and host not in [nil, ""] <- URI.new(url) do
      cond do
        query != nil or userinfo != nil -> {:error, @key_in_url}
        String.trim(token) == "" -> {:error, @no_token}
        not Mcp.sendable?(token) -> {:error, @only_token}
        true -> :ok
      end
    else
      _ -> {:error, @bad_url}
    end
  end

  # An entry alone ("tavily": {…}) gets the braces that make it an object.
  defp decode(text) do
    text = text |> String.trim() |> String.trim_trailing(",")
    json = if String.starts_with?(text, "{"), do: text, else: "{" <> text <> "}"

    case Jason.decode(json) do
      {:ok, %{} = json} -> {:ok, json}
      _ -> {:error, @unreadable}
    end
  end

  # mcpServers' tavily or, when only mcpServers was pasted, its only server
  # whatever its name. In a whole file, an only server may be another one.
  defp entry(%{"mcpServers" => %{"tavily" => entry}}), do: server(entry)

  defp entry(%{"mcpServers" => %{} = servers} = json)
       when map_size(json) == 1 and map_size(servers) == 1,
       do: servers |> Map.values() |> hd() |> server()

  # Claude Code keeps a server added for one project under that project.
  defp entry(%{"projects" => %{} = projects}) do
    entries = for {_path, %{"mcpServers" => %{"tavily" => entry}}} <- projects, do: entry

    case Enum.uniq(entries) do
      [entry] -> server(entry)
      _none_or_several -> {:error, @no_entry}
    end
  end

  defp entry(%{"mcpServers" => %{}}), do: {:error, @no_entry}
  defp entry(%{"tavily" => entry}), do: server(entry)

  defp entry(%{} = json) when is_map_key(json, "type") or is_map_key(json, "url"),
    do: {:ok, json}

  defp entry(_json), do: {:error, @no_entry}

  defp server(%{} = entry), do: {:ok, entry}
  defp server(_entry), do: {:error, @no_entry}

  defp http(%{"type" => "http"}), do: :ok
  defp http(_entry), do: {:error, @not_http}

  # The token may be empty here; validate/2 says so. The pattern's \s takes
  # only ASCII whitespace, so the token is trimmed too, as
  # Settings.put_first_key/2 trims it: the sign-in password check then sees
  # the token that gets saved.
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
end
