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
  @stale "Your keys changed; here is the current order."

  setup %{conn: conn} do
    :ets.delete(Keys, "brain")
    {:ok, conn: init_test_session(conn, auth_gen: Auth.generation())}
  end

  defp save_brain_keys(keys) do
    [main | backups] = keys
    :ok = Settings.put_secret("brain", main)
    for key <- backups, do: :ok = Settings.add_backup_key("brain", key)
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

  defp ids(list, name), do: Enum.map(list.keys, &"#{name}-key-#{&1.id}")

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

  defp reorder(view, order, version) do
    view
    |> element("#brain-keys")
    |> render_hook("reorder_keys", %{
      "provider" => "brain",
      "order" => order,
      "version" => version
    })
  end

  test "saved keys are bars in the order they are tried, each with its status inside", %{
    conn: conn
  } do
    list = save_brain_keys([@a, @b, @c])
    {:ok, view, _} = live(conn, ~p"/settings")

    assert bar_ids(view, "brain") == ids(list, "brain")

    for {%{id: id, masked: masked}, i} <- Enum.with_index(list.keys) do
      bar = "#brain-key-#{id}"
      assert has_element?(view, "#{bar}[data-pos='#{i}'] .kb-key", masked)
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

    # KeyOrder sends data-provider and data-version with each move; role=list
    # keeps the list a list in Safari despite list-style: none.
    assert has_element?(
             view,
             "ol#brain-keys[role=list][phx-hook=KeyOrder][data-provider=brain]" <>
               "[data-version='#{list.version}']"
           )

    assert has_element?(view, "#brain-keys-hint", "Drag to set the order keys are tried in.")
    # The arrow keys are on screen for sighted keyboard users too.
    assert has_element?(view, "#brain-keys-hint", "up or down arrow")
    refute has_element?(view, "#brain-keys-hint .sr-only")
    assert has_element?(view, "#brain-keys-live[aria-live=polite][phx-update=ignore]")
    refute has_element?(view, "#brain-key-form")
    refute has_element?(view, ".bk-row, [id^=brain-backup-0]")
  end

  test "a single key has no handle to drag", %{conn: conn} do
    %{keys: [%{id: id}]} = save_brain_keys([@a])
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

    reorder(view, [2, 0, 1], list.version)
    assert_reply(view, %{ok: true})

    assert Settings.keys("brain") == [@c, @a, @b]
    assert Settings.get_secret("brain") == @c
    assert bar_ids(view, "brain") == [c, a, b]
    assert_statuses(view, [c, a, b], c)
    refute_receive {:brain_request, _}, 200

    refute has_element?(view, "#brain-keys .kb-stat", "Checking")
    assert has_element?(view, "#brain-keys[data-version='#{Settings.key_list("brain").version}']")
    refute has_element?(view, "#brain-keys-note")

    # Another device reorders: the statuses move along, still with no re-check.
    :ok = Settings.reorder_keys("brain", [1, 2, 0], Settings.key_list("brain").version)
    _ = :sys.get_state(view.pid)

    assert bar_ids(view, "brain") == [a, b, c]
    assert_statuses(view, [a, b, c], c)
    refute_receive {:brain_request, _}, 200
  end

  # The other device's change is written without a broadcast, so only the
  # refusal itself can show this page the current list.
  test "a refused reorder shows the current list, and a key added meanwhile is still checked",
       %{conn: conn} do
    :ok = Settings.put(["brain", "base_url"], picky_brain())
    list = save_brain_keys([@a, @b])
    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view)
    [a, b] = ids(list, "brain")

    save_unannounced("brain", [@c, @a, @b])
    current = Settings.key_list("brain")
    [c, ^a, ^b] = ids(current, "brain")
    assert bar_ids(view, "brain") == [a, b]

    reorder(view, [1, 0], list.version)
    assert_reply(view, %{ok: false})

    assert has_element?(view, "#brain-keys-note[role=status]", @stale)
    assert bar_ids(view, "brain") == [c, a, b]
    assert has_element?(view, "#brain-keys[data-version='#{current.version}']")
    assert Settings.keys("brain") == [@c, @a, @b]

    # The other device's broadcast lands after this page already lists the
    # new key; it is checked all the same.
    send(view.pid, {:secrets_changed, "brain", self()})
    _ = :sys.get_state(view.pid)
    render_async(view)
    assert_statuses(view, [c, a, b], c)
  end

  test "a reorder of a list that changed since is refused with a note", %{conn: conn} do
    list = save_brain_keys([@a, @b, @c])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b, c] = ids(list, "brain")

    # Another device moves the last key to the top.
    :ok = Settings.reorder_keys("brain", [2, 0, 1], list.version)
    _ = :sys.get_state(view.pid)
    assert bar_ids(view, "brain") == [c, a, b]

    reorder(view, [1, 0, 2], list.version)
    assert_reply(view, %{ok: false})

    assert has_element?(view, "#brain-keys-note[role=status]", @stale)
    assert Settings.keys("brain") == [@c, @a, @b]
    assert bar_ids(view, "brain") == [c, a, b]

    # Not a reordering of the current list.
    reorder(view, [0, 0, 1], Settings.key_list("brain").version)
    assert_reply(view, %{ok: false})
    assert Settings.keys("brain") == [@c, @a, @b]

    # Whole-number floats are refused too, and the view lives on (renders).
    reorder(view, [1.0, 0, 2], Settings.key_list("brain").version)
    assert_reply(view, %{ok: false})
    assert Settings.keys("brain") == [@c, @a, @b]
    assert bar_ids(view, "brain") == [c, a, b]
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

    reorder(view, [1, 0], list.version)
    assert_reply(view, %{ok: true})
    refute has_element?(view, "#brain-keys .in-use")

    # The top key works and the list is refreshed.
    :ok = Keys.with_rotation("brain", Settings.keys("brain"), works_second)
    send(view.pid, {:secrets_changed, "brain", self()})
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "##{b}[data-pos='0'] .in-use", "In use")
  end

  test "removing the top key promotes the next; removing the last brings back the paste form",
       %{conn: conn} do
    list = save_brain_keys([@a, @b])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b] = ids(list, "brain")

    view |> element("##{a}-remove") |> render_click()

    assert Settings.get_secret("brain") == @b
    assert Settings.keys("brain") == [@b]
    assert bar_ids(view, "brain") == [b]
    assert has_element?(view, "##{b}[data-pos='0']")

    view |> element("##{b}-remove") |> render_click()

    assert Settings.keys("brain") == []
    refute has_element?(view, "#brain-keys")
    refute has_element?(view, "#brain-backup-form")
    assert has_element?(view, "#brain-key-form #brain-key-save", "Save")
    assert has_element?(view, "#brain-key-input[placeholder='Not needed for some local servers']")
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

  test "the paste form shows only while a provider has no key", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    for name <- ~w(groq elevenlabs cohere brain) do
      assert has_element?(view, "##{name}-key-form ##{name}-key-save[type=submit]", "Save")
      refute has_element?(view, "##{name}-keys")
      refute has_element?(view, "##{name}-backup-form")
    end

    for name <- ~w(groq elevenlabs cohere) do
      assert has_element?(view, "##{name}-key-status.off", "Paste your key and choose Save.")
    end

    refute has_element?(view, "#brain-key-status")

    submit_key(view, "#brain-key-form", @a)

    %{keys: [%{id: id}]} = Settings.key_list("brain")
    refute has_element?(view, "#brain-key-form")
    assert has_element?(view, "#brain-key-#{id} .kb-key", "sk_••••aaaa")
    assert has_element?(view, "#brain-backup-form #brain-backup-add[type=submit]", "Add")
    refute has_element?(view, "label[for=brain-key-input]")
    assert has_element?(view, "#st-brain .lb", "API keys")
  end

  test "the Add form appends, up to six keys", %{conn: conn} do
    save_brain_keys([@a])
    {:ok, view, _} = live(conn, ~p"/settings")

    submit_key(view, "#brain-backup-form", @b)
    assert Settings.keys("brain") == [@a, @b]
    assert bar_ids(view, "brain") == ids(Settings.key_list("brain"), "brain")

    more = for n <- 3..6, do: "sk_test_key_#{n}_00000#{n}#{n}#{n}"
    for key <- more, do: submit_key(view, "#brain-backup-form", key)

    assert Settings.keys("brain") == [@a, @b | more]
    assert length(bar_ids(view, "brain")) == 6
    refute has_element?(view, "#brain-backup-form")
  end

  test "saving the first key keeps a key saved meanwhile", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    save_unannounced("brain", [@a])

    submit_key(view, "#brain-key-form", @b)

    assert Settings.keys("brain") == [@b, @a]
    assert bar_ids(view, "brain") == ids(Settings.key_list("brain"), "brain")
  end

  test "saving the first key when six were saved meanwhile writes nothing and says why", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/settings")
    six = for n <- 1..6, do: "sk_test_key_#{n}_00000#{n}#{n}#{n}"
    save_unannounced("brain", six)

    submit_key(view, "#brain-key-form", @b)

    assert Settings.keys("brain") == six
    assert bar_ids(view, "brain") == ids(Settings.key_list("brain"), "brain")
    assert has_element?(view, "#brain-keys-note[role=status]", "You can keep up to 6 keys.")
  end

  # The server's patch removes the focused control in these three cases, so it
  # says where the focus goes next (assets/js/focus.js). Never to a
  # Remove, where a second Enter would remove that key too.
  test "after the first key is saved, the focus moves to the Add input", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    submit_key(view, "#brain-key-form", @a)

    assert_push_event(view, "focus", %{id: "brain-backup-input"})
    assert has_element?(view, "#brain-backup-input")
  end

  # Five saved on another device, not yet announced: the pasted key goes first
  # and fills the list, so there is no Add field to move to.
  test "when the first key fills the list, the focus moves to its handle", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    save_unannounced("brain", for(n <- 1..5, do: "sk_test_key_#{n}_00000#{n}#{n}#{n}"))

    submit_key(view, "#brain-key-form", @b)

    id = "brain-key-#{Settings.key_id(@b)}-move"
    assert_push_event(view, "focus", %{id: ^id})
    assert has_element?(view, "##{id}")
    refute has_element?(view, "#brain-backup-input")
  end

  test "after the sixth key is added, the focus moves to its handle", %{conn: conn} do
    save_brain_keys([@a, @b, @c, "sk_test_key_4_00000444"])
    {:ok, view, _} = live(conn, ~p"/settings")

    # The Add form stays, and with it the focus.
    submit_key(view, "#brain-backup-form", "sk_test_key_5_00000555")
    refute_push_event(view, "focus", %{})

    submit_key(view, "#brain-backup-form", "sk_test_key_6_00000666")

    id = "brain-key-#{Settings.key_id("sk_test_key_6_00000666")}-move"
    assert_push_event(view, "focus", %{id: ^id})
    assert has_element?(view, "##{id}")
  end

  test "after a removal the focus moves to the next key's handle, else to the field for a key", %{
    conn: conn
  } do
    list = save_brain_keys([@a, @b, @c, "sk_test_key_4_00000444"])
    {:ok, view, _} = live(conn, ~p"/settings")
    [a, b, c, d] = ids(list, "brain")

    view |> element("##{a}-remove") |> render_click()
    next = "#{b}-move"
    assert_push_event(view, "focus", %{id: ^next})
    assert has_element?(view, "##{next}")

    # The last key has none after it, so the one above.
    view |> element("##{d}-remove") |> render_click()
    above = "#{c}-move"
    assert_push_event(view, "focus", %{id: ^above})

    # One key can't be moved, so it has no handle.
    view |> element("##{c}-remove") |> render_click()
    assert_push_event(view, "focus", %{id: "brain-backup-input"})
    assert has_element?(view, "#brain-backup-input")

    view |> element("##{b}-remove") |> render_click()
    assert_push_event(view, "focus", %{id: "brain-key-input"})
    assert has_element?(view, "#brain-key-input")
  end

  # With no Tavily server, the tokens "Change server" kept are the whole list,
  # so the last removal takes it all away and the server's paste field is left.
  test "removing the last kept Tavily token moves the focus to the server's paste field", %{
    conn: conn
  } do
    :ok = Settings.put_secret("tavily", "th-kept-0001")
    {:ok, view, _} = live(conn, ~p"/settings")
    [token] = ids(Settings.key_list("tavily"), "tavily")

    view |> element("##{token}-remove") |> render_click()

    assert_push_event(view, "focus", %{id: "tavily-paste-input"})
    assert has_element?(view, "#tavily-paste-input")
    refute has_element?(view, "#tavily-key-input")
  end
end
