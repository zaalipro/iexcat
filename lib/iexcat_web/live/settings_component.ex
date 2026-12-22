defmodule IexcatWeb.SettingsComponent do
  @moduledoc """
  The Settings panel: a full-height panel at 1024 px and wider, a page below
  that. Sections, order, controls and copy follow the "Settings" mockup:
  Provider keys, Ears, Turn detection, Brain, Mouth, Memory and long
  conversations, Web search, Access, Look.

  Preferences save through `phx-change`. Credentials require an explicit
  submission. Saved keys are validated straight away; only masked hints are rendered.
  Each provider keeps up to six keys, tried from the top (`Iexcat.Keys`).
  Every saved key is a bar with its own check line; the KeyOrder hook
  (assets/js/key_order.js) reorders them by drag or arrow keys.
  Model and voice lists come from `Iexcat.Catalog` through `start_async`, so
  the panel opens at once and fills in. Voice previews play the voice's
  `preview_url` in the browser; nothing is synthesised.

  Web search's Tavily server is pasted from `~/.claude.json`
  (`Iexcat.Mcp.Paste`) or typed as a URL and a token. Its tokens, and
  Brave Search's keys, are key bars like the others.
  """
  use IexcatWeb, :live_component

  alias Iexcat.{Auth, Brain, Catalog, Keys, Mcp, ProviderError, Settings}
  alias Iexcat.Mcp.Paste
  alias Iexcat.Providers.{Cohere, ElevenLabs, Groq}

  @key_names ~w(groq elevenlabs cohere brain tavily brave)
  @max_keys 6
  @stale_note "Your keys changed; here is the current order."
  @custom "__custom__"

  # Brave's low plans allow about one request a second, so its key checks,
  # each a search, are spaced out.
  @brave_gap_ms 1_100

  # The credential fields of each Tavily form, cleared after every submit.
  @tavily_inputs %{
    "paste" => ["tavily-paste-input"],
    "manual" => ["tavily-url-input", "tavily-token-input"]
  }
  @tavily_example """
  "tavily": {
    "type": "http",
    "url": "https://…/mcp",
    "headers": { "Authorization": "Bearer …" }
  }\
  """

  @ears_providers [{"groq", "Groq"}, {"elevenlabs", "ElevenLabs"}, {"cohere", "Cohere"}]
  @ears_labels %{
    "whisper-large-v3-turbo" => "whisper-large-v3-turbo (fast, recommended)",
    "whisper-large-v3" => "whisper-large-v3 (most accurate)",
    "scribe_v3_live" => "scribe_v3_live (real-time)",
    "scribe_v2_realtime" => "scribe_v2_realtime (real-time)",
    "cohere-transcribe-2.0" => "cohere-transcribe-2.0 (most accurate, recommended)",
    "cohere-transcribe-2.0-nano" => "cohere-transcribe-2.0-nano (smaller, faster)"
  }
  @ears_defaults %{
    "groq" => ~w(whisper-large-v3-turbo whisper-large-v3),
    "elevenlabs" => ~w(scribe_v3_live scribe_v2_realtime),
    "cohere" => ~w(cohere-transcribe-2.0 cohere-transcribe-2.0-nano)
  }
  @ears_hints %{
    "groq" =>
      "Sends each turn as one upload once you stop talking. Groq bills at least 10 seconds per request.",
    "elevenlabs" =>
      "Streams while you talk, so captions show live. The end of your turn is still decided on your device.",
    "cohere" =>
      "Sends each turn as one upload once you stop talking. Cohere can't transcribe Georgian or Russian. A trial key allows 20 turns a minute and 1,000 a month."
  }
  @languages [
    {"", "Detect automatically"},
    {"en", "English"},
    {"es", "Spanish"},
    {"ka", "Georgian"},
    {"ru", "Russian"}
  ]
  @sensitivities ~w(low normal high)

  @formats [
    {"openai_chat", "OpenAI Chat"},
    {"anthropic", "Anthropic"},
    {"openai_responses", "OpenAI Responses"}
  ]
  @efforts [
    {"", "Don't send"},
    {"low", "Low"},
    {"medium", "Medium"},
    {"high", "High"},
    {"max", "Max"}
  ]

  @mouth_providers [{"elevenlabs", "ElevenLabs"}, {"groq", "Groq"}]
  @el_models [
    {"eleven_flash_v2_5", "Flash v2.5: fastest, stops instantly when you interrupt"},
    {"eleven_v4_turbo", "v4 Turbo: more expressive, slower to stop"},
    {"eleven_v4", "v4: highest quality, not real-time"},
    {"eleven_v3_conversational", "v3 Conversational"},
    {"eleven_v3", "v3"},
    {"eleven_multilingual_v2", "Multilingual v2"},
    {"eleven_flash_v2", "Flash v2 (English only)"}
  ]
  @groq_mouth_default "canopylabs/orpheus-v1-english"

  @compact_presets [100_000, 200_000, 500_000, 1_000_000]
  @keep_presets [10, 20, 50]

  # Settings saved as they are, with how to read the form value.
  @fields [
    {["turn", "wait_ms"], {:int, 300, 2000}},
    {["turn", "sensitivity"], :sensitivity},
    {["turn", "interrupt_by_voice"], :bool},
    {["ears", "language"], :language},
    {["brain", "format"], {:one_of, Enum.map(@formats, &elem(&1, 0))}},
    {["brain", "base_url"], :trim},
    {["brain", "effort"], :effort},
    {["mouth", "provider"], {:one_of, Enum.map(@mouth_providers, &elem(&1, 0))}},
    {["mouth", "model"], :string},
    {["mouth", "speed"], {:float, 0.7, 1.2}},
    {["mouth", "stability"], {:float, 0.0, 1.0}},
    {["mouth", "similarity"], {:float, 0.0, 1.0}},
    {["mouth", "groq_model"], :string},
    {["mouth", "groq_voice"], :string},
    {["memory", "enabled"], :bool},
    {["memory", "keep_recent"], {:int, 1, 10_000}},
    {["memory", "compact_prompt"], :string},
    {["search", "enabled"], :bool},
    {["look", "playful"], :bool}
  ]

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded: false,
       statuses: Map.new(@key_names, &{&1, %{}}),
       key_notes: %{},
       groq_models: nil,
       el_models: nil,
       el_tier: nil,
       voices: nil,
       voices_error: nil,
       voice_tab: :mine,
       voice_query: "",
       library: nil,
       voice_note: nil,
       brain_models: nil,
       brain_models_error: nil,
       brain_suggested: nil,
       brain_custom: false,
       brain_test: nil,
       compact_custom: false,
       groq_speech: nil,
       password_open: false,
       password_status: nil,
       renew_token: nil,
       saved_rev: 0
     )}
  end

  @impl true
  def update(%{refresh_key: name}, socket) do
    ids = fn socket -> MapSet.new(socket.assigns.keys[name].keys, & &1.id) end
    before = ids.(socket)
    socket = socket |> assign(brain_test: nil) |> refresh_keys()

    # When another device only reordered the keys, their checks still hold.
    # An earlier refresh may already list a new key, so look for unchecked keys too.
    unchecked? = Enum.any?(ids.(socket), &(not Map.has_key?(socket.assigns.statuses[name], &1)))
    {:ok, if(ids.(socket) == before and not unchecked?, do: socket, else: recheck(socket, name))}
  end

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns.loaded do
      {:ok, socket}
    else
      {:ok,
       socket
       |> assign(loaded: true)
       |> refresh_keys()
       |> check_key("groq")
       |> check_key("elevenlabs")
       |> check_key("cohere")
       |> check_key("tavily")
       |> check_key("brave")
       |> load_brain_models()
       |> check_groq_mouth()}
    end
  end

  ## Events

  @impl true
  def handle_event(
        event,
        %{"intent" => event, "provider" => name, "api_key" => raw} = params,
        socket
      )
      when event in ~w(save_key add_backup) and name in @key_names and is_binary(raw) and
             not is_map_key(params, "_target") do
    value = String.trim(raw)
    kind = if event == "save_key", do: "key", else: "backup"

    socket =
      socket
      |> push_event("clear-api-key", %{id: "#{name}-#{kind}-input"})
      |> put_note(name, kind, nil)

    cond do
      value == "" or String.contains?(value, "••••") ->
        {:noreply, socket}

      Auth.verify_password(value) or (raw != value and Auth.verify_password(raw)) ->
        note = "Use a provider #{noun(name)}, not your sign-in password."
        {:noreply, put_note(socket, name, kind, note)}

      # No header can carry it, so each check would say it was rejected.
      name in ~w(tavily brave) and not Mcp.sendable?(value) ->
        note = "Enter only the #{noun(name)}, without \"Bearer\" or spaces."
        {:noreply, put_note(socket, name, kind, note)}

      event == "save_key" and value == Settings.get_secret(name) ->
        {:noreply, socket}

      true ->
        {:noreply, save_credential(socket, name, kind, value)}
    end
  end

  # Old tabs can still send change events without a submit button.
  def handle_event(event, _params, socket) when event in ~w(save_key add_backup),
    do: {:noreply, socket}

  # The id names the key, not its place, so a list that changed since this page
  # showed it (an earlier Remove still unanswered, a reorder, another device)
  # loses the key that was clicked and no other.
  def handle_event("remove_key", %{"provider" => name, "id" => id}, socket)
      when name in @key_names and is_binary(id) do
    index = Enum.find_index(socket.assigns.keys[name].keys, &(&1.id == id)) || 0
    :ok = Settings.delete_key(name, id)

    socket =
      socket
      |> put_note(name, "backup", nil)
      |> keys_saved(name)
      |> focus_after_remove(name, index)

    {:noreply, if(name == "groq", do: check_groq_mouth(socket), else: socket)}
  end

  # From the KeyOrder hook, which has already moved the bars; the reply tells
  # it whether to keep them there. Statuses follow the keys by id.
  def handle_event(
        "reorder_keys",
        %{"provider" => name, "order" => order, "version" => version},
        socket
      )
      when name in @key_names and is_list(order) and is_binary(version) do
    case Settings.reorder_keys(name, order, version) do
      :ok -> {:reply, %{ok: true}, keys_saved(socket, name)}
      {:error, :stale} -> {:reply, %{ok: false}, stale(socket, name)}
    end
  end

  def handle_event("reorder_keys", _params, socket), do: {:reply, %{ok: false}, socket}

  # The Tavily server, pasted from ~/.claude.json or typed as a URL and a
  # token. These events carry the paste, and a crash would log the event as
  # the process's last message. Phoenix filters it there only while the
  # field names are flat and contain "token" or "api_key": the brackets of
  # a nested name are URL-encoded, so the filter wouldn't find "token=".
  def handle_event("save_tavily_paste", %{"config_token" => raw}, socket) when is_binary(raw) do
    parsed =
      with {:ok, server} <- Paste.parse(raw),
           :ok <- not_password(server.token, server.token),
           do: {:ok, server}

    {:noreply, save_tavily(socket, "paste", parsed)}
  end

  def handle_event("save_tavily_manual", %{"url_token" => url, "api_key" => raw}, socket)
      when is_binary(url) and is_binary(raw) do
    {url, token} = {String.trim(url), String.trim(raw)}

    parsed =
      with :ok <- not_password(token, raw),
           :ok <- Paste.validate(url, token),
           do: {:ok, %{url: url, token: token}}

    {:noreply, save_tavily(socket, "manual", parsed)}
  end

  def handle_event(event, _params, socket)
      when event in ~w(save_tavily_paste save_tavily_manual),
      do: {:noreply, socket}

  # Keeps the tokens, so they can be removed or used with the next server.
  # A check still running against the old server is cancelled, so its
  # lines can't land on the kept tokens. Which protocol the old server
  # speaks is forgotten, so saving it again starts afresh.
  def handle_event("change_tavily", _params, socket) do
    url = Settings.get()["search"]["tavily_url"]
    :ok = Settings.put(["search", "tavily_url"], nil)
    socket = cancel_async(socket, :tavily)
    if is_binary(url), do: Mcp.forget(url)

    {:noreply,
     socket
     |> clear_tavily_notes()
     |> recheck("tavily")
     |> after_save([["search", "tavily_url"]])
     |> focus("tavily-paste-input")}
  end

  def handle_event("save", %{"s" => %{} = params}, socket) do
    current = Settings.get()
    {special, socket} = special_changes(params, current, socket)

    changes =
      for {path, type} <- @fields,
          raw = dig(params, path),
          is_binary(raw),
          {:ok, value} <- [cast(type, raw)],
          value != get_in(current, path),
          do: {path, value}

    changes = special ++ changes
    :ok = Settings.put_many(changes)
    {:noreply, after_save(socket, Enum.map(changes, &elem(&1, 0)))}
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  def handle_event("use_suggested", _params, %{assigns: %{brain_suggested: url}} = socket)
      when is_binary(url) do
    :ok = Settings.put(["brain", "base_url"], url)
    {:noreply, after_save(socket, [["brain", "base_url"]])}
  end

  def handle_event("check_groq_speech", _params, socket) do
    {:noreply, check_groq_mouth(socket, :recheck)}
  end

  def handle_event("test_brain", _params, socket) do
    config = brain_config()

    {:noreply,
     socket
     |> assign(brain_test: :testing)
     |> start_async(:brain_test, fn -> {config.model, Brain.test_connection(config)} end)}
  end

  def handle_event("voice_tab", %{"tab" => tab}, socket) when tab in ~w(mine lib) do
    socket = assign(socket, voice_tab: String.to_existing_atom(tab), voice_note: nil)
    {:noreply, if(tab == "lib", do: search_library(socket), else: socket)}
  end

  def handle_event("voice_search", %{"q" => q}, socket) do
    socket = assign(socket, voice_query: q)
    {:noreply, if(socket.assigns.voice_tab == :lib, do: search_library(socket), else: socket)}
  end

  def handle_event("pick_voice", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.voices || [], &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      voice ->
        :ok = Settings.put(["mouth", "voice_id"], voice.id)
        :ok = Settings.put(["mouth", "voice_name"], voice.name)
        {:noreply, after_save(socket, [["mouth", "voice_id"]])}
    end
  end

  def handle_event("add_voice", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.library || [], &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      voice ->
        {:noreply,
         socket
         |> assign(voice_note: {:off, "Adding #{voice.name} to your voices…"})
         |> start_async(:add_voice, fn -> add_library_voice(voice) end)}
    end
  end

  def handle_event("toggle_password", _params, socket) do
    {:noreply, assign(socket, password_open: !socket.assigns.password_open, password_status: nil)}
  end

  def handle_event("change_password", params, socket) do
    current = params["current_password"] || ""
    new = params["new_password"] || ""

    status =
      cond do
        not Auth.verify_password(current) ->
          {:err, "That isn't your current password."}

        String.trim(new) == "" ->
          {:err, "Choose a new password."}

        new != params["repeat_password"] ->
          {:err, "The new passwords don't match."}

        true ->
          :ok = Auth.change_password(new)
          {:ok, "Password changed."}
      end

    {:noreply, assign(socket, password_status: status, password_open: elem(status, 0) == :err)}
  end

  # Signs every cookie out, then this device straight back in: the form below
  # posts a short-lived token for the new generation to AuthController.renew.
  def handle_event("sign_out_others", _params, socket) do
    :ok = Auth.rotate_generation()
    token = Phoenix.Token.sign(IexcatWeb.Endpoint, "renew", Auth.generation())
    {:noreply, assign(socket, renew_token: token)}
  end

  ## Async results

  @impl true
  def handle_async(:groq, {:ok, %{checks: checks}}, socket) do
    models = Enum.find_value(checks, fn {_id, r} -> match?({:ok, _}, r) && elem(r, 1) end)

    {:noreply,
     socket
     |> put_checks("groq", checks, &groq_line/1)
     |> assign(groq_models: models)}
  end

  def handle_async(:elevenlabs, {:ok, %{checks: checks, lists: lists}}, socket) do
    socket = put_checks(socket, "elevenlabs", checks, &elevenlabs_line/1)

    {:noreply,
     case lists do
       {:ok, %{tier: tier, models: models, voices: voices}} ->
         assign(socket, el_models: models, el_tier: tier, voices: voices, voices_error: nil)

       {:error, e} ->
         assign(socket, el_models: nil, voices: nil, voices_error: ProviderError.message(e))
     end}
  end

  def handle_async(:cohere, {:ok, %{checks: checks}}, socket),
    do: {:noreply, put_checks(socket, "cohere", checks, &cohere_line/1)}

  # The server may be gone by now: cleared on another device, or by "Change
  # server" just after this result was sent (cancel_async/3 kills the task
  # but still takes a result it already sent). Without a server the tokens
  # show no status, as check_key/2 leaves them.
  def handle_async(:tavily, {:ok, %{checks: checks}}, socket) do
    socket =
      if no_tavily_server?(),
        do: put_statuses(socket, "tavily", %{}),
        else: put_checks(socket, "tavily", checks, &tavily_line/1)

    {:noreply, socket}
  end

  def handle_async(:brave, {:ok, %{checks: checks}}, socket),
    do: {:noreply, put_checks(socket, "brave", checks, &brave_line/1)}

  def handle_async(:brain_models, {:ok, {result, checks}}, socket) do
    socket = put_checks(socket, "brain", checks, &groq_line/1)

    {:noreply,
     case result do
       {:ok, ids} ->
         assign(socket, brain_models: ids, brain_models_error: nil, brain_suggested: nil)

       {:ok, ids, suggested_base: url} ->
         assign(socket, brain_models: ids, brain_models_error: nil, brain_suggested: url)

       {:error, e} ->
         assign(socket,
           brain_models: nil,
           brain_models_error: ProviderError.message(e),
           brain_suggested: nil
         )
     end}
  end

  def handle_async(:brain_test, {:ok, {model, result}}, socket) do
    status =
      case result do
        {:ok, %{first_token_ms: ms, tools: tools}} ->
          tools_text = if tools, do: ", and tool calling works", else: ""
          {:ok, "Connected. #{model} started replying in #{ms} ms#{tools_text}."}

        {:error, e} ->
          {:err, ProviderError.message(e)}
      end

    {:noreply, assign(socket, brain_test: status)}
  end

  def handle_async(:groq_mouth, {:ok, result}, socket) do
    status =
      case result do
        {:ok, :works} -> {:ok, "Groq speech is ready."}
        {:error, %ProviderError{kind: :terms_required}} -> :terms_required
        {:error, error} -> {:err, ProviderError.message(error)}
      end

    {:noreply, assign(socket, groq_speech: status)}
  end

  def handle_async(:library, {:ok, {query, result}}, socket) do
    {:noreply,
     case result do
       # A newer search may already be on its way; keep only the latest.
       _ when query != socket.assigns.voice_query -> socket
       {:ok, voices} -> assign(socket, library: voices, voice_note: nil)
       {:error, e} -> assign(socket, library: [], voice_note: {:err, ProviderError.message(e)})
     end}
  end

  def handle_async(:add_voice, {:ok, result}, socket) do
    case result do
      {:ok, voice_id, name, voices} ->
        :ok = Settings.put(["mouth", "voice_id"], voice_id)
        :ok = Settings.put(["mouth", "voice_name"], name)

        {:noreply,
         socket
         |> assign(voices: voices, voice_tab: :mine, voice_query: "", voice_note: nil)
         |> after_save([["mouth", "voice_id"]])}

      {:error, e} ->
        {:noreply, assign(socket, voice_note: {:err, ProviderError.message(e)})}
    end
  end

  def handle_async(name, {:exit, _reason}, socket) do
    line = "Something went wrong there. Try again."

    {:noreply,
     case name do
       name when name in [:groq, :elevenlabs, :cohere, :tavily, :brave] ->
         check_failed(socket, to_string(name), line)

       :brain_test ->
         assign(socket, brain_test: {:err, line})

       :groq_mouth ->
         assign(socket, groq_speech: {:err, line})

       :brain_models ->
         socket
         |> assign(brain_models: nil, brain_models_error: line)
         |> check_failed("brain", line)

       _other ->
         assign(socket, voice_note: {:err, line})
     end}
  end

  ## Loading

  # Checks every key on its own, so each gets its own line (by key id); lists
  # come from the first key that works. Tavily tokens are checked against
  # the saved server, so without one nothing is checked.
  defp check_key(socket, name) do
    keys = Settings.keys(name)

    if keys == [] or (name == "tavily" and no_tavily_server?()) do
      put_statuses(socket, name, %{})
    else
      socket
      |> put_statuses(name, Map.new(keys, &{Settings.key_id(&1), :checking}))
      |> start_async(String.to_existing_atom(name), fn -> check_all(name, keys) end)
    end
  end

  # Read from the database, not @settings, which can lag behind a save.
  defp no_tavily_server?, do: trimmed(Settings.get()["search"]["tavily_url"]) in [nil, ""]

  # No catch-all: a provider missing here crashes into the :exit clause
  # instead of sending its key to another provider. Public for its test:
  # a Tavily server cleared before the check reads it is a race that no
  # test can time through the page.
  @doc false
  def check_all(name, keys) do
    results =
      case name do
        "groq" ->
          Enum.map(keys, &Catalog.groq_models/1)

        "elevenlabs" ->
          Enum.map(keys, &Catalog.elevenlabs_user/1)

        "cohere" ->
          Enum.map(keys, &Catalog.cohere_check/1)

        "tavily" ->
          tavily_checks(keys)

        "brave" ->
          brave_checks(keys)
      end

    checks = %{checks: Enum.zip(Enum.map(keys, &Settings.key_id/1), results)}

    if name == "elevenlabs",
      do: Map.put(checks, :lists, elevenlabs_lists(Enum.zip(keys, results))),
      else: checks
  end

  # check_key/2 saw a server, but it can be cleared (on another device)
  # before this reads it: then nothing is checked, and no token gets a line.
  defp tavily_checks(keys) do
    url = Settings.get()["search"]["tavily_url"]
    if trimmed(url) in [nil, ""], do: [], else: Enum.map(keys, &Catalog.tavily_check(url, &1))
  end

  # One key after another, with a pause before each check that makes a
  # request once an earlier one has: two in a row would hit Brave's limit
  # of about one a second and show a rate limit for a good key.
  defp brave_checks(keys) do
    {results, _requested?} =
      Enum.map_reduce(keys, false, fn key, requested? ->
        cached? = Catalog.brave_cached?(key)
        if requested? and not cached?, do: Process.sleep(@brave_gap_ms)
        {Catalog.brave_check(key), requested? or not cached?}
      end)

    results
  end

  # Models and voices from the first key whose plan check worked.
  defp elevenlabs_lists(results) do
    case Enum.find(results, &match?({_key, {:ok, _}}, &1)) do
      {key, {:ok, user}} ->
        with {:ok, models} <- Catalog.elevenlabs_models(key),
             {:ok, voices} <- Catalog.elevenlabs_voices(key) do
          {:ok, %{tier: user.tier, models: models, voices: voices}}
        end

      nil ->
        Enum.find_value(results, fn {_key, result} -> result end)
    end
  end

  # Each key's own check runs first, so the list (which rotates through the
  # keys) is mostly read back from the cache.
  defp load_brain_models(socket) do
    keys = Settings.keys("brain")

    if String.trim(Settings.get()["brain"]["base_url"] || "") == "" do
      socket
      |> assign(brain_models: nil, brain_models_error: nil, brain_suggested: nil)
      |> put_statuses("brain", %{})
    else
      socket
      |> put_statuses("brain", Map.new(keys, &{Settings.key_id(&1), :checking}))
      |> start_async(:brain_models, fn ->
        checks = Enum.map(keys, &{Settings.key_id(&1), Catalog.brain_models(&1)})
        {Catalog.brain_models(), checks}
      end)
    end
  end

  defp recheck(socket, "brain"), do: load_brain_models(socket)
  defp recheck(socket, "groq"), do: socket |> check_key("groq") |> check_groq_mouth()
  defp recheck(socket, name), do: check_key(socket, name)

  defp check_groq_mouth(socket, purpose \\ :probe) do
    mouth = socket.assigns.settings["mouth"]

    if mouth["provider"] == "groq" and Settings.keys("groq") != [] do
      model = mouth["groq_model"]
      voice = mouth["groq_voice"]

      socket
      |> assign(groq_speech: :testing)
      |> start_async(:groq_mouth, fn -> Catalog.groq_mouth_check(model, voice, purpose) end)
    else
      assign(socket, groq_speech: nil)
    end
  end

  defp search_library(%{assigns: %{voice_query: query}} = socket) do
    query = String.trim(query)

    if query == "" do
      assign(socket, library: nil)
    else
      raw = socket.assigns.voice_query

      start_async(socket, :library, fn ->
        {raw,
         Keys.with_rotation("elevenlabs", Settings.keys("elevenlabs"), fn key ->
           ElevenLabs.search_library(key, query)
         end)}
      end)
    end
  end

  # The voice is added to the account of the key that works, and the list is
  # read back with that same key.
  defp add_library_voice(voice) do
    Keys.with_rotation("elevenlabs", Settings.keys("elevenlabs"), fn key ->
      with {:ok, voice_id} <-
             ElevenLabs.add_library_voice(key, voice.owner_id, voice.id, voice.name),
           :ok <- Catalog.refresh(:elevenlabs_voices),
           {:ok, voices} <- Catalog.elevenlabs_voices(key) do
        {:ok, voice_id, voice.name, voices}
      end
    end)
  end

  ## Saving

  # Fields whose meaning depends on another one in the same change.
  defp special_changes(params, current, socket) do
    {brain, socket} = brain_model_change(params, current, socket)
    {compact, socket} = compact_change(params, current, socket)
    {ears_change(params, current) ++ brain ++ compact, socket}
  end

  # Switching the Ears provider also switches to one of its models.
  defp ears_change(params, current) do
    provider = dig(params, ["ears", "provider"])
    model = dig(params, ["ears", "model"])
    ears = current["ears"]

    cond do
      provider in Map.keys(@ears_defaults) and provider != ears["provider"] ->
        [
          {["ears", "provider"], provider},
          {["ears", "model"], hd(@ears_defaults[provider])}
        ] ++ language_reset(provider, ears["language"])

      is_binary(model) and model != ears["model"] and ears_model?(ears["provider"], model) ->
        [{["ears", "model"], model}]

      true ->
        []
    end
  end

  # Switching to Cohere drops a language it can't transcribe ("Detect automatically").
  defp language_reset("cohere", language),
    do: if(Cohere.supported_language?(language), do: [], else: [{["ears", "language"], nil}])

  defp language_reset(_provider, _language), do: []

  defp ears_model?("groq", model), do: String.contains?(model, "whisper")
  defp ears_model?("cohere", model), do: model in @ears_defaults["cohere"]
  defp ears_model?(_elevenlabs, model), do: String.starts_with?(model, "scribe")

  # The model select has "Type a model ID…", which reveals a text field.
  defp brain_model_change(params, current, socket) do
    selected = dig(params, ["brain", "model"])
    typed = params |> dig(["brain", "custom_model"]) |> trimmed()

    {model, socket} =
      cond do
        selected == @custom -> {typed, assign(socket, brain_custom: true)}
        is_binary(selected) and selected != "" -> {selected, assign(socket, brain_custom: false)}
        true -> {typed, socket}
      end

    if model not in [nil, "", current["brain"]["model"]],
      do: {[{["brain", "model"], model}], socket},
      else: {[], socket}
  end

  # "Custom…" reveals a number field for the token threshold.
  defp compact_change(params, current, socket) do
    selected = dig(params, ["memory", "compact_at"])

    {raw, socket} =
      case selected do
        "custom" ->
          {dig(params, ["memory", "compact_custom"]), assign(socket, compact_custom: true)}

        value when is_binary(value) ->
          {value, assign(socket, compact_custom: false)}

        nil ->
          {nil, socket}
      end

    stored = current["memory"]["compact_at"]

    case raw && cast({:int, 1_000, 100_000_000}, raw) do
      {:ok, n} when n != stored -> {[{["memory", "compact_at"], n}], socket}
      _ -> {[], socket}
    end
  end

  defp after_save(socket, []), do: socket

  defp after_save(socket, paths) do
    touched? = fn keys -> Enum.any?(paths, &(&1 in keys)) end

    socket =
      socket
      |> assign(settings: Settings.get())
      |> saved()

    socket =
      if Enum.any?(paths, &match?(["brain" | _], &1)),
        do: assign(socket, brain_test: nil),
        else: socket

    socket =
      if touched?.([["brain", "format"], ["brain", "base_url"]]),
        do: load_brain_models(socket),
        else: socket

    if touched?.([["mouth", "provider"], ["mouth", "groq_model"], ["mouth", "groq_voice"]]),
      do: check_groq_mouth(socket),
      else: socket
  end

  defp saved(socket), do: update(socket, :saved_rev, &(&1 + 1))

  defp cast({:one_of, options}, value), do: if(value in options, do: {:ok, value}, else: :error)
  defp cast(:bool, value), do: {:ok, value == "true"}
  defp cast(:trim, value), do: {:ok, String.trim(value)}
  defp cast(:string, value), do: if(String.trim(value) == "", do: :error, else: {:ok, value})

  defp cast(:language, value) do
    cond do
      value == "" -> {:ok, nil}
      List.keymember?(@languages, value, 0) -> {:ok, value}
      true -> :error
    end
  end

  defp cast(:effort, ""), do: {:ok, nil}
  defp cast(:effort, value), do: cast({:one_of, ~w(low medium high max)}, value)

  defp cast(:sensitivity, value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..3 -> {:ok, Enum.at(@sensitivities, n - 1)}
      _ -> :error
    end
  end

  defp cast({:int, min, max}, value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= min and n <= max -> {:ok, n}
      _ -> :error
    end
  end

  defp cast({:float, min, max}, value) do
    case Float.parse(value) do
      {f, ""} when f >= min and f <= max -> {:ok, Float.round(f, 2)}
      _ -> :error
    end
  end

  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _path), do: nil

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: nil

  ## Helpers

  defp shortcut_label(""), do: "Off"

  defp shortcut_label(binding) do
    binding
    |> String.split("+")
    |> Enum.map_join(" + ", &String.replace(&1, ~r/^(Key|Digit)/, ""))
  end

  # Check lines by key id, so they stay with their key when the list is
  # reordered or a key above them is removed.
  defp put_statuses(socket, name, statuses),
    do: update(socket, :statuses, &Map.put(&1, name, statuses))

  defp put_note(socket, name, kind, note),
    do: update(socket, :key_notes, &Map.put(&1, {name, kind}, note))

  # The paste form, for a first key. Another device may have saved one since
  # this page showed the form, so any saved meanwhile stay as backups.
  defp save_credential(socket, name, "key", value) do
    case Settings.put_first_key(name, value) do
      :ok ->
        socket
        |> assign(brain_test: nil)
        |> keys_saved(name)
        |> recheck(name)
        |> focus_after_first(name)

      # The list replaces the form, so the note goes under the list.
      {:error, :too_many} ->
        socket |> refresh_keys() |> put_note(name, "order", too_many(name))
    end
  end

  defp save_credential(socket, name, "backup", value) do
    case Settings.add_backup_key(name, value) do
      :ok ->
        socket |> keys_saved(name) |> recheck(name) |> focus_when_full(name)

      {:error, :duplicate} ->
        put_note(socket, name, "backup", "That #{noun(name)} is already saved.")

      {:error, :too_many} ->
        put_note(socket, name, "backup", too_many(name))
    end
  end

  # The server's patch can take the focused control off the page: a paste form,
  # the Add form, a Remove button or "Change server". assets/js/focus.js then
  # focuses `id`, if it was the keyboard's focus that dropped.
  defp focus(socket, id), do: push_event(socket, "focus", %{id: id})

  # A key's handle, never its Remove: a second Enter there would remove it too.
  defp focus_handle(socket, name, key), do: focus(socket, "#{name}-key-#{key.id}-move")

  # A key just saved goes first, and the Add field takes the focus. A full list
  # has none (six tokens kept for a new server, or five keys saved on another
  # device meanwhile), so then that key's handle.
  defp focus_after_first(socket, name) do
    keys = socket.assigns.keys[name].keys

    if length(keys) == @max_keys,
      do: focus_handle(socket, name, hd(keys)),
      else: focus(socket, "#{name}-backup-input")
  end

  # The sixth key takes the Add form away.
  defp focus_when_full(socket, name) do
    keys = socket.assigns.keys[name].keys

    if length(keys) == @max_keys,
      do: focus_handle(socket, name, List.last(keys)),
      else: socket
  end

  # To the key now in the removed one's place, else the one above. A single
  # key has no handle, so then to the Add field, and with none left to the
  # field that takes a new one.
  defp focus_after_remove(socket, name, index) do
    case socket.assigns.keys[name].keys do
      [] -> focus(socket, paste_input(name))
      [_key] -> focus(socket, "#{name}-backup-input")
      keys -> focus_handle(socket, name, Enum.at(keys, index) || List.last(keys))
    end
  end

  # With no Tavily server, its token list goes with the last token, and the
  # server's paste field is what's left.
  defp paste_input("tavily"),
    do: if(no_tavily_server?(), do: "tavily-paste-input", else: "tavily-key-input")

  defp paste_input(name), do: "#{name}-key-input"

  defp too_many(name), do: "You can keep up to #{@max_keys} #{noun(name)}s."

  # What a provider's notes and key list call its keys: Tavily's are tokens.
  defp noun("tavily"), do: "token"
  defp noun(_name), do: "key"

  # Saves a Tavily server from `form` ("paste" or "manual"): the token goes
  # first among the saved ones, then the URL is saved. Either way the
  # form's credential fields are cleared. An error shows in the form's
  # note; a save clears both forms' notes, so neither comes back with the
  # forms. The server may have changed since its URL was last used, so
  # which protocol it speaks is asked again.
  defp save_tavily(socket, form, parsed) do
    with {:ok, %{url: url, token: token}} <- parsed,
         :ok <- first_token(token) do
      Settings.put(["search", "tavily_url"], url)
      Mcp.forget(url)

      socket
      |> clear_tavily(form)
      |> clear_tavily_notes()
      |> keys_saved("tavily")
      |> recheck("tavily")
      |> after_save([["search", "tavily_url"]])
      |> focus_after_first("tavily")
    else
      {:error, message} -> socket |> clear_tavily(form) |> put_note("tavily", form, message)
    end
  end

  defp clear_tavily(socket, form),
    do: Enum.reduce(@tavily_inputs[form], socket, &push_event(&2, "clear-api-key", %{id: &1}))

  defp clear_tavily_notes(socket),
    do: socket |> put_note("tavily", "paste", nil) |> put_note("tavily", "manual", nil)

  # Like the key forms, this checks the field as typed too: a password
  # manager fills in a sign-in password with any space at its ends.
  defp not_password(token, typed) do
    if Auth.verify_password(token) or (typed != token and Auth.verify_password(typed)),
      do: {:error, "Use your Tavily token, not your sign-in password."},
      else: :ok
  end

  defp first_token(token) do
    case Settings.put_first_key("tavily", token) do
      :ok ->
        :ok

      {:error, :too_many} ->
        {:error, "You can keep up to #{@max_keys} Tavily tokens. Remove one, then try again."}
    end
  end

  defp keys_saved(socket, name),
    do: socket |> put_note(name, "order", nil) |> refresh_keys() |> saved()

  defp stale(socket, name),
    do: socket |> refresh_keys() |> put_note(name, "order", @stale_note)

  # Turns `{key_id, result}` checks into status lines.
  defp put_checks(socket, name, checks, line) do
    statuses =
      Map.new(checks, fn
        {id, {:error, %ProviderError{} = e}} -> {id, {:error, check_error(e)}}
        {id, result} -> {id, {:ok, line.(result)}}
      end)

    socket |> put_statuses(name, statuses) |> refresh_keys()
  end

  # A server that takes the token but lacks the search tool isn't "an
  # address it couldn't find" (Iexcat.Providers.Tavily.check/2).
  defp check_error(%ProviderError{
         provider: :tavily,
         kind: :not_found,
         detail: "tavily_search isn't offered" <> _
       }),
       do: "This server doesn't offer tavily_search."

  defp check_error(e), do: ProviderError.message(e)

  defp check_failed(socket, name, line) do
    statuses = Map.new(socket.assigns.statuses[name], fn {id, _} -> {id, {:error, line}} end)
    put_statuses(socket, name, statuses)
  end

  defp groq_line({:ok, %{ears: ears, mouth: mouth, chat: chat}}),
    do: "Works. #{length(ears) + length(mouth) + length(chat)} models found."

  defp groq_line({:ok, ids}), do: "Works. #{length(ids)} models found."
  defp groq_line({:ok, ids, _suggested}), do: "Works. #{length(ids)} models found."

  # Short enough to fit in the key's bar.
  defp elevenlabs_line({:ok, user}),
    do: "Works. #{String.capitalize(user.tier)} plan, balance: #{delimit(user.chars_left)}"

  defp cohere_line({:ok, :valid}), do: "Works. Used for Ears only."
  defp tavily_line({:ok, :ready}), do: "Works. tavily_search ready."
  defp brave_line({:ok, :valid}), do: "Works."

  # Every provider's saved keys (Settings.key_list/1), with the position of
  # the key that last worked.
  defp refresh_keys(socket) do
    keys =
      Map.new(@key_names, fn name ->
        in_use = Keys.in_use(name, Settings.keys(name))
        {name, Map.put(Settings.key_list(name), :in_use, in_use)}
      end)

    assign(socket, keys: keys)
  end

  defp brain_config do
    brain = Settings.get()["brain"]

    %{
      format: brain["format"],
      base_url: brain["base_url"],
      api_keys: Settings.keys("brain"),
      model: brain["model"]
    }
  end

  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  # Adds the stored value when a fetched list doesn't have it, so a select
  # never silently shows something else.
  defp with_current(options, current) do
    if current in [nil, ""] or List.keymember?(options, current, 0),
      do: options,
      else: options ++ [{current, current}]
  end

  defp ears_options(settings, groq_models) do
    provider = settings["ears"]["provider"]

    ids =
      case {provider, groq_models} do
        {"groq", %{ears: [_ | _] = ears}} -> ears
        _ -> @ears_defaults[provider] || []
      end

    ids
    |> Enum.map(&{&1, Map.get(@ears_labels, &1, &1)})
    |> with_current(settings["ears"]["model"])
  end

  # Cohere Transcribe has no Georgian or Russian. A stored language it can't
  # take stays listed, so the select never shows something else.
  defp ears_languages(%{"provider" => "cohere"} = ears) do
    for {code, _} = option <- @languages,
        Cohere.supported_language?(code) or code == ears["language"],
        do: option
  end

  defp ears_languages(_ears), do: @languages

  defp el_model_options(models, current) do
    known = Enum.map(@el_models, &elem(&1, 0))

    options =
      case models do
        [_ | _] ->
          ids = Enum.map(models, & &1.id)

          for({id, _} = option <- @el_models, id in ids, do: option) ++
            for(m <- models, m.id not in known, do: {m.id, m.name})

        _ ->
          @el_models
      end

    with_current(options, current)
  end

  defp groq_mouth_options(groq_models, current) do
    ids =
      case groq_models do
        %{mouth: mouth} -> Enum.filter(mouth, &(Groq.voices(&1) != []))
        nil -> []
      end

    ids = if ids == [], do: [@groq_mouth_default], else: ids
    ids |> Enum.map(&{&1, &1}) |> with_current(current)
  end

  defp groq_voice_options(model) do
    voices = Groq.voices(model || @groq_mouth_default)
    voices = if voices == [], do: Groq.voices(@groq_mouth_default), else: voices
    Enum.map(voices, &{&1, String.capitalize(&1)})
  end

  defp filter_voices(voices, query) do
    case String.downcase(String.trim(query)) do
      "" ->
        voices

      q ->
        Enum.filter(voices, fn v ->
          [v.name, v.description, v.accent] |> Enum.join(" ") |> String.downcase() =~ q
        end)
    end
  end

  defp voice_line(%{description: d, accent: a}) do
    [d, a && String.capitalize(a)] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(", ")
  end

  defp voice_line(%{description: d}), do: d || ""

  # The free plan can't use shared library voices through the API (402
  # payment_required), even after they are added to the account.
  @library_categories ~w(professional high_quality famous)
  @paid_line "Needs a paid ElevenLabs plan"

  defp voice_line(voice, tier, library? \\ false) do
    if tier == "free" and (library? or voice[:category] in @library_categories),
      do: @paid_line,
      else: voice_line(voice)
  end

  defp premade_hint(voices, voice_id) do
    case voices && Enum.find(voices, &(&1.id == voice_id)) do
      %{category: "premade", name: name} ->
        "#{name} is one of ElevenLabs' default voices, which they retire on Dec 31. " <>
          "The app will ask you to pick another one then."

      _ ->
        nil
    end
  end

  defp key_line(nil), do: {"off", "Not checked yet."}
  defp key_line(:checking), do: {"off", "Checking…"}
  defp key_line({:ok, text}), do: {nil, text}
  defp key_line({:error, text}), do: {"err", text}

  defp test_line(nil), do: {"off", "Not tested yet"}
  defp test_line(:testing), do: {"off", "Testing…"}
  defp test_line({:ok, text}), do: {nil, text}
  defp test_line({:err, text}), do: {"err", text}

  defp note_class({:err, _}), do: "err"
  defp note_class({:off, _}), do: "off"

  defp seconds(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 1)
  defp two(f), do: :erlang.float_to_binary(f * 1.0, decimals: 2)

  defp sensitivity_index(s), do: (Enum.find_index(@sensitivities, &(&1 == s)) || 1) + 1

  defp compact_options do
    for(n <- @compact_presets, do: {Integer.to_string(n), "#{delimit(n)} tokens"}) ++
      [{"custom", "Custom…"}]
  end

  defp keep_options(current) do
    Enum.uniq(@keep_presets ++ [current])
    |> Enum.sort()
    |> Enum.map(&{Integer.to_string(&1), "Last #{&1} messages"})
  end

  ## Template

  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :options, :list, required: true
  attr :label, :string, required: true

  defp seg(assigns) do
    ~H"""
    <div class="seg" role="radiogroup" aria-label={@label}>
      <label :for={{value, text} <- @options} class={value == @value && "on"}>
        <input type="radio" name={@name} value={value} checked={value == @value} />{text}
      </label>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :checked, :boolean, required: true
  attr :label, :string, required: true
  attr :hint, :string, required: true

  defp toggle(assigns) do
    ~H"""
    <label class="tg" for={@id}>
      <input type="hidden" name={@name} value="false" />
      <input type="checkbox" id={@id} name={@name} value="true" checked={@checked} />
      <span>{@label}<small>{@hint}</small></span>
    </label>
    """
  end

  attr :id, :string, default: nil
  attr :line, :any, required: true

  defp status(assigns) do
    ~H"""
    <div id={@id} class={["status", elem(@line, 0)]}><i></i>{elem(@line, 1)}</div>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true, doc: ~s(the provider, as in "Groq")
  attr :noun, :string, default: "key"
  attr :placeholder, :string, required: true
  attr :note, :string, default: nil
  attr :myself, :any, required: true
  attr :backup, :boolean, default: false

  defp key_form(assigns) do
    %{label: label, noun: noun, backup: backup} = assigns

    assigns =
      assign(assigns,
        form: to_form(%{"provider" => assigns.name, "api_key" => ""}),
        prefix: assigns.name <> if(backup, do: "-backup", else: "-key"),
        intent: if(backup, do: "add_backup", else: "save_key"),
        # "Groq API key" or "Tavily token"; "Add a Groq key" or "Add a Tavily token".
        field_label:
          cond do
            backup -> "Add a #{label} #{noun}"
            noun == "key" -> "#{label} API key"
            true -> "#{label} #{noun}"
          end
      )

    ~H"""
    <.form
      for={@form}
      id={"#{@prefix}-form"}
      class={["key-form", @backup && "bk-add"]}
      method="post"
      autocomplete="off"
      phx-auto-recover="ignore"
      phx-submit={@intent}
      phx-target={@myself}
    >
      <.input type="hidden" id={"#{@prefix}-provider"} field={@form[:provider]} />
      <.input
        type="password"
        field={@form[:api_key]}
        id={"#{@prefix}-input"}
        class="inp"
        phx-hook="ApiKey"
        phx-update="ignore"
        data-placeholder={@placeholder}
        placeholder={@placeholder}
        aria-label={@field_label}
        autocomplete="off"
        data-1p-ignore="true"
        data-lpignore="true"
        data-bwignore="true"
        spellcheck="false"
        required
      />
      <button
        type="submit"
        id={if @backup, do: "#{@prefix}-add", else: "#{@prefix}-save"}
        name="intent"
        value={@intent}
        class="btn"
        aria-label={if @backup, do: @field_label, else: "Save #{@field_label}"}
      >
        {if @backup, do: "Add", else: "Save"}
      </button>
    </.form>
    <p :if={@note} id={"#{@prefix}-note"} class="status err" role="alert">
      <i></i>{@note}
    </p>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :list, :map, required: true, doc: "Settings.key_list/1 plus :in_use"
  attr :statuses, :map, required: true, doc: "check results by key id"
  attr :notes, :map, required: true
  attr :placeholder, :string, required: true
  attr :noun, :string, default: "key", doc: ~s(what the provider calls a key, as in "token")
  attr :empty_status, :boolean, default: true
  attr :myself, :any, required: true

  # A provider's saved keys, one bar each, tried from the top. With no key
  # yet, the paste form for the first one instead.
  defp key_list(assigns) do
    bars =
      for {key, i} <- Enum.with_index(assigns.list.keys) do
        {class, text} = key_line(assigns.statuses[key.id])

        Map.merge(key, %{
          pos: i,
          ending: String.slice(key.masked, -4, 4),
          class: class,
          text: text,
          in_use: assigns.list.in_use == i
        })
      end

    assigns = assign(assigns, bars: bars, count: length(bars), max: @max_keys)

    ~H"""
    <%= if @count == 0 do %>
      <.key_form
        name={@name}
        label={@label}
        noun={@noun}
        placeholder={@placeholder}
        note={@notes[{@name, "key"}]}
        myself={@myself}
      />
      <.status
        :if={@empty_status}
        id={"#{@name}-key-status"}
        line={{"off", "Paste your #{@noun} and choose Save."}}
      />
    <% else %>
      <%!-- The server renders the bars, and statuses arrive while the list is
      open, so it isn't phx-update="ignore". KeyOrder only moves bars into the
      order the server is about to render; their ids follow the keys, so the
      patch finds them in place. --%>
      <ol
        id={"#{@name}-keys"}
        class="kbars"
        role="list"
        phx-hook="KeyOrder"
        phx-target={@myself}
        data-provider={@name}
        data-version={@list.version}
        aria-label={"#{@label} #{@noun}s, tried from the top"}
      >
        <li
          :for={bar <- @bars}
          :key={bar.id}
          id={"#{@name}-key-#{bar.id}"}
          class="kbar"
          data-pos={bar.pos}
        >
          <button
            :if={@count > 1}
            type="button"
            id={"#{@name}-key-#{bar.id}-move"}
            class="grip"
            data-grip
            aria-label={"Move the #{@label} #{@noun} ending in #{bar.ending}"}
            aria-describedby={"#{@name}-keys-hint"}
          >
            <.icon name="hero-bars-2-micro" class="size-4" />
          </button>
          <span class="kb-key">{bar.masked}</span>
          <span id={"#{@name}-key-#{bar.id}-status"} class={["kb-stat", bar.class]} title={bar.text}>
            <i></i><span>{bar.text}</span>
          </span>
          <span :if={bar.in_use} class="in-use">In use</span>
          <button
            type="button"
            id={"#{@name}-key-#{bar.id}-remove"}
            class="link-btn"
            phx-click="remove_key"
            phx-value-provider={@name}
            phx-value-id={bar.id}
            phx-target={@myself}
            aria-label={"Remove the #{@label} #{@noun} ending in #{bar.ending}"}
          >
            Remove
          </button>
        </li>
      </ol>
      <p :if={@count > 1} id={"#{@name}-keys-hint"} class="hint">
        Drag to set the order {@noun}s are tried in. Or press the up or down arrow on a {@noun}'s handle.
      </p>
      <p id={"#{@name}-keys-live"} class="sr-only" aria-live="polite" phx-update="ignore"></p>
      <p :if={@notes[{@name, "order"}]} id={"#{@name}-keys-note"} class="status off" role="status">
        <i></i>{@notes[{@name, "order"}]}
      </p>
      <.key_form
        :if={@count < @max}
        name={@name}
        label={@label}
        noun={@noun}
        placeholder={"Add another #{@noun}"}
        note={@notes[{@name, "backup"}]}
        myself={@myself}
        backup
      />
    <% end %>
    """
  end

  attr :options, :list, required: true
  attr :selected, :any, required: true

  defp options(assigns) do
    ~H"""
    <option :for={{value, text} <- @options} value={value} selected={value == @selected}>
      {text}
    </option>
    """
  end

  @impl true
  def render(assigns) do
    s = assigns.settings
    mouth = s["mouth"]
    brain = s["brain"]

    brain_custom? =
      assigns.brain_custom or assigns.brain_models == nil or
        (brain["model"] != "" and brain["model"] not in assigns.brain_models)

    tavily_url = s["search"]["tavily_url"]

    assigns =
      assign(assigns,
        ears: s["ears"],
        turn: s["turn"],
        brain: brain,
        mouth: mouth,
        memory: s["memory"],
        search: s["search"],
        # Only the host: a URL can carry a key.
        tavily_host:
          if(trimmed(tavily_url) in [nil, ""], do: nil, else: URI.parse(tavily_url).host || ""),
        tavily_example: @tavily_example,
        look: s["look"],
        brain_custom?: brain_custom?,
        compact_custom?:
          assigns.compact_custom or s["memory"]["compact_at"] not in @compact_presets,
        mine: filter_voices(assigns.voices || [], assigns.voice_query),
        hint: premade_hint(assigns.voices, mouth["voice_id"]),
        ears_providers: @ears_providers,
        mouth_providers: @mouth_providers,
        formats: @formats,
        efforts: @efforts,
        languages: ears_languages(s["ears"]),
        custom: @custom,
        playful_hint:
          ~s|Rotates lines from your first video ("let him cook…", "done bestie") instead of "Thinking".|
      )

    ~H"""
    <section id="settings-panel" class="settings-panel" aria-label="Settings">
      <header class="settings-top">
        <h2>Settings</h2>
        <span :if={@saved_rev > 0} id={"saved-#{@saved_rev}"} class="saved" role="status">
          Saved
        </span>
        <.link patch={@close_to} class="txt-btn" id="close-settings">Close</.link>
      </header>

      <div class="settings">
        <%!-- Provider keys --%>
        <div class="st" id="st-keys">
          <div class="st-h">
            <h3>Provider keys</h3>
          </div>
          <p class="d">
            Keys are encrypted on your server and shared across signed-in devices. Ears and Mouth share these keys; Cohere only does Ears, since it has no text to speech. The Brain has its own key below. If a key is rejected or runs out, the next one is tried.
          </p>
          <div
            :for={
              {name, label} <- [{"groq", "Groq"}, {"elevenlabs", "ElevenLabs"}, {"cohere", "Cohere"}]
            }
            class="keyrow"
          >
            <b>{label}</b>
            <div>
              <.key_list
                name={name}
                label={label}
                list={@keys[name]}
                statuses={@statuses[name]}
                notes={@key_notes}
                placeholder="Paste your key"
                myself={@myself}
              />
            </div>
          </div>
        </div>

        <%!-- Ears --%>
        <form class="st" id="ears-form" phx-change="save" phx-target={@myself}>
          <div class="st-h">
            <h3>Ears</h3><span>Turns your voice into text</span>
          </div>
          <div class="f">
            <.seg
              name="s[ears][provider]"
              value={@ears["provider"]}
              options={@ears_providers}
              label="Ears provider"
            />
          </div>
          <div class="two">
            <div class="f">
              <label for="ears-model">Model</label>
              <select class="sel" id="ears-model" name="s[ears][model]">
                <.options options={ears_options(@settings, @groq_models)} selected={@ears["model"]} />
              </select>
            </div>
            <div class="f">
              <label for="ears-language">Language</label>
              <select
                class="sel"
                id="ears-language"
                name="s[ears][language]"
                aria-describedby="ears-hint"
              >
                <.options options={@languages} selected={@ears["language"] || ""} />
              </select>
            </div>
          </div>
          <p class="hint" id="ears-hint">{ears_hint(@ears["provider"])}</p>
        </form>

        <%!-- Turn detection --%>
        <form class="st" id="turn-form" phx-change="save" phx-target={@myself}>
          <div class="st-h">
            <h3>Turn detection</h3><span>Silero, runs on your device</span>
          </div>
          <div class="f">
            <label for="turn-wait">Wait after you stop talking</label>
            <div class="range">
              <input
                type="range"
                id="turn-wait"
                name="s[turn][wait_ms]"
                min="300"
                max="2000"
                step="100"
                value={@turn["wait_ms"]}
              />
              <output for="turn-wait">{seconds(@turn["wait_ms"])} s</output>
            </div>
          </div>
          <div class="f">
            <label for="turn-sensitivity">Voice sensitivity</label>
            <div class="range">
              <input
                type="range"
                id="turn-sensitivity"
                name="s[turn][sensitivity]"
                min="1"
                max="3"
                step="1"
                value={sensitivity_index(@turn["sensitivity"])}
              />
              <output for="turn-sensitivity">{String.capitalize(@turn["sensitivity"])}</output>
            </div>
          </div>
          <.toggle
            id="turn-interrupt"
            name="s[turn][interrupt_by_voice]"
            checked={@turn["interrupt_by_voice"]}
            label="Interrupt by talking"
            hint="Talk over the assistant to stop it. On an iPhone speaker, tap the orb instead. Headphones work best."
          />
        </form>

        <section
          class="st"
          id="voice-shortcuts"
          phx-hook="VoiceShortcuts"
          phx-update="ignore"
          data-hold={@settings["shortcuts"]["hold"]}
          data-toggle={@settings["shortcuts"]["toggle"]}
        >
          <div class="st-h">
            <h3>Voice shortcuts</h3>
            <button type="button" id="shortcut-reset" class="txt-btn">Restore defaults</button>
          </div>
          <p class="d">
            Select a shortcut, then press a key or combination. Shortcuts sync across your devices.
          </p>
          <div
            :for={
              {id, action, name, hint} <- [
                {"push-to-talk", "hold", "Push to talk", "Hold for one turn. Release to send."},
                {"toggle-voice", "toggle", "Toggle voice mode", "Press once to start, again to stop."}
              ]
            }
            class="shortcut-row"
          >
            <div>
              <strong>{name}</strong><p class="d">{hint}</p>
            </div>
            <button
              type="button"
              id={"shortcut-#{id}"}
              class="btn"
              data-record={action}
              aria-label={"Set shortcut: #{name}"}
              aria-pressed="false"
            >
              {shortcut_label(@settings["shortcuts"][action])}
            </button>
            <button
              type="button"
              id={"shortcut-clear-#{id}"}
              class="txt-btn"
              data-clear={action}
              title={"Clear shortcut: #{name}"}
              aria-label={"Clear shortcut: #{name}"}
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <p class="d" id="shortcut-status" role="status">
            Shortcuts work on the conversation screen when you’re not typing.
          </p>
        </section>

        <%!-- Brain --%>
        <div class="st" id="st-brain">
          <div class="st-h">
            <h3>Brain</h3><span>Any provider, any model</span>
          </div>
          <form id="brain-form" phx-change="save" phx-target={@myself}>
            <div class="f">
              <div class="lb">API format</div>
              <.seg
                name="s[brain][format]"
                value={@brain["format"]}
                options={@formats}
                label="API format"
              />
            </div>
            <div class="f">
              <label for="brain-base">Endpoint URL</label>
              <input
                class="inp"
                id="brain-base"
                name="s[brain][base_url]"
                value={@brain["base_url"]}
                placeholder={
                  if @brain["format"] == "anthropic",
                    do: "https://api.anthropic.com/v1",
                    else: "https://api.example.com/v1"
                }
                inputmode="url"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="blur"
              />
              <p :if={@brain_suggested} class="hint" id="brain-suggested">
                Did you mean {@brain_suggested}?
                <button
                  type="button"
                  class="link-btn"
                  id="use-suggested"
                  phx-click="use_suggested"
                  phx-target={@myself}
                >
                  Use it
                </button>
              </p>
            </div>
          </form>
          <div class="two">
            <div class="f">
              <label :if={@keys["brain"].keys == []} for="brain-key-input">API key</label>
              <div :if={@keys["brain"].keys != []} class="lb">API keys</div>
              <.key_list
                name="brain"
                label="Brain"
                list={@keys["brain"]}
                statuses={@statuses["brain"]}
                notes={@key_notes}
                placeholder="Not needed for some local servers"
                empty_status={false}
                myself={@myself}
              />
            </div>
            <form class="f" id="brain-model-form" phx-change="save" phx-target={@myself}>
              <label for={if @brain_models, do: "brain-model", else: "brain-custom-model"}>
                Model
              </label>
              <select :if={@brain_models} class="sel" id="brain-model" name="s[brain][model]">
                <option :if={@brain["model"] == "" and !@brain_custom?} value="" selected disabled>
                  Choose a model
                </option>
                <.options
                  options={Enum.map(@brain_models, &{&1, &1})}
                  selected={if @brain_custom?, do: @custom, else: @brain["model"]}
                />
                <option value={@custom} selected={@brain_custom?}>Type a model ID…</option>
              </select>
              <input
                :if={@brain_custom?}
                class={["inp", @brain_models && "below"]}
                id="brain-custom-model"
                name="s[brain][custom_model]"
                value={@brain["model"]}
                placeholder="Model ID"
                aria-label="Model ID"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="blur"
              />
            </form>
          </div>
          <p :if={@brain_models_error} class="status err" id="brain-models-error">
            <i></i>{@brain_models_error}
          </p>
          <div class="two">
            <form class="f" id="brain-effort-form" phx-change="save" phx-target={@myself}>
              <label for="brain-effort">Thinking effort</label>
              <select class="sel" id="brain-effort" name="s[brain][effort]">
                <.options options={@efforts} selected={@brain["effort"] || ""} />
              </select>
            </form>
            <div class="f">
              <div class="lb">&nbsp;</div>
              <button
                type="button"
                class="btn wide"
                id="test-brain"
                phx-click="test_brain"
                phx-target={@myself}
                disabled={@brain_test == :testing}
              >
                Test connection
              </button>
            </div>
          </div>
          <.status id="brain-test-status" line={test_line(@brain_test)} />
          <p class="hint">
            The model list comes from the endpoint. If it doesn't offer one, type the model ID. Higher thinking effort means longer pauses before replies.
          </p>
        </div>

        <%!-- Mouth --%>
        <div class="st" id="st-mouth">
          <div class="st-h">
            <h3>Mouth</h3><span>Turns replies into speech</span>
          </div>
          <form id="mouth-form" phx-change="save" phx-target={@myself}>
            <div class="f">
              <.seg
                name="s[mouth][provider]"
                value={@mouth["provider"]}
                options={@mouth_providers}
                label="Mouth provider"
              />
            </div>
            <div :if={@mouth["provider"] == "elevenlabs"} class="f">
              <label for="mouth-model">Model</label>
              <select class="sel" id="mouth-model" name="s[mouth][model]">
                <.options
                  options={el_model_options(@el_models, @mouth["model"])}
                  selected={@mouth["model"]}
                />
              </select>
            </div>
          </form>

          <%= if @mouth["provider"] == "elevenlabs" do %>
            <div class="f">
              <div class="lb">Voice</div>
              <div class="voices" id="voices" phx-hook=".VoicePreview" data-speaker={@speaker}>
                <audio id="voice-audio" preload="none" phx-update="ignore"></audio>
                <div class="v-tabs">
                  <button
                    type="button"
                    id="voice-tab-mine"
                    aria-pressed={to_string(@voice_tab == :mine)}
                    phx-click="voice_tab"
                    phx-value-tab="mine"
                    phx-target={@myself}
                  >
                    Your voices ({length(@voices || [])})
                  </button>
                  <button
                    type="button"
                    id="voice-tab-lib"
                    aria-pressed={to_string(@voice_tab == :lib)}
                    phx-click="voice_tab"
                    phx-value-tab="lib"
                    phx-target={@myself}
                  >
                    Voice library
                  </button>
                </div>
                <form
                  class="v-search"
                  id="voice-search"
                  phx-change="voice_search"
                  phx-submit="voice_search"
                  phx-target={@myself}
                >
                  <input
                    name="q"
                    value={@voice_query}
                    placeholder="Search by name, accent or style"
                    aria-label="Search voices"
                    autocomplete="off"
                    phx-debounce="300"
                  />
                </form>
                <div class="v-list" id="voice-list">
                  <%= cond do %>
                    <% @voice_tab == :lib -> %>
                      <%= cond do %>
                        <% @library == nil -> %>
                          <div class="v empty">
                            <span></span>
                            <div>
                              <b>Search the library</b><small>Thousands of shared voices. Type to search, then add one to your account.</small>
                            </div>
                          </div>
                        <% @library == [] -> %>
                          <div class="v empty"><span></span><small>No voices match.</small></div>
                        <% true -> %>
                          <div :for={v <- @library} class="v lib" id={"lib-#{v.id}"}>
                            <.play url={v.preview_url} name={v.name} />
                            <button
                              type="button"
                              class="v-main"
                              phx-click="add_voice"
                              phx-value-id={v.id}
                              phx-target={@myself}
                            >
                              <span>
                                <b>{v.name}</b><small>{voice_line(v, @el_tier, true)}</small>
                              </span>
                              <span class="tick">Add and use</span>
                            </button>
                          </div>
                      <% end %>
                    <% @keys["elevenlabs"].keys == [] -> %>
                      <div class="v empty">
                        <span></span><small>Add an ElevenLabs key above to see your voices.</small>
                      </div>
                    <% @voices_error -> %>
                      <div class="v empty"><span></span><small>{@voices_error}</small></div>
                    <% @voices == nil -> %>
                      <div class="v empty"><span></span><small>Loading voices…</small></div>
                    <% @mine == [] -> %>
                      <div class="v empty"><span></span><small>No voices match.</small></div>
                    <% true -> %>
                      <div
                        :for={v <- @mine}
                        class={["v", v.id == @mouth["voice_id"] && "sel-v"]}
                        id={"voice-#{v.id}"}
                      >
                        <.play url={v.preview_url} name={v.name} />
                        <button
                          type="button"
                          class="v-main"
                          phx-click="pick_voice"
                          phx-value-id={v.id}
                          phx-target={@myself}
                          aria-pressed={to_string(v.id == @mouth["voice_id"])}
                        >
                          <span><b>{v.name}</b><small>{voice_line(v, @el_tier)}</small></span>
                          <span class="tick">Selected</span>
                        </button>
                      </div>
                  <% end %>
                </div>
              </div>
              <script :type={Phoenix.LiveView.ColocatedHook} name=".VoicePreview">
                export default {
                  mounted() {
                    this.audio = this.el.querySelector("audio")
                    this.playing = null
                    this.audio.addEventListener("ended", () => this.stop())
                    this.el.addEventListener("click", e => {
                      const button = e.target.closest("[data-preview]")
                      if (!button) return
                      const url = button.dataset.preview
                      if (this.playing === url) return this.stop()
                      this.audio.pause()
                      this.audio.src = url
                      this.playing = url
                      this.mark()
                      const output = this.el.dataset.speaker
                      if (this.audio.setSinkId && this.audio.sinkId !== output) {
                        this.audio.setSinkId(output).then(() => {
                          if (this.playing === url) return this.audio.play()
                        }).catch(() => this.stop())
                      } else {
                        this.audio.play().catch(() => this.stop())
                      }
                    })
                  },
                  updated() { this.mark() },
                  destroyed() { this.audio.pause() },
                  stop() {
                    this.audio.pause()
                    this.playing = null
                    this.mark()
                  },
                  mark() {
                    this.el.querySelectorAll("[data-preview]").forEach(b => {
                      const on = b.dataset.preview === this.playing
                      b.classList.toggle("on", on)
                      b.setAttribute("aria-pressed", String(on))
                    })
                  }
                }
              </script>
            </div>
            <p :if={@voice_note} class={["status", note_class(@voice_note)]} id="voice-picker-note">
              <i></i>{elem(@voice_note, 1)}
            </p>
            <p :if={!@voice_note && @hint} class="hint" id="voice-picker-note">{@hint}</p>
            <form id="tune-form" phx-change="save" phx-target={@myself}>
              <details id="tune" phx-mounted={JS.ignore_attributes("open")}>
                <summary>Tune the voice</summary>
                <div class="f">
                  <label for="mouth-speed">Speed</label>
                  <div class="range">
                    <input
                      type="range"
                      id="mouth-speed"
                      name="s[mouth][speed]"
                      min="0.7"
                      max="1.2"
                      step="0.05"
                      value={@mouth["speed"]}
                    />
                    <output for="mouth-speed">{two(@mouth["speed"])}×</output>
                  </div>
                </div>
                <div class="f">
                  <label for="mouth-stability">Stability</label>
                  <div class="range">
                    <input
                      type="range"
                      id="mouth-stability"
                      name="s[mouth][stability]"
                      min="0"
                      max="1"
                      step="0.05"
                      value={@mouth["stability"]}
                    />
                    <output for="mouth-stability">{two(@mouth["stability"])}</output>
                  </div>
                </div>
                <div class="f">
                  <label for="mouth-similarity">Similarity</label>
                  <div class="range">
                    <input
                      type="range"
                      id="mouth-similarity"
                      name="s[mouth][similarity]"
                      min="0"
                      max="1"
                      step="0.05"
                      value={@mouth["similarity"]}
                    />
                    <output for="mouth-similarity">{two(@mouth["similarity"])}</output>
                  </div>
                </div>
              </details>
            </form>
          <% else %>
            <form id="groq-mouth-form" phx-change="save" phx-target={@myself}>
              <div class="f">
                <label for="groq-model">Model<span class="preview-tag">Preview</span></label>
                <select class="sel" id="groq-model" name="s[mouth][groq_model]">
                  <.options
                    options={groq_mouth_options(@groq_models, @mouth["groq_model"])}
                    selected={@mouth["groq_model"]}
                  />
                </select>
              </div>
              <div class="f">
                <label for="groq-voice">Voice</label>
                <select class="sel" id="groq-voice" name="s[mouth][groq_voice]">
                  <.options
                    options={groq_voice_options(@mouth["groq_model"])}
                    selected={@mouth["groq_voice"]}
                  />
                </select>
              </div>
              <p class="hint" id="groq-preview-note">
                Groq marks this model as Preview, which means it can be withdrawn. Replies start later than with ElevenLabs, because it can't stream and takes up to 200 characters per request.
              </p>
              <div class="f">
                <button
                  type="button"
                  class="btn"
                  id="check-groq-speech"
                  phx-click="check_groq_speech"
                  phx-target={@myself}
                  disabled={@groq_speech in [nil, :testing]}
                >
                  Check Groq speech
                </button>
                <%= if @groq_speech == :terms_required do %>
                  <p class="status err" id="groq-mouth-error">
                    <i></i>
                    <span>
                      To use this Groq voice,
                      <.link
                        href={"https://console.groq.com/playground?" <> URI.encode_query(model: @mouth["groq_model"])}
                        class="link-btn"
                        target="_blank"
                        rel="noopener noreferrer"
                      >accept the model’s terms on Groq</.link> and check again.
                    </span>
                  </p>
                <% else %>
                  <.status :if={@groq_speech} id="groq-speech-status" line={test_line(@groq_speech)} />
                <% end %>
              </div>
              <p class="d" id="speech-fallback">
                <%= if @keys["elevenlabs"].keys != [] do %>
                  If all Groq keys are blocked by pending terms, replies use your ElevenLabs voice and credits. If neither can speak, replies appear as text.
                <% else %>
                  If Groq requires terms acceptance, replies appear as text. Add an ElevenLabs key to use its voice and credits as a fallback.
                <% end %>
              </p>
            </form>
          <% end %>
        </div>

        <%!-- Memory and long conversations --%>
        <form class="st" id="memory-form" phx-change="save" phx-target={@myself}>
          <div class="st-h">
            <h3>Memory and long conversations</h3>
          </div>
          <.toggle
            id="memory-enabled"
            name="s[memory][enabled]"
            checked={@memory["enabled"]}
            label="Let the assistant save memories and edit notes"
            hint="It does this while you talk and shows a short confirmation. Your Brain model needs tool calling for this. If it doesn't support it, this turns off and the app says why."
          />
          <div class="two">
            <div class="f">
              <label for="memory-compact">Compact when the conversation reaches</label>
              <select class="sel" id="memory-compact" name="s[memory][compact_at]">
                <.options
                  options={compact_options()}
                  selected={
                    if @compact_custom?,
                      do: "custom",
                      else: Integer.to_string(@memory["compact_at"])
                  }
                />
              </select>
              <input
                :if={@compact_custom?}
                type="number"
                class="inp below"
                id="memory-compact-custom"
                name="s[memory][compact_custom]"
                value={@memory["compact_at"]}
                min="1000"
                step="1000"
                aria-label="Tokens before compacting"
                phx-debounce="blur"
              />
            </div>
            <div class="f">
              <label for="memory-keep">Keep word for word</label>
              <select class="sel" id="memory-keep" name="s[memory][keep_recent]">
                <.options
                  options={keep_options(@memory["keep_recent"])}
                  selected={Integer.to_string(@memory["keep_recent"])}
                />
              </select>
            </div>
          </div>
          <p class="hint">
            Compacting replaces older messages with a summary, and saves anything worth keeping to memory first. If your model's limit is lower than this, it compacts when the model says it's full.
          </p>
          <details id="compact-details" phx-mounted={JS.ignore_attributes("open")}>
            <summary>Edit the compaction instructions</summary>
            <div class="f">
              <textarea
                class="inp"
                id="memory-prompt"
                name="s[memory][compact_prompt]"
                aria-label="Compaction instructions"
                phx-debounce="blur"
              >{@memory["compact_prompt"]}</textarea>
            </div>
          </details>
        </form>

        <%!-- Web search. Every form and button here needs phx-target: AppLive
        has no handler for these events. --%>
        <div class="st" id="st-search">
          <div class="st-h">
            <h3>Web search</h3><span>Tavily first, then Brave Search</span>
          </div>
          <form id="web-search-form" phx-change="save" phx-target={@myself}>
            <.toggle
              id="web-search-enabled"
              name="s[search][enabled]"
              checked={@search["enabled"]}
              label="Let iexcat search the web"
              hint="Ask it to look something up and keep talking. Each answer comes later, when nobody is speaking. Your Brain model needs tool calling for this."
            />
          </form>
          <div class="keyrow">
            <b>Tavily</b>
            <div>
              <%= if @tavily_host do %>
                <div class="tv-server">
                  <.icon name="hero-server-micro" class="size-4" />
                  <p id="tavily-host">{@tavily_host}</p>
                  <button
                    type="button"
                    id="tavily-change"
                    class="link-btn"
                    phx-click="change_tavily"
                    phx-target={@myself}
                  >
                    Change server
                  </button>
                </div>
              <% else %>
                <%!-- The fields carry a token, so their names say so, without
                brackets (the log filter), they render no value and only Save
                sends them. --%>
                <.form
                  for={%{}}
                  id="tavily-paste-form"
                  class="tv-paste"
                  method="post"
                  autocomplete="off"
                  phx-auto-recover="ignore"
                  phx-submit="save_tavily_paste"
                  phx-target={@myself}
                >
                  <textarea
                    id="tavily-paste-input"
                    name="config_token"
                    class="inp"
                    rows="6"
                    phx-hook="ApiKey"
                    phx-update="ignore"
                    placeholder={@tavily_example}
                    data-placeholder={@tavily_example}
                    aria-label="The tavily entry from ~/.claude.json"
                    aria-describedby="tavily-paste-hint"
                    autocomplete="off"
                    autocapitalize="off"
                    spellcheck="false"
                    data-1p-ignore="true"
                    data-lpignore="true"
                    data-bwignore="true"
                    required
                  ></textarea>
                  <div class="tv-actions">
                    <p class="hint" id="tavily-paste-hint">
                      Copy the tavily entry from ~/.claude.json, where Claude Code keeps it. Only its URL and token are kept.
                    </p>
                    <button type="submit" id="tavily-paste-save" class="btn">Save</button>
                  </div>
                </.form>
                <p
                  :if={@key_notes[{"tavily", "paste"}]}
                  id="tavily-paste-note"
                  class="status err"
                  role="alert"
                >
                  <i></i>{@key_notes[{"tavily", "paste"}]}
                </p>
                <details id="tavily-manual" phx-mounted={JS.ignore_attributes("open")}>
                  <summary>Enter the URL and token instead</summary>
                  <.form
                    for={%{}}
                    id="tavily-manual-form"
                    class="tv-manual"
                    method="post"
                    autocomplete="off"
                    phx-auto-recover="ignore"
                    phx-submit="save_tavily_manual"
                    phx-target={@myself}
                  >
                    <div class="f">
                      <label for="tavily-url-input">Server URL</label>
                      <.input
                        type="text"
                        name="url_token"
                        id="tavily-url-input"
                        value=""
                        class="inp"
                        phx-hook="ApiKey"
                        phx-update="ignore"
                        placeholder="https://…/mcp"
                        data-placeholder="https://…/mcp"
                        inputmode="url"
                        autocomplete="off"
                        autocapitalize="off"
                        spellcheck="false"
                        data-1p-ignore="true"
                        data-lpignore="true"
                        data-bwignore="true"
                        required
                      />
                    </div>
                    <div class="f">
                      <label for="tavily-token-input">Token</label>
                      <div class="key-form">
                        <.input
                          type="password"
                          name="api_key"
                          id="tavily-token-input"
                          value=""
                          class="inp"
                          phx-hook="ApiKey"
                          phx-update="ignore"
                          placeholder="Paste your token"
                          data-placeholder="Paste your token"
                          autocomplete="off"
                          spellcheck="false"
                          data-1p-ignore="true"
                          data-lpignore="true"
                          data-bwignore="true"
                          required
                        />
                        <button type="submit" id="tavily-manual-save" class="btn">Save</button>
                      </div>
                    </div>
                  </.form>
                  <p
                    :if={@key_notes[{"tavily", "manual"}]}
                    id="tavily-manual-note"
                    class="status err"
                    role="alert"
                  >
                    <i></i>{@key_notes[{"tavily", "manual"}]}
                  </p>
                </details>
              <% end %>
              <%!-- The server's tokens. Without a server, the ones "Change
              server" kept, below the forms, so they can be removed. --%>
              <div
                :if={@tavily_host || @keys["tavily"].keys != []}
                class={[!@tavily_host && "tv-kept"]}
              >
                <p :if={!@tavily_host} class="hint" id="tavily-kept-hint">
                  Your saved tokens stay. A new one goes to the top.
                </p>
                <.key_list
                  name="tavily"
                  label="Tavily"
                  noun={noun("tavily")}
                  list={@keys["tavily"]}
                  statuses={@statuses["tavily"]}
                  notes={@key_notes}
                  placeholder="Paste your token"
                  myself={@myself}
                />
              </div>
            </div>
          </div>
          <div class="keyrow">
            <b>Brave Search</b>
            <div>
              <.key_list
                name="brave"
                label="Brave Search"
                list={@keys["brave"]}
                statuses={@statuses["brave"]}
                notes={@key_notes}
                placeholder="Paste your key"
                myself={@myself}
              />
            </div>
          </div>
          <p class="hint">
            Tavily runs through your MCP server; Brave Search is tried when it fails. Checking a Brave key costs one search, so a key that works isn't checked again for 6 hours.
          </p>
        </div>

        <%!-- Access --%>
        <div class="st" id="st-access">
          <div class="st-h">
            <h3>Access</h3><span id="server-address">{@host}</span>
          </div>
          <div class="f btns">
            <button
              type="button"
              class="btn"
              id="show-password-form"
              phx-click="toggle_password"
              phx-target={@myself}
              aria-expanded={to_string(@password_open)}
            >
              Change password
            </button>
            <button
              type="button"
              class="btn"
              id="sign-out-others"
              phx-click="sign_out_others"
              phx-target={@myself}
            >
              Sign out of other devices
            </button>
          </div>
          <form
            :if={@password_open}
            id="password-form"
            method="post"
            phx-auto-recover="ignore"
            phx-submit="change_password"
            phx-target={@myself}
          >
            <div class="f">
              <label for="current-password">Current password</label>
              <input
                type="password"
                class="inp"
                id="current-password"
                name="current_password"
                autocomplete="current-password"
              />
            </div>
            <div class="two">
              <div class="f">
                <label for="new-password">New password</label>
                <input
                  type="password"
                  class="inp"
                  id="new-password"
                  name="new_password"
                  autocomplete="new-password"
                />
              </div>
              <div class="f">
                <label for="repeat-password">Repeat the new password</label>
                <input
                  type="password"
                  class="inp"
                  id="repeat-password"
                  name="repeat_password"
                  autocomplete="new-password"
                />
              </div>
            </div>
            <div class="f"><button type="submit" class="btn">Save the new password</button></div>
          </form>
          <.status
            :if={@password_status}
            id="password-status"
            line={{if(elem(@password_status, 0) == :err, do: "err"), elem(@password_status, 1)}}
          />
          <.form
            for={%{}}
            id="renew-form"
            action={~p"/login/renew"}
            phx-trigger-action={@renew_token != nil}
            hidden
          >
            <input type="hidden" name="token" value={@renew_token} />
          </.form>
        </div>

        <%!-- Look --%>
        <form class="st" id="look-form" phx-change="save" phx-target={@myself}>
          <div class="st-h">
            <h3>Look</h3>
          </div>
          <.toggle
            id="look-playful"
            name="s[look][playful]"
            checked={@look["playful"]}
            label="Playful thinking lines"
            hint={@playful_hint}
          />
        </form>
      </div>
    </section>
    """
  end

  attr :url, :string, default: nil
  attr :name, :string, required: true

  defp play(assigns) do
    ~H"""
    <button
      :if={@url}
      type="button"
      class="play"
      data-preview={@url}
      aria-label={"Preview #{@name}"}
      aria-pressed="false"
    >
      <svg viewBox="0 0 12 12" fill="currentColor" aria-hidden="true">
        <path class="i-play" d="M3 1.5v9l7.5-4.5z" />
        <g class="i-pause">
          <rect x="2.5" y="2" width="2.5" height="8" /><rect
            x="7"
            y="2"
            width="2.5"
            height="8"
          />
        </g>
      </svg>
    </button>
    <span :if={!@url}></span>
    """
  end

  defp ears_hint(provider), do: @ears_hints[provider]
end
