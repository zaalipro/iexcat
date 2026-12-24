defmodule IexcatWeb.SettingsBrainTest do
  @moduledoc """
  Settings' list of Brain providers, the answer length and the click beside the
  panel. Offline: the endpoints are Test.FakeHttp.
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Keys, Settings}

  setup %{conn: conn} do
    :ets.delete(Keys, "brain")
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp submit_key(view, form_id, key) do
    view
    |> form(form_id, %{api_key: key})
    |> put_submitter("button[type=submit]")
    |> render_submit()
  end

  defp change(view, form_id, id, params),
    do: view |> form(form_id, %{"s" => %{id => params}}) |> render_change()

  defp add_provider(view) do
    view |> element("#brain-add") |> render_click()
    List.last(Settings.brain_ids(Settings.get()))
  end

  defp json(status, body),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(body)}

  defp models(ids), do: json(200, %{data: Enum.map(ids, &%{id: &1})})

  # Answers the next request held by the endpoint `name`.
  defp answer_models(name, ids) do
    assert_receive {:http_request, ^name, %{method: "GET", conn: conn}}, 5_000
    :ok = Test.FakeHttp.release(conn, models(ids))
  end

  test "one provider is shown and marked as the default, with nothing to remove", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "#brain-list #brain-pick-brain[aria-pressed=true]", "New provider")
    assert has_element?(view, "#brain-pick-brain small", "Default")
    assert has_element?(view, "#brain-add", "Add provider")
    assert has_element?(view, "#brain-name[placeholder='New provider']")
    # Without a list of models, the backup is typed.
    assert has_element?(view, "input#brain-backup[placeholder=None]")
    refute has_element?(view, "#brain-default")
    refute has_element?(view, "#brain-remove")
  end

  test "a provider added is shown at once and edited apart from the first", %{conn: conn} do
    :ok = Settings.put(["brain", "name"], "First")
    {:ok, view, _} = live(conn, ~p"/settings")
    id = add_provider(view)

    assert has_element?(view, "#brain-pick-#{id}[aria-pressed=true]", "New provider")
    assert has_element?(view, "#brain-pick-brain[aria-pressed=false]", "First")
    assert has_element?(view, "#brain-default", "Make default")
    assert has_element?(view, "#brain-remove[data-confirm]", "Remove provider")

    change(view, "#brain-form", id, %{"name" => " Second ", "format" => "anthropic"})
    change(view, "#brain-effort-form", id, %{"effort" => "xhigh"})
    change(view, "#brain-model-form", id, %{"custom_model" => "model-2"})
    submit_key(view, "##{id}-key-form", "sk_second_fixture_2222")

    assert %{
             "name" => "Second",
             "format" => "anthropic",
             "effort" => "xhigh",
             "model" => "model-2"
           } =
             Settings.brain(Settings.get(), id)

    assert Settings.keys(id) == ["sk_second_fixture_2222"]
    assert Settings.keys("brain") == []

    assert %{"name" => "First", "format" => "openai_chat", "effort" => nil, "model" => ""} =
             Settings.brain(Settings.get(), "brain")

    # Looking at or adding one doesn't switch to it.
    assert Settings.get()["brain_id"] == "brain"
    assert has_element?(view, "#brain-pick-#{id}", "Second")
    assert has_element?(view, "##{id}-keys .kb-key", "sk_••••2222")

    view |> element("#brain-pick-brain") |> render_click()
    assert has_element?(view, "#brain-name[value=First]")
    assert has_element?(view, "#brain-key-form")
    refute has_element?(view, "##{id}-keys")
  end

  # LiveView sends the forms again after a reconnect, when the page is back on the default.
  test "a change is saved for the provider its fields name, not the one shown", %{conn: conn} do
    {:ok, id} = Settings.add_brain()
    {:ok, view, _} = live(conn, ~p"/settings")

    view |> element("#brain-form") |> render_change(%{"s" => %{id => %{"format" => "anthropic"}}})

    view
    |> element("#brain-form")
    |> render_change(%{"s" => %{"brain_removed" => %{"name" => "gone"}}})

    assert Settings.brain(Settings.get(), id)["format"] == "anthropic"
    assert Settings.brain(Settings.get(), "brain")["format"] == "openai_chat"
    refute Settings.get()["brain_removed"]
  end

  test "Make default moves the mark; removing shows the default again", %{conn: conn} do
    {:ok, id} = Settings.add_brain()
    :ok = Settings.put([id, "name"], "Second")
    :ok = Settings.add_key(id, "sk_second_fixture_2222")
    {:ok, view, _} = live(conn, ~p"/settings")

    view |> element("#brain-pick-#{id}") |> render_click()
    view |> element("#brain-default") |> render_click()

    assert Settings.get()["brain_id"] == id
    assert has_element?(view, "#brain-pick-#{id} small", "Default")
    refute has_element?(view, "#brain-pick-brain small")
    refute has_element?(view, "#brain-default")

    view |> element("#brain-remove") |> render_click()

    assert Settings.brain_ids(Settings.get()) == ["brain"]
    assert Settings.keys(id) == []
    assert has_element?(view, "#brain-pick-brain[aria-pressed=true] small", "Default")
    refute has_element?(view, "#brain-pick-#{id}")
    refute has_element?(view, "#brain-remove")
  end

  test "another device's keys and removals don't upset the page", %{conn: conn} do
    {:ok, id} = Settings.add_brain()
    {:ok, view, _} = live(conn, ~p"/settings")

    :ok = Settings.add_key(id, "sk_second_fixture_2222")
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#brain-pick-brain[aria-pressed=true]")

    view |> element("#brain-pick-#{id}") |> render_click()
    :ok = Settings.delete_brain(id)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#brain-pick-brain[aria-pressed=true]")
    refute has_element?(view, "#brain-pick-#{id}")
  end

  test "Refresh list fetches the models again", %{conn: conn} do
    url = Test.FakeHttp.start(:refresh, fn _ -> :hold end)
    :ok = Settings.put(["brain", "base_url"], url <> "/v1")
    {:ok, view, _} = live(conn, ~p"/settings")
    answer_models(:refresh, ["one"])
    render_async(view)
    assert has_element?(view, "#brain-model option[value=one]")

    view |> element("#brain-refresh", "Refresh list") |> render_click()
    assert has_element?(view, "#brain-refresh[disabled]", "Refreshing…")
    answer_models(:refresh, ["one", "two"])
    render_async(view)

    assert has_element?(view, "#brain-model option[value=two]")
    assert has_element?(view, "#brain-refresh:not([disabled])", "Refresh list")
  end

  test "a model list that arrives for a provider no longer shown changes nothing", %{conn: conn} do
    url = Test.FakeHttp.start(:slow, fn _ -> :hold end)
    :ok = Settings.put(["brain", "base_url"], url <> "/v1")
    {:ok, view, _} = live(conn, ~p"/settings")
    id = add_provider(view)
    answer_models(:slow, ["first-model"])
    render_async(view)

    assert has_element?(view, "#brain-pick-#{id}[aria-pressed=true]")
    assert has_element?(view, "#brain-custom-model")
    # The new provider has no endpoint, so no list and nothing to refresh.
    refute has_element?(view, "#brain-model")
    refute has_element?(view, "#brain-refresh")
  end

  test "Test connection sends the chosen effort and shows a refusal", %{conn: conn} do
    refused = json(400, %{error: %{message: "xhigh is not supported"}})

    url =
      Test.FakeHttp.start(:effort, fn
        %{method: "GET"} -> models(["m"])
        %{method: "POST"} -> refused
      end)

    :ok = Settings.put_many([{["brain", "base_url"], url <> "/v1"}, {["brain", "model"], "m"}])
    {:ok, view, _} = live(conn, ~p"/settings")
    change(view, "#brain-effort-form", "brain", %{"effort" => "xhigh"})
    view |> element("#test-brain") |> render_click()
    render_async(view)

    assert has_element?(view, "#brain-test-status.err", "xhigh is not supported")

    efforts =
      for %{method: "POST", body: body} <- Test.FakeHttp.requests(:effort),
          do: Jason.decode!(body)["reasoning_effort"]

    assert efforts == ["xhigh", "xhigh"]
  end

  test "the backup model is chosen from the list, and tested with its own effort", %{conn: conn} do
    url =
      Test.FakeHttp.start(:backup, fn
        %{method: "GET"} ->
          models(["m", "spare", "third"])

        %{method: "POST", body: body} ->
          if Jason.decode!(body)["model"] == "m",
            do: {200, [{"content-type", "text/event-stream"}], "data: [DONE]\n\n"},
            else: json(404, %{error: %{message: "no such model"}})
      end)

    :ok =
      Settings.put_many([
        {["brain", "base_url"], url <> "/v1"},
        {["brain", "model"], "m"},
        {["brain", "effort"], "low"}
      ])

    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view, 5_000)
    refute has_element?(view, "#brain-backup option[selected]")
    refute has_element?(view, "#brain-backup option[value=m]")

    change(view, "#brain-backup-form", "brain", %{"backup_model" => "spare"})
    assert Settings.backup_model(Settings.brain(Settings.get())) == "spare"
    assert has_element?(view, "#brain-backup option[value=spare][selected]")

    view |> element("#test-brain") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#brain-test-status.err", "spare: The Brain endpoint couldn't find")
    assert has_element?(view, "#brain-test-status", "m started replying in")

    asked =
      for %{method: "POST", body: body} <- Test.FakeHttp.requests(:backup),
          do: body |> Jason.decode!() |> Map.take(~w(model reasoning_effort))

    assert asked == [%{"model" => "m", "reasoning_effort" => "low"}, %{"model" => "spare"}]

    # The model itself is no backup.
    change(view, "#brain-model-form", "brain", %{"model" => "spare"})
    assert Settings.backup_model(Settings.brain(Settings.get())) == nil
    refute has_element?(view, "#brain-backup option[selected]")

    change(view, "#brain-backup-form", "brain", %{"backup_model" => ""})
    assert Settings.get()["brain"]["backup_model"] == ""
  end

  test "the first browser sets the time zone, then only Settings does", %{conn: conn} do
    open = fn zone ->
      conn |> put_connect_params(%{"time_zone" => zone}) |> live(~p"/settings")
    end

    {:ok, view, _} = open.("Mars/Olympus")
    assert Settings.get()["clock"]["time_zone"] == nil
    assert has_element?(view, "#time-zone option[value=UTC][selected]")

    {:ok, view, _} = open.("Asia/Tbilisi")
    assert has_element?(view, "#time-zone option[value='Asia/Tbilisi'][selected]")
    {:ok, view, _} = open.("Europe/Berlin")
    assert Settings.get()["clock"]["time_zone"] == "Asia/Tbilisi"

    zone = %{"s" => %{"clock" => %{"time_zone" => "America/New_York"}}}
    view |> form("#clock-form", zone) |> render_change()
    assert Settings.get()["clock"]["time_zone"] == "America/New_York"
    assert has_element?(view, "#time-zone option[selected]", "America/New York")
  end

  test "the answer length is chosen under Answers, with its spoken time", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#answers-form input[value=short][checked]")

    view
    |> form("#answers-form", %{"s" => %{"answers" => %{"length" => "long"}}})
    |> render_change()

    assert Settings.get()["answers"]["length"] == "long"
    assert has_element?(view, "#answers-form label.on", "Long")
    assert has_element?(view, "#answers-hint", "a minute and a half")
    assert has_element?(view, "#answers-hint", "in the menu")
    assert has_element?(view, "#brain-hint", "in the menu")
  end

  test "a click beside the panel closes Settings", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "a#settings-backdrop[aria-hidden=true][tabindex='-1']")

    view |> element("#settings-backdrop") |> render_click()

    assert_patch(view, ~p"/start")
    refute has_element?(view, "#settings-panel")
  end
end
