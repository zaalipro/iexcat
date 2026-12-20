defmodule Iexcat.Providers.Cohere do
  @moduledoc """
  Cohere Transcribe (speech to text) and Cohere's key check. Cohere has no
  text to speech, so it is an Ears provider only.

  Transcription requires `language`: nil or "" (detect automatically) is sent
  as `auto`, which only the 2.0 models accept. A code Cohere can't transcribe
  (Georgian, Russian) is refused here, without a request.

  The key check reads `valid`: Cohere answers a bad key with HTTP 200 and
  `{"valid": false}`, not a 401.
  """

  alias Iexcat.ProviderError

  @base "https://api.cohere.com"
  # ISO-639-1 codes Cohere Transcribe supports (docs.cohere.com/docs/transcribe).
  @languages ~w(en de fr it es pt el nl pl vi zh ar ja ko)

  @doc ~s|Whether Cohere can transcribe `language`; nil and "" mean detect automatically.|
  @spec supported_language?(String.t() | nil) :: boolean()
  def supported_language?(language), do: language in [nil, "" | @languages]

  @spec check_key(String.t()) :: {:ok, :valid} | {:error, ProviderError.t()}
  def check_key(key) do
    # Over HTTP/1.1 Cohere answers a POST without Content-Length with 411, so send `{}`.
    case request(key, method: :post, url: "/v1/check-api-key", json: %{}) do
      {:ok, %{"valid" => true}} ->
        {:ok, :valid}

      {:ok, %{"valid" => false}} ->
        {:error, %ProviderError{provider: :cohere, kind: :auth, detail: "key not valid"}}

      {:ok, _} ->
        unexpected("unexpected key check response")

      {:error, _} = error ->
        error
    end
  end

  @spec transcribe(String.t(), binary(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, ProviderError.t()}
  def transcribe(key, wav, model, language) do
    if supported_language?(language) do
      fields = [
        model: model,
        language: if(language in [nil, ""], do: "auto", else: language),
        # Cohere expects the file as the last form part.
        file: {wav, filename: "audio.wav", content_type: "audio/wav"}
      ]

      case request(key, method: :post, url: "/v2/audio/transcriptions", form_multipart: fields) do
        {:ok, %{"text" => text}} when is_binary(text) -> {:ok, String.trim(text)}
        {:ok, _} -> unexpected("unexpected transcription response")
        {:error, _} = error -> error
      end
    else
      {:error,
       %ProviderError{
         provider: :cohere,
         kind: :bad_request,
         detail:
           ~s|it can't transcribe language "#{language}". Choose another language or Ears provider in Settings.|
       }}
    end
  end

  defp unexpected(detail),
    do: {:error, %ProviderError{provider: :cohere, kind: :unknown, detail: detail}}

  defp request(key, opts) do
    [base_url: @base, auth: {:bearer, key}, retry: false, receive_timeout: 30_000]
    |> Keyword.merge(opts)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, ProviderError.from_response(:cohere, status, body)}

      {:error, reason} ->
        {:error, ProviderError.network(:cohere, reason)}
    end
  end
end
