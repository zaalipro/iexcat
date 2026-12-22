defmodule IexcatWeb.MenuTest do
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Catalog, Projects, Sessions, Settings}
  alias Test.FakeHttp

  setup %{conn: conn} do
    {:ok, project} = Projects.create_project("Menu")
    {:ok, session} = Sessions.create_session(project.id)
    :ok = Settings.put(["brain", "base_url"], models_endpoint(:first, ["one", "two"]))
    :ok = Settings.put(["brain", "model"], "own")
    conn = init_test_session(conn, auth_gen: Auth.generation())
    {:ok, conn: conn, project: project, sid: session.id}
  end

  defp models_endpoint(name, ids) do
    FakeHttp.start(name, fn _ ->
      {200, %{"content-type" => "application/json"},
       Jason.encode!(%{data: Enum.map(ids, &%{id: &1})})}
    end)
  end

  defp open(conn, sid) do
    {:ok, view, _} = live(conn, ~p"/s/#{sid}")
    view
  end

  # As the browser sends it: the whole form, with the changed field in _target.
  defp choose(view, field, value) do
    view
    |> element("#choices-form")
    |> render_change(%{"_target" => [field], field => value})
  end

  defp chosen(view, select),
    do:
      view
      |> element("#{select} option[selected]")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

  test "it shows what the conversation runs on, and loads the models when opened", %{
    conn: conn,
    sid: sid
  } do
    view = open(conn, sid)
    assert has_element?(view, "#device-toggle[aria-label='Menu'][aria-controls=device-panel]")
    assert chosen(view, "#choice-provider") == "127.0.0.1"
    assert chosen(view, "#choice-model") == "own"
    assert chosen(view, "#choice-effort") == "Model default"
    assert has_element?(view, "#choice-length input[value=short][checked]")
    refute has_element?(view, "#choice-model option[value=one]")
    refute has_element?(view, "#choices-reset")
    assert FakeHttp.requests(:first) == []

    render_hook(view, "open_menu", %{})
    render_async(view)
    assert has_element?(view, "#choice-model option[value=one]")
    # Not in the endpoint's list, but in use.
    assert chosen(view, "#choice-model") == "own"
    refute has_element?(view, "#models-note")
  end

  test "a choice stays in its conversation until Use defaults", %{
    conn: conn,
    project: project,
    sid: sid
  } do
    {:ok, other} = Sessions.create_session(project.id)
    view = open(conn, sid)
    tab = open(conn, sid)
    other = open(conn, other.id)

    choose(view, "model", "two")
    choose(view, "effort", "xhigh")
    choose(view, "length", "long")

    for page <- [view, tab] do
      assert chosen(page, "#choice-model") == "two"
      assert chosen(page, "#choice-effort") == "Extra high"
      assert has_element?(page, "#choice-length input[value=long][checked]")
    end

    assert chosen(other, "#choice-model") == "own"
    refute has_element?(other, "#choices-reset")
    assert Settings.get()["brain"]["model"] == "own"

    tab |> element("#choices-reset") |> render_click()
    assert chosen(view, "#choice-model") == "own"
    assert has_element?(view, "#choice-length input[value=short][checked]")
    refute has_element?(view, "#choices-reset")

    # It also tries again a model that refused tools.
    :ok = Sessions.refuse_tools(sid, Settings.brain(Settings.get()))
    view |> element("#choices-reset") |> render_click()
    assert Sessions.get_session!(sid).choices == %{}
  end

  test "another provider brings its model and its list", %{conn: conn, sid: sid} do
    {:ok, id} = Settings.add_brain()
    :ok = Settings.put([id, "name"], "Second")
    :ok = Settings.put([id, "base_url"], models_endpoint(:second, ["three"]))
    :ok = Settings.put([id, "model"], "three")
    view = open(conn, sid)
    render_hook(view, "open_menu", %{})
    render_async(view)

    choose(view, "provider", id)
    assert chosen(view, "#choice-provider") == "Second"
    render_async(view)
    assert chosen(view, "#choice-model") == "three"
    refute has_element?(view, "#choice-model option[value=one]")
    assert [%{path: "/models"}] = FakeHttp.requests(:second)
  end

  test "a list that can't load leaves the model in use and one line", %{conn: conn, sid: sid} do
    :ok = Settings.put(["brain", "base_url"], "")
    view = open(conn, sid)
    render_hook(view, "open_menu", %{})
    render_async(view)
    assert chosen(view, "#choice-model") == "own"
    assert has_element?(view, "#models-note")
  end

  test "the direction follows the conversation's provider", %{conn: conn, sid: sid} do
    :ok = Settings.put_secret("groq", "gsk_menu_test")
    :ok = Settings.put(["mouth", "provider"], "groq")
    {:ok, id} = Settings.add_brain()
    view = open(conn, sid)
    refute has_element?(view, "#key-direction")
    choose(view, "provider", id)
    assert has_element?(view, "#key-direction", "Choose a Brain endpoint and model")
  end

  test "Groq voices need no list and have no sample", %{conn: conn, sid: sid} do
    :ok = Settings.put(["mouth", "provider"], "groq")
    view = open(conn, sid)
    choose(view, "voice", "troy")
    assert chosen(view, "#choice-voice") == "Troy"
    assert Sessions.get_session!(sid).choices == %{"mouth" => %{"groq_voice" => "troy"}}
    refute has_element?(view, "#menu-voice [data-preview]")
  end

  test "ElevenLabs voices load with their samples", %{conn: conn, sid: sid} do
    key = "sk_menu_#{System.unique_integer([:positive])}"
    :ok = Settings.put_secret("elevenlabs", key)

    voices = [
      %{id: "v1", name: "Sarah", preview_url: "https://example.com/sarah.mp3"},
      %{id: "v2", name: "Liam", preview_url: nil}
    ]

    # What Catalog.elevenlabs_voices/1 caches: the provider has no offline endpoint.
    cached = {:elevenlabs_voices, :crypto.hash(:sha256, key)}
    :ets.insert(Catalog, {cached, {:ok, voices}, System.monotonic_time(:millisecond)})
    on_exit(fn -> Catalog.refresh(:elevenlabs_voices) end)

    view = open(conn, sid)
    render_hook(view, "open_menu", %{})
    render_async(view)
    choose(view, "voice", "v1")

    assert Sessions.get_session!(sid).choices ==
             %{"mouth" => %{"voice_id" => "v1", "voice_name" => "Sarah"}}

    assert has_element?(view, "#menu-voice [data-preview='https://example.com/sarah.mp3']")
    choose(view, "voice", "v2")
    assert chosen(view, "#choice-voice") == "Liam"
    refute has_element?(view, "#menu-voice [data-preview]")
  end
end
