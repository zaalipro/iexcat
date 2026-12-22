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

  @defaults %{
    "ears" => %{"provider" => "groq", "model" => "whisper-large-v3-turbo", "language" => nil},
    "turn" => %{"wait_ms" => 800, "sensitivity" => "normal", "interrupt_by_voice" => true},
    "brain" => %{"format" => "openai_chat", "base_url" => "", "model" => "", "effort" => nil},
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
    "look" => %{"playful" => false},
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
  def put_secret(name, value) when name in @secret_names and is_binary(value) do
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
  def keys(name) when name in @secret_names do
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
  def key_list(name) when name in @secret_names,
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
  def reorder_keys(name, ids) when name in @secret_names and is_list(ids) do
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
  def delete_key(name, id) when name in @secret_names and is_binary(id) do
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
  def add_key(name, value, opts \\ []) when name in @secret_names and is_binary(value) do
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
