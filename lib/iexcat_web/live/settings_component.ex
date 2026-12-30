defmodule IexcatWeb.SettingsComponent do
  @moduledoc """
  The Settings panel: a full-height panel at 1024 px and wider, a page below
  that. Sections, order, controls and copy follow the "Settings" mockup:
  Provider keys, Ears, Turn detection, Brain, Answers, Mouth, Memory and long
  conversations, Web search, Access, Look. A click beside the panel closes it.

  The Brain section shows one of the saved providers at a time (`brain_view`).
  Its fields are named by that provider's id, which is also its keys' name.

  Preferences save through `phx-change`. Credentials require an explicit
  submission. Saved keys are validated straight away; only masked hints are rendered.
  Each provider keeps up to six keys, tried from the top (`Iexcat.Keys`).
  Every saved key is a bar with its own check line; the KeyOrder hook
  (assets/js/key_order.js) reorders them by drag or arrow keys.
  Model and voice lists come from `Iexcat.Catalog` through `start_async`, so
  the panel opens at once and fills in. Voice previews play the voice's
  `preview_url` in the browser; nothing is synthesised.

  Web search's Tavily server is pasted from `~/.claude.json`
  (`Iexcat.Mcp.Paste`). Its tokens, and Brave Search's keys, are key bars
  like the others.
  """
  use IexcatWeb, :live_component

  alias Iexcat.{Auth, Brain, Catalog, Clock, Keys, Mcp, ProviderError, Settings}
  alias Iexcat.Mcp.Paste
  alias Iexcat.Providers.{Cohere, ElevenLabs, Groq}

  import Iexcat.Settings, only: [secret_name: 1]

  # The keys with a row of their own. The Brain providers have theirs.
  @key_names ~w(groq elevenlabs cohere tavily brave)
  @max_keys 6
  @custom "__custom__"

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
    {["answers", "length"], {:one_of, Enum.map(Settings.lengths(), &elem(&1, 0))}},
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
    {["clock", "time_zone"], :time_zone},
    {["look", "playful"], :bool}
  ]

  # The same for each Brain provider, under its id.
  @brain_fields [
    {"name", :trim},
    {"format", {:one_of, Enum.map(@formats, &elem(&1, 0))}},
    {"base_url", :trim},
    {"effort", :effort},
    {"backup_model", :trim}
  ]

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded: false,
       time_zones: Clock.zones(),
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
       brain_view: nil,
       brain_refreshing: false,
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
  def update(%{refresh_key: name}, socket),
    do: {:ok, socket |> assign(brain_test: nil) |> refresh_keys() |> recheck(name)}

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns.loaded do
      {:ok, keep_brain_view(socket)}
    else
      {:ok,
       socket
       |> assign(loaded: true)
       |> show_brain(nil)
       |> check_key("groq")
       |> check_key("elevenlabs")
       |> check_key("cohere")
       |> check_key("tavily")
       |> check_key("brave")
       |> check_groq_mouth()}
    end
  end

  ## Events

  @impl true
  def handle_event(
        "save_key",
        %{"intent" => "save_key", "provider" => name, "api_key" => raw} = params,
        socket
      )
      when secret_name(name) and is_binary(raw) and not is_map_key(params, "_target") do
    value = String.trim(raw)

    socket =
      socket
      |> push_event("clear-api-key", %{id: "#{name}-key-input"})
      |> put_note(name, nil)

    cond do
      value == "" or String.contains?(value, "••••") ->
        {:noreply, socket}

      Auth.verify_password(value) or (raw != value and Auth.verify_password(raw)) ->
        note = "Use a provider #{noun(name)}, not your sign-in password."
        {:noreply, put_note(socket, name, note)}

      # No header can carry it, so each check would say it was rejected.
      name in ~w(tavily brave) and not Mcp.sendable?(value) ->
        note = "Enter only the #{noun(name)}, without \"Bearer\" or spaces."
        {:noreply, put_note(socket, name, note)}

      true ->
        {:noreply, save_credential(socket, name, value)}
    end
  end

  # Old tabs can still send change events without a submit button.
  def handle_event("save_key", _params, socket), do: {:noreply, socket}

  # The id names the key, not its place, so a list that changed since this page
  # showed it (an earlier Remove still unanswered, a reorder, another device)
  # loses the key that was clicked and no other.
  def handle_event("remove_key", %{"provider" => name, "id" => id}, socket)
      when secret_name(name) and is_binary(id) do
    :ok = Settings.delete_key(name, id)
    socket = socket |> put_note(name, nil) |> keys_saved()

    {:noreply, if(name == "groq", do: check_groq_mouth(socket), else: socket)}
  end

  # From the KeyOrder hook, which has already moved the bars. Statuses follow
  # the keys by id.
  def handle_event("reorder_keys", %{"provider" => name, "ids" => ids}, socket)
      when secret_name(name) and is_list(ids) do
    :ok = Settings.reorder_keys(name, ids)
    {:noreply, keys_saved(socket)}
  end

  # The Tavily server, pasted from ~/.claude.json. This event carries the
  # paste, and a crash would log it. Phoenix filters it there because the
  # field's name contains "token"; a nested name's brackets are URL-encoded,
  # so the filter wouldn't find "token=" in one.
  def handle_event("save_tavily_paste", %{"config_token" => raw}, socket) when is_binary(raw) do
    socket = push_event(socket, "clear-api-key", %{id: "tavily-paste-input"})

    with {:ok, %{url: url, token: token}} <- Paste.parse(raw),
         :ok <- not_password(token),
         :ok <- first_token(token) do
      :ok = Settings.put(["search", "tavily_url"], url)

      {:noreply,
       socket
       |> put_note("tavily_paste", nil)
       |> keys_saved()
       |> recheck("tavily")
       |> after_save([["search", "tavily_url"]])}
    else
      {:error, message} -> {:noreply, put_note(socket, "tavily_paste", message)}
    end
  end

  def handle_event("save_tavily_paste", _params, socket), do: {:noreply, socket}

  # Keeps the tokens, so they can be removed or used with the next server.
  # A check still running against the old server is cancelled, so its
  # lines can't land on the kept tokens.
  def handle_event("change_tavily", _params, socket) do
    :ok = Settings.put(["search", "tavily_url"], nil)

    {:noreply,
     socket
     |> cancel_async(:tavily)
     |> put_note("tavily_paste", nil)
     |> recheck("tavily")
     |> after_save([["search", "tavily_url"]])}
  end

  def handle_event("save", %{"s" => %{} = params}, socket) do
    current = Settings.get()
    {special, socket} = special_changes(params, current, socket)

    changes =
      for {path, type} <- @fields ++ brain_fields(current),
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
    path = [socket.assigns.brain_view, "base_url"]
    :ok = Settings.put(path, url)
    {:noreply, after_save(socket, [path])}
  end

  def handle_event("pick_brain", %{"id" => id}, %{assigns: %{brain_view: id}} = socket),
    do: {:noreply, socket}

  def handle_event("pick_brain", %{"id" => id}, socket), do: {:noreply, show_brain(socket, id)}

  def handle_event("add_brain", _params, socket) do
    {:ok, id} = Settings.add_brain()
    {:noreply, socket |> after_save([["brains"]]) |> show_brain(id)}
  end

  def handle_event("default_brain", %{"id" => id}, socket) do
    :ok = Settings.put(["brain_id"], id)
    {:noreply, after_save(socket, [["brain_id"]])}
  end

  # The button names its provider, so a page that another device has moved to a
  # different one can't remove that one instead.
  def handle_event("remove_brain", %{"id" => id}, socket) do
    # {:error, :last} when the others were removed on another device meanwhile.
    _ = Settings.delete_brain(id)
    {:noreply, after_save(socket, [["brains"]])}
  end

  def handle_event("refresh_brain_models", _params, socket) do
    :ok = Catalog.refresh(:brain_models)
    {:noreply, socket |> assign(brain_refreshing: true) |> load_brain_models()}
  end

  def handle_event("check_groq_speech", _params, socket) do
    {:noreply, check_groq_mouth(socket, :recheck)}
  end

  def handle_event("test_brain", _params, socket) do
    brain = Settings.brain(Settings.get(), socket.assigns.brain_view)
    config = Brain.config(brain)

    # The backup model is asked as a reply asks it: with its own effort.
    models = [{brain["model"], brain["effort"]}, {Settings.backup_model(brain), nil}]

    {:noreply,
     socket
     |> assign(brain_test: :testing)
     |> start_async({:brain_test, brain["id"]}, fn ->
       for {model, effort} <- models, model do
         {model, Brain.test_connection(%{config | model: model}, effort)}
       end
     end)}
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
  # Once: a second click would sign this device out too.
  def handle_event("sign_out_others", _params, %{assigns: %{renew_token: nil}} = socket) do
    :ok = Auth.rotate_generation()
    token = Phoenix.Token.sign(IexcatWeb.Endpoint, "renew", Auth.generation())
    {:noreply, assign(socket, renew_token: token)}
  end

  def handle_event("sign_out_others", _params, socket), do: {:noreply, socket}

  ## Async results

  # A model list or a test of a provider no longer shown changes nothing.
  @impl true
  def handle_async({_, id}, _result, %{assigns: %{brain_view: shown}} = socket)
      when id != shown,
      do: {:noreply, socket}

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

  def handle_async({:brain_models, id}, {:ok, {result, checks}}, socket) do
    socket = socket |> assign(brain_refreshing: false) |> put_checks(id, checks, &groq_line/1)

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

  def handle_async({:brain_test, _id}, {:ok, results}, socket) do
    failed =
      for {model, {:error, e}} <- results,
          do: if(match?([_], results), do: "", else: "#{model}: ") <> ProviderError.message(e)

    works =
      for {model, {:ok, %{first_token_ms: ms, tools: tools}}} <- results do
        tools_text = if tools, do: ", and tool calling works", else: ""
        "#{model} started replying in #{ms} ms#{tools_text}."
      end

    status =
      if failed == [],
        do: {:ok, Enum.join(["Connected." | works], " ")},
        else: {:err, Enum.join(failed ++ works, " ")}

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

       {:brain_test, _id} ->
         assign(socket, brain_test: {:err, line})

       :groq_mouth ->
         assign(socket, groq_speech: {:err, line})

       {:brain_models, id} ->
         socket
         |> assign(brain_models: nil, brain_models_error: line, brain_refreshing: false)
         |> check_failed(id, line)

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
  # instead of sending its key to another provider.
  defp check_all(name, keys) do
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

  # Each check is a search, and Brave's low plans allow about one a second.
  defp brave_checks([first | rest]) do
    result = Catalog.brave_check(first)

    results =
      for key <- rest do
        Process.sleep(1_100)
        Catalog.brave_check(key)
      end

    [result | results]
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

  # Shows the Brain provider `id`, or the default one, and drops what was
  # loaded for the one shown before.
  defp show_brain(socket, id) do
    socket
    |> assign(
      brain_view: Settings.brain(socket.assigns.settings, id)["id"],
      brain_refreshing: false,
      brain_models: nil,
      brain_models_error: nil,
      brain_suggested: nil,
      brain_custom: false,
      brain_test: nil
    )
    |> refresh_keys()
    |> load_brain_models()
  end

  # The provider shown may be gone: removed here, or on another device.
  defp keep_brain_view(%{assigns: %{brain_view: id, settings: settings}} = socket) do
    if id in Settings.brain_ids(settings), do: socket, else: show_brain(socket, nil)
  end

  # Each key's own check runs first, so the list (which rotates through the
  # keys) is mostly read back from the cache.
  defp load_brain_models(socket) do
    brain = Settings.brain(Settings.get(), socket.assigns.brain_view)
    id = brain["id"]
    keys = Settings.keys(id)

    if String.trim(brain["base_url"] || "") == "" do
      socket
      |> assign(brain_models: nil, brain_models_error: nil, brain_suggested: nil)
      |> assign(brain_refreshing: false)
      |> put_statuses(id, %{})
    else
      socket
      |> put_statuses(id, Map.new(keys, &{Settings.key_id(&1), :checking}))
      |> start_async({:brain_models, id}, fn ->
        checks = Enum.map(keys, &{Settings.key_id(&1), Catalog.brain_models(brain, &1)})
        {Catalog.brain_models(brain), checks}
      end)
    end
  end

  defp recheck(socket, "groq"), do: socket |> check_key("groq") |> check_groq_mouth()
  defp recheck(socket, name) when name in @key_names, do: check_key(socket, name)

  # A Brain provider's keys: only the one shown is checked.
  defp recheck(socket, id) do
    if id == socket.assigns.brain_view, do: load_brain_models(socket), else: socket
  end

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

  # The form names a provider by its id, so a change always lands on the
  # provider it was made in, also when LiveView sends it again after a reconnect.
  defp brain_fields(settings) do
    for id <- Settings.brain_ids(settings), {key, type} <- @brain_fields, do: {[id, key], type}
  end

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
    id = Enum.find(Settings.brain_ids(current), &is_map_key(params, &1))
    selected = dig(params, [id, "model"])
    typed = params |> dig([id, "custom_model"]) |> trimmed()

    {model, socket} =
      cond do
        selected == @custom -> {typed, assign(socket, brain_custom: true)}
        is_binary(selected) and selected != "" -> {selected, assign(socket, brain_custom: false)}
        true -> {typed, socket}
      end

    if model not in [nil, "", get_in(current, [id, "model"])],
      do: {[{[id, "model"], model}], socket},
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
      |> keep_brain_view()
      |> saved()

    view = socket.assigns.brain_view

    socket =
      if Enum.any?(paths, &match?([^view | _], &1)),
        do: assign(socket, brain_test: nil),
        else: socket

    socket =
      if touched?.([[view, "format"], [view, "base_url"]]),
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

  defp cast(:time_zone, value), do: cast({:one_of, Clock.zones()}, value)
  defp cast(:effort, ""), do: {:ok, nil}

  defp cast(:effort, value),
    do: cast({:one_of, Enum.map(Settings.efforts(), &elem(&1, 0))}, value)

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

  # Notes by provider, plus "tavily_paste" for the server's paste box.
  defp put_note(socket, name, note),
    do: update(socket, :key_notes, &Map.put(&1, name, note))

  defp save_credential(socket, name, value) do
    case Settings.add_key(name, value) do
      :ok ->
        socket |> assign(brain_test: nil) |> keys_saved() |> recheck(name)

      {:error, :duplicate} ->
        put_note(socket, name, "That #{noun(name)} is already saved.")

      {:error, :too_many} ->
        put_note(socket, name, "You can keep up to #{@max_keys} #{noun(name)}s.")
    end
  end

  # What a provider's notes and key list call its keys: Tavily's are tokens.
  defp noun("tavily"), do: "token"
  defp noun(_name), do: "key"

  defp not_password(token) do
    if Auth.verify_password(token),
      do: {:error, "Use your Tavily token, not your sign-in password."},
      else: :ok
  end

  defp first_token(token) do
    case Settings.add_key("tavily", token, first: true) do
      :ok ->
        :ok

      {:error, :too_many} ->
        {:error, "You can keep up to #{@max_keys} Tavily tokens. Remove one, then try again."}
    end
  end

  defp keys_saved(socket), do: socket |> refresh_keys() |> saved()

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

  # The saved keys (Settings.key_list/1) of every row and of the Brain provider
  # shown, marking the one that last worked.
  defp refresh_keys(socket) do
    keys =
      Map.new([socket.assigns.brain_view | @key_names], fn name ->
        in_use = Keys.in_use(name, Settings.keys(name))
        list = Enum.with_index(Settings.key_list(name), &Map.put(&1, :in_use, &2 == in_use))
        {name, list}
      end)

    assign(socket, keys: keys)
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
  attr :label, :string, required: true
  attr :list, :list, required: true, doc: "from refresh_keys/1"
  attr :statuses, :map, required: true, doc: "check results by key id"
  attr :notes, :map, required: true
  attr :placeholder, :string, required: true, doc: "for the first key"
  attr :noun, :string, default: "key", doc: ~s(what the provider calls a key, as in "token")
  attr :empty_status, :boolean, default: true
  attr :myself, :any, required: true

  # A provider's saved keys, one bar each, tried from the top, and the form
  # that adds one.
  defp key_list(assigns) do
    bars =
      for {key, i} <- Enum.with_index(assigns.list) do
        {class, text} = key_line(assigns.statuses[key.id])
        ending = String.slice(key.masked, -4, 4)
        Map.merge(key, %{pos: i, ending: ending, class: class, text: text})
      end

    %{name: name, label: label, noun: noun} = assigns

    assigns =
      assign(assigns,
        bars: bars,
        count: length(bars),
        max: @max_keys,
        form: to_form(%{"provider" => name, "api_key" => ""}),
        field_label: if(noun == "key", do: "#{label} API key", else: "#{label} #{noun}"),
        placeholder: if(bars == [], do: assigns.placeholder, else: "Add another #{noun}")
      )

    ~H"""
    <%= if @count > 0 do %>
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
        aria-label={"#{@label} #{@noun}s, tried from the top"}
      >
        <li
          :for={bar <- @bars}
          :key={bar.id}
          id={"#{@name}-key-#{bar.id}"}
          class="kbar"
          data-key={bar.id}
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
    <% end %>
    <.form
      :if={@count < @max}
      for={@form}
      id={"#{@name}-key-form"}
      class={["key-form", @count > 0 && "bk-add"]}
      method="post"
      autocomplete="off"
      phx-auto-recover="ignore"
      phx-submit="save_key"
      phx-target={@myself}
    >
      <.input type="hidden" id={"#{@name}-key-provider"} field={@form[:provider]} />
      <.input
        type="password"
        field={@form[:api_key]}
        id={"#{@name}-key-input"}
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
        id={"#{@name}-key-save"}
        name="intent"
        value="save_key"
        class="btn"
        aria-label={"#{if @count > 0, do: "Add", else: "Save"} #{@field_label}"}
      >
        {if @count > 0, do: "Add", else: "Save"}
      </button>
    </.form>
    <p :if={@notes[@name]} id={"#{@name}-key-note"} class="status err" role="alert">
      <i></i>{@notes[@name]}
    </p>
    <.status
      :if={@count == 0 and @empty_status}
      id={"#{@name}-key-status"}
      line={{"off", "Paste your #{@noun} and choose Save."}}
    />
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
    brain = Settings.brain(s, assigns.brain_view)

    brain_custom? =
      assigns.brain_custom or assigns.brain_models == nil or
        (brain["model"] != "" and brain["model"] not in assigns.brain_models)

    tavily_url = s["search"]["tavily_url"]

    assigns =
      assign(assigns,
        ears: s["ears"],
        turn: s["turn"],
        brain: brain,
        brains: Enum.map(Settings.brain_ids(s), &Settings.brain(s, &1)),
        default_brain: Settings.brain(s)["id"],
        answer_length: s["answers"]["length"],
        lengths: Settings.lengths(),
        mouth: mouth,
        memory: s["memory"],
        search: s["search"],
        # Only the host: a URL can carry a key.
        tavily_host:
          if(trimmed(tavily_url) in [nil, ""], do: nil, else: URI.parse(tavily_url).host || ""),
        tavily_example: @tavily_example,
        look: s["look"],
        time_zone: s["clock"]["time_zone"] || "UTC",
        brain_custom?: brain_custom?,
        compact_custom?:
          assigns.compact_custom or s["memory"]["compact_at"] not in @compact_presets,
        mine: filter_voices(assigns.voices || [], assigns.voice_query),
        hint: premade_hint(assigns.voices, mouth["voice_id"]),
        ears_providers: @ears_providers,
        mouth_providers: @mouth_providers,
        formats: @formats,
        efforts: Settings.efforts(),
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
            Keys are encrypted on your server and shared across signed-in devices. Ears and Mouth share these keys; Cohere only does Ears, since it has no text to speech. Each Brain provider has its own keys below. If a key is rejected or runs out, the next one is tried.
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
        <form
          class="st"
          id="ears-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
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
        <form
          class="st"
          id="turn-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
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
          <div id="brain-list" class="chips" role="group" aria-label="Brain providers">
            <button
              :for={b <- @brains}
              type="button"
              class="chip"
              id={"brain-pick-#{b["id"]}"}
              aria-pressed={to_string(b["id"] == @brain["id"])}
              phx-click="pick_brain"
              phx-value-id={b["id"]}
              phx-target={@myself}
            >
              <span>{b["label"]}</span>
              <small :if={b["id"] == @default_brain}>Default</small>
            </button>
            <button
              type="button"
              class="chip add"
              id="brain-add"
              phx-click="add_brain"
              phx-target={@myself}
            >
              Add provider
            </button>
          </div>
          <form id="brain-form" phx-change="save" phx-auto-recover="ignore" phx-target={@myself}>
            <div class="f">
              <label for="brain-name">Name</label>
              <input
                class="inp"
                id="brain-name"
                name={"s[#{@brain["id"]}][name]"}
                value={@brain["name"]}
                placeholder={@brain["label"]}
                autocomplete="off"
                phx-debounce="blur"
              />
            </div>
            <%!-- New radios for each provider: renaming checked ones in place unchecks them. --%>
            <div class="f" id={"brain-format-#{@brain["id"]}"}>
              <div class="lb">API format</div>
              <.seg
                name={"s[#{@brain["id"]}][format]"}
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
                name={"s[#{@brain["id"]}][base_url]"}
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
              <label :if={@keys[@brain["id"]] == []} for={"#{@brain["id"]}-key-input"}>API key</label>
              <div :if={@keys[@brain["id"]] != []} class="lb">API keys</div>
              <.key_list
                name={@brain["id"]}
                label="Brain"
                list={@keys[@brain["id"]]}
                statuses={@statuses[@brain["id"]]}
                notes={@key_notes}
                placeholder="Not needed for some local servers"
                empty_status={false}
                myself={@myself}
              />
            </div>
            <form
              class="f"
              id="brain-model-form"
              phx-change="save"
              phx-auto-recover="ignore"
              phx-target={@myself}
            >
              <div class="lb with-link">
                <label for={if @brain_models, do: "brain-model", else: "brain-custom-model"}>
                  Model
                </label>
                <button
                  :if={@brain["base_url"] not in [nil, ""]}
                  type="button"
                  class="link-btn"
                  id="brain-refresh"
                  phx-click="refresh_brain_models"
                  phx-target={@myself}
                  disabled={@brain_refreshing}
                >
                  {if @brain_refreshing, do: "Refreshing…", else: "Refresh list"}
                </button>
              </div>
              <select
                :if={@brain_models}
                class="sel"
                id="brain-model"
                name={"s[#{@brain["id"]}][model]"}
              >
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
                name={"s[#{@brain["id"]}][custom_model]"}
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
            <form
              class="f"
              id="brain-effort-form"
              phx-change="save"
              phx-auto-recover="ignore"
              phx-target={@myself}
            >
              <label for="brain-effort">Thinking effort</label>
              <select class="sel" id="brain-effort" name={"s[#{@brain["id"]}][effort]"}>
                <.options options={@efforts} selected={@brain["effort"] || ""} />
              </select>
            </form>
            <form
              class="f"
              id="brain-backup-form"
              phx-change="save"
              phx-auto-recover="ignore"
              phx-target={@myself}
            >
              <label for="brain-backup">Backup model</label>
              <select
                :if={@brain_models}
                class="sel"
                id="brain-backup"
                name={"s[#{@brain["id"]}][backup_model]"}
              >
                <option value="">None</option>
                <.options
                  options={
                    (@brain_models -- [@brain["model"]])
                    |> Enum.map(&{&1, &1})
                    |> with_current(Settings.backup_model(@brain))
                  }
                  selected={Settings.backup_model(@brain)}
                />
              </select>
              <input
                :if={!@brain_models}
                class="inp"
                id="brain-backup"
                name={"s[#{@brain["id"]}][backup_model]"}
                value={@brain["backup_model"]}
                placeholder="None"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="blur"
              />
            </form>
          </div>
          <p class="hint" id="brain-backup-hint">
            The backup model takes over when the model fails, or hasn't started to answer after 4 seconds, thinking included. With files attached it gets 30 seconds.
          </p>
          <div class="f">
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
          <.status id="brain-test-status" line={test_line(@brain_test)} />
          <div :if={length(@brains) > 1} class="f btns">
            <button
              :if={@brain["id"] != @default_brain}
              type="button"
              class="btn"
              id="brain-default"
              phx-click="default_brain"
              phx-value-id={@brain["id"]}
              phx-target={@myself}
            >
              Make default
            </button>
            <button
              type="button"
              class="link-btn"
              id="brain-remove"
              phx-click="remove_brain"
              phx-value-id={@brain["id"]}
              phx-target={@myself}
              data-confirm={"Remove #{@brain["label"]} and its saved keys?"}
            >
              Remove provider
            </button>
          </div>
          <p class="hint" id="brain-hint">
            The model list comes from the endpoint. If it doesn't offer one, type the model ID. Higher thinking effort means longer pauses before replies. A conversation can pick its own provider, model and effort in the menu.
          </p>
        </div>

        <%!-- Answers --%>
        <form
          class="st"
          id="answers-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <div class="st-h">
            <h3>Answers</h3><span>How long replies are</span>
          </div>
          <div class="f">
            <.seg
              name="s[answers][length]"
              value={@answer_length}
              options={@lengths}
              label="Answer length"
            />
          </div>
          <p class="hint" id="answers-hint">
            Spoken, a short answer takes about 10 seconds, a medium one half a minute and a long one a minute and a half. A conversation can pick its own length in the menu.
          </p>
        </form>

        <%!-- Mouth --%>
        <div class="st" id="st-mouth">
          <div class="st-h">
            <h3>Mouth</h3><span>Turns replies into speech</span>
          </div>
          <form id="mouth-form" phx-change="save" phx-auto-recover="ignore" phx-target={@myself}>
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
              <div class="voices" id="voices" phx-hook="VoicePreview" data-speaker={@speaker}>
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
                    <% @keys["elevenlabs"] == [] -> %>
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
            </div>
            <p :if={@voice_note} class={["status", note_class(@voice_note)]} id="voice-picker-note">
              <i></i>{elem(@voice_note, 1)}
            </p>
            <p :if={!@voice_note && @hint} class="hint" id="voice-picker-note">{@hint}</p>
            <form id="tune-form" phx-change="save" phx-auto-recover="ignore" phx-target={@myself}>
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
            <form
              id="groq-mouth-form"
              phx-change="save"
              phx-auto-recover="ignore"
              phx-target={@myself}
            >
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
                <%= if @keys["elevenlabs"] != [] do %>
                  If all Groq keys are blocked by pending terms, replies use your ElevenLabs voice and credits. If neither can speak, replies appear as text.
                <% else %>
                  If Groq requires terms acceptance, replies appear as text. Add an ElevenLabs key to use its voice and credits as a fallback.
                <% end %>
              </p>
            </form>
          <% end %>
        </div>

        <%!-- Memory and long conversations --%>
        <form
          class="st"
          id="memory-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <div class="st-h">
            <h3>Memory and long conversations</h3>
          </div>
          <.toggle
            id="memory-enabled"
            name="s[memory][enabled]"
            checked={@memory["enabled"]}
            label="Let the assistant save memories and edit notes"
            hint="It does this while you talk and shows a short confirmation. Your Brain model needs tool calling for this. If it doesn't support it, iexcat says so."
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
          <form id="web-search-form" phx-change="save" phx-auto-recover="ignore" phx-target={@myself}>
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
                <%!-- The paste carries a token, so the field's name says so (the
                log filter), it renders no value and only Save sends it. --%>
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
                  :if={@key_notes["tavily_paste"]}
                  id="tavily-paste-note"
                  class="status err"
                  role="alert"
                >
                  <i></i>{@key_notes["tavily_paste"]}
                </p>
              <% end %>
              <%!-- The server's tokens. Without a server, the ones "Change
              server" kept, below the paste box, so they can be removed. --%>
              <div
                :if={@tavily_host || @keys["tavily"] != []}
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

        <%!-- Date and time --%>
        <form
          class="st"
          id="clock-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <div class="st-h">
            <h3>Date and time</h3>
          </div>
          <div class="f">
            <label for="time-zone">Time zone</label>
            <select class="sel" id="time-zone" name="s[clock][time_zone]">
              <.options
                options={Enum.map(@time_zones, &{&1, String.replace(&1, "_", " ")})}
                selected={@time_zone}
              />
            </select>
          </div>
          <p class="hint" id="clock-hint">
            iexcat uses it to know the time and what "today" and "tomorrow" mean. Your first visit set it from your browser.
          </p>
        </form>

        <%!-- Look --%>
        <form
          class="st"
          id="look-form"
          phx-change="save"
          phx-auto-recover="ignore"
          phx-target={@myself}
        >
          <div class="st-h">
            <h3>Look</h3>
          </div>
          <div class="f text-size">
            <div>
              Text size<small>What you and iexcat say, on the main screen. Also in the menu.</small>
            </div>
            <.text_size id="look-text-size" size={@look["text_size"]} />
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
