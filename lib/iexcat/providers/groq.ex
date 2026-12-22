defmodule Iexcat.Providers.Groq do
  @moduledoc """
  Groq's OpenAI-compatible API: model list, Whisper transcription and
  Orpheus speech.

  `speak/4` requests WAV at normal speed and reads the sample rate from
  the WAV header. Groq checks Orpheus terms separately from model listing
  and transcription access.

  The base URL is the `:groq_base_url` app env, read at call time, so
  tests can point it at a local endpoint.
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
    body = %{model: model, input: text, voice: voice, response_format: "wav", speed: 1.0}

    with {:ok, wav} <-
           request(key,
             method: :post,
             url: "/audio/speech",
             headers: [{"accept", "audio/wav"}],
             json: body
           ) do
      case Wav.decode(wav) do
        {:ok, %{pcm: pcm, rate: rate}} when byte_size(pcm) > 0 and rate > 0 ->
          {:ok, %{pcm: pcm, rate: rate}}

        _ ->
          unexpected("empty or unreadable WAV")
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
    base_url = Application.get_env(:iexcat, :groq_base_url, @base)

    [base_url: base_url, auth: {:bearer, key}, retry: false, receive_timeout: 30_000]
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
