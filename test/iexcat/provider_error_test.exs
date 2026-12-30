defmodule Iexcat.ProviderErrorTest do
  use ExUnit.Case, async: true

  alias Iexcat.ProviderError

  @page "\r\n<html>\r\n<head><title>405 Not Allowed</title></head></html>"
  @address "Tavily couldn't find that model or address. Check it in Settings."

  # A redirect that isn't followed, a server that doesn't take the method,
  # or a web page where an API should be.
  test "a redirect, a 405 and a 4xx web page point at the address" do
    for {status, body} <- [
          {301, ""},
          {308, @page},
          {405, @page},
          {405, ""},
          {405, %{"error" => %{"message" => "Method not allowed."}}},
          {400, @page},
          {404, @page}
        ] do
      e = ProviderError.from_response(:tavily, status, body)
      assert %ProviderError{kind: :not_found, status: ^status} = e
      assert ProviderError.message(e) == @address
    end
  end

  test "a web page keeps the kind its status names, and never becomes the detail" do
    for {status, kind} <- [
          {401, :auth},
          {402, :forbidden},
          {403, :forbidden},
          {429, :rate_limited},
          {502, :unknown},
          # The request's size, not its address.
          {411, :bad_request},
          {413, :bad_request}
        ] do
      assert %ProviderError{kind: ^kind, detail: nil} =
               ProviderError.from_response(:groq, status, @page)
    end
  end

  test "a key without the needed permission isn't called rejected" do
    body = %{"detail" => %{"status" => "missing_permissions", "message" => "No speech_to_text"}}
    assert %ProviderError{kind: :forbidden} = ProviderError.from_response(:elevenlabs, 401, body)

    body = %{"detail" => %{"status" => "invalid_api_key", "message" => "Invalid API key"}}
    assert %ProviderError{kind: :auth} = ProviderError.from_response(:elevenlabs, 401, body)
  end

  test "a 400 with a plain or JSON body keeps its details" do
    for body <- ["Bad query", %{"error" => "Bad query"}] do
      e = ProviderError.from_response(:tavily, 400, body)
      assert ProviderError.message(e) == "Tavily couldn't handle the request: Bad query"
    end
  end
end
