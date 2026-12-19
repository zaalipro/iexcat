defmodule Iexcat.Providers.ElevenLabs do
  @moduledoc """
  ElevenLabs HTTP API: models, account voices, the voice library, plan
  info and streaming text to speech (raw `pcm_24000`).

  `eleven_v3*` and `eleven_v4*` only speak through Text to Dialogue, so
  `speak_stream/4` sends them there with a single voice.

  The free plan refuses library voices added to the account (402
  `payment_required`, classified `:forbidden`); premade voices work. See
  `docs/superpowers/notes/elevenlabs-free-plan.md`.
  """

  alias Iexcat.ProviderError

  @base "https://api.elevenlabs.io"
  @hidden_models ~w(eleven_turbo_v2 eleven_turbo_v2_5)

  @type model :: %{id: String.t(), name: String.t(), languages: [String.t()]}
  @type voice :: %{
          id: String.t(),
          name: String.t(),
          description: String.t() | nil,
          category: String.t() | nil,
          accent: String.t() | nil,
          preview_url: String.t() | nil
        }
  @type library_voice :: %{
          id: String.t(),
          owner_id: String.t(),
          name: String.t(),
          description: String.t() | nil,
          preview_url: String.t() | nil
        }

  @doc "Text-to-speech models, minus the deprecated turbo ones. `languages` are language ids."
  @spec list_models(String.t()) :: {:ok, [model]} | {:error, ProviderError.t()}
  def list_models(key) do
    case request(key, method: :get, url: "/v1/models") do
      {:ok, models} when is_list(models) ->
        {:ok,
         for %{"model_id" => id, "can_do_text_to_speech" => true} = m <- models,
             id not in @hidden_models do
           %{
             id: id,
             name: m["name"],
             languages: for(%{"language_id" => l} <- m["languages"] || [], do: l)
           }
         end}

      {:ok, _} ->
        unexpected("unexpected model list")

      error ->
        error
    end
  end

  @doc "Every voice on the account, following `next_page_token` until `has_more` is false."
  @spec list_voices(String.t()) :: {:ok, [voice]} | {:error, ProviderError.t()}
  def list_voices(key), do: list_voices(key, nil, [])

  defp list_voices(key, token, acc) do
    params = [page_size: 100] ++ if(token, do: [next_page_token: token], else: [])

    case request(key, method: :get, url: "/v2/voices", params: params) do
      {:ok, %{"voices" => voices} = page} ->
        acc = acc ++ Enum.map(voices, &voice/1)

        if page["has_more"] && page["next_page_token"],
          do: list_voices(key, page["next_page_token"], acc),
          else: {:ok, acc}

      {:ok, _} ->
        unexpected("unexpected voice list")

      error ->
        error
    end
  end

  defp voice(v) do
    {name, description} = split_name(v["name"], v["description"])

    %{
      id: v["voice_id"],
      name: name,
      description: description,
      category: v["category"],
      accent: get_in(v, ["labels", "accent"]),
      preview_url: v["preview_url"]
    }
  end

  @doc "Searches the shared voice library (30 results)."
  @spec search_library(String.t(), String.t()) ::
          {:ok, [library_voice]} | {:error, ProviderError.t()}
  def search_library(key, query) do
    params = [page_size: 30, search: query]

    case request(key, method: :get, url: "/v1/shared-voices", params: params) do
      {:ok, %{"voices" => voices}} ->
        {:ok,
         for v <- voices do
           {name, description} = split_name(v["name"], v["description"])

           %{
             id: v["voice_id"],
             owner_id: v["public_owner_id"],
             name: name,
             description: description,
             preview_url: v["preview_url"]
           }
         end}

      {:ok, _} ->
        unexpected("unexpected library search response")

      error ->
        error
    end
  end

  @doc "Adds a library voice to the account and returns its new voice id."
  @spec add_library_voice(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, ProviderError.t()}
  def add_library_voice(key, owner_id, voice_id, name) do
    url = "/v1/voices/add/#{URI.encode(owner_id)}/#{URI.encode(voice_id)}"

    case request(key, method: :post, url: url, json: %{new_name: name}) do
      {:ok, %{"voice_id" => id}} -> {:ok, id}
      {:ok, _} -> unexpected("unexpected add voice response")
      error -> error
    end
  end

  @doc "The plan tier and the characters left this period."
  @spec user_info(String.t()) ::
          {:ok, %{tier: String.t(), chars_left: non_neg_integer}} | {:error, ProviderError.t()}
  def user_info(key) do
    case request(key, method: :get, url: "/v1/user/subscription") do
      {:ok, %{"tier" => tier, "character_count" => used, "character_limit" => limit}} ->
        {:ok, %{tier: tier, chars_left: max(limit - used, 0)}}

      {:ok, _} ->
        unexpected("unexpected subscription response")

      error ->
        error
    end
  end

  @doc """
  Streams speech for `text` as 24 kHz mono PCM16, calling `on_chunk` with
  each received piece. Every piece is whole 16-bit samples: an odd trailing
  byte is held back and prepended to the next piece.
  """
  @spec speak_stream(
          String.t(),
          String.t(),
          %{
            model: String.t(),
            voice_id: String.t(),
            speed: number,
            stability: number,
            similarity: number
          },
          (binary -> any)
        ) :: :ok | {:error, ProviderError.t()}
  def speak_stream(key, text, %{model: model, voice_id: voice_id} = s, on_chunk) do
    {url, body} =
      if String.starts_with?(model, ["eleven_v3", "eleven_v4"]) do
        {"/v1/text-to-dialogue/stream",
         %{model_id: model, inputs: [%{text: text, voice_id: voice_id}]}}
      else
        {"/v1/text-to-speech/#{URI.encode(voice_id)}/stream",
         %{
           text: text,
           model_id: model,
           voice_settings: %{
             stability: s.stability,
             similarity_boost: s.similarity,
             speed: s.speed
           }
         }}
      end

    into = fn {:data, data}, {req, resp} ->
      if resp.status == 200 do
        carry = Req.Response.get_private(resp, :carry, "")
        data = carry <> data
        whole = byte_size(data) - rem(byte_size(data), 2)
        <<pcm::binary-size(whole), rest::binary>> = data
        if pcm != "", do: on_chunk.(pcm)
        {:cont, {req, Req.Response.put_private(resp, :carry, rest)}}
      else
        {:cont, {req, %{resp | body: IO.iodata_to_binary([resp.body || "", data])}}}
      end
    end

    case Req.request(
           base_options(key) ++
             [
               method: :post,
               url: url,
               params: [output_format: "pcm_24000"],
               json: body,
               into: into
             ]
         ) do
      {:ok, %Req.Response{status: 200}} ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, ProviderError.from_response(:elevenlabs, status, decode(body))}

      {:error, reason} ->
        {:error, ProviderError.network(:elevenlabs, reason)}
    end
  end

  # "Jessica - Playful, Bright, Warm" -> {"Jessica", "Playful, Bright, Warm"}
  defp split_name(full, fallback) do
    case String.split(full || "", " - ", parts: 2) do
      [name, description] -> {name, description}
      [name] -> {name, fallback}
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  defp decode(body), do: body

  defp unexpected(detail),
    do: {:error, %ProviderError{provider: :elevenlabs, kind: :unknown, detail: detail}}

  defp base_options(key),
    do: [base_url: @base, headers: [{"xi-api-key", key}], retry: false, receive_timeout: 30_000]

  defp request(key, opts) do
    case Req.request(base_options(key) ++ opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, ProviderError.from_response(:elevenlabs, status, decode(body))}

      {:error, reason} ->
        {:error, ProviderError.network(:elevenlabs, reason)}
    end
  end
end
