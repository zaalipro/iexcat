defmodule Iexcat.Catalog do
  @moduledoc """
  Model and voice lists for Settings, fetched with the stored keys and cached
  in ETS for 6 hours under `{kind, sha256(key)}`, so a new key gets fresh
  lists. Each key is cached on its own, and the stored keys are tried in
  turn (`Iexcat.Keys`). Only successful lists are cached. Speech checks store
  eligibility, never audio. ElevenLabs plan info is never cached because it
  shows the characters left. Cohere has no listable transcription models, so
  only its key check is cached. The search checks (a Tavily server's tools,
  a one-result Brave search) are cached the same way.

  The GenServer only owns the table; lookups and fetches run in the caller.
  """
  use GenServer

  alias Iexcat.{Brain, Keys, ProviderError, Settings}
  alias Iexcat.Providers.{Brave, Cohere, ElevenLabs, Groq, Tavily}

  @table __MODULE__
  @ttl_ms :timer.hours(6)

  @type kind ::
          :groq_models
          | :elevenlabs_models
          | :elevenlabs_voices
          | :brain_models
          | :cohere_check
          | :tavily_check
          | :brave_check
          | {:groq_mouth, String.t()}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Groq models by role: `ears`, `mouth` and (not shown in Settings) `chat`.

  Each list without a key argument tries the stored keys in turn
  (`Iexcat.Keys`); with a key it asks with that key only.
  """
  @spec groq_models() ::
          {:ok, %{ears: [String.t()], mouth: [String.t()], chat: [String.t()]}}
          | {:error, ProviderError.t()}
  def groq_models, do: rotate("groq", &groq_models/1)

  def groq_models(key), do: cached(:groq_models, key, fn -> Groq.list_models(key) end)

  @spec elevenlabs_models() :: {:ok, [ElevenLabs.model()]} | {:error, ProviderError.t()}
  def elevenlabs_models, do: rotate("elevenlabs", &elevenlabs_models/1)

  def elevenlabs_models(key),
    do: cached(:elevenlabs_models, key, fn -> ElevenLabs.list_models(key) end)

  @spec elevenlabs_voices() :: {:ok, [ElevenLabs.voice()]} | {:error, ProviderError.t()}
  def elevenlabs_voices, do: rotate("elevenlabs", &elevenlabs_voices/1)

  def elevenlabs_voices(key),
    do: cached(:elevenlabs_voices, key, fn -> ElevenLabs.list_voices(key) end)

  @doc "The plan and characters left. Never cached."
  @spec elevenlabs_user() ::
          {:ok, %{tier: String.t(), chars_left: non_neg_integer()}} | {:error, ProviderError.t()}
  def elevenlabs_user, do: rotate("elevenlabs", &ElevenLabs.user_info/1)

  def elevenlabs_user(key), do: ElevenLabs.user_info(key)

  @doc "Whether Cohere accepts `key`. Only an accepted key is cached."
  @spec cohere_check(String.t()) :: {:ok, :valid} | {:error, ProviderError.t()}
  def cohere_check(key), do: cached(:cohere_check, key, fn -> Cohere.check_key(key) end)

  @doc """
  Whether the Tavily server at `url` offers `tavily_search` to `token`.
  Cached by URL and token; only a success is cached.
  """
  @spec tavily_check(String.t(), String.t()) :: {:ok, :ready} | {:error, ProviderError.t()}
  def tavily_check(url, token),
    do: cached(:tavily_check, url <> "\n" <> token, fn -> Tavily.check(url, token) end)

  @doc """
  Whether Brave accepts `key`, by a one-result search: a billed request, so
  a success is reused for 6 hours. Only a success is cached.
  """
  @spec brave_check(String.t()) :: {:ok, :valid} | {:error, ProviderError.t()}
  def brave_check(key), do: cached(:brave_check, key, fn -> Brave.check_key(key) end)

  @doc "Whether `brave_check/1` would answer `key` from the cache, without a request."
  @spec brave_cached?(String.t()) :: boolean()
  def brave_cached?(key), do: match?({:ok, _}, fresh(id(:brave_check, key)))

  @doc "Model ids from the Brain endpoint in Settings (the key is optional)."
  @spec brain_models() ::
          {:ok, [String.t()]}
          | {:ok, [String.t()], [suggested_base: String.t()]}
          | {:error, ProviderError.t()}
  def brain_models do
    case Settings.keys("brain") do
      [] -> brain_models(nil)
      keys -> Keys.with_rotation("brain", keys, &brain_models/1)
    end
  end

  def brain_models(key) do
    brain = Settings.get()["brain"]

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
  Settings probes a refused model again so accepting its terms can restore
  speech immediately. Successful checks are reused for up to six hours.
  """
  @spec groq_mouth_check(String.t(), String.t(), :probe | :recheck) ::
          {:ok, :works} | {:error, ProviderError.t()}
  def groq_mouth_check(model, voice \\ "autumn", purpose \\ :probe) do
    rotate("groq", fn key ->
      with {:ok, _} <- groq_speech(key, "Hi.", model, voice, purpose), do: {:ok, :works}
    end)
  end

  @doc "Skips recently refused speech requests for this key and model, not its backups."
  @spec groq_speech(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{pcm: binary(), rate: integer()}} | {:error, ProviderError.t()}
  def groq_speech(key, text, model, voice), do: groq_speech(key, text, model, voice, :reply)

  defp groq_speech(key, text, model, voice, purpose) do
    id = {{:groq_mouth, model}, :crypto.hash(:sha256, key)}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, id) do
      [{^id, {:works, ^voice}, at}] when purpose == :probe and now - at < @ttl_ms ->
        {:ok, :works}

      [{^id, :terms_required, at}] when purpose == :reply and now - at < 60_000 ->
        {:error, %ProviderError{provider: :groq, kind: :terms_required}}

      _ ->
        result = Groq.speak(key, text, model, voice)

        case result do
          {:ok, _} ->
            :ets.insert(@table, {id, {:works, voice}, now})

          {:error, %ProviderError{kind: :terms_required}} ->
            :ets.insert(@table, {id, :terms_required, now})

          {:error, _} ->
            :ets.delete(@table, id)
        end

        result
    end
  end

  @doc "Drops every cached list of `kind`."
  @spec refresh(kind()) :: :ok
  def refresh(kind) do
    :ets.match_delete(@table, {{kind, :_}, :_, :_})
    :ok
  end

  defp cached(kind, material, fetch) do
    id = id(kind, material)

    case fresh(id) do
      {:ok, result} ->
        result

      :error ->
        result = fetch.()

        if elem(result, 0) == :ok,
          do: :ets.insert(@table, {id, result, System.monotonic_time(:millisecond)})

        result
    end
  end

  defp id(kind, material), do: {kind, :crypto.hash(:sha256, material)}

  # The result stored under `id`, unless it is 6 hours old.
  defp fresh(id) do
    case :ets.lookup(@table, id) do
      [{^id, result, at}] ->
        if System.monotonic_time(:millisecond) - at < @ttl_ms, do: {:ok, result}, else: :error

      [] ->
        :error
    end
  end

  defp rotate(name, fetch), do: Keys.with_rotation(name, Settings.keys(name), fetch)
end
