defmodule Iexcat.Providers.Groq do
  @moduledoc """
  Groq's OpenAI-compatible API: model list, Whisper transcription and
  Orpheus speech.

  Orpheus WAV sample rate: not yet measured. On 2026-12-19 Groq refused
  `canopylabs/orpheus-v1-english` with 400 "requires terms acceptance" until
  the org admin accepts its terms in the Groq console. `speak/4` reads the
  rate from the WAV header, so callers never assume one.
  """

  alias Iexcat.Audio.Wav
  alias Iexcat.ProviderError

  @base "https://api.groq.com/openai/v1"

  @spec list_models(String.t()) ::
          {:ok, %{ears: [String.t()], mouth: [String.t()], chat: [String.t()]}}
          | {:error, ProviderError.t()}
  def list_models(key) do
    with {:ok, %{"data" => data}} <- request(key, method: :get, url: "/models") do
      ids = for %{"id" => id} = m <- data, m["active"] != false, do: id
      groups = Enum.group_by(ids, &classify/1)
      {:ok, %{ears: groups[:ears] || [], mouth: groups[:mouth] || [], chat: groups[:chat] || []}}
    else
      {:error, _} = error -> error
      {:ok, _} -> unexpected("unexpected model list")
    end
  end

  defp classify(id) do
    cond do
      String.contains?(id, "whisper") -> :ears
      String.contains?(id, ["orpheus", "tts"]) -> :mouth
      true -> :chat
    end
  end

  @spec transcribe(String.t(), binary, String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, ProviderError.t()}
  def transcribe(key, wav, model, language) do
    fields =
      [model: model, response_format: "json", temperature: "0"] ++
        if(language in [nil, ""], do: [], else: [language: language]) ++
        [file: {wav, filename: "audio.wav", content_type: "audio/wav"}]

    with {:ok, %{"text" => text}} <-
           request(key, method: :post, url: "/audio/transcriptions", form_multipart: fields) do
      {:ok, String.trim(text)}
    else
      {:error, _} = error -> error
      {:ok, _} -> unexpected("unexpected transcription response")
    end
  end

  @spec speak(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, %{pcm: binary, rate: integer}} | {:error, ProviderError.t()}
  def speak(key, text, model, voice) do
    body = %{model: model, input: text, voice: voice, response_format: "wav"}

    with {:ok, wav} <- request(key, method: :post, url: "/audio/speech", json: body) do
      case Wav.decode(wav) do
        {:ok, %{pcm: pcm, rate: rate}} ->
          {:ok, %{pcm: pcm, rate: rate}}

        :error ->
          unexpected("unreadable WAV")
      end
    end
  end

  @spec voices(String.t()) :: [String.t()]
  def voices(model) do
    if String.ends_with?(model, "orpheus-v1-english"),
      do: ~w(autumn diana hannah austin daniel troy),
      else: []
  end

  defp unexpected(detail),
    do: {:error, %ProviderError{provider: :groq, kind: :unknown, detail: detail}}

  defp request(key, opts) do
    [base_url: @base, auth: {:bearer, key}, retry: false, receive_timeout: 30_000]
    |> Keyword.merge(opts)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, ProviderError.from_response(:groq, status, body)}

      {:error, reason} ->
        {:error, ProviderError.network(:groq, reason)}
    end
  end
end
