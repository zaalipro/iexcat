defmodule Iexcat.ProviderError do
  @moduledoc """
  A failed call to Groq, ElevenLabs, Cohere or a Brain endpoint.

  `kind` drives behaviour (retry without tools, compact, show an error) and
  `message/1` gives the one plain line the UI shows.
  """

  @type provider :: :groq | :elevenlabs | :cohere | :brain
  @type kind ::
          :auth
          | :forbidden
          | :quota
          | :rate_limited
          | :bad_request
          | :not_found
          | :context_length
          | :tools_unsupported
          | :network
          | :terms_required
          | :unknown

  @type t :: %__MODULE__{
          provider: provider(),
          kind: kind(),
          status: non_neg_integer() | nil,
          detail: String.t() | nil
        }

  defstruct [:provider, :kind, :status, :detail]

  @doc "Builds an error from an HTTP status and decoded (map) or raw (binary) body."
  @spec from_response(provider(), non_neg_integer(), term()) :: t()
  def from_response(provider, status, body) do
    detail = detail(body)
    %__MODULE__{provider: provider, status: status, detail: detail, kind: kind(status, detail)}
  end

  @doc "Builds a `:network` error from a transport exception or reason."
  @spec network(provider(), term()) :: t()
  def network(provider, reason) do
    detail = if is_exception(reason), do: Exception.message(reason), else: inspect(reason)
    %__MODULE__{provider: provider, kind: :network, detail: detail}
  end

  @doc "The one-line, user-facing description of the error."
  @spec message(t()) :: String.t()
  def message(%__MODULE__{provider: provider, kind: kind} = e) do
    name = name(provider)

    case kind do
      :auth ->
        "#{name} rejected the key. Update it in Settings."

      :forbidden ->
        "#{name} refused this: the key lacks a permission or your plan doesn't include it."

      :quota ->
        "#{name} says you're out of credits. Top up or switch provider in Settings."

      :rate_limited ->
        "#{name} is rate limiting you. Wait a moment and try again."

      :not_found ->
        "#{name} couldn't find that model or address. Check it in Settings."

      :context_length ->
        "The conversation is too long for this model."

      :tools_unsupported ->
        "Your Brain model doesn't support tools, so memory saving is now off."

      :network ->
        "Couldn't reach #{name}. Check the connection or the address in Settings."

      :terms_required ->
        "#{name} needs you to accept this model's terms once#{terms_link(e.detail)}, then try again."

      :bad_request ->
        "#{name} couldn't handle the request: #{short(e.detail)}"

      :unknown ->
        "#{name} returned an error#{if e.status, do: " (#{e.status})", else: ""}."
    end
  end

  defp name(:groq), do: "Groq"
  defp name(:elevenlabs), do: "ElevenLabs"
  defp name(:cohere), do: "Cohere"
  defp name(:brain), do: "The Brain endpoint"

  defp kind(status, detail) do
    text = String.downcase(detail || "")

    cond do
      String.contains?(text, "terms acceptance") ->
        :terms_required

      String.contains?(text, [
        "quota_exceeded",
        "insufficient_quota",
        "out of credits",
        "credit balance"
      ]) ->
        :quota

      # ElevenLabs answers 402 "payment_required" for features the plan lacks
      # (e.g. library voices on the free plan); running out is "quota_exceeded".
      String.contains?(text, "payment_required") ->
        :forbidden

      status == 401 ->
        :auth

      # Cohere answers 402 at its billing cap ("Maximum billing reached…") or
      # with no payment method ("…update your payment method…").
      status == 402 and
          String.contains?(text, ["credit", "quota", "balance", "billing", "payment method"]) ->
        :quota

      status == 402 ->
        :forbidden

      status == 403 ->
        :forbidden

      status == 404 ->
        :not_found

      status == 429 ->
        :rate_limited

      status in 400..499 ->
        :bad_request

      true ->
        :unknown
    end
  end

  defp detail(%{"error" => %{"message" => m}}) when is_binary(m), do: m
  defp detail(%{"error" => m}) when is_binary(m), do: m
  defp detail(%{"detail" => %{"message" => m} = d}) when is_binary(m), do: status_prefix(d) <> m
  defp detail(%{"detail" => m}) when is_binary(m), do: m
  defp detail(%{"message" => m}) when is_binary(m), do: m
  defp detail(body) when is_binary(body) and body != "", do: String.slice(body, 0, 500)
  defp detail(body) when is_map(body) or is_list(body), do: String.slice(inspect(body), 0, 500)
  defp detail(_), do: nil

  defp status_prefix(%{"status" => s}) when is_binary(s), do: s <> ": "
  defp status_prefix(_), do: ""

  defp terms_link(detail) do
    case Regex.run(~r{https://\S+[^\s.,)]}, detail || "") do
      [url] -> " at " <> url
      _ -> " in its console"
    end
  end

  defp short(nil), do: "no details given."
  defp short(text), do: text |> String.slice(0, 160) |> String.trim()
end
