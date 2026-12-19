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
  @secret_names ~w(groq elevenlabs brain)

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
    "look" => %{"playful" => false}
  }

  @doc "Defaults deep-merged with stored settings."
  @spec get() :: map()
  def get, do: deep_merge(@defaults, row().data)

  @doc "Stores `value` at `path` and broadcasts `{:settings_changed}` on \"settings\"."
  @spec put([String.t()], term()) :: :ok
  def put(path, value) when is_list(path) and path != [] do
    row = row()
    update!(row, data: put_path(row.data, path, value))
    Phoenix.PubSub.broadcast(Iexcat.PubSub, @topic, {:settings_changed})
    :ok
  end

  @spec put_secret(String.t(), String.t()) :: :ok
  def put_secret(name, value) when name in @secret_names and is_binary(value) do
    row = row()
    update!(row, secrets: Map.put(row.secrets, name, Secrets.encrypt(value)))
    :ok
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
      nil ->
        nil

      secret ->
        prefix =
          case Regex.run(~r/\A[A-Za-z]{1,8}_/, secret) do
            [head] -> head
            nil -> ""
          end

        prefix <> "••••" <> String.slice(secret, -4, 4)
    end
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
