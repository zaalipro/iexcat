defmodule Iexcat.Settings do
  @moduledoc "The single settings row: user settings, encrypted secrets, password hash and session generation."

  alias Iexcat.{Keys, Repo, Secrets}

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    schema "settings" do
      field :data, :map, default: %{}
      field :secrets, :map, default: %{}
      field :password_hash, :string
      field :generation, :integer, default: 0
      timestamps(type: :utc_datetime)
    end
  end

  @topic "settings"
  @secret_names ~w(groq elevenlabs cohere brain tavily brave)
  @max_keys 6

  # A Brain provider's id is its secret name too.
  @doc false
  defguard secret_name(name)
           when name in @secret_names or
                  (is_binary(name) and binary_part(name, 0, 6) == "brain_")

  @efforts [
    {"", "Model default"},
    {"low", "Low"},
    {"medium", "Medium"},
    {"high", "High"},
    {"xhigh", "Extra high"},
    {"max", "Max"}
  ]
  @lengths [{"short", "Short"}, {"medium", "Medium"}, {"long", "Long"}]
  # The conversation's text on screen, in percent.
  @text_sizes [85, 100, 115, 130, 150, 175, 200]

  @defaults %{
    "ears" => %{"provider" => "groq", "model" => "whisper-large-v3-turbo", "language" => nil},
    "turn" => %{"wait_ms" => 800, "sensitivity" => "normal", "interrupt_by_voice" => true},
    # The Brain providers' ids, each the key of its own settings, and the default one.
    "brains" => ["brain"],
    "brain_id" => "brain",
    "brain" => %{
      "name" => "",
      "format" => "openai_chat",
      "base_url" => "",
      "model" => "",
      "effort" => nil,
      "backup_model" => ""
    },
    "answers" => %{"length" => "short"},
    "mouth" => %{
      "provider" => "elevenlabs",
      "model" => "eleven_flash_v2_5",
      "voice_id" => nil,
      "voice_name" => nil,
      "speed" => 1.0,
      "stability" => 0.5,
      "similarity" => 0.75,
      "groq_model" => "canopylabs/orpheus-v1-english",
      "groq_voice" => "autumn"
    },
    "memory" => %{
      "enabled" => true,
      "compact_at" => 500_000,
      "keep_recent" => 20,
      "compact_prompt" =>
        "Summarize the conversation so far. Keep decisions, open questions, numbers and anything I asked you to remember. Drop small talk."
    },
    "search" => %{"enabled" => true, "tavily_url" => nil},
    # Set by the first browser that opens the app, then in Settings.
    "clock" => %{"time_zone" => nil},
    "look" => %{"playful" => false, "text_size" => 100},
    "panels" => %{"rail" => true, "side" => true},
    "shortcuts" => %{"hold" => "Space", "toggle" => "Alt+KeyV"},
    "devices" => %{}
  }

  @device_defaults %{"microphone" => "", "speaker" => "", "echo_hint" => false}
  @max_devices 20
  @binding ~r/\A(?:Ctrl\+)?(?:Alt\+)?(?:Shift\+)?(?:Meta\+)?(?!Unidentified|Escape|Tab|CapsLock|Control|Alt|Shift|Meta|Fn)[A-Za-z][A-Za-z0-9]*\z/

  @doc "Defaults deep-merged with stored settings."
  @spec get() :: map()
  def get, do: deep_merge(@defaults, row().data)

  @doc """
  `get/0` with the session's choices (`Iexcat.Sessions.choose/3`) laid over
  it. A choice of a removed Brain provider is ignored. Memory and search are
  off while the Brain is one that refused tools here
  (`Iexcat.Sessions.refuse_tools/2`).
  """
  @spec for_session(Iexcat.Sessions.Session.t()) :: map()
  def for_session(%{choices: choices}) do
    settings = get()
    {no_tools, choices} = Map.pop(choices, "no_tools")
    {brain, choices} = Map.pop(choices, "brain")

    choices =
      if brain && brain["id"] in brain_ids(settings),
        do: Map.merge(choices, %{"brain_id" => brain["id"], brain["id"] => brain}),
        else: choices

    settings = deep_merge(settings, choices)

    if no_tools && no_tools == Map.take(brain(settings), Map.keys(no_tools)),
      do: deep_merge(settings, Map.new(~w(memory search), &{&1, %{"enabled" => false}})),
      else: settings
  end

  @doc "The thinking efforts, as `{value, label}`. `\"\"` is stored as nil."
  @spec efforts() :: [{String.t(), String.t()}]
  def efforts, do: @efforts

  @doc "The answer lengths, as `{value, label}`."
  @spec lengths() :: [{String.t(), String.t()}]
  def lengths, do: @lengths

  @doc "The Brain providers' ids, never empty."
  @spec brain_ids(map()) :: [String.t()]
  def brain_ids(settings), do: settings["brains"] || @defaults["brains"]

  @doc """
  The Brain provider `id`, or the default one, with its `"id"` and a
  `"label"` to show: its name, else its endpoint's host.
  """
  @spec brain(map(), String.t() | nil) :: map()
  def brain(settings, id \\ nil) do
    ids = brain_ids(settings)
    id = Enum.find([id, settings["brain_id"]], hd(ids), &(&1 in ids))
    brain = Map.merge(@defaults["brain"], settings[id] || %{})
    Map.merge(brain, %{"id" => id, "label" => brain_label(brain)})
  end

  defp brain_label(%{"name" => name, "base_url" => url}) do
    Enum.find([name, URI.parse(url || "").host], "New provider", &(&1 not in [nil, ""]))
  end

  @doc "The model that takes over when `brain`'s own fails or is slow, or nil."
  @spec backup_model(map()) :: String.t() | nil
  def backup_model(%{"backup_model" => backup, "model" => model}),
    do: if(backup not in ["", model], do: backup)

  @doc "Adds a Brain provider after the others."
  @spec add_brain() :: {:ok, String.t()}
  def add_brain do
    id = "brain_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    :ok = change_data(&Map.put(&1, "brains", brain_ids(&1) ++ [id]))
    {:ok, id}
  end

  @doc """
  Removes a Brain provider with its settings and keys, unless it is the last
  one. If it was the default, the first one left becomes the default.
  """
  @spec delete_brain(String.t()) :: :ok | {:error, :last}
  def delete_brain(id) do
    write({:settings_changed}, fn row ->
      ids = brain_ids(row.data)

      cond do
        # Removed on another device meanwhile.
        id not in ids ->
          :ok

        ids == [id] ->
          {:error, :last}

        true ->
          data = row.data |> Map.delete(id) |> Map.put("brains", List.delete(ids, id))
          data = Map.put(data, "brain_id", brain(data)["id"])
          update!(row, data: data, secrets: Map.drop(row.secrets, [id, backup_name(id)]))
          :ok
      end
    end)
  end

  @doc "Stores `value` at `path` and broadcasts `{:settings_changed}` on \"settings\"."
  @spec put([String.t()], term()) :: :ok
  def put(path, value) when is_list(path) and path != [], do: put_many([{path, value}])

  def put_many([]), do: :ok

  def put_many(changes) do
    change_data(fn data ->
      Enum.reduce(changes, data, fn {path, value}, acc -> put_path(acc, path, value) end)
    end)
  end

  def toggle_panel(panel) when panel in ~w(rail side) do
    change_data(fn data ->
      open = get_in(data, ["panels", panel]) != false
      put_path(data, ["panels", panel], not open)
    end)
  end

  @doc "The sizes of the conversation's text, in percent, smallest first."
  @spec text_sizes() :: [pos_integer()]
  def text_sizes, do: @text_sizes

  @doc "Makes the conversation's text one size smaller (-1) or larger (1)."
  @spec step_text_size(-1 | 1) :: :ok
  def step_text_size(by) when by in [-1, 1] do
    change_data(fn data ->
      size = get_in(data, ["look", "text_size"]) || @defaults["look"]["text_size"]
      at = Enum.find_index(@text_sizes, &(&1 == size)) + by
      put_path(data, ["look", "text_size"], Enum.at(@text_sizes, max(at, 0), size))
    end)
  end

  def reset_shortcuts, do: put(["shortcuts"], @defaults["shortcuts"])

  def save_shortcut(action, binding)
      when action in ~w(hold toggle) and is_binary(binding) and byte_size(binding) <= 80 do
    if binding == "" or Regex.match?(@binding, binding) do
      change_data(fn data ->
        other = if action == "hold", do: "toggle", else: "hold"
        shortcuts = Map.merge(@defaults["shortcuts"], data["shortcuts"] || %{})

        if binding != "" and binding == shortcuts[other],
          do: {:error, :duplicate},
          else: put_path(data, ["shortcuts", action], binding)
      end)
    else
      {:error, :invalid}
    end
  end

  def save_shortcut(_, _), do: {:error, :invalid}

  def device(settings, id) do
    stored = settings["devices"][id] || %{}
    Map.merge(@device_defaults, Map.take(stored, Map.keys(@device_defaults)))
  end

  def save_device(id, kind, value)
      when is_binary(id) and
             ((kind in ~w(microphone speaker) and is_binary(value) and byte_size(value) <= 1024) or
                (kind == "echo_hint" and value == true)) do
    change_data(fn data ->
      devices = data["devices"] || %{}

      updated =
        Map.merge(devices[id] || %{}, %{
          kind => value,
          "updated" => System.system_time(:microsecond)
        })

      # Private browsing can issue a new device ID on every sign-in.
      recent =
        devices
        |> Map.delete(id)
        |> Enum.sort_by(fn {_, d} -> d["updated"] end, :desc)
        |> Enum.take(@max_devices - 1)

      Map.put(data, "devices", Map.put(Map.new(recent), id, updated))
    end)
  end

  def save_device(_, _, _), do: {:error, :invalid}

  defp change_data(fun) do
    write({:settings_changed}, fn row ->
      case fun.(row.data) do
        {:error, _} = error ->
          error

        data ->
          update!(row, data: data)
          :ok
      end
    end)
  end

  # A phone and laptop can edit different fields of the same JSON row at once.
  # Acquire SQLite's write lock before reading, and notify only after commit.
  defp write(event, fun) do
    {:ok, result} = Repo.transaction(fn -> fun.(row()) end, mode: :immediate)
    if result == :ok, do: Phoenix.PubSub.broadcast(Iexcat.PubSub, @topic, event)
    result
  end

  @spec put_secret(String.t(), String.t()) :: :ok
  def put_secret(name, value) when secret_name(name) and is_binary(value) do
    write({:secrets_changed, name, self()}, fn row ->
      update!(row, secrets: Map.put(row.secrets, name, Secrets.encrypt(value)))
      :ok
    end)
  end

  @doc """
  Every key for `name` in the order they are tried. The first is stored under
  `name` and the others under `name_backups`. A key saved twice is listed once.
  """
  @spec keys(String.t()) :: [String.t()]
  def keys(name) when secret_name(name) do
    secrets = row().secrets

    keys =
      for blob <- [secrets[name] | secrets[backup_name(name)] || []],
          is_binary(blob),
          {:ok, key} when key != "" <- [Secrets.decrypt(blob)],
          do: key

    Enum.uniq(keys)
  end

  @doc """
  The keys for `name` as Settings shows them, in `keys/1` order: masked, each
  with an id that stays with the key when the list is reordered. Ids are
  `Iexcat.Secrets.tag/1`s, so they reveal nothing about the keys.
  """
  @spec key_list(String.t()) :: [%{id: String.t(), masked: String.t()}]
  def key_list(name) when secret_name(name),
    do: Enum.map(keys(name), &%{id: key_id(&1), masked: mask(&1)})

  @doc "The id `key_list/1` gives `key`."
  @spec key_id(String.t()) :: String.t()
  def key_id(key), do: Secrets.tag(key)

  @doc """
  Sorts the keys for `name` by the place of their id in `ids`. An unknown id
  is ignored and a key that isn't listed goes last, so no key is lost. The
  next call starts from the new first key.
  """
  @spec reorder_keys(String.t(), [String.t()]) :: :ok
  def reorder_keys(name, ids) when secret_name(name) and is_list(ids) do
    write({:secrets_changed, name, self()}, fn row ->
      place = fn key -> Enum.find_index(ids, &(&1 == key_id(key))) || length(ids) end
      :ok = put_keys(row, name, Enum.sort_by(keys(name), place))
      Keys.forget(name)
    end)
  end

  @doc """
  Removes the key that `key_list/1` gave `id`. A key already gone, say removed
  on another device, is left at that: nothing is written.
  """
  @spec delete_key(String.t(), String.t()) :: :ok
  def delete_key(name, id) when secret_name(name) and is_binary(id) do
    write({:secrets_changed, name, self()}, fn row ->
      keys = keys(name)

      case Enum.reject(keys, &(key_id(&1) == id)) do
        ^keys -> :gone
        rest -> put_keys(row, name, rest)
      end
    end)

    :ok
  end

  @doc """
  Adds `value` (trimmed) after the other keys for `name`, up to #{@max_keys} in all.

  With `first: true` it goes first instead, moved up if it was already saved,
  and the next call starts from it.
  """
  @spec add_key(String.t(), String.t(), first: boolean()) ::
          :ok | {:error, :duplicate | :too_many}
  def add_key(name, value, opts \\ []) when secret_name(name) and is_binary(value) do
    value = String.trim(value)
    first? = Keyword.get(opts, :first, false)

    write({:secrets_changed, name, self()}, fn row ->
      keys = keys(name)
      others = List.delete(keys, value)

      cond do
        others != keys and not first? ->
          {:error, :duplicate}

        length(others) >= @max_keys ->
          {:error, :too_many}

        first? ->
          :ok = put_keys(row, name, [value | others])
          Keys.forget(name)

        true ->
          put_keys(row, name, keys ++ [value])
      end
    end)
  end

  defp put_keys(row, name, keys) do
    secrets =
      case keys do
        [] ->
          Map.drop(row.secrets, [name, backup_name(name)])

        [main | backups] ->
          row.secrets
          |> Map.put(name, Secrets.encrypt(main))
          |> Map.put(backup_name(name), Enum.map(backups, &Secrets.encrypt/1))
      end

    update!(row, secrets: secrets)
    :ok
  end

  defp backup_name(name), do: name <> "_backups"

  # The key prefix up to `_`, then `••••`, then the last 4 characters. Only a
  # short letters-only vendor prefix (`gsk_`, `sk_`) is shown, so a `_` deep
  # inside a random key body never reveals the start of the key.
  defp mask(secret) do
    prefix =
      case Regex.run(~r/\A[A-Za-z]{1,8}_/, secret) do
        [head] -> head
        nil -> ""
      end

    if String.length(secret) <= String.length(prefix) + 4,
      do: "••••",
      else: prefix <> "••••" <> String.slice(secret, -4, 4)
  end

  @doc false
  def row do
    Repo.get(Row, 1) ||
      (
        Repo.insert!(%Row{id: 1}, on_conflict: :nothing, conflict_target: :id)
        Repo.get!(Row, 1)
      )
  end

  @doc false
  def update!(%Row{} = row, changes) do
    row |> Ecto.Changeset.change(changes) |> Repo.update!()
  end

  defp put_path(map, [key], value), do: Map.put(map, key, value)

  defp put_path(map, [key | rest], value) do
    inner = if is_map(map[key]), do: map[key], else: %{}
    Map.put(map, key, put_path(inner, rest, value))
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn
      _key, %{} = l, %{} = r -> deep_merge(l, r)
      _key, _l, r -> r
    end)
  end
end
