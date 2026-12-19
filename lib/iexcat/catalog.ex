defmodule Iexcat.Catalog do
  @moduledoc """
  Model and voice lists for Settings, fetched with the stored keys and cached
  in ETS for 6 hours under `{kind, sha256(key)}`, so a new key gets fresh
  lists. Only successful answers are cached. ElevenLabs plan info is never
  cached because it shows the characters left.

  The GenServer only owns the table; lookups and fetches run in the caller.
  """
  use GenServer

  alias Iexcat.{Brain, ProviderError, Settings}
  alias Iexcat.Providers.{ElevenLabs, Groq}

  @table __MODULE__
  @ttl_ms :timer.hours(6)

  @type kind ::
          :groq_models
          | :elevenlabs_models
          | :elevenlabs_voices
          | :brain_models
          | {:groq_mouth, String.t()}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Groq models by role: `ears`, `mouth` and (not shown in Settings) `chat`."
  @spec groq_models() ::
          {:ok, %{ears: [String.t()], mouth: [String.t()], chat: [String.t()]}}
          | {:error, ProviderError.t()}
  def groq_models do
    with {:ok, key} <- key("groq", :groq) do
      cached(:groq_models, key, fn -> Groq.list_models(key) end)
    end
  end

  @spec elevenlabs_models() :: {:ok, [ElevenLabs.model()]} | {:error, ProviderError.t()}
  def elevenlabs_models do
    with {:ok, key} <- key("elevenlabs", :elevenlabs) do
      cached(:elevenlabs_models, key, fn -> ElevenLabs.list_models(key) end)
    end
  end

  @spec elevenlabs_voices() :: {:ok, [ElevenLabs.voice()]} | {:error, ProviderError.t()}
  def elevenlabs_voices do
    with {:ok, key} <- key("elevenlabs", :elevenlabs) do
      cached(:elevenlabs_voices, key, fn -> ElevenLabs.list_voices(key) end)
    end
  end

  @doc "The plan and characters left. Never cached."
  @spec elevenlabs_user() ::
          {:ok, %{tier: String.t(), chars_left: non_neg_integer()}} | {:error, ProviderError.t()}
  def elevenlabs_user do
    with {:ok, key} <- key("elevenlabs", :elevenlabs), do: ElevenLabs.user_info(key)
  end

  @doc "Model ids from the Brain endpoint in Settings (the key is optional)."
  @spec brain_models() ::
          {:ok, [String.t()]}
          | {:ok, [String.t()], [suggested_base: String.t()]}
          | {:error, ProviderError.t()}
  def brain_models do
    brain = Settings.get()["brain"]
    key = Settings.get_secret("brain")

    config = %{
      format: brain["format"],
      base_url: brain["base_url"],
      api_key: key,
      model: brain["model"]
    }

    material = Enum.join([config.format, config.base_url, key || ""], "\n")
    cached(:brain_models, material, fn -> Brain.list_models(config) end)
  end

  @doc """
  Speaks three characters with a Groq Mouth model to learn whether the
  account may use it (Orpheus needs its terms accepted once in the Groq
  console). Cached only once it works.
  """
  @spec groq_mouth_check(String.t()) :: {:ok, :works} | {:error, ProviderError.t()}
  def groq_mouth_check(model) do
    with {:ok, key} <- key("groq", :groq) do
      cached({:groq_mouth, model}, key, fn ->
        voice = List.first(Groq.voices(model)) || "autumn"

        with {:ok, _audio} <- Groq.speak(key, "Hi.", model, voice), do: {:ok, :works}
      end)
    end
  end

  @doc "Drops every cached list of `kind`."
  @spec refresh(kind()) :: :ok
  def refresh(kind) do
    :ets.match_delete(@table, {{kind, :_}, :_, :_})
    :ok
  end

  defp cached(kind, material, fetch) do
    id = {kind, :crypto.hash(:sha256, material)}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, id) do
      [{^id, result, at}] when now - at < @ttl_ms ->
        result

      _ ->
        result = fetch.()
        if elem(result, 0) == :ok, do: :ets.insert(@table, {id, result, now})
        result
    end
  end

  defp key(name, provider) do
    case Settings.get_secret(name) do
      key when is_binary(key) and key != "" ->
        {:ok, key}

      _ ->
        {:error, %ProviderError{provider: provider, kind: :auth, detail: "no key stored"}}
    end
  end
end
