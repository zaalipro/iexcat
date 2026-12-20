defmodule Iexcat.Settings do
  @moduledoc "The single settings row: user settings, encrypted secrets, password hash and session generation."

  alias Iexcat.{Repo, Secrets}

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
  @secret_names ~w(groq elevenlabs cohere brain)
  @max_backups 5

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

  @spec get_secret(String.t()) :: String.t() | nil
  def get_secret(name) when name in @secret_names do
    with blob when is_binary(blob) <- row().secrets[name],
         {:ok, plain} <- Secrets.decrypt(blob) do
      plain
    else
      _ -> nil
    end
  end

  @doc """
  The key prefix up to `_`, then `••••`, then the last 4 characters.

  Only a short letters-only vendor prefix (`gsk_`, `sk_`) is shown, so a `_`
  deep inside a random key body never reveals the start of the key.
  """
  @spec masked_secret(String.t()) :: String.t() | nil
  def masked_secret(name) do
    case get_secret(name) do
      nil -> nil
      secret -> mask(secret)
    end
  end

  @doc """
  Every key for `name` in the order they are tried: the main key (if set),
  then the backups in the order they were added.
  """
  @spec keys(String.t()) :: [String.t()]
  def keys(name) when name in @secret_names do
    case get_secret(name) do
      main when main in [nil, ""] -> backup_keys(name)
      main -> [main | backup_keys(name)]
    end
  end

  @doc "The backup keys for `name`, in order, without the main key."
  @spec backup_keys(String.t()) :: [String.t()]
  def backup_keys(name) when name in @secret_names do
    for blob <- row().secrets[backup_name(name)] || [],
        {:ok, plain} <- [Secrets.decrypt(blob)],
        do: plain
  end

  @spec masked_backup_keys(String.t()) :: [String.t()]
  def masked_backup_keys(name), do: Enum.map(backup_keys(name), &mask/1)

  @doc "Adds a backup key after the others, encrypted like the main key. At most #{@max_backups}."
  @spec add_backup_key(String.t(), String.t()) :: :ok | {:error, :duplicate | :too_many}
  def add_backup_key(name, value) when name in @secret_names and is_binary(value) do
    value = String.trim(value)

    write({:secrets_changed, name, self()}, fn row ->
      backups = backup_keys(name)

      cond do
        value == get_secret(name) or value in backups -> {:error, :duplicate}
        length(backups) >= @max_backups -> {:error, :too_many}
        true -> put_backups(row, name, backups ++ [value])
      end
    end)
  end

  @doc "Removes the backup key at `index` (0 is the first backup)."
  @spec delete_backup_key(String.t(), non_neg_integer()) :: :ok
  def delete_backup_key(name, index) when name in @secret_names and is_integer(index) do
    write({:secrets_changed, name, self()}, fn row ->
      put_backups(row, name, List.delete_at(backup_keys(name), index))
    end)
  end

  defp put_backups(row, name, keys) do
    blobs = Enum.map(keys, &Secrets.encrypt/1)
    update!(row, secrets: Map.put(row.secrets, backup_name(name), blobs))
    :ok
  end

  defp backup_name(name), do: name <> "_backups"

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
