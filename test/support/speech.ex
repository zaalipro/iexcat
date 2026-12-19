defmodule Test.Speech do
  @moduledoc """
  Real recorded speech for tests: Groq Orpheus (voice "troy") resampled to
  16 kHz mono PCM16. Cached in `tmp/test/speech/<sha>.wav` so reruns don't
  spend quota.
  """

  alias Iexcat.Audio.Wav
  alias Iexcat.Providers.Groq

  @model "canopylabs/orpheus-v1-english"
  @voice "troy"
  @dir "tmp/test/speech"

  @spec say(String.t()) :: %{pcm16k: binary, wav16k: binary}
  def say(text) do
    sha = :crypto.hash(:sha256, "#{@model}|#{@voice}|#{text}") |> Base.encode16(case: :lower)
    path = Path.join(@dir, "#{sha}.wav")

    wav16k =
      case File.read(path) do
        {:ok, wav} ->
          wav

        {:error, _} ->
          wav = synthesize(text)
          # Async tests may share a phrase: write then rename so no reader
          # ever sees a half-written file.
          File.mkdir_p!(@dir)
          tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
          File.write!(tmp, wav)
          File.rename!(tmp, path)
          wav
      end

    {:ok, %{pcm: pcm16k, rate: 16_000}} = Wav.decode(wav16k)
    %{pcm16k: pcm16k, wav16k: wav16k}
  end

  defp synthesize(text) do
    key = System.get_env("GROQ_API_KEY") || raise "GROQ_API_KEY is needed for Test.Speech"

    case Groq.speak(key, text, @model, @voice) do
      {:ok, %{pcm: pcm, rate: rate}} -> pcm |> Wav.resample(rate, 16_000) |> Wav.encode(16_000)
      {:error, e} -> raise "Test.Speech could not synthesize: #{Iexcat.ProviderError.message(e)}"
    end
  end
end
