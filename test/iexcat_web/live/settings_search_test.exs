defmodule IexcatWeb.SettingsSearchTest do
  @moduledoc """
  The Web search section of Settings: the switch, the Tavily server (pasted
  from ~/.claude.json, or typed as a URL and a token) and Brave Search keys.

  Not async: Test.FakeBrave points :brave_base_url at itself, and Keys,
  Catalog and Iexcat.Mcp remember things node-wide.
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Auth, Catalog, Keys, Mcp, Settings}
  alias IexcatWeb.SettingsComponent
  alias Test.{FakeBrave, FakeMcp}

  @too_many "You can keep up to 6 Tavily tokens. Remove one, then try again."

  setup %{conn: conn} do
    Enum.each(~w(tavily brave), &Keys.forget/1)
    refresh = fn -> Enum.each([:tavily_check, :brave_check], &Catalog.refresh/1) end
    refresh.()
    on_exit(refresh)
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  # Ports are reused between tests, so forget what this URL spoke before.
  defp mcp(opts) do
    url = FakeMcp.start(:mcp, opts)
    Mcp.forget(url)
    url
  end

  defp entry(url, token) do
    ~s("tavily": {"type": "http", "url": "#{url}", "headers": {"Authorization": "Bearer #{token}"}})
  end

  defp paste(view, text) do
    view
    |> form("#tavily-paste-form", %{"config_token" => text})
    |> render_submit()
  end

  defp manual(view, url, token) do
    view
    |> form("#tavily-manual-form", %{"url_token" => url, "api_key" => token})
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
    for token <- backups, do: :ok = Settings.add_backup_key("tavily", token)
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

    # With no server yet: the paste box, the URL and token form, no host.
    assert has_element?(view, "#tavily-paste-form #tavily-paste-save[type=submit]", "Save")

    assert has_element?(
             view,
             "#tavily-manual #tavily-manual-form #tavily-manual-save[type=submit]"
           )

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
    refute has_element?(view, "#tavily-manual")

    render_async(view, 5_000)
    %{keys: [%{id: id}]} = Settings.key_list("tavily")

    assert has_element?(
             view,
             "#tavily-keys #tavily-key-#{id}-status:not(.err):not(.off)",
             "Works. tavily_search ready."
           )

    assert has_element?(
             view,
             "#tavily-backup-form #tavily-backup-input[aria-label='Add a Tavily token']"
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

    for params <- [
          %{"api_key" => "th-x"},
          %{"url_token" => "https://x.test/mcp", "api_key" => 1}
        ] do
      render_hook(component, "save_tavily_manual", params)
    end

    assert has_element?(view, "#tavily-paste-form")
    assert has_element?(view, "#tavily-manual-form")
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
    refute_received {:secrets_changed, _, _}
    refute_received {:settings_changed}
  end

  # If the view crashes during a save, its crash report prints the event.
  test "the forms' submitted values are filtered from an inspected message", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    document = view |> render() |> LazyHTML.from_document()

    for form <- ~w(#tavily-paste-form #tavily-manual-form) do
      names =
        document |> LazyHTML.query("#{form} [name]") |> LazyHTML.attribute("name")

      assert names != []

      for name <- names do
        value = URI.encode_query([{name, "th-secret-0001"}])
        payload = %{"type" => "form", "event" => "save", "value" => value}
        shown = inspect(%Phoenix.Socket.Message{topic: "lv:x", event: "event", payload: payload})
        assert shown =~ "[FILTERED]"
        refute shown =~ "th-secret"
      end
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

  test "the manual form refuses a URL with a query string", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    manual(view, "https://mcp.tavily.test/mcp/?tavilyApiKey=tvly-secret-0001", "th-1")

    assert_push_event(view, "clear-api-key", %{id: "tavily-url-input"})
    assert_push_event(view, "clear-api-key", %{id: "tavily-token-input"})

    assert has_element?(
             view,
             "#tavily-manual #tavily-manual-note.status.err[role=alert]",
             "Put the key in the token field, not in the URL."
           )

    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
    shown? = render(view) =~ "tvly-secret"
    refute shown?
  end

  test "the manual form saves the URL and token", %{conn: conn} do
    url = mcp(tokens: ["th-typed"])
    {:ok, view, _} = live(conn, ~p"/settings")

    manual(view, "  #{url} ", " th-typed\n")

    assert_push_event(view, "clear-api-key", %{id: "tavily-url-input"})
    assert_push_event(view, "clear-api-key", %{id: "tavily-token-input"})
    assert Settings.get()["search"]["tavily_url"] == url
    assert Settings.keys("tavily") == ["th-typed"]
    assert has_element?(view, "#tavily-host", "127.0.0.1")

    render_async(view, 5_000)
    %{keys: [%{id: id}]} = Settings.key_list("tavily")
    assert has_element?(view, "#tavily-key-#{id}-status", "Works. tavily_search ready.")
  end

  test "the sign-in password isn't taken as a token", %{conn: conn} do
    :ok = Auth.change_password("test-login-password")
    {:ok, view, _} = live(conn, ~p"/settings")

    manual(view, "https://x.test/mcp", "test-login-password")
    assert has_element?(view, "#tavily-manual-note[role=alert]", "sign-in password")

    paste(view, entry("https://x.test/mcp", "test-login-password"))
    assert has_element?(view, "#tavily-paste-note[role=alert]", "sign-in password")

    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
  end

  # As on the key forms: a password manager fills in the password with the
  # space it ends in, and saving trims the token.
  test "the sign-in password is refused as typed, before trimming", %{conn: conn} do
    :ok = Auth.change_password("test login password ")
    {:ok, view, _} = live(conn, ~p"/settings")

    manual(view, "https://x.test/mcp", "test login password ")

    assert_push_event(view, "clear-api-key", %{id: "tavily-token-input"})
    assert has_element?(view, "#tavily-manual-note[role=alert]", "sign-in password")
    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == []
  end

  # The pasted token is checked as it is saved: trimmed.
  test "a pasted sign-in password is refused with spaces around it", %{conn: conn} do
    :ok = Auth.change_password("test-login-password")
    {:ok, view, _} = live(conn, ~p"/settings")

    # Also with no-break spaces, which the Bearer pattern's \s doesn't take.
    for token <- ["  test-login-password  ", "\u00A0test-login-password\u00A0"] do
      paste(view, entry("https://x.test/mcp", token))

      assert has_element?(view, "#tavily-paste-note[role=alert]", "sign-in password")
      assert Settings.get()["search"]["tavily_url"] == nil
      assert Settings.keys("tavily") == []
    end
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

    assert Settings.get()["search"]["tavily_url"] == nil
    assert Settings.keys("tavily") == ["th-kept-0001", "th-kept-0002"]
    refute has_element?(view, "#tavily-host")
    assert has_element?(view, "#tavily-paste-form")
    assert has_element?(view, "#tavily-manual-form")

    # The tokens stay, to be removed or kept; with no server, nothing checks them.
    for %{id: id} <- Settings.key_list("tavily").keys do
      assert has_element?(view, "#tavily-keys #tavily-key-#{id}-status.off", "Not checked yet.")
      assert has_element?(view, "#tavily-key-#{id}-remove[phx-target]")
    end

    # A new server's token goes first; the others stay behind it.
    paste(view, entry(url, "th-new-0003"))
    assert Settings.keys("tavily") == ["th-new-0003", "th-kept-0001", "th-kept-0002"]
    assert has_element?(view, "#tavily-host", "127.0.0.1")
    render_async(view, 5_000)
  end

  # Which protocol a URL speaks is remembered, and may have changed since.
  test "saving a server asks again which protocol it speaks", %{conn: conn} do
    url = mcp(mode: :legacy)
    {:ok, view, _} = live(conn, ~p"/settings")

    :ets.insert(Mcp, {url, :modern})
    paste(view, entry(url, "th-again-0001"))
    assert_push_event(view, "focus", %{id: "tavily-backup-input"})
    render_async(view, 5_000)

    [%{id: id}] = Settings.key_list("tavily").keys
    assert has_element?(view, "#tavily-key-#{id}-status", "Works. tavily_search ready.")
  end

  # Six tokens leave no Add field to move to.
  test "saving a server with one of six kept tokens moves the focus to its handle", %{conn: conn} do
    url = mcp([])
    keep_tokens(for n <- 1..6, do: "th-full-000#{n}")
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, entry(url, "th-full-0004"))

    id = "tavily-key-#{Settings.key_id("th-full-0004")}-move"
    assert_push_event(view, "focus", %{id: ^id})
    assert has_element?(view, "##{id}")
    refute has_element?(view, "#tavily-backup-input")
    render_async(view, 5_000)
  end

  test "change server forgets the old server's protocol", %{conn: conn} do
    url = mcp([])
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-kept-0001"])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)
    assert :ets.lookup(Mcp, url) == [{url, :modern}]

    view |> element("#tavily-change") |> render_click()
    assert :ets.lookup(Mcp, url) == []

    # Its button has left the page, so the focus goes to what replaced it.
    assert_push_event(view, "focus", %{id: "tavily-paste-input"})

    # A second click, from a tab that still shows the server, changes nothing.
    render_hook(with_target(view, "#settings-panel"), "change_tavily", %{})
    assert has_element?(view, "#tavily-paste-form")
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

    [%{id: id}] = Settings.key_list("tavily").keys
    assert has_element?(view, "#tavily-key-#{id}-status.off", "Not checked yet.")
  end

  # The server is cleared on another device while the check runs, so the
  # check's result lands with no server: it shows nothing. A result sent
  # just before "Change server" cancels the check lands the same way.
  test "a check that lands after the server was cleared shows no status", %{conn: conn} do
    url = mcp(hold_list: true)
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-held-0001"])
    {:ok, view, _} = live(conn, ~p"/settings")
    assert_receive {:http_request, :mcp, req}, 5_000

    :ok = Settings.put(["search", "tavily_url"], nil)
    _ = :sys.get_state(view.pid)
    FakeMcp.release(req, :ok)
    render_async(view, 5_000)

    [%{id: id}] = Settings.key_list("tavily").keys
    assert has_element?(view, "#tavily-key-#{id}-status.off", "Not checked yet.")
    refute has_element?(view, "#tavily-key-#{id}-status", "Works.")
  end

  test "a successful save clears the other form's note too", %{conn: conn} do
    url = mcp(tokens: ["th-good"])
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, "not json")
    assert has_element?(view, "#tavily-paste-note")

    manual(view, url, "th-good")
    assert Settings.get()["search"]["tavily_url"] == url
    render_async(view, 5_000)

    # The server is cleared on another device, so the forms show again.
    :ok = Settings.put(["search", "tavily_url"], nil)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#tavily-paste-form")
    refute has_element?(view, "#tavily-paste-note")
    refute has_element?(view, "#tavily-manual-note")
  end

  test "change server clears both forms' notes", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    paste(view, "not json")
    manual(view, "https://x.test/mcp?k=1", "th-1")
    assert has_element?(view, "#tavily-paste-note")
    assert has_element?(view, "#tavily-manual-note")

    # A server saved on another device, then changed here.
    :ok = Settings.put(["search", "tavily_url"], "https://x.test/mcp")
    _ = :sys.get_state(view.pid)
    view |> element("#tavily-change") |> render_click()

    assert has_element?(view, "#tavily-paste-form")
    refute has_element?(view, "#tavily-paste-note")
    refute has_element?(view, "#tavily-manual-note")
  end

  # check_key/2 starts a check only with a server saved, but the server can
  # be cleared on another device before the check reads it. Nothing here
  # can hit that window, so the test runs the check itself.
  test "a check that finds no server saved checks nothing" do
    keep_tokens(["th-kept-0001"])

    for url <- [nil, "  "] do
      :ok = Settings.put(["search", "tavily_url"], url)
      assert SettingsComponent.check_all("tavily", Settings.keys("tavily")) == %{checks: []}
    end
  end

  test "a server without tavily_search says so; other errors keep their own line", %{
    conn: conn
  } do
    url = mcp(tools: ["tavily_extract"], tokens: ["th-good"])
    :ok = Settings.put(["search", "tavily_url"], url)
    keep_tokens(["th-good", "th-bad"])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    [good, bad] = Settings.key_list("tavily").keys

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

    %{keys: [%{id: id}]} = Settings.key_list("brave")

    assert has_element?(
             view,
             "#brave-keys #brave-key-#{id}-status:not(.err):not(.off)",
             ~r/\A\s*Works\.\s*\z/
           )

    assert [%{query: %{"count" => "1"}}] = requests(:brave)
  end

  # Brave's low plans allow about one request a second.
  test "Brave keys that aren't cached are checked more than a second apart", %{conn: conn} do
    FakeBrave.start(:brave, [])
    :ok = Settings.put_secret("brave", "bk-gap-0001")
    :ok = Settings.add_backup_key("brave", "bk-gap-0002")

    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    assert [first, second] = requests(:brave)
    assert second.at - first.at >= 1_100

    for %{id: id} <- Settings.key_list("brave").keys do
      assert has_element?(view, "#brave-key-#{id}-status:not(.err)", "Works.")
    end

    # Both checks are cached now, so the next visit asks nothing and doesn't wait.
    started = System.monotonic_time(:millisecond)
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    assert System.monotonic_time(:millisecond) - started < 1_100
    assert requests(:brave) == []

    for %{id: id} <- Settings.key_list("brave").keys do
      assert has_element?(view, "#brave-key-#{id}-status:not(.err)", "Works.")
    end
  end

  test "Tavily's notes say token where Brave's say key", %{conn: conn} do
    FakeBrave.start(:brave, [])
    :ok = Auth.change_password("test login password")
    keep_tokens(["th-kept-0001"])
    :ok = Settings.put_secret("brave", "bk-kept-0001")
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)

    for {name, key, noun} <- [
          {"tavily", "th-kept-0001", "token"},
          {"brave", "bk-kept-0001", "key"}
        ] do
      note = "##{name}-backup-note[role=alert]"

      submit_key(view, "##{name}-backup-form", key)
      assert has_element?(view, note, "That #{noun} is already saved.")

      submit_key(view, "##{name}-backup-form", "test login password")
      assert has_element?(view, note, "Use a provider #{noun}, not your sign-in password.")
    end
  end

  # Such a token can't be sent, and every check would say it was rejected.
  test "a token with Bearer in front or a space inside is refused", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    manual(view, "https://x.test/mcp", "Bearer th-typed-0001")
    assert has_element?(view, "#tavily-manual-note[role=alert]", "Enter only the token")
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
      submit_key(view, "##{name}-backup-form", typed)

      assert has_element?(
               view,
               "##{name}-backup-note[role=alert]",
               ~s(Enter only the #{noun}, without "Bearer" or spaces.)
             )

      assert Settings.keys(name) == [kept]
    end
  end

  test "credential fields carry token in their names and use no phx-change", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "form#tavily-paste-form[method=post][autocomplete=off][phx-auto-recover=ignore]" <>
               "[phx-submit=save_tavily_paste][phx-target]"
           )

    # The ApiKey hook copies data-placeholder only on update, so both are set.
    assert has_element?(
             view,
             "#tavily-paste-form textarea#tavily-paste-input[name=config_token]" <>
               "[phx-hook=ApiKey][phx-update=ignore][placeholder][data-placeholder]"
           )

    assert has_element?(
             view,
             "form#tavily-manual-form[method=post][autocomplete=off][phx-auto-recover=ignore]" <>
               "[phx-submit=save_tavily_manual][phx-target]"
           )

    assert has_element?(
             view,
             "#tavily-manual-form input#tavily-url-input[name=url_token]" <>
               "[phx-hook=ApiKey][phx-update=ignore][data-placeholder]"
           )

    assert has_element?(
             view,
             "#tavily-manual-form input#tavily-token-input[name=api_key][type=password]" <>
               "[phx-hook=ApiKey][phx-update=ignore][data-placeholder]"
           )

    # A re-render doesn't close the form someone is typing into.
    assert has_element?(view, "details#tavily-manual[phx-mounted]")

    for form <- ~w(#tavily-paste-form #tavily-manual-form) do
      refute has_element?(view, "#{form}[phx-change]")

      refute has_element?(
               view,
               "#{form} [phx-change], #{form} [phx-blur], #{form} [phx-debounce]"
             )

      refute has_element?(view, "#{form} input[value]:not([value=''])")
    end

    refute has_element?(view, "#tavily-paste-input", ~r/\S/)

    # AppLive has no handler for these events, so each goes to the component.
    refute has_element?(view, "#st-search form:not([phx-target])")
    refute has_element?(view, "#st-search button[phx-click]:not([phx-target])")
  end
end
