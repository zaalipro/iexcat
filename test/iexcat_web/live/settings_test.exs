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
        view |> form("#groq-key-form", %{api_key: key}) |> render_submit()
      end)

    assert html =~ "Works."
    assert html =~ ~r/Works\. \d+ models found\./
    assert html =~ "whisper-large-v3-turbo"

    # Booleans only, so a failure never prints the key.
    stored? = Settings.get_secret("groq") == key
    shown? = String.contains?(html, key)
    assert stored?
    refute shown?
  end

  test "invalid groq key shows the rejection line", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    view |> form("#groq-key-form", %{api_key: "gsk_invalid"}) |> render_submit()

    assert render_async(view, 30_000) =~ "Groq rejected the key. Update it in Settings."
  end

  @tag :groq
  test "backup keys show masked with their own check line and can be removed", %{conn: conn} do
    :ets.delete(Keys, "groq")
    :ok = Settings.put_secret("groq", "gsk_invalid_main_key")
    key = System.get_env("GROQ_API_KEY")

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert render(view) =~ "If a key is rejected or runs out, the next one is tried."

    html =
      groq_ui(view, fn ->
        view |> form("#groq-backup-form", %{api_key: key}) |> render_submit()
      end)

    assert has_element?(view, "#groq-key-status", "Groq rejected the key.")
    assert has_element?(view, "#groq-backup-0 .bk-key", "gsk_••••" <> String.slice(key, -4, 4))
    assert html =~ ~r/id="groq-backup-0-status"[^>]*>\s*<i><\/i>Works\. \d+ models found\./

    view |> form("#groq-backup-form", %{api_key: "gsk_invalid_backup_test"}) |> render_submit()
    render_async(view, 30_000)

    assert has_element?(
             view,
             "#groq-backup-1-status",
             "Groq rejected the key. Update it in Settings."
           )

    view |> form("#groq-backup-form", %{api_key: key}) |> render_submit()
    assert has_element?(view, "#groq-backup-note", "That key is already saved.")

    # A rotating call settles on the working backup (its list is cached, the
    # rejected main key is tried first); the next refresh marks it in use.
    refute has_element?(view, ".in-use")
    assert {:ok, _} = Catalog.groq_models()

    view |> element("#groq-backup-1 button", "Remove") |> render_click()
    refute has_element?(view, "#groq-backup-1")
    assert has_element?(view, "#groq-backup-0 .in-use", "In use")
    assert Settings.masked_backup_keys("groq") == ["gsk_••••" <> String.slice(key, -4, 4)]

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
    view |> form("#elevenlabs-key-form", %{api_key: key}) |> render_submit()
    html = render_async(view, 30_000)

    assert html =~ ~r/Works\. \w[\w ]* plan, [\d,]+ characters left this month\./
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

    assert Auth.generation() == old_gen + 1

    conn = follow_trigger_action(view |> form("#renew-form"), conn)
    assert redirected_to(conn) == ~p"/settings"
    assert get_session(conn, :auth_gen) == old_gen + 1
    assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}

    assert redirected_to(get(other_device, ~p"/")) == ~p"/login"
  end
end
