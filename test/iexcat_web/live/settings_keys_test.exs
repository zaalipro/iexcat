defmodule IexcatWeb.SettingsKeysTest do
  @moduledoc """
  The provider key lists in Settings: one bar per saved key, in the order
  they are tried, reordered by the KeyOrder hook's "reorder_keys" event.

  The Brain is used where a key check would otherwise call a provider: with
  no endpoint it checks nothing, and a local endpoint (picky_brain/0) accepts
  one key and rejects the others, offline.
  """
  use IexcatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Iexcat.{Auth, Keys, Secrets, Settings}

  @a "sk_test_key_a_0000aaaa"
  @b "sk_test_key_b_0000bbbb"
  @c "sk_test_key_c_0000cccc"

  setup %{conn: conn} do
    :ets.delete(Keys, "brain")
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp save_brain_keys(keys) do
    [main | backups] = keys
    :ok = Settings.put_secret("brain", main)
    for key <- backups, do: :ok = Settings.add_key("brain", key)
    Settings.key_list("brain")
  end

  defp bar_ids(view, name) do
    view
    |> element("##{name}-keys")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("li.kbar")
    |> LazyHTML.attribute("id")
  end

  defp ids(list, name), do: Enum.map(list, &"#{name}-key-#{&1.id}")

  # The values the button at `selector` sends if clicked now, to replay it
  # after the page has changed.
  defp click_values(view, selector) do
    [{_tag, attrs, _children}] =
      view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.to_tree()

    for {"phx-value-" <> key, value} <- attrs, into: %{}, do: {key, value}
  end

  # Another device's change whose broadcast hasn't reached the page yet.
  defp save_unannounced(name, keys) do
    [main | backups] = keys
    row = Settings.row()

    secrets = %{
      name => Secrets.encrypt(main),
      "#{name}_backups" => Enum.map(backups, &Secrets.encrypt/1)
    }

    Settings.update!(row, secrets: Map.merge(row.secrets, secrets))
  end

  defp submit_key(view, form_id, key) do
    view
    |> form(form_id, %{api_key: key})
    |> put_submitter("button[type=submit]")
    |> render_submit()
  end

  # A Brain endpoint whose model list works for @c only and rejects every
  # other key, so each key gets its own status. The test gets
  # {:brain_request, key} for every request.
  defp picky_brain do
    test = self()
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    start_supervised!({Task, fn -> serve(listen, test) end})
    "http://127.0.0.1:#{port}/v1"
  end

  defp serve(listen, test) do
    {:ok, socket} = :gen_tcp.accept(listen)

    key =
      case Regex.run(~r/\r\nauthorization: Bearer (\S+)/i, read_head(socket, "")) do
        [_, key] -> key
        nil -> nil
      end

    send(test, {:brain_request, key})

    {status, body} =
      if key == @c,
        do: {"200 OK", ~s({"data":[{"id":"m"}]})},
        else: {"401 Unauthorized", ~s({"error":{"message":"Invalid API key"}})}

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status}\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
        body
      ])

    :gen_tcp.close(socket)
    serve(listen, test)
  end

  defp read_head(socket, data) do
    if String.contains?(data, "\r\n\r\n") do
      data
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
      read_head(socket, data <> more)
    end
  end

  defp flush_requests do
    receive do
      {:brain_request, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  # @c's bar shows it works; the others show they were rejected.
  defp assert_statuses(view, ids, c) do
    for {id, i} <- Enum.with_index(ids) do
      bar = "##{id}[data-pos='#{i}']"

      if id == c,
        do: assert(has_element?(view, "#{bar} ##{id}-status:not(.err):not(.off)", "Works.")),
        else: assert(has_element?(view, "#{bar} ##{id}-status.err", "rejected the key"))
    end
  end

  # Sends bar ids as the hook does: each bar's data-key.
  defp reorder(view, bars) do
    ids = Enum.map(bars, &String.replace_prefix(&1, "brain-key-", ""))

    view
    |> element("#brain-keys")
    |> render_hook("reorder_keys", %{"provider" => "brain", "ids" => ids})
  end

  test "saved keys are bars in the order they are tried, each with its status inside", %{
    conn: conn
  } do
    list = save_brain_keys([@a, @b, @c])
    {:ok, view, _} = live(conn, ~p"/settings")

    assert bar_ids(view, "brain") == ids(list, "brain")

    for {%{id: id, masked: masked}, i} <- Enum.with_index(list) do
      bar = "#brain-key-#{id}"
      assert has_element?(view, "#{bar}[data-pos='#{i}'][data-key='#{id}'] .kb-key", masked)
      assert has_element?(view, "#{bar} #brain-key-#{id}-status.off", "Not checked yet.")
      assert has_element?(view, "#{bar} #brain-key-#{id}-status[title='Not checked yet.']")
      assert has_element?(view, "#{bar} #brain-key-#{id}-remove", "Remove")

      # KeyOrder finds its handles by data-grip.
      assert has_element?(
               view,
               "#{bar} button#brain-key-#{id}-move[data-grip][aria-describedby=brain-keys-hint]" <>
                 "[aria-label='Move the Brain key ending in #{String.slice(masked, -4, 4)}']"
             )
    end

    # KeyOrder sends data-provider with each move; role=list keeps the list a
    # list in Safari despite list-style: none.
    assert has_element?(view, "ol#brain-keys[role=list][phx-hook=KeyOrder][data-provider=brain]")

    assert has_element?(view, "#brain-keys-hint", "Drag to set the order keys are tried in.")
    # The arrow keys are on screen for sighted keyboard users too.
    assert has_element?(view, "#brain-keys-hint", "up or down arrow")
    refute has_element?(view, "#brain-keys-hint .sr-only")
    assert has_element?(view, "#brain-keys-live[aria-live=polite][phx-update=ignore]")
    assert has_element?(view, "#brain-key-form")
  end

  test "a single key has no handle to drag", %{conn: conn} do
    [%{id: id}] = save_brain_keys([@a])
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "#brain-key-#{id} .kb-key", "sk_••••aaaa")
    refute has_element?(view, "#brain-key-#{id}-move")
    refute has_element?(view, "#brain-keys-hint")
  end

  test "reordering saves the new order and moves the statuses along without a re-check", %{
    conn: conn
  } do
    :ok = Settings.put(["brain", "base_url"], picky_brain())
    list = save_brain_keys([@a, @b, @c])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view)
    flush_requests()
    [a, b, c] = ids(list, "brain")

    assert_statuses(view, [a, b, c], c)

    reorder(view, [c, a, b])

    assert Settings.keys("brain") == [@c, @a, @b]
    assert hd(Settings.keys("brain")) == @c
    assert bar_ids(view, "brain") == [c, a, b]
    assert_statuses(view, [c, a, b], c)
    refute_receive {:brain_request, _}, 200

    refute has_element?(view, "#brain-keys .kb-stat", "Checking")
  end

  test "keys changed on another device are shown and checked", %{conn: conn} do
    :ok = Settings.put(["brain", "base_url"], picky_brain())
    [a, b] = ids(save_brain_keys([@a, @b]), "brain")
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view)

    save_unannounced("brain", [@c, @a, @b])
    [c, ^a, ^b] = ids(Settings.key_list("brain"), "brain")
    assert bar_ids(view, "brain") == [a, b]

    # A move sent before the other device's change shows keeps the new key.
    reorder(view, [b, a])
    assert bar_ids(view, "brain") == [b, a, c]
    assert Settings.keys("brain") == [@b, @a, @c]

    send(view.pid, {:secrets_changed, "brain", self()})
    _ = :sys.get_state(view.pid)
    render_async(view)
    assert_statuses(view, [b, a, c], c)
  end

  test "any key can be the one in use; reordering starts again from the top", %{conn: conn} do
    list = save_brain_keys([@a, @b])
    [a, b] = ids(list, "brain")

    works_second = fn key ->
      if key == @b, do: :ok, else: {:error, %Iexcat.ProviderError{kind: :auth}}
    end

    :ok = Keys.with_rotation("brain", Settings.keys("brain"), works_second)
    {:ok, view, _} = live(conn, ~p"/settings")

    assert has_element?(view, "##{b} .in-use", "In use")
    refute has_element?(view, "##{a} .in-use")

    reorder(view, [b, a])
    refute has_element?(view, "#brain-keys .in-use")

    # The top key works and the list is refreshed.
    :ok = Keys.with_rotation("brain", Settings.keys("brain"), works_second)
    send(view.pid, {:secrets_changed, "brain", self()})
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "##{b}[data-pos='0'] .in-use", "In use")
  end

  test "removing the top key promotes the next; removing the last brings back the empty form",
       %{conn: conn} do
    list = save_brain_keys([@a, @b])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b] = ids(list, "brain")

    view |> element("##{a}-remove") |> render_click()

    assert hd(Settings.keys("brain")) == @b
    assert Settings.keys("brain") == [@b]
    assert bar_ids(view, "brain") == [b]
    assert has_element?(view, "##{b}[data-pos='0']")

    view |> element("##{b}-remove") |> render_click()

    assert Settings.keys("brain") == []
    refute has_element?(view, "#brain-keys")
    assert has_element?(view, "#brain-key-form #brain-key-save", "Save")

    assert has_element?(
             view,
             "#brain-key-input[data-placeholder='Not needed for some local servers']"
           )
  end

  test "a second Remove sent before the first one's reply removes its key, with no note", %{
    conn: conn
  } do
    list = save_brain_keys([@a, @b, @c])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b, c] = ids(list, "brain")

    # C's Remove as it was when the user tapped it, before A's reply.
    sent = click_values(view, "##{c}-remove")
    view |> element("##{a}-remove") |> render_click()
    view |> element("##{c}-remove") |> render_click(sent)

    assert Settings.keys("brain") == [@b]
    assert bar_ids(view, "brain") == [b]
    refute has_element?(view, "#brain-keys-note")
  end

  test "removing a key another device already removed shows the current list, with no note", %{
    conn: conn
  } do
    list = save_brain_keys([@a, @b])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b] = ids(list, "brain")
    save_unannounced("brain", [@b])
    stored = Settings.row().secrets

    view |> element("##{a}-remove") |> render_click()

    assert Settings.row().secrets == stored
    assert bar_ids(view, "brain") == [b]
    refute has_element?(view, "#brain-keys-note")
  end

  test "a provider with no key has one field to save the first, then to add more", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    for name <- ~w(groq elevenlabs cohere brain) do
      assert has_element?(view, "##{name}-key-form ##{name}-key-save[type=submit]", "Save")
      refute has_element?(view, "##{name}-keys")
    end

    for name <- ~w(groq elevenlabs cohere) do
      assert has_element?(view, "##{name}-key-status.off", "Paste your key and choose Save.")
    end

    refute has_element?(view, "#brain-key-status")

    submit_key(view, "#brain-key-form", @a)

    [%{id: id}] = Settings.key_list("brain")
    assert has_element?(view, "#brain-key-#{id} .kb-key", "sk_••••aaaa")
    assert has_element?(view, "#brain-key-form #brain-key-save[type=submit]", "Add")
    # The field itself stays (phx-update=ignore); the ApiKey hook shows this.
    assert has_element?(view, "#brain-key-input[data-placeholder='Add another key']")
    refute has_element?(view, "#st-brain .f > label[for=brain-key-input]")
    assert has_element?(view, "#st-brain .lb", "API keys")
  end

  test "the Add form appends, up to six keys", %{conn: conn} do
    save_brain_keys([@a])
    {:ok, view, _} = live(conn, ~p"/settings")

    submit_key(view, "#brain-key-form", @b)
    assert Settings.keys("brain") == [@a, @b]
    assert bar_ids(view, "brain") == ids(Settings.key_list("brain"), "brain")

    more = for n <- 3..6, do: "sk_test_key_#{n}_00000#{n}#{n}#{n}"
    for key <- more, do: submit_key(view, "#brain-key-form", key)

    assert Settings.keys("brain") == [@a, @b | more]
    assert length(bar_ids(view, "brain")) == 6
    refute has_element?(view, "#brain-key-form")
  end

  test "a seventh key is refused with a note when six were saved meanwhile", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    six = for n <- 1..6, do: "sk_test_key_#{n}_00000#{n}#{n}#{n}"
    save_unannounced("brain", six)

    submit_key(view, "#brain-key-form", @b)
    assert Settings.keys("brain") == six
    assert has_element?(view, "#brain-key-note[role=alert]", "You can keep up to 6 keys.")

    # The note stays when the other device's keys show and the form goes.
    send(view.pid, {:secrets_changed, "brain", self()})
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "#brain-key-form")
    assert has_element?(view, "#brain-key-note")
  end
end
