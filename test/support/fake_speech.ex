defmodule Test.FakeSpeech do
  @moduledoc """
  A fake Groq speech and transcription API on `Test.FakeHttp`, for offline
  voice tests. Start it from the test process and point Groq at the URL it
  returns (`Test.SessionHelpers.put_speech/1` does). Groq's Ears and Mouth
  share the base URL.

    * `POST /audio/speech` answers a WAV of silence at 24,000 Hz, 0.2 s long
      or as many milliseconds as the `clip_ms:` option says, and the test
      process gets `{:speech_request, input}`. With `terms: true` it answers
      Groq's 400 for a model whose terms aren't accepted instead.
    * `POST /audio/transcriptions` answers `{"text": transcript}`, with the
      `transcript:` option (default `""`), and the test process gets
      `:transcription_request`.

  The test process also gets FakeHttp's `{:http_request, name, req}`
  messages.
  """

  alias Iexcat.Audio.Wav
  alias Test.FakeHttp

  @rate 24_000

  # What Groq answers while the Orpheus terms aren't accepted.
  @terms %{
    "error" => %{
      "message" =>
        "The model `canopylabs/orpheus-v1-english` requires terms acceptance. Please have " <>
          "the org admin accept the terms at " <>
          "https://console.groq.com/playground?model=canopylabs%2Forpheus-v1-english",
      "type" => "invalid_request_error",
      "code" => "model_terms_required"
    }
  }

  @doc "Starts the endpoint and returns its base URL, `http://127.0.0.1:<port>`."
  @spec start(term(), keyword()) :: String.t()
  def start(name, opts \\ []) do
    test = self()
    FakeHttp.start(name, &handle(&1, test, opts))
  end

  defp handle(%{method: "POST", path: "/audio/speech"} = req, test, opts) do
    send(test, {:speech_request, Jason.decode!(req.body)["input"]})

    if opts[:terms],
      do: {400, [{"content-type", "application/json"}], Jason.encode!(@terms)},
      else: {200, [{"content-type", "audio/wav"}], silence(opts[:clip_ms] || 200)}
  end

  defp handle(%{method: "POST", path: "/audio/transcriptions"}, test, opts) do
    send(test, :transcription_request)
    text = Jason.encode!(%{"text" => opts[:transcript] || ""})
    {200, [{"content-type", "application/json"}], text}
  end

  defp handle(_req, _test, _opts), do: {404, [], ""}

  # `ms` of 16-bit mono silence.
  defp silence(ms), do: Wav.encode(:binary.copy(<<0::16>>, div(@rate * ms, 1_000)), @rate)
end
