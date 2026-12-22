defmodule Iexcat.CatalogTest do
  use Iexcat.DataCase

  import Iexcat.Live, only: [retrying: 1]
  import Test.FakeHttp, only: [requests: 1]

  alias Iexcat.{Catalog, ProviderError, Settings}
  alias Test.{FakeBrave, FakeHttp, FakeMcp}

  # Rate-limit retries below can wait up to a minute per call.
  @moduletag timeout: 300_000

  # Takes the secret's name, not the key, so a failing assertion never prints a key.
  defp cached?(kind, secret) do
    :ets.member(Catalog, {kind, :crypto.hash(:sha256, hd(Settings.keys(secret)))})
  end

  test "lists need a stored key" do
    assert {:error, %ProviderError{provider: :groq, kind: :auth}} = Catalog.groq_models()

    assert {:error, %ProviderError{provider: :elevenlabs, kind: :auth}} =
             Catalog.elevenlabs_voices()

    assert {:error, %ProviderError{provider: :elevenlabs, kind: :auth}} =
             Catalog.elevenlabs_user()
  end

  @tag :groq
  test "groq models are cached per key until refreshed" do
    key = System.get_env("GROQ_API_KEY")
    :ok = Settings.put_secret("groq", key)

    assert {:ok, %{ears: ears, mouth: mouth}} = retrying(fn -> Catalog.groq_models() end)
    assert "whisper-large-v3-turbo" in ears
    assert "canopylabs/orpheus-v1-english" in mouth
    assert cached?(:groq_models, "groq")

    assert :ok = Catalog.refresh(:groq_models)
    refute cached?(:groq_models, "groq")
  end

  test "a rejected key is not cached" do
    :ok = Settings.put_secret("groq", "gsk_invalid")

    assert {:error, %ProviderError{kind: :auth}} = Catalog.groq_models()
    refute cached?(:groq_models, "groq")
  end

  test "a failed Groq speech recheck invalidates the cached voice status" do
    key = "gsk_invalid_speech_test"
    :ok = Settings.put_secret("groq", key)
    model = "canopylabs/orpheus-v1-english"
    id = {{:groq_mouth, model}, :crypto.hash(:sha256, key)}
    :ets.insert(Catalog, {id, {:works, "troy"}, System.monotonic_time(:millisecond)})
    on_exit(fn -> :ets.delete(Catalog, id) end)

    assert {:ok, :works} = Catalog.groq_mouth_check(model, "troy")

    assert {:error, %ProviderError{kind: :auth}} =
             Catalog.groq_mouth_check(model, "troy", :recheck)

    refute cached?({:groq_mouth, model}, "groq")
  end

  test "a working Cohere key check is reused from the cache" do
    id = {:cohere_check, :crypto.hash(:sha256, "iexcat-cached-check-0000")}
    :ets.insert(Catalog, {id, {:ok, :valid}, System.monotonic_time(:millisecond)})
    on_exit(fn -> :ets.delete(Catalog, id) end)

    assert {:ok, :valid} = Catalog.cohere_check("iexcat-cached-check-0000")
  end

  test "a rejected Cohere key check is not cached" do
    :ok = Settings.put_secret("cohere", "iexcat-fake-key-0000")

    assert {:error,
            %ProviderError{provider: :cohere, kind: :auth, status: nil, detail: "key not valid"}} =
             Catalog.cohere_check(hd(Settings.keys("cohere")))

    refute cached?(:cohere_check, "cohere")
  end

  test "a working Brave key check is reused without a request" do
    FakeBrave.start(:brave, [])
    key = "bk-catalog-0001"
    on_exit(fn -> :ets.delete(Catalog, {:brave_check, :crypto.hash(:sha256, key)}) end)

    assert {:ok, :valid} = Catalog.brave_check(key)
    assert [%{query: %{"count" => "1"}}] = requests(:brave)
    assert {:ok, :valid} = Catalog.brave_check(key)
    assert requests(:brave) == []
  end

  test "a rejected Brave key check is not cached" do
    key = "bk-catalog-0002"
    FakeBrave.start(:brave, keys: %{key => {422, "SUBSCRIPTION_TOKEN_INVALID"}})

    for _check <- 1..2 do
      assert {:error, %ProviderError{provider: :brave, kind: :auth}} = Catalog.brave_check(key)
    end

    assert [_, _] = requests(:brave)
  end

  test "a Tavily check is cached by URL and token" do
    url = FakeMcp.start(:mcp, tokens: ["th-a", "th-b"])
    other = FakeMcp.start(:other, tokens: ["th-a"])

    ids =
      for {u, token} <- [{url, "th-a"}, {url, "th-b"}, {other, "th-a"}],
          do: {:tavily_check, :crypto.hash(:sha256, u <> "\n" <> token)}

    on_exit(fn -> Enum.each(ids, &:ets.delete(Catalog, &1)) end)

    assert {:ok, :ready} = Catalog.tavily_check(url, "th-a")
    assert {:ok, :ready} = Catalog.tavily_check(url, "th-a")
    assert [_] = requests(:mcp)

    # Another token on the same server, or the same token on another
    # server, is checked on its own.
    assert {:ok, :ready} = Catalog.tavily_check(url, "th-b")
    assert [_] = requests(:mcp)
    assert {:ok, :ready} = Catalog.tavily_check(other, "th-a")
    assert [_] = requests(:other)

    assert Enum.all?(ids, &:ets.member(Catalog, &1))
  end

  @tag :elevenlabs
  test "elevenlabs models and voices are cached; the plan is always fetched" do
    key = System.get_env("ELEVENLABS_API_KEY")
    :ok = Settings.put_secret("elevenlabs", key)

    assert {:ok, models} = Catalog.elevenlabs_models()
    assert "eleven_flash_v2_5" in Enum.map(models, & &1.id)

    assert {:ok, voices} = Catalog.elevenlabs_voices()
    assert "Jessica" in Enum.map(voices, & &1.name)
    assert cached?(:elevenlabs_models, "elevenlabs")
    assert cached?(:elevenlabs_voices, "elevenlabs")

    assert {:ok, %{tier: tier, chars_left: left}} = Catalog.elevenlabs_user()
    assert is_binary(tier) and is_integer(left)
    refute cached?(:elevenlabs_user, "elevenlabs")
  end

  @tag :groq
  test "brain models come from the configured endpoint" do
    :ok = Settings.put(["brain", "base_url"], "https://api.groq.com/openai/v1")
    :ok = Settings.put_secret("brain", System.get_env("GROQ_API_KEY"))

    assert {:ok, ids} = retrying(fn -> Catalog.brain_models(Settings.brain(Settings.get())) end)
    assert "openai/gpt-oss-120b" in ids
  end

  test "brain models come from the given provider, with its own keys" do
    url =
      FakeHttp.start(:models, fn req ->
        id = "model-for-" <> (req.headers["authorization"] || "nobody")
        {200, [{"content-type", "application/json"}], Jason.encode!(%{data: [%{id: id}]})}
      end)

    {:ok, id} = Settings.add_brain()
    :ok = Settings.put([id, "base_url"], url)
    assert {:ok, ["model-for-nobody"]} = Catalog.brain_models(Settings.brain(Settings.get(), id))

    :ok = Settings.add_key(id, "sk-catalog")
    brain = Settings.brain(Settings.get(), id)
    assert {:ok, ["model-for-Bearer sk-catalog"]} = Catalog.brain_models(brain)
    assert {:ok, ["model-for-Bearer sk-other"]} = Catalog.brain_models(brain, "sk-other")
  end
end
