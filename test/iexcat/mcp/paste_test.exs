defmodule Iexcat.Mcp.PasteTest do
  use ExUnit.Case, async: true

  alias Iexcat.Mcp.Paste

  @url "https://x.test/mcp"
  @ok {:ok, %{url: @url, token: "th-1"}}

  @bad_url "The entry needs the server's http or https URL."
  @key_in_url "Put the key in the Authorization header, not in the URL."
  @no_token ~s(There's no token after "Bearer".)
  @bad_token ~s(The token after "Bearer" can't contain spaces or accented letters.)

  # A Claude Code server entry, without the "tavily": in front.
  defp entry(url, authorization) do
    Jason.encode!(%{
      "type" => "http",
      "url" => url,
      "headers" => %{"Authorization" => authorization}
    })
  end

  defp parse(url, authorization), do: Paste.parse(~s("tavily": ) <> entry(url, authorization))

  test "takes the entry alone, in braces, in mcpServers or bare" do
    entry = entry(@url, "Bearer th-1")

    for text <- [
          ~s("tavily": #{entry}),
          ~s({"tavily": #{entry}}),
          ~s({"mcpServers": {"tavily": #{entry}}}),
          entry
        ] do
      assert Paste.parse(text) == @ok
    end
  end

  test "takes an entry as it is copied from the file" do
    # Indented, with the comma that follows it, and a lowercase header name.
    copied = """
        "tavily": {
          "type": "http",
          "url": "https://x.test/mcp",
          "headers": {
            "authorization": "Bearer   th-1"
          }
        },
    """

    assert Paste.parse(copied) == @ok
  end

  test "a whole ~/.claude.json gives only the tavily entry" do
    file =
      Jason.encode!(%{
        "numStartups" => 12,
        "primaryApiKey" => "sk-ant-secret-0001",
        "mcpServers" => %{
          "github" => Jason.decode!(entry("https://gh.test/mcp", "Bearer ghp_secret_0002")),
          "tavily" => Jason.decode!(entry(@url, "Bearer th-1")),
          "files" => %{"type" => "stdio", "command" => "npx", "env" => %{"TOKEN" => "s3"}}
        }
      })

    assert Paste.parse(file) == @ok
  end

  test "without a tavily entry there is nothing to take" do
    other = ~s({"mcpServers": {"github": #{entry(@url, "Bearer th-1")}}})

    for text <- [other, ~s({"mcpServers": {}}), ~s({"numStartups": 3}), ~s({"tavily": 1})] do
      assert {:error, "Couldn't find a tavily entry" <> _} = Paste.parse(text)
    end
  end

  test "only an http server is taken" do
    stdio = ~s("tavily": {"type": "stdio", "command": "npx", "args": ["-y", "tavily-mcp"]})
    untyped = ~s("tavily": {"url": "#{@url}", "headers": {"Authorization": "Bearer th-1"}})

    for text <- [stdio, untyped] do
      assert {:error, "That isn't an http server." <> _} = Paste.parse(text)
    end
  end

  test "it needs an Authorization header with a Bearer token" do
    for headers <- [~s({}), ~s({"X-Key": "th-1"}), ~s({"Authorization": 1}), ~s("Bearer th-1")] do
      text = ~s("tavily": {"type": "http", "url": "#{@url}", "headers": #{headers}})
      assert {:error, "The entry has no Authorization header" <> _} = Paste.parse(text)
    end

    for authorization <- ["Basic dGg6MQ==", "th-1", "Bearerth-1"] do
      assert {:error, "The entry has no Authorization header" <> _} = parse(@url, authorization)
    end
  end

  # The sign-in password check must see the token as it is saved: trimmed. The
  # Bearer pattern's \s doesn't take a no-break space.
  test "the token comes trimmed, and must be one a header can carry" do
    assert parse(@url, "Bearer \u00A0th-1\u00A0") == @ok

    for authorization <- ["Bearer", "Bearer ", "bearer    "] do
      assert parse(@url, authorization) == {:error, @no_token}
    end

    for token <- ["Bearer th-1", "th-1 th-2", "th-café"] do
      assert parse(@url, "Bearer " <> token) == {:error, @bad_token}
    end
  end

  test "the URL must be http or https with a host" do
    assert {:ok, _} = parse("http://127.0.0.1:4000/mcp", "Bearer th-1")

    for url <- ["ftp://x.test/mcp", "x.test/mcp", "https:///mcp", "https://x.test/a b", "", 1] do
      assert parse(url, "Bearer th-1") == {:error, @bad_url}
    end
  end

  # The URL is saved as a plain setting, not as an encrypted secret.
  test "a key in the URL is refused" do
    for url <- [@url <> "/?tavilyApiKey=tvly-0001", "https://user:tvly-0001@x.test/mcp"] do
      assert parse(url, "Bearer th-1") == {:error, @key_in_url}
    end
  end

  # Jason.DecodeError keeps the whole input, which may hold other secrets.
  test "invalid JSON gives a message that doesn't contain the input" do
    unclosed = ~s("tavily": ) <> String.trim_trailing(entry(@url, "Bearer th-secret-1"), "}")

    for text <- [unclosed, "not json th-secret-2", "[\"th-secret-3\"]", "", <<0xFF, 0xFE>>] do
      assert {:error, message} = Paste.parse(text)
      refute message =~ "th-secret"
    end
  end
end
