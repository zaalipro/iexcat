defmodule Iexcat.Voice.Mouth do
  @moduledoc """
  Text to speech for the configured Mouth.

  Groq Orpheus takes at most 200 characters per request and returns one WAV
  per piece. ElevenLabs streams raw `pcm_24000` per sentence. When no
  ElevenLabs voice is chosen yet, the account's first premade voice is used,
  so `speak_stream` is never called without a voice id.
  """

  alias Iexcat.{ProviderError, Settings}
  alias Iexcat.Providers.{ElevenLabs, Groq}
  alias Iexcat.Voice.Sentences

  @elevenlabs_rate 24_000

  @type on_audio :: (rate :: integer(), pcm :: binary() -> any())

  @spec max_chars(map()) :: 200 | 1000
  def max_chars(%{"mouth" => %{"provider" => "groq"}}), do: 200
  def max_chars(_settings), do: 1000

  @doc "Speaks one piece of text (at most `max_chars/1`), calling `on_audio` with each PCM16 chunk."
  @spec speak(map(), String.t(), on_audio()) :: :ok | {:error, ProviderError.t()}
  def speak(%{"mouth" => %{"provider" => "groq"} = mouth}, text, on_audio) do
    with {:ok, key} <- key(mouth, :groq),
         {:ok, %{pcm: pcm, rate: rate}} <-
           Groq.speak(key, text, mouth["groq_model"], mouth["groq_voice"]) do
      on_audio.(rate, pcm)
      :ok
    end
  end

  def speak(%{"mouth" => mouth}, text, on_audio) do
    with {:ok, key} <- key(mouth, :elevenlabs),
         {:ok, voice_id} <- voice_id(key, mouth["voice_id"]) do
      ElevenLabs.speak_stream(
        key,
        text,
        %{
          model: mouth["model"],
          voice_id: voice_id,
          speed: mouth["speed"],
          stability: mouth["stability"],
          similarity: mouth["similarity"]
        },
        fn pcm -> on_audio.(@elevenlabs_rate, pcm) end
      )
    end
  end

  @doc "Splits `text` into pieces of at most `max_chars/1` and speaks them in order."
  @spec speak_text(map(), String.t(), on_audio()) :: :ok | {:error, ProviderError.t()}
  def speak_text(settings, text, on_audio) do
    max = max_chars(settings)
    {sentences, rest} = Sentences.split(text, max)
    pieces = sentences ++ Sentences.flush(rest, max)

    with {:ok, settings} <- resolve_voice(settings) do
      Enum.reduce_while(pieces, :ok, fn piece, :ok ->
        case speak(settings, piece, on_audio) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  @doc """
  Fills in the default ElevenLabs voice when none is chosen, so a caller
  speaking many pieces looks it up once instead of per piece.
  """
  @spec resolve_voice(map()) :: {:ok, map()} | {:error, ProviderError.t()}
  def resolve_voice(%{"mouth" => %{"provider" => "groq"}} = settings), do: {:ok, settings}

  def resolve_voice(%{"mouth" => mouth} = settings) do
    with {:ok, key} <- key(mouth, :elevenlabs),
         {:ok, voice_id} <- voice_id(key, mouth["voice_id"]) do
      {:ok, put_in(settings, ["mouth", "voice_id"], voice_id)}
    end
  end

  @doc """
  Reads the Mouth's key once into `settings["mouth"]["key"]`, which `speak/3`
  and `resolve_voice/1` then use instead of reading the database. For a
  process that may be killed mid-speech; never store the result.
  """
  @spec with_key(map()) :: map()
  def with_key(%{"mouth" => mouth} = settings),
    do: put_in(settings, ["mouth", "key"], Settings.get_secret(secret_name(provider(mouth))))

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

  defp provider(%{"provider" => "groq"}), do: :groq
  defp provider(_mouth), do: :elevenlabs

  defp secret_name(provider), do: Atom.to_string(provider)

  defp key(mouth, provider) do
    case Map.get_lazy(mouth, "key", fn -> Settings.get_secret(secret_name(provider)) end) do
      key when is_binary(key) and key != "" ->
        {:ok, key}

      _ ->
        {:error, %ProviderError{provider: provider, kind: :auth, detail: "no key stored"}}
    end
  end
end
