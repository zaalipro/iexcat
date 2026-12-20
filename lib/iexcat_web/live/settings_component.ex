defmodule IexcatWeb.SettingsComponent do
  @moduledoc """
  The Settings panel: a full-height panel at 1024 px and wider, a page below
  that. Sections, order, controls and copy follow the "Settings" mockup:
  Provider keys, Ears, Turn detection, Brain, Mouth, Memory and long
  conversations, Access, Look.

  Preferences save through `phx-change`. Credentials require an explicit
  submission. Saved keys are validated straight away; only masked hints are rendered.
  Each key can have up to five backup keys (`Iexcat.Keys` tries them in
  turn), each with its own check line.
  Model and voice lists come from `Iexcat.Catalog` through `start_async`, so
  the panel opens at once and fills in. Voice previews play the voice's
  `preview_url` in the browser; nothing is synthesised.
  """
  use IexcatWeb, :live_component

  alias Iexcat.{Auth, Brain, Catalog, Keys, ProviderError, Settings}
  alias Iexcat.Providers.{Cohere, ElevenLabs, Groq}

  @key_names ~w(groq elevenlabs cohere brain)
  @max_backups 5
  @custom "__custom__"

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
    {["look", "playful"], :bool}
  ]

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       loaded: false,
       masked: masked(),
       key_status: %{"groq" => nil, "elevenlabs" => nil, "cohere" => nil},
       backup_status: Map.new(@key_names, &{&1, []}),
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
  def update(%{refresh_key: provider}, socket) do
    {:ok,
     socket |> assign(masked: masked(), brain_test: nil) |> refresh_backups() |> recheck(provider)}
  end

  def update(assigns, socket) do
    socket = assign(socket, assigns)

    if socket.assigns.loaded do
      {:ok, socket}
    else
      {:ok,
       socket
       |> assign(loaded: true)
       |> refresh_backups()
       |> check_key("groq")
       |> check_key("elevenlabs")
       |> check_key("cohere")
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
        {:noreply, put_note(socket, name, kind, "Use a provider key, not your sign-in password.")}

      event == "save_key" and value == Settings.get_secret(name) ->
        {:noreply, socket}

      true ->
        {:noreply, save_credential(socket, name, kind, value)}
    end
  end

  # Old tabs can still send change events without a submit button.
  def handle_event(event, _params, socket) when event in ~w(save_key add_backup),
    do: {:noreply, socket}

  def handle_event("remove_backup", %{"provider" => name, "index" => index}, socket)
      when name in @key_names do
    case Integer.parse(index) do
      {i, ""} ->
        :ok = Settings.delete_backup_key(name, i)

        socket =
          socket
          |> update(
            :backup_status,
            &Map.update!(&1, name, fn list -> List.delete_at(list, i) end)
          )
          |> put_note(name, "backup", nil)
          |> refresh_backups()
          |> saved()

        {:noreply, if(name == "groq", do: check_groq_mouth(socket), else: socket)}

      _ ->
        {:noreply, socket}
    end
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
  def handle_async(:groq, {:ok, %{main: main, backups: backups}}, socket) do
    models = Enum.find_value([main | backups], fn r -> match?({:ok, _}, r) && elem(r, 1) end)

    {:noreply,
     socket
     |> put_checks("groq", main, backups, &groq_line/1)
     |> assign(groq_models: models)}
  end

  def handle_async(:elevenlabs, {:ok, %{main: main, backups: backups, lists: lists}}, socket) do
    socket = put_checks(socket, "elevenlabs", main, backups, &elevenlabs_line/1)

    {:noreply,
     case lists do
       {:ok, %{tier: tier, models: models, voices: voices}} ->
         assign(socket, el_models: models, el_tier: tier, voices: voices, voices_error: nil)

       {:error, e} ->
         assign(socket, el_models: nil, voices: nil, voices_error: ProviderError.message(e))
     end}
  end

  def handle_async(:cohere, {:ok, %{main: main, backups: backups}}, socket),
    do: {:noreply, put_checks(socket, "cohere", main, backups, &cohere_line/1)}

  def handle_async(:brain_models, {:ok, {result, backups}}, socket) do
    socket = put_checks(socket, "brain", nil, backups, &groq_line/1)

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
       name when name in [:groq, :elevenlabs, :cohere] ->
         check_failed(socket, to_string(name), line)

       :brain_test ->
         assign(socket, brain_test: {:err, line})

       :groq_mouth ->
         assign(socket, groq_speech: {:err, line})

       :brain_models ->
         assign(socket, brain_models: nil, brain_models_error: line)

       _other ->
         assign(socket, voice_note: {:err, line})
     end}
  end

  ## Loading

  # Checks the main key and every backup on its own, so each gets its own
  # line; lists come from the first key that works.
  defp check_key(socket, name) do
    if Settings.keys(name) == [] do
      socket |> put_status(name, nil) |> put_backup_status(name, [])
    else
      socket
      |> put_status(name, if(Settings.get_secret(name), do: :checking))
      |> put_backup_status(name, Enum.map(Settings.backup_keys(name), fn _ -> :checking end))
      |> start_async(String.to_existing_atom(name), fn -> check_all(name) end)
    end
  end

  # No catch-all: a provider missing here crashes into the :exit clause
  # instead of sending its key to another provider.
  defp check_all(name) do
    check =
      case name do
        "groq" -> &Catalog.groq_models/1
        "elevenlabs" -> &Catalog.elevenlabs_user/1
        "cohere" -> &Catalog.cohere_check/1
      end

    main = Settings.get_secret(name)
    backups = Settings.backup_keys(name)
    checks = %{main: main && check.(main), backups: Enum.map(backups, check)}

    if name == "elevenlabs" do
      results = Enum.zip([main | backups], [checks.main | checks.backups])
      Map.put(checks, :lists, elevenlabs_lists(results))
    else
      checks
    end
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

  defp load_brain_models(socket) do
    backups = Settings.backup_keys("brain")

    if String.trim(Settings.get()["brain"]["base_url"] || "") == "" do
      socket
      |> assign(brain_models: nil, brain_models_error: nil, brain_suggested: nil)
      |> put_backup_status("brain", Enum.map(backups, fn _ -> nil end))
    else
      socket
      |> put_backup_status("brain", Enum.map(backups, fn _ -> :checking end))
      |> start_async(:brain_models, fn ->
        {Catalog.brain_models(), Enum.map(backups, &Catalog.brain_models/1)}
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

  defp masked, do: Map.new(@key_names, &{&1, Settings.masked_secret(&1)})

  defp shortcut_label(""), do: "Off"

  defp shortcut_label(binding) do
    binding
    |> String.split("+")
    |> Enum.map_join(" + ", &String.replace(&1, ~r/^(Key|Digit)/, ""))
  end

  defp put_status(socket, name, status),
    do: update(socket, :key_status, &Map.put(&1, name, status))

  defp put_backup_status(socket, name, statuses),
    do: update(socket, :backup_status, &Map.put(&1, name, statuses))

  defp put_note(socket, name, kind, note),
    do: update(socket, :key_notes, &Map.put(&1, {name, kind}, note))

  defp save_credential(socket, name, "key", value) do
    :ok = Settings.put_secret(name, value)

    socket
    |> assign(masked: masked(), brain_test: nil)
    |> saved()
    |> recheck(name)
  end

  defp save_credential(socket, name, "backup", value) do
    case Settings.add_backup_key(name, value) do
      :ok ->
        socket |> refresh_backups() |> saved() |> recheck(name)

      {:error, :duplicate} ->
        put_note(socket, name, "backup", "That key is already saved.")

      {:error, :too_many} ->
        put_note(socket, name, "backup", "You can keep up to #{@max_backups} backup keys.")
    end
  end

  # Turns per-key check results into status lines; nil means no main key.
  defp put_checks(socket, name, main, backups, line) do
    status = fn
      nil -> nil
      {:error, %ProviderError{} = e} -> {:error, ProviderError.message(e)}
      result -> {:ok, line.(result)}
    end

    socket = if name == "brain", do: socket, else: put_status(socket, name, status.(main))

    socket
    |> put_backup_status(name, Enum.map(backups, status))
    |> refresh_backups()
  end

  defp check_failed(socket, name, line) do
    socket
    |> put_status(name, socket.assigns.key_status[name] && {:error, line})
    |> update(
      :backup_status,
      &Map.update!(&1, name, fn list -> Enum.map(list, fn _ -> {:error, line} end) end)
    )
  end

  defp groq_line({:ok, %{ears: ears, mouth: mouth, chat: chat}}),
    do: "Works. #{length(ears) + length(mouth) + length(chat)} models found."

  defp groq_line({:ok, ids}), do: "Works. #{length(ids)} models found."
  defp groq_line({:ok, ids, _suggested}), do: "Works. #{length(ids)} models found."

  defp elevenlabs_line({:ok, user}),
    do:
      "Works. #{String.capitalize(user.tier)} plan, #{delimit(user.chars_left)} characters left this month."

  defp cohere_line({:ok, :valid}), do: "Works. Used for Ears only."

  # Masked backups, and which backup (by index) is the key in use, when it
  # isn't the main key.
  defp refresh_backups(socket) do
    assign(socket,
      backups: Map.new(@key_names, &{&1, Settings.masked_backup_keys(&1)}),
      in_use: Map.new(@key_names, &{&1, backup_in_use(&1)})
    )
  end

  defp backup_in_use(name) do
    offset = if Settings.get_secret(name), do: 1, else: 0

    case Keys.in_use(name, Settings.keys(name)) do
      i when is_integer(i) and i >= offset -> i - offset
      _ -> nil
    end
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

  defp key_line(nil), do: {"off", "Paste your key and choose Save."}
  defp key_line(:checking), do: {"off", "Checking…"}
  defp key_line({:ok, text}), do: {nil, text}
  defp key_line({:error, text}), do: {"err", text}

  defp backup_line(nil), do: {"off", "Not checked yet."}
  defp backup_line(status), do: key_line(status)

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
  attr :placeholder, :string, required: true
  attr :note, :string, default: nil
  attr :myself, :any, required: true
  attr :backup, :boolean, default: false

  defp key_form(assigns) do
    assigns =
      assign(assigns,
        form: to_form(%{"provider" => assigns.name, "api_key" => ""}),
        prefix: assigns.name <> if(assigns.backup, do: "-backup", else: "-key"),
        intent: if(assigns.backup, do: "add_backup", else: "save_key")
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
        aria-label={@label}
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
        aria-label={if @backup, do: @label, else: "Save #{@label}"}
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
  attr :masked, :list, required: true
  attr :statuses, :list, required: true
  attr :in_use, :integer, default: nil
  attr :note, :string, default: nil
  attr :can_add, :boolean, required: true
  attr :myself, :any, required: true

  defp backups(assigns) do
    assigns = assign(assigns, max: @max_backups)

    ~H"""
    <div class="backups" id={"#{@name}-backups"}>
      <div :for={{masked, i} <- Enum.with_index(@masked)} class="bk" id={"#{@name}-backup-#{i}"}>
        <div class="bk-row">
          <span class="bk-key">{masked}</span>
          <span :if={@in_use == i} class="in-use">In use</span>
          <button
            type="button"
            class="link-btn"
            phx-click="remove_backup"
            phx-value-provider={@name}
            phx-value-index={i}
            phx-target={@myself}
            aria-label={"Remove the #{@label} backup key ending in #{String.slice(masked, -4, 4)}"}
          >
            Remove
          </button>
        </div>
        <.status id={"#{@name}-backup-#{i}-status"} line={backup_line(Enum.at(@statuses, i))} />
      </div>
      <.key_form
        :if={@can_add and length(@masked) < @max}
        name={@name}
        label={"Add a backup #{@label} key"}
        placeholder="Add a backup key"
        note={@note}
        myself={@myself}
        backup
      />
    </div>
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

    assigns =
      assign(assigns,
        ears: s["ears"],
        turn: s["turn"],
        brain: brain,
        mouth: mouth,
        memory: s["memory"],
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
              <.key_form
                name={name}
                label={"#{label} API key"}
                placeholder={@masked[name] || "Paste your key"}
                note={@key_notes[{name, "key"}]}
                myself={@myself}
              />
              <.status id={"#{name}-key-status"} line={key_line(@key_status[name])} />
              <.backups
                name={name}
                label={label}
                masked={@backups[name]}
                statuses={@backup_status[name]}
                in_use={@in_use[name]}
                note={@key_notes[{name, "backup"}]}
                can_add={@masked[name] != nil}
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
              <label for="brain-key-input">API key</label>
              <.key_form
                name="brain"
                label="Brain API key"
                placeholder={@masked["brain"] || "Not needed for some local servers"}
                note={@key_notes[{"brain", "key"}]}
                myself={@myself}
              />
              <.backups
                name="brain"
                label="Brain"
                masked={@backups["brain"]}
                statuses={@backup_status["brain"]}
                in_use={@in_use["brain"]}
                note={@key_notes[{"brain", "backup"}]}
                can_add={@masked["brain"] != nil}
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
                    <% @key_status["elevenlabs"] == nil -> %>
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
                <%= if @masked["elevenlabs"] || @backups["elevenlabs"] != [] do %>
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
