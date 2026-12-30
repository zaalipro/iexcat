defmodule IexcatWeb.SettingsTest do
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Iexcat.Live, only: [retrying: 1]

  alias Iexcat.{Auth, Catalog, Keys, Settings}
  alias Iexcat.Providers.ElevenLabs

  # Rate-limit retries below can wait up to a minute per call.
  @moduletag timeout: 300_000

  @groq_base "https://api.groq.com/openai/v1"

  setup %{conn: conn} do
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp submit_key(view, form_id, key) do
    view
    |> form(form_id, %{api_key: key})
    |> put_submitter("button[type=submit]")
    |> render_submit()
  end

  test "key forms submit only on Save or Add, not on change, blur or recovery", %{conn: conn} do
    :ok = Settings.put_secret("brain", "sk_test_original_0001")
    {:ok, view, _} = live(conn, ~p"/settings")

    for provider <- ~w(groq elevenlabs cohere) do
      assert has_element?(
               view,
               "##{provider}-key-form ##{provider}-key-save[type=submit]",
               "Save"
             )
    end

    assert has_element?(view, "#brain-key-form #brain-key-save[type=submit]", "Add")
    refute has_element?(view, "#settings-panel form[phx-change=save_key]")
    refute has_element?(view, "input[name=api_key][phx-blur], input[name=api_key][phx-debounce]")
    assert has_element?(view, "#groq-key-form[phx-auto-recover=ignore]")
    assert has_element?(view, "#brain-key-form[phx-auto-recover=ignore]")
    assert has_element?(view, "#memory-form[phx-change=save]")
    # A page that reconnects would send its old values again, over newer ones.
    refute has_element?(
             view,
             "#settings-panel form[phx-change=save]:not([phx-auto-recover=ignore])"
           )
  end

  test "autofill and submits without a key button cannot overwrite or add credentials", %{
    conn: conn
  } do
    original = "sk_test_original_0001"
    :ok = Settings.put_secret("brain", original)
    {:ok, view, _} = live(conn, ~p"/settings")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")

    for _ <- 1..3, form_id <- ~w(#groq-key-form #brain-key-form) do
      view
      |> form(form_id, %{api_key: "unintended"})
      |> render_submit(%{"_target" => ["api_key"]})
    end

    view |> form("#groq-key-form", %{api_key: "not submitted"}) |> render_submit()
    view |> form("#brain-key-form", %{api_key: "not added"}) |> render_submit()
    assert Settings.keys("groq") == []
    assert Settings.keys("brain") == [original]
    refute_received {:secrets_changed, _, _}
    refute has_element?(view, "#settings-panel .saved")
  end

  test "an explicit submit clears only its own field and unchanged keys are not rewritten", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/settings")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")
    key = "sk_brain_fixture_1111"
    submit_key(view, "#brain-key-form", key)
    assert_push_event(view, "clear-api-key", %{id: "brain-key-input"})
    assert_received {:secrets_changed, "brain", _}

    [%{id: id}] = Settings.key_list("brain")
    assert has_element?(view, "#brain-key-#{id} .kb-key", "sk_••••1111")
    assert has_element?(view, "#brain-key-input[phx-update=ignore]")

    for value <- [key, "", "   ", "sk_••••1111"] do
      submit_key(view, "#brain-key-form", value)
    end

    refute_received {:secrets_changed, _, _}
    assert Settings.keys("brain") == [key]
    submit_key(view, "#brain-key-form", "sk_backup_fixture_2222")
    assert_push_event(view, "clear-api-key", %{id: "brain-key-input"})
    assert Settings.keys("brain") == [key, "sk_backup_fixture_2222"]
    assert has_element?(view, "#groq-key-input[phx-update=ignore]")
    assert has_element?(view, "#elevenlabs-key-input")
    assert has_element?(view, "#brain-key-#{id} .kb-key", "sk_••••1111")
  end

  test "a login password cannot be saved or checked as a provider key", %{conn: conn} do
    :ok = Auth.change_password("test login password")
    :ok = Settings.put_secret("brain", "sk_test_original_0001")
    {:ok, view, _} = live(conn, ~p"/settings")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "settings")

    for prefix <- ~w(groq-key brain-key) do
      submit_key(view, "##{prefix}-form", "test login password")
      assert has_element?(view, "##{prefix}-note[role=alert]", "sign-in password")
      assert Settings.keys("groq") == []
      assert Settings.keys("brain") == ["sk_test_original_0001"]
      refute_received {:secrets_changed, _, _}
    end
  end

  # Runs a UI action that calls Groq and waits for its async result. A rate
  # limited answer is shown as one line in the UI; it is retried like any
  # other live Groq call, and if it persists the page is returned as is so
  # the assertion shows that line.
  defp groq_ui(view, action) do
    result =
      retrying(fn ->
        action.()
        html = render_async(view, 60_000)

        if html =~ "rate limiting you",
          do: {:error, %{kind: :rate_limited, html: html}},
          else: html
      end)

    case result do
      {:error, %{html: html}} -> html
      html -> html
    end
  end

  @tag :groq
  test "groq key validates and lists whisper models", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    key = System.get_env("GROQ_API_KEY")

    html =
      groq_ui(view, fn ->
        submit_key(view, "#groq-key-form", key)
      end)

    assert html =~ "Works."
    assert html =~ ~r/Works\. \d+ models found\./
    assert html =~ "whisper-large-v3-turbo"

    # Booleans only, so a failure never prints the key.
    stored? = hd(Settings.keys("groq")) == key
    shown? = String.contains?(html, key)
    assert stored?
    refute shown?
  end

  test "invalid groq key shows the rejection line", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    submit_key(view, "#groq-key-form", "gsk_invalid")

    assert render_async(view, 30_000) =~ "Groq rejected the key. Update it in Settings."
  end

  @tag :groq
  test "every key shows masked with its own check line in its bar and can be removed", %{
    conn: conn
  } do
    :ets.delete(Keys, "groq")
    :ok = Settings.put_secret("groq", "gsk_invalid_main_key")
    key = System.get_env("GROQ_API_KEY")

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert render(view) =~ "If a key is rejected or runs out, the next one is tried."

    groq_ui(view, fn ->
      submit_key(view, "#groq-key-form", key)
    end)

    [main, good] = Settings.key_list("groq")
    assert has_element?(view, "#groq-key-#{main.id} .kb-stat.err", "Groq rejected the key.")

    assert has_element?(
             view,
             "#groq-key-#{good.id} .kb-key",
             "gsk_••••" <> String.slice(key, -4, 4)
           )

    assert has_element?(
             view,
             "#groq-key-#{good.id} #groq-key-#{good.id}-status",
             ~r/Works\. \d+ models found\./
           )

    submit_key(view, "#groq-key-form", "gsk_invalid_backup_test")
    render_async(view, 30_000)
    [_, _, bad] = Settings.key_list("groq")

    assert has_element?(
             view,
             "#groq-key-#{bad.id}-status",
             "Groq rejected the key. Update it in Settings."
           )

    submit_key(view, "#groq-key-form", key)
    assert has_element?(view, "#groq-key-note", "That key is already saved.")

    # A rotating call settles on the working key (its list is cached, the
    # rejected main key is tried first); the next refresh marks it in use.
    refute has_element?(view, ".in-use")
    assert {:ok, _} = Catalog.groq_models()

    view |> element("#groq-key-#{bad.id}-remove") |> render_click()
    refute has_element?(view, "#groq-key-#{bad.id}")
    assert has_element?(view, "#groq-key-#{good.id} .in-use", "In use")
    assert Enum.map(Settings.key_list("groq"), & &1.id) == [main.id, good.id]

    # Booleans only, so a failure never prints the key.
    shown? = String.contains?(render(view), key)
    refute shown?
  end

  test "Cohere has its own key row and is offered for Ears but not Mouth", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "#cohere-key-form #cohere-key-save[type=submit]", "Save")
    assert has_element?(view, "#cohere-key-status", "Paste your key and choose Save.")
    refute has_element?(view, "#cohere-keys")
    assert has_element?(view, "#ears-form input[name='s[ears][provider]'][value=cohere]")
    refute has_element?(view, "#mouth-form input[name='s[mouth][provider]'][value=cohere]")
    assert has_element?(view, "#st-keys .d", "Cohere only does Ears")
  end

  test "choosing Cohere for Ears switches to its model and the languages it can transcribe",
       %{conn: conn} do
    :ok = Settings.put(["ears", "language"], "ka")
    {:ok, view, _} = live(conn, ~p"/settings")

    view
    |> form("#ears-form", %{"s" => %{"ears" => %{"provider" => "cohere"}}})
    |> render_change()

    assert Settings.get()["ears"] ==
             %{"provider" => "cohere", "model" => "cohere-transcribe-2.0", "language" => nil}

    assert has_element?(view, "#ears-model option[value='cohere-transcribe-2.0-nano']")
    assert has_element?(view, "#ears-language option[value=es]")
    assert has_element?(view, "#ears-language[aria-describedby=ears-hint]")
    assert has_element?(view, "#ears-hint", "Georgian")
    refute has_element?(view, "#ears-language option[value=ka]")
    refute has_element?(view, "#ears-language option[value=ru]")

    view
    |> form("#ears-form", %{"s" => %{"ears" => %{"model" => "cohere-transcribe-2.0-nano"}}})
    |> render_change()

    assert Settings.get()["ears"]["model"] == "cohere-transcribe-2.0-nano"
  end

  test "a stored language Cohere can't transcribe stays selected", %{conn: conn} do
    :ok =
      Settings.put_many([
        {["ears", "provider"], "cohere"},
        {["ears", "model"], "cohere-transcribe-2.0"},
        {["ears", "language"], "ka"}
      ])

    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "#ears-language option[value=ka][selected]")
    refute has_element?(view, "#ears-language option[value=ru]")
  end

  test "a language Cohere can transcribe is kept when switching to or from Cohere",
       %{conn: conn} do
    for language <- ~w(en es) do
      :ok =
        Settings.put_many([
          {["ears", "provider"], "groq"},
          {["ears", "model"], "whisper-large-v3-turbo"},
          {["ears", "language"], language}
        ])

      {:ok, view, _} = live(conn, ~p"/settings")

      view
      |> form("#ears-form", %{"s" => %{"ears" => %{"provider" => "cohere"}}})
      |> render_change()

      assert Settings.get()["ears"] ==
               %{
                 "provider" => "cohere",
                 "model" => "cohere-transcribe-2.0",
                 "language" => language
               }

      assert has_element?(view, "#ears-language option[value=#{language}][selected]")
    end

    # Only the UI keeps Georgian off Cohere, so store it directly.
    for {provider, model} <- [
          {"groq", "whisper-large-v3-turbo"},
          {"elevenlabs", "scribe_v3_live"}
        ] do
      :ok =
        Settings.put_many([
          {["ears", "provider"], "cohere"},
          {["ears", "model"], "cohere-transcribe-2.0"},
          {["ears", "language"], "ka"}
        ])

      {:ok, view, _} = live(conn, ~p"/settings")

      view
      |> form("#ears-form", %{"s" => %{"ears" => %{"provider" => provider}}})
      |> render_change()

      assert Settings.get()["ears"] ==
               %{"provider" => provider, "model" => model, "language" => "ka"}

      assert has_element?(view, "#ears-language option[value=ka][selected]")
      assert has_element?(view, "#ears-language option[value=ru]")
      refute has_element?(view, "#ears-hint", "Georgian")
    end
  end

  test "Cohere Ears takes only its own model IDs", %{conn: conn} do
    :ok =
      Settings.put_many([
        {["ears", "provider"], "cohere"},
        {["ears", "model"], "cohere-transcribe-2.0"}
      ])

    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "#ears-model option[value='cohere-transcribe-2.0'][selected]",
             "cohere-transcribe-2.0 (most accurate, recommended)"
           )

    assert has_element?(
             view,
             "#ears-model option[value='cohere-transcribe-2.0-nano']",
             "cohere-transcribe-2.0-nano (smaller, faster)"
           )

    # The select has no "Type a model ID…" field, so send the IDs past its options
    # the way a hand-made request would.
    for model <- ~w(cohere-transcribe-03-2026 whisper-large-v3-turbo scribe_v3_live) do
      view
      |> element("#ears-form")
      |> render_change(%{"s" => %{"ears" => %{"model" => model}}})

      assert Settings.get()["ears"]["model"] == "cohere-transcribe-2.0"
      assert has_element?(view, "#ears-model option[value='cohere-transcribe-2.0'][selected]")
      refute has_element?(view, "#ears-model option[value='#{model}']")
    end
  end

  test "invalid cohere key shows the rejection line", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    submit_key(view, "#cohere-key-form", "iexcat-fake-key-0000")

    render_async(view, 30_000)
    [%{id: id}] = Settings.key_list("cohere")

    assert has_element?(
             view,
             "#cohere-key-#{id} #cohere-key-#{id}-status.err",
             "Cohere rejected the key. Update it in Settings."
           )
  end

  @tag :cohere
  test "a working Cohere key says it is for Ears only", %{conn: conn} do
    key = System.get_env("COHERE_API_KEY")
    {:ok, view, _html} = live(conn, ~p"/settings")

    submit_key(view, "#cohere-key-form", key)
    render_async(view, 30_000)
    [%{id: id}] = Settings.key_list("cohere")

    assert has_element?(view, "#cohere-key-#{id}-status", "Works. Used for Ears only.")

    # Booleans only, so a failure never prints the key.
    shown? = String.contains?(render(view), key)
    refute shown?
  end

  @tag :elevenlabs
  test "elevenlabs voices render with previews and premade hint", %{conn: conn} do
    key = System.get_env("ELEVENLABS_API_KEY")
    {:ok, voices} = ElevenLabs.list_voices(key)
    jessica = Enum.find(voices, &(&1.name == "Jessica"))

    {:ok, view, _html} = live(conn, ~p"/settings")
    submit_key(view, "#elevenlabs-key-form", key)
    html = render_async(view, 30_000)

    [%{id: id}] = Settings.key_list("elevenlabs")

    # Short enough for the key's bar, such as "Works. Free plan, balance: 31,822".
    assert has_element?(
             view,
             "#elevenlabs-key-#{id}-status",
             ~r/Works\. [A-Z]\w*( \w+)* plan, balance: \d{1,3}(,\d{3})*\s*$/
           )

    refute html =~ "characters left"
    assert html =~ "Jessica"
    assert html =~ "<audio" or html =~ "data-preview"
    assert has_element?(view, "#voice-#{jessica.id} [data-preview='#{jessica.preview_url}']")

    view |> element("#voice-#{jessica.id} .v-main") |> render_click()

    assert has_element?(view, "#voice-#{jessica.id}.sel-v")

    assert render(view) =~
             "is one of ElevenLabs&#39; default voices, which they retire on Dec 31. " <>
               "The app will ask you to pick another one then."

    assert Settings.get()["mouth"]["voice_id"] == jessica.id
    assert Settings.get()["mouth"]["voice_name"] == "Jessica"

    # The free plan refuses shared library voices through the API.
    {:ok, %{tier: tier}} = ElevenLabs.user_info(key)
    paid = "Needs a paid ElevenLabs plan"
    refute view |> element("#voice-#{jessica.id} small") |> render() =~ paid

    for v <- voices, v.category in ~w(professional high_quality famous) do
      line = view |> element("#voice-#{v.id} small") |> render()
      if tier == "free", do: assert(line =~ paid), else: refute(line =~ paid)
    end
  end

  # Settings opens over the talk screen, whose voice client writes into
  # #voice-note; the voice picker's own line must not take that id.
  test "a voice picker error shows in Settings without clashing with the talk screen",
       %{conn: conn} do
    {:ok, project} = Iexcat.Projects.create_project("TikTok recommendation")
    {:ok, _session} = Iexcat.Sessions.create_session(project.id)
    :ok = Settings.put(["mouth", "provider"], "elevenlabs")

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#talk #voice-note")

    view |> element("#voice-tab-lib") |> render_click()
    view |> form("#voice-search", %{q: "calm"}) |> render_change()
    render_async(view)

    assert has_element?(view, "#voice-picker-note.err")
    assert has_element?(view, "#talk #voice-note")
    refute has_element?(view, "#settings-panel #voice-note")
  end

  @tag :groq
  test "brain test connection succeeds against groq", %{conn: conn} do
    :ok = Settings.put(["brain", "format"], "openai_chat")
    :ok = Settings.put(["brain", "base_url"], @groq_base)
    :ok = Settings.put(["brain", "model"], "openai/gpt-oss-120b")
    :ok = Settings.put_secret("brain", System.get_env("GROQ_API_KEY"))

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#brain-test-status", "Not tested yet")

    html = groq_ui(view, fn -> view |> element("#test-brain") |> render_click() end)

    assert html =~ "Connected."
    assert has_element?(view, "#brain-test-status", "openai/gpt-oss-120b started replying in")
  end

  test "a second signed-in device sees only masked key hints and current settings", %{conn: conn} do
    {:ok, first, _} = live(conn, ~p"/settings")
    {:ok, other, _} = live(conn, ~p"/settings")
    key = "sk_private_brain_1234"
    backup = "sk_private_backup_5678"
    submit_key(first, "#brain-key-form", key)
    submit_key(first, "#brain-key-form", backup)
    first |> form("#memory-form", %{s: %{memory: %{compact_at: "200000"}}}) |> render_change()
    assert Settings.keys("brain") == [key, backup]
    {:ok, fresh, _} = live(conn, ~p"/settings")
    [main_bar, backup_bar] = Settings.key_list("brain")

    for view <- [first, other, fresh] do
      assert has_element?(
               view,
               "#brain-key-form[method=post] input[name=api_key][autocomplete=off]"
             )

      refute has_element?(view, "input[name=api_key][value]:not([value=''])")
      assert has_element?(view, "#brain-key-#{main_bar.id} .kb-key", "sk_••••1234")
      assert has_element?(view, "#brain-key-#{backup_bar.id} .kb-key", "sk_••••5678")
      assert has_element?(view, "#memory-form option[value='200000'][selected]")
      refute has_element?(view, "[value='#{key}'],[value='#{backup}']")
      refute has_element?(view, "#talk[data-settings*='private']")
    end
  end

  test "Groq explains when ElevenLabs can speak and use credits", %{conn: conn} do
    :ok = Settings.put(["mouth", "provider"], "groq")
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#groq-mouth-form #speech-fallback", "ElevenLabs")
    assert has_element?(view, "#speech-fallback", "credits")
    assert has_element?(view, "#check-groq-speech[disabled]")
    refute has_element?(view, "#talk #speech-fallback")
  end

  test "settings exposes separate configurable voice shortcuts", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#voice-shortcuts #shortcut-push-to-talk")
    assert has_element?(view, "#voice-shortcuts #shortcut-toggle-voice", "Alt + V")
    assert has_element?(view, "#voice-shortcuts #shortcut-clear-push-to-talk")
    assert has_element?(view, "#voice-shortcuts #shortcut-clear-toggle-voice")
  end

  test "changing compaction threshold persists", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view
    |> form("#memory-form", %{s: %{memory: %{compact_at: "200000"}}})
    |> render_change()

    assert Settings.get()["memory"]["compact_at"] == 200_000

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#memory-form select option[value='200000'][selected]")
  end

  test "change password requires the current one", %{conn: conn} do
    :ok = Auth.change_password("correct horse")
    {:ok, view, _html} = live(conn, ~p"/settings")

    view |> element("#show-password-form") |> render_click()

    html =
      view
      |> form("#password-form", %{
        current_password: "wrong",
        new_password: "battery staple",
        repeat_password: "battery staple"
      })
      |> render_submit()

    assert html =~ "That isn&#39;t your current password."
    refute Auth.verify_password("battery staple")
    assert Auth.verify_password("correct horse")

    html =
      view
      |> form("#password-form", %{
        current_password: "correct horse",
        new_password: "battery staple",
        repeat_password: "battery staple"
      })
      |> render_submit()

    assert html =~ "Password changed."
    assert Auth.verify_password("battery staple")
    refute Auth.verify_password("correct horse")
  end

  test "sign out of other devices keeps this device signed in", %{conn: conn} do
    old_gen = Auth.generation()
    other_device = conn
    IexcatWeb.Endpoint.subscribe("auth:#{old_gen}")

    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#sign-out-others") |> render_click()
    # A double click: a second rotation would sign this device out too.
    view |> element("#sign-out-others") |> render_click()

    assert Auth.generation() == old_gen + 1

    conn = follow_trigger_action(view |> form("#renew-form"), conn)
    assert redirected_to(conn) == ~p"/settings"
    assert get_session(conn, :auth_gen) == old_gen + 1
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}

    assert redirected_to(get(other_device, ~p"/")) == ~p"/login"
  end
end
