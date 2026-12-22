defmodule IexcatWeb.SettingsSearchTest do
  @moduledoc """
  The Web search section of Settings: the switch, the Tavily server pasted
  from ~/.claude.json and Brave Search keys.

  Not async: Test.FakeBrave points :brave_base_url at itself, and Keys
  and Catalog remember things node-wide.
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Auth, Catalog, Keys, Settings}
  alias Test.{FakeBrave, FakeMcp}

  @too_many "You can keep up to 6 Tavily tokens. Remove one, then try again."

  setup %{conn: conn} do
    Enum.each(~w(tavily brave), &Keys.forget/1)
    refresh = fn -> Enum.each([:tavily_check, :brave_check], &Catalog.refresh/1) end
    refresh.()
    on_exit(refresh)
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp mcp(opts), do: FakeMcp.start(:mcp, opts)

  defp entry(url, token) do
    ~s("tavily": {"type": "http", "url": "#{url}", "headers": {"Authorization": "Bearer #{token}"}})
  end

  defp paste(view, text) do
    view
    |> form("#tavily-paste-form", %{"config_token" => text})
    |> render_submit()
  end

  defp submit_key(view, form_id, key) do
    view
    |> form(form_id, %{api_key: key})
    |> put_submitter("button[type=submit]")
    |> render_submit()
  end

  defp keep_tokens(tokens) do
    [main | backups] = tokens
    :ok = Settings.put_secret("tavily", main)
    for token <- backups, do: :ok = Settings.add_key("tavily", token)
    :ok
  end

  defp section_ids(view) do
    view
    |> element("#settings-panel .settings")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".settings > [id]")
    |> LazyHTML.attribute("id")
  end

  test "the section renders with the switch on", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "#st-search h3", "Web search")
    assert has_element?(view, "#st-search #web-search-form[phx-change=save]")
    assert has_element?(view, "#st-search #web-search-enabled[checked]")

    assert has_element?(
             view,
             "#st-search label[for=web-search-enabled]",
             "Let iexcat search the web"
           )

    # After Memory and long conversations, before Access.
    ids = section_ids(view)
    at = Enum.find_index(ids, &(&1 == "st-search"))
    assert Enum.at(ids, at - 1) == "memory-form"
    assert Enum.at(ids, at + 1) == "st-access"

    # With no server yet: the paste box, no host.
    assert has_element?(view, "#tavily-paste-form #tavily-paste-save[type=submit]", "Save")

    refute has_element?(view, "#tavily-host")
    refute has_element?(view, "#tavily-keys")
    refute has_element?(view, "#tavily-paste-note")

    assert has_element?(view, "#st-search #brave-key-form #brave-key-save[type=submit]", "Save")
    assert has_element?(view, "#brave-key-status.off", "Paste your key and choose Save.")
  end

  test "turning search off saves it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    view
    |> form("#web-search-form", %{"s" => %{"search" => %{"enabled" => "false"}}})
    |> render_change()

    assert Settings.get()["search"]["enabled"] == false
    refute has_element?(view, "#web-search-enabled[checked]")
    assert has_element?(view, "#settings-panel .saved", "Saved")
  end

  test "pasting an entry saves URL and token and checks it", %{conn: conn} do
    url = mcp(tokens: ["th-good"])
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, entry(url, "th-good"))

    assert_push_event(view, "clear-api-key", %{id: "tavily-paste-input"})
    assert Settings.get()["search"]["tavily_url"] == url
    assert Settings.keys("tavily") == ["th-good"]
    assert has_element?(view, "#tavily-host", "127.0.0.1")
    assert has_element?(view, "#tavily-change[phx-click=change_tavily][phx-target]")
    refute has_element?(view, "#tavily-paste-form")

    render_async(view, 5_000)
    [%{id: id}] = Settings.key_list("tavily")

    assert has_element?(
             view,
             "#tavily-keys #tavily-key-#{id}-status:not(.err):not(.off)",
             "Works. tavily_search ready."
           )

    assert has_element?(
             view,
             "#tavily-key-form #tavily-key-input[placeholder='Add another token'][aria-label='Tavily token']"
           )

    # Booleans only, so a failure never prints the token.
    shown? = render(view) =~ "th-good"
    refute shown?
  end

  test "a bad paste shows a note and saves nothing", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")

    # The closing brace is missing.
    paste(view, String.trim_trailing(entry("https://x.test/mcp", "th-secret-0001"), "}"))

    assert_push_event(view, "clear-api-key", %{id: "tavily-paste-input"})
    assert has_element?(view, "#tavily-paste-note.status.err[role=alert]", "~/.claude.json")
    refute has_element?(view, "#tavily-paste-note", "th-secret")
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
    refute_received {:secrets_changed, _, _}
    refute_received {:settings_changed}

    # A stdio entry is refused with its own note.
    paste(view, ~s("tavily": {"type": "stdio", "command": "npx"}))
    assert has_element?(view, "#tavily-paste-note[role=alert]", ~s("type": "http"))
    assert Settings.keys("tavily") == []
  end

  # The catch-all clause keeps a crash from logging the event, paste and all.
  test "malformed Tavily params save nothing and keep the view alive", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    component = with_target(view, "#settings-panel")

    for params <- [%{}, %{"tavily" => "th-x"}, %{"config_token" => ["th-x"]}] do
      render_hook(component, "save_tavily_paste", params)
    end

    assert has_element?(view, "#tavily-paste-form")
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
    refute_received {:secrets_changed, _, _}
    refute_received {:settings_changed}
  end

  # If the view crashes during a save, its crash report prints the event.
  test "a submitted paste is filtered from an inspected message", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    document = view |> render() |> LazyHTML.from_document()
    names = document |> LazyHTML.query("#tavily-paste-form [name]") |> LazyHTML.attribute("name")
    assert names != []

    for name <- names do
      value = URI.encode_query([{name, "th-secret-0001"}])
      payload = %{"type" => "form", "event" => "save", "value" => value}
      shown = inspect(%Phoenix.Socket.Message{topic: "lv:x", event: "event", payload: payload})
      assert shown =~ "[FILTERED]"
      refute shown =~ "th-secret"
    end
  end

  test "a full token list refuses a new token", %{conn: conn} do
    tokens = for n <- 1..6, do: "th-full-000#{n}"
    keep_tokens(tokens)
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#tavily-keys")

    paste(view, entry("https://x.test/mcp", "th-new-0007"))

    assert_push_event(view, "clear-api-key", %{id: "tavily-paste-input"})
    assert has_element?(view, "#tavily-paste-note[role=alert]", @too_many)
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == tokens
    assert has_element?(view, "#tavily-keys")
    assert has_element?(view, "#tavily-paste-form")
  end

  test "the sign-in password isn't taken as a token", %{conn: conn} do
    :ok = Auth.change_password("test-login-password")
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, entry("https://x.test/mcp", "test-login-password"))
    assert has_element?(view, "#tavily-paste-note[role=alert]", "sign-in password")

    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
  end

  test "change server shows the paste box again and keeps the tokens", %{conn: conn} do
    url = mcp([])
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-kept-0001", "th-kept-0002"])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    assert has_element?(view, "#tavily-host", "127.0.0.1")
    refute has_element?(view, "#tavily-paste-form")

    view |> element("#tavily-change") |> render_click()
    # A second click, from a tab that still shows the server, changes nothing.
    render_hook(with_target(view, "#settings-panel"), "change_tavily", %{})

    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == ["th-kept-0001", "th-kept-0002"]
    refute has_element?(view, "#tavily-host")
    assert has_element?(view, "#tavily-paste-form")

    # The tokens stay, to be removed or kept; with no server, nothing checks them.
    for %{id: id} <- Settings.key_list("tavily") do
      assert has_element?(view, "#tavily-keys #tavily-key-#{id}-status.off", "Not checked yet.")
      assert has_element?(view, "#tavily-key-#{id}-remove[phx-target]")
    end

    # A new server's token goes first; the others stay behind it.
    paste(view, entry(url, "th-new-0003"))
    assert Settings.keys("tavily") == ["th-new-0003", "th-kept-0001", "th-kept-0002"]
    assert has_element?(view, "#tavily-host", "127.0.0.1")
    render_async(view, 5_000)
  end

  # Otherwise the old server's lines would land on the kept tokens.
  test "change server cancels a running check", %{conn: conn} do
    url = mcp(hold_list: true)
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-held-0001"])
    {:ok, view, _} = live(conn, ~p"/settings")
    assert_receive {:http_request, :mcp, %{conn: held} = req}, 5_000

    view |> element("#tavily-change") |> render_click()

    # The request is cancelled, not only its answer ignored.
    assert_receive {:http_closed, :mcp, ^held}, 5_000
    FakeMcp.release(req, :ok)
    render_async(view, 5_000)

    [%{id: id}] = Settings.key_list("tavily")
    assert has_element?(view, "#tavily-key-#{id}-status.off", "Not checked yet.")
  end

  test "a server without tavily_search says so; other errors keep their own line", %{
    conn: conn
  } do
    url = mcp(tools: ["tavily_extract"], tokens: ["th-good"])
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-good", "th-bad"])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    [good, bad] = Settings.key_list("tavily")

    assert has_element?(
             view,
             "#tavily-key-#{good.id}-status.err",
             "This server doesn't offer tavily_search."
           )

    assert has_element?(
             view,
             "#tavily-key-#{bad.id}-status.err",
             "Tavily rejected the key. Update it in Settings."
           )
  end

  test "a Brave key shows Works.", %{conn: conn} do
    FakeBrave.start(:brave, [])
    {:ok, view, _} = live(conn, ~p"/settings")

    submit_key(view, "#brave-key-form", "bk-works-0001")
    render_async(view, 5_000)

    [%{id: id}] = Settings.key_list("brave")

    assert has_element?(
             view,
             "#brave-keys #brave-key-#{id}-status:not(.err):not(.off)",
             ~r/\A\s*Works\.\s*\z/
           )

    assert [%{query: %{"count" => "1"}}] = requests(:brave)
  end

  # Brave's low plans allow about one request a second.
  test "Brave keys are checked more than a second apart", %{conn: conn} do
    FakeBrave.start(:brave, [])
    :ok = Settings.put_secret("brave", "bk-gap-0001")
    :ok = Settings.add_key("brave", "bk-gap-0002")

    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    assert [first, second] = requests(:brave)
    assert second.at - first.at >= 1_100

    for %{id: id} <- Settings.key_list("brave") do
      assert has_element?(view, "#brave-key-#{id}-status:not(.err)", "Works.")
    end
  end

  # Such a token can't be sent, and every check would say it was rejected.
  test "a token with Bearer in front or a space inside is refused", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, entry("https://x.test/mcp", "Bearer th-typed-0001"))
    assert has_element?(view, "#tavily-paste-note[role=alert]", "can't contain spaces")
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []

    submit_key(view, "#brave-key-form", "Bearer bk-typed-0001")
    assert has_element?(view, "#brave-key-note[role=alert]", "Enter only the key")
    assert Settings.keys("brave") == []

    keep_tokens(["th-kept-0001"])
    :ok = Settings.put_secret("brave", "bk-kept-0001")
    _ = :sys.get_state(view.pid)

    for {name, noun, kept} <- [
          {"tavily", "token", "th-kept-0001"},
          {"brave", "key", "bk-kept-0001"}
        ],
        typed <- ["Bearer #{kept}", "#{kept} x", "#{kept}é"] do
      submit_key(view, "##{name}-key-form", typed)

      assert has_element?(
               view,
               "##{name}-key-note[role=alert]",
               ~s(Enter only the #{noun}, without "Bearer" or spaces.)
             )

      assert Settings.keys(name) == [kept]
    end
  end

  test "a paste leaves the browser only on Save, and password managers ignore it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "#tavily-paste-form[autocomplete=off][phx-auto-recover=ignore]:not([phx-change])"
           )

    assert has_element?(
             view,
             "#tavily-paste-input[phx-update=ignore][autocomplete=off][data-1p-ignore]" <>
               "[data-lpignore][data-bwignore]:not([phx-change]):not([phx-blur])"
           )
  end
end
