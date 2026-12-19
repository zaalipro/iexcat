defmodule Test.Speech do
  @moduledoc """
  Real recorded speech for tests, as 16 kHz mono PCM16.

  Phrases in `@fixtures` come from committed recordings in
  `test/fixtures/speech/` (made once with ElevenLabs Flash, voice Jessica).
  Any other phrase is synthesized with Groq Orpheus (voice "troy") and cached
  in `tmp/test/speech/<sha>.wav`; that needs the Orpheus terms accepted on the
  Groq account.
  """

  alias Iexcat.Audio.Wav
  alias Iexcat.Providers.Groq

  @model "canopylabs/orpheus-v1-english"
  @voice "troy"
  @dir "tmp/test/speech"

  @fixtures %{
    "What is two plus two? Answer in one short sentence." => "two_plus_two",
    "Count slowly from one to thirty, one number per sentence." => "count_to_thirty",
    "Please remember that my favourite colour is green." => "remember_green",
    "Front, center." => "front_center_16k"
  }

  @doc "The phrases available without Groq text-to-speech."
  def fixture_phrases, do: Map.keys(@fixtures)

  @spec say(String.t()) :: %{pcm16k: binary, wav16k: binary}
  def say(text) do
    case @fixtures do
      %{^text => slug} -> decode(File.read!("test/fixtures/speech/#{slug}.wav"))
      _ -> say_with_groq(text)
    end
  end

  defp decode(wav16k) do
    {:ok, %{pcm: pcm16k, rate: 16_000}} = Wav.decode(wav16k)
    %{pcm16k: pcm16k, wav16k: wav16k}
  end

  defp say_with_groq(text) do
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

    decode(wav16k)
  end

  defp synthesize(text) do
    key = System.get_env("GROQ_API_KEY") || raise "GROQ_API_KEY is needed for Test.Speech"

    case Groq.speak(key, text, @model, @voice) do
      {:ok, %{pcm: pcm, rate: rate}} -> pcm |> Wav.resample(rate, 16_000) |> Wav.encode(16_000)
      {:error, e} -> raise "Test.Speech could not synthesize: #{Iexcat.ProviderError.message(e)}"
    end
  end
end
