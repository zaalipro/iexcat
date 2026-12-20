defmodule Iexcat.Providers.CohereTest do
  use ExUnit.Case, async: true

  alias Iexcat.ProviderError
  alias Iexcat.Providers.Cohere

  @fake "iexcat-fake-key-0000"
  @green "Please remember that my favourite colour is green."

  test "supported_language? accepts automatic detection and Cohere's languages, not Georgian or Russian" do
    for language <- [nil, "", "en", "es"], do: assert(Cohere.supported_language?(language))
    for language <- ["ka", "ru"], do: refute(Cohere.supported_language?(language))
  end

  test "a language Cohere can't transcribe is refused without a request" do
    assert {:error, %ProviderError{provider: :cohere, kind: :bad_request, status: nil} = e} =
             Cohere.transcribe(@fake, "RIFF", "cohere-transcribe-2.0", "ka")

    assert e.detail =~ ~s("ka")
    assert ProviderError.message(e) =~ "Cohere couldn't handle the request"
  end

  test "Cohere error bodies map to the kinds the UI explains" do
    e =
      ProviderError.from_response(:cohere, 401, %{"id" => "x", "message" => "invalid api token"})

    assert e.kind == :auth
    assert ProviderError.message(e) == "Cohere rejected the key. Update it in Settings."

    e =
      ProviderError.from_response(:cohere, 402, %{
        "message" => "Maximum billing reached for this API key as set in your dashboard"
      })

    assert e.kind == :quota

    assert ProviderError.message(e) ==
             "Cohere says you're out of credits. Top up or switch provider in Settings."

    e =
      ProviderError.from_response(:cohere, 402, %{
        "message" =>
          "Please add or update your payment method at https://dashboard.cohere.com/billing?tab=payment to continue"
      })

    assert e.kind == :quota

    e = ProviderError.from_response(:cohere, 402, %{"message" => "Please add a payment method"})
    assert e.kind == :quota

    e =
      ProviderError.from_response(:cohere, 429, %{
        "message" => "You are using a Trial key, which is limited to 40 API calls / minute."
      })

    assert e.kind == :rate_limited

    e = ProviderError.from_response(:cohere, 498, %{"message" => "invalid token"})
    assert e.kind == :bad_request

    e = ProviderError.from_response(:cohere, 503, %{"message" => "unavailable"})
    assert e.kind == :unknown
    assert ProviderError.message(e) == "Cohere returned an error (503)."
  end

  # Without a request body Req sends HTTP/1.1 with no Content-Length, and
  # Cohere answers 411 (a :bad_request here) instead of {"valid": false}.
  # status: nil pins the 200 {"valid": false} answer: a GET or a wrong path
  # gets a 401 instead, which is also :auth but carries the status.
  test "a made-up key fails the key check as rejected" do
    assert {:error,
            %ProviderError{provider: :cohere, kind: :auth, status: nil, detail: "key not valid"}} =
             Cohere.check_key(@fake)
  end

  test "a made-up key is rejected by transcription" do
    %{wav16k: wav} = Test.Speech.say(@green)

    assert {:error, %ProviderError{provider: :cohere, kind: :auth, status: 401}} =
             Cohere.transcribe(@fake, wav, "cohere-transcribe-2.0", nil)
  end

  @tag :cohere
  test "a real key passes the key check" do
    assert {:ok, :valid} = Cohere.check_key(System.get_env("COHERE_API_KEY"))
  end

  @tag :cohere
  test "speech round-trips through cohere-transcribe-2.0-nano" do
    key = System.get_env("COHERE_API_KEY")
    %{wav16k: wav} = Test.Speech.say(@green)

    assert {:ok, text} = Cohere.transcribe(key, wav, "cohere-transcribe-2.0-nano", "en")
    assert String.downcase(text) =~ "green"
  end
end
