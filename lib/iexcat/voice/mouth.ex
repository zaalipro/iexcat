defmodule Iexcat.Voice.Mouth do
  @moduledoc """
  Text to speech for the configured Mouth.

  Groq Orpheus takes at most 200 characters per request and returns one WAV
  per piece. ElevenLabs streams raw `pcm_24000` per sentence. When no
  ElevenLabs voice is chosen yet, the account's first premade voice is used,
  so `speak_stream` is never called without a voice id. If Groq's keys
  cannot speak because the model requires terms acceptance, ElevenLabs
  takes over from the refused piece through the end of this reply.

  Each request tries the provider's keys in turn (`Iexcat.Keys`), but only
  until the first audio chunk reached `on_audio`: after that an error is
  returned as it is, so no speech is ever repeated.
  """

  alias Iexcat.{Catalog, Keys, ProviderError, Settings}
  alias Iexcat.Providers.ElevenLabs
  alias Iexcat.Voice.Sentences

  @elevenlabs_rate 24_000

  @type on_audio :: (rate :: integer(), pcm :: binary() -> any())

  @spec max_chars(map()) :: 200 | 1000
  def max_chars(%{"mouth" => %{"provider" => "groq"}}), do: 200
  def max_chars(_settings), do: 1000

  @doc "Speaks one piece of text (at most `max_chars/1`), calling `on_audio` with each PCM16 chunk."
  @spec speak(map(), String.t(), on_audio()) :: :ok | {:error, ProviderError.t()}
  def speak(settings, text, on_audio) do
    with {:ok, _settings} <- speak_piece(settings, text, on_audio), do: :ok
  end

  @doc "Returns the voice to use for the remaining pieces of this reply only."
  @spec speak_piece(map(), String.t(), on_audio()) :: {:ok, map()} | {:error, ProviderError.t()}
  def speak_piece(%{"mouth" => %{"provider" => "groq"} = mouth} = settings, text, on_audio) do
    result =
      Keys.with_rotation("groq", keys(mouth, "groq"), fn key ->
        Catalog.groq_speech(key, text, mouth["groq_model"], mouth["groq_voice"])
      end)

    case result do
      {:ok, %{pcm: pcm, rate: rate}} ->
        on_audio.(rate, pcm)
        {:ok, settings}

      {:error, %ProviderError{kind: :terms_required}} = refusal ->
        # Groq returns a whole WAV or an error, so no audio from this piece was played.
        if keys(mouth, "elevenlabs") == [] do
          refusal
        else
          fallback = put_in(settings, ["mouth", "provider"], "elevenlabs")
          with {:ok, voice} <- resolve_voice(fallback), do: speak_piece(voice, text, on_audio)
        end

      error ->
        error
    end
  end

  def speak_piece(%{"mouth" => mouth} = settings, text, on_audio) do
    keys = keys(mouth, "elevenlabs")
    started = {__MODULE__, :started, make_ref()}

    on_chunk = fn pcm ->
      Process.put(started, true)
      on_audio.(@elevenlabs_rate, pcm)
    end

    result =
      Keys.with_rotation("elevenlabs", keys, fn key ->
        with {:ok, voice_id} <- voice_id(key, mouth["voice_id"]),
             {:error, _} = error <-
               ElevenLabs.speak_stream(key, text, opts(mouth, voice_id), on_chunk) do
          if Process.get(started), do: {:after_audio, error}, else: error
        end
      end)

    played? = Process.delete(started)

    case result do
      :ok when played? == true ->
        {:ok, settings}

      :ok ->
        {:error, %ProviderError{provider: :elevenlabs, kind: :unknown, detail: "empty audio"}}

      {:after_audio, error} ->
        error

      error ->
        error
    end
  end

  defp opts(mouth, voice_id) do
    %{
      model: mouth["model"],
      voice_id: voice_id,
      speed: mouth["speed"],
      stability: mouth["stability"],
      similarity: mouth["similarity"]
    }
  end

  @doc "Splits `text` into pieces of at most `max_chars/1` and speaks them in order."
  @spec speak_text(map(), String.t(), on_audio()) :: :ok | {:error, ProviderError.t()}
  def speak_text(settings, text, on_audio) do
    max = max_chars(settings)
    {sentences, rest} = Sentences.split(text, max)
    pieces = sentences ++ Sentences.flush(rest, max)

    with {:ok, settings} <- resolve_voice(settings) do
      result =
        Enum.reduce_while(pieces, {:ok, settings}, fn piece, {:ok, current} ->
          case speak_piece(current, piece, on_audio) do
            {:ok, _} = next -> {:cont, next}
            error -> {:halt, error}
          end
        end)

      with {:ok, _} <- result, do: :ok
    end
  end

  @doc """
  Fills in the default ElevenLabs voice when none is chosen, so a caller
  speaking many pieces looks it up once instead of per piece.
  """
  @spec resolve_voice(map()) :: {:ok, map()} | {:error, ProviderError.t()}
  def resolve_voice(%{"mouth" => %{"provider" => "groq"}} = settings), do: {:ok, settings}

  def resolve_voice(%{"mouth" => mouth} = settings) do
    keys = keys(mouth, "elevenlabs")

    with {:ok, voice_id} <-
           Keys.with_rotation("elevenlabs", keys, &voice_id(&1, mouth["voice_id"])) do
      {:ok, put_in(settings, ["mouth", "voice_id"], voice_id)}
    end
  end

  @doc """
  Snapshots each potential provider's own keys before starting a cancellable
  reply task, which must not read the database mid-speech. Never persist this map.
  """
  @spec with_keys(map()) :: map()
  def with_keys(%{"mouth" => mouth} = settings) do
    providers = if mouth["provider"] == "groq", do: ~w(groq elevenlabs), else: ~w(elevenlabs)
    put_in(settings, ["mouth", "keys"], Map.new(providers, &{&1, Settings.keys(&1)}))
  end

  defp voice_id(_key, id) when is_binary(id) and id != "", do: {:ok, id}

  defp voice_id(key, _none) do
    case ElevenLabs.list_voices(key) do
      {:ok, voices} ->
        case Enum.find(voices, &(&1.category == "premade")) || List.first(voices) do
          %{id: id} ->
            {:ok, id}

          nil ->
            {:error, %ProviderError{provider: :elevenlabs, kind: :not_found, detail: "no voices"}}
        end

      error ->
        error
    end
  end

  defp keys(%{"keys" => keys}, provider), do: Map.get(keys, provider, [])
  defp keys(_mouth, provider), do: Settings.keys(provider)
end
