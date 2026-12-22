defmodule Iexcat.Mcp.PasteTest do
  use ExUnit.Case, async: true

  alias Iexcat.Mcp.Paste

  @url "https://x.test/mcp"
  @ok {:ok, %{url: @url, token: "th-1"}}

  @bad_url "Enter the server's http or https URL."
  @key_in_url "Put the key in the token field, not in the URL."
  @no_token "Enter the token."
  @only_token ~s(Enter only the token, without "Bearer" or spaces.)

  # A Claude Code server entry, without the "tavily": in front.
  defp entry(url, authorization) do
    Jason.encode!(%{
      "type" => "http",
      "url" => url,
      "headers" => %{"Authorization" => authorization}
    })
  end

  describe "parse/1" do
    test "takes the entry alone, in braces, in mcpServers (by name or as the only server) or bare" do
      entry = entry(@url, "Bearer th-1")

      for text <- [
            ~s("tavily": #{entry}),
            ~s({"tavily": #{entry}}),
            ~s({"mcpServers": {"tavily": #{entry}}}),
            ~s({"mcpServers": {"tavily-hikari": #{entry}}}),
            ~s("mcpServers": {"tavily": #{entry}}),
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
          "oauthAccount" => %{"emailAddress" => "someone@example.test"},
          "mcpServers" => %{
            "github" => %{
              "type" => "http",
              "url" => "https://api.github.test/mcp",
              "headers" => %{"Authorization" => "Bearer ghp_secret_0002"}
            },
            "tavily" => Jason.decode!(entry(@url, "Bearer th-1")),
            "files" => %{"type" => "stdio", "command" => "npx", "env" => %{"TOKEN" => "s3"}}
          }
        })

      assert Paste.parse(file) == @ok
    end

    # Claude Code keeps a server added for one project under that project.
    test "a whole ~/.claude.json gives the tavily entry of its projects, never another server" do
      tavily = Jason.decode!(entry(@url, "Bearer th-1"))
      other = Jason.decode!(entry("https://gh.test/mcp", "Bearer ghp_secret_0002"))

      file = fn projects ->
        Jason.encode!(%{
          "numStartups" => 12,
          "mcpServers" => %{"github" => other},
          "projects" => projects
        })
      end

      in_project = %{"mcpServers" => %{"tavily" => tavily, "github" => other}}
      bare = %{"mcpServers" => %{}, "history" => []}

      # The same entry in two projects is still one entry.
      for projects <- [
            %{"/a" => in_project, "/b" => bare, "/c" => 1},
            %{"/a" => in_project, "/b" => in_project}
          ] do
        assert Paste.parse(file.(projects)) == @ok
      end

      assert Paste.parse(Jason.encode!(%{"projects" => %{"/a" => in_project}})) == @ok

      second = %{"mcpServers" => %{"tavily" => %{tavily | "url" => "https://y.test/mcp"}}}

      for projects <- [%{}, [], %{"/b" => bare}, %{"/a" => in_project, "/b" => second}] do
        assert {:error, message} = Paste.parse(file.(projects))
        assert message =~ "Couldn't find a tavily entry"
      end
    end

    test "mcpServers without tavily and with several servers has no entry to take" do
      servers =
        Jason.encode!(%{
          "mcpServers" => %{
            "one" => Jason.decode!(entry(@url, "Bearer th-1")),
            "two" => Jason.decode!(entry(@url, "Bearer th-2"))
          }
        })

      for text <- [servers, ~s({"mcpServers": {}}), ~s({"numStartups": 3}), ~s({"tavily": 1})] do
        assert {:error, message} = Paste.parse(text)
        assert message =~ "tavily"
      end
    end

    test "only an http server is taken" do
      stdio = ~s("tavily": {"type": "stdio", "command": "npx", "args": ["-y", "tavily-mcp"]})
      sse = ~s("tavily": ) <> String.replace(entry(@url, "Bearer th-1"), "http\"", "sse\"")
      untyped = ~s("tavily": {"url": "#{@url}", "headers": {"Authorization": "Bearer th-1"}})

      for text <- [stdio, sse, untyped] do
        assert {:error, message} = Paste.parse(text)
        assert message =~ "http"
      end
    end

    test "it needs an Authorization header with a Bearer token" do
      no_headers = ~s("tavily": {"type": "http", "url": "#{@url}"})

      other_header =
        ~s("tavily": {"type": "http", "url": "#{@url}", "headers": {"X-Key": "th-1"}})

      for text <- [
            no_headers,
            other_header,
            ~s("tavily": ) <> entry(@url, "Basic dGg6MQ=="),
            ~s("tavily": ) <> entry(@url, "th-1"),
            ~s("tavily": ) <> entry(@url, "Bearerth-1"),
            ~s("tavily": {"type": "http", "url": "#{@url}", "headers": {"Authorization": 1}}),
            ~s("tavily": {"type": "http", "url": "#{@url}", "headers": "Bearer th-1"})
          ] do
        assert {:error, message} = Paste.parse(text)
        assert message =~ "Bearer"
      end
    end

    test "a key in the URL is refused" do
      for url <- [@url <> "/?tavilyApiKey=tvly-0001", "https://user:tvly-0001@x.test/mcp"] do
        text = ~s("tavily": ) <> entry(url, "Bearer th-1")
        assert Paste.parse(text) == {:error, @key_in_url}
      end
    end

    # Settings.put_first_key/2 saves the token trimmed, and the sign-in
    # password check must see that same value. The Bearer pattern's \s
    # doesn't take a no-break space or an ideographic space.
    test "the Bearer token comes trimmed of any whitespace around it" do
      for authorization <- ["Bearer \u00A0th-1\u00A0", "Bearer\u3000th-1\t"] do
        assert Paste.parse(~s("tavily": ) <> entry(@url, authorization)) == @ok
      end
    end

    test "a URL without http or https or a host is refused, and so is an empty Bearer token" do
      for url <- ["ftp://x.test/mcp", "x.test/mcp", "https:///mcp", "https://", "", "mailto:a"] do
        assert Paste.parse(~s("tavily": ) <> entry(url, "Bearer th-1")) == {:error, @bad_url}
      end

      # The URL isn't a string at all.
      no_url = ~s("tavily": {"type": "http", "headers": {"Authorization": "Bearer th-1"}})
      assert Paste.parse(no_url) == {:error, @bad_url}

      for authorization <- ["Bearer", "Bearer ", "bearer    "] do
        assert Paste.parse(~s("tavily": ) <> entry(@url, authorization)) == {:error, @no_token}
      end
    end

    # Jason.DecodeError keeps the whole input, which may hold other secrets.
    test "invalid JSON gives a message that doesn't contain the input" do
      unclosed = ~s("tavily": ) <> String.trim_trailing(entry(@url, "Bearer th-secret-1"), "}")

      for text <- [unclosed, "not json th-secret-2", "[\"th-secret-3\"]", ~s("th-secret-4")] do
        assert {:error, message} = Paste.parse(text)
        refute message =~ "th-secret"
        refute message =~ text
      end

      for text <- ["", "   ", <<0xFF, 0xFE>>, <<"{\"tavily\": \"", 0xFF, "\"}">>] do
        assert {:error, message} = Paste.parse(text)
        assert is_binary(message)
      end
    end
  end

  describe "validate/2" do
    test "wants an http or https URL with a host and no query string, and a token" do
      assert Paste.validate(@url, "th-1") == :ok
      assert Paste.validate("http://127.0.0.1:4000/mcp", "th-1") == :ok
      assert Paste.validate("HTTPS://X.test/mcp", "th-1") == :ok

      for url <- ["x.test/mcp", "ftp://x.test/", "https://", "https://x.test/a b", <<0xFF>>] do
        assert Paste.validate(url, "th-1") == {:error, @bad_url}
      end

      assert Paste.validate(@url <> "?tavilyApiKey=tvly-1", "th-1") == {:error, @key_in_url}
      assert Paste.validate(@url <> "?", "th-1") == {:error, @key_in_url}
      assert Paste.validate(@url, "") == {:error, @no_token}
      assert Paste.validate(@url, " \n ") == {:error, @no_token}
    end

    # No header can carry such a token, so each check would say it was rejected.
    test "refuses a token with Bearer in front, a space or a character a header can't carry" do
      for token <- ["Bearer th-1", "th-1 th-2", "th-1\nth-2", "th-café", "th-\u00A01", <<0xFF>>] do
        assert Paste.validate(@url, token) == {:error, @only_token}
      end

      assert Paste.parse(~s("tavily": ) <> entry(@url, "Bearer Bearer th-1")) ==
               {:error, @only_token}
    end

    # The URL is a plain setting, not an encrypted secret.
    test "refuses user info in the URL as it refuses a query string" do
      for url <- [
            "https://user:secret@x.test/mcp",
            "https://th-secret@x.test/mcp",
            "https://@x.test/mcp"
          ] do
        assert Paste.validate(url, "th-1") == {:error, @key_in_url}
      end
    end
  end
end
