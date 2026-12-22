defmodule Iexcat.KeysTest do
  # Not async: which key worked last is remembered per provider for the whole node.
  use ExUnit.Case

  import Iexcat.Live, only: [retrying: 1]

  alias Iexcat.{Brain, Keys, ProviderError}
  alias Iexcat.Brain.Request
  alias Iexcat.Providers.{ElevenLabs, Groq}

  @moduletag timeout: 300_000

  setup do
    for name <- ~w(groq elevenlabs cohere brain), do: :ets.delete(Keys, name)
    :ok
  end

  # Runs with_rotation and returns its result plus the indexes (never the
  # keys, so a failing assertion prints no key) of the keys `fun` was given.
  defp rotate(name, keys, fun, opts \\ []) do
    ref = make_ref()

    result =
      Keys.with_rotation(
        name,
        keys,
        fn key ->
          send(self(), {ref, Enum.find_index(keys, &(&1 == key))})
          fun.(key)
        end,
        opts
      )

    {result, collect(ref)}
  end

  defp collect(ref) do
    receive do
      {^ref, index} -> [index | collect(ref)]
    after
      0 -> []
    end
  end

  test "no keys is a missing key error for the provider" do
    assert {:error, %ProviderError{provider: :groq, kind: :auth, detail: "no key stored"}} =
             Keys.with_rotation("groq", [], fn _ -> flunk("no key to try") end)

    assert {:error, %ProviderError{provider: :cohere, kind: :auth, detail: "no key stored"}} =
             Keys.with_rotation("cohere", [], fn _ -> flunk("no key to try") end)

    assert {:error, %ProviderError{provider: :brain, kind: :auth}} =
             Keys.with_rotation("brain", [], fn _ -> :ok end)

    for {name, provider} <- [{"tavily", :tavily}, {"brave", :brave}] do
      assert {:error, %ProviderError{provider: ^provider, kind: :auth}} =
               Keys.with_rotation(name, [], fn _ -> :ok end)
    end

    assert Keys.in_use("groq", []) == nil
  end

  test "a forgotten provider starts again from its first key" do
    keys = ["key_one", "key_two"]

    works_second = fn key ->
      if key == "key_two", do: :ok, else: {:error, %ProviderError{kind: :auth}}
    end

    assert {:ok, [0, 1]} = rotate("groq", keys, works_second)
    assert {:ok, [1]} = rotate("groq", keys, works_second)
    assert :ok = rotate("elevenlabs", keys, works_second) |> elem(0)

    assert Keys.forget("groq") == :ok
    assert Keys.in_use("groq", keys) == nil
    assert {:ok, [0, 1]} = rotate("groq", keys, works_second)
    # Other providers keep theirs.
    assert Keys.in_use("elevenlabs", keys) == 1
  end

  # A reply holds its own copy of the list, so a call on the old order can
  # finish after the keys were reordered (and forgotten).
  test "a key that worked in the old order is not tried first in a new one" do
    [a, b] = old = ["key_a", "key_b"]
    new = [b, a]
    works = fn _key -> :ok end

    assert {:ok, [0]} = rotate("groq", old, works)
    assert Keys.in_use("groq", old) == 0
    assert Keys.in_use("groq", new) == nil

    :ok = Keys.forget("groq")
    # The in-flight reply's next piece, on its copy of the old order.
    assert {:ok, [0]} = rotate("groq", old, works)

    assert Keys.in_use("groq", new) == nil
    assert {:ok, [0]} = rotate("groq", new, works)
    assert Keys.in_use("groq", new) == 0
    # The same list again keeps its working key.
    assert {:ok, [0]} = rotate("groq", new, works)
  end

  test "adding or removing another key keeps the working key, reordering doesn't" do
    [a, b, c] = ["key_a", "key_b", "key_c"]
    works_b = fn key -> if key == b, do: :ok, else: {:error, %ProviderError{kind: :auth}} end

    assert {:ok, [0, 1]} = rotate("groq", [a, b, c], works_b)
    assert Keys.in_use("groq", [a, b]) == 1
    assert Keys.in_use("groq", [a, b, c, "key_d"]) == 1
    assert Keys.in_use("groq", [c, a, b]) == nil
    assert Keys.in_use("groq", [b, a]) == nil
    # Straight to the working key after a removal.
    assert {:ok, [1]} = rotate("groq", [a, b], works_b)
  end

  # Every key is limited on the first pass only. The wait Groq names is
  # waited out, unless it is past the caller's max_wait_ms.
  test "a rate limit is waited out only within the caller's max wait" do
    keys = ["key_one", "key_two"]

    limited = %ProviderError{
      provider: :groq,
      kind: :rate_limited,
      detail: "Please try again in 1ms."
    }

    limited_once = fn ->
      calls = :counters.new(1, [])

      fn _key ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) <= length(keys), do: {:error, limited}, else: :ok
      end
    end

    assert {:ok, [0, 1, 0]} = rotate("groq", keys, limited_once.())
    assert {{:error, ^limited}, [0, 1]} = rotate("groq", keys, limited_once.(), max_wait_ms: 0)
  end

  # Groq's free tier allows 7,000 to 8,000 (input) tokens a minute per model
  # and answers "Please try again in N s" past it. Five 1,700-token prompts go
  # over it whatever earlier tests used, and each needs at most ~15 s of refill.
  @tag :groq
  test "a per-minute limit on every key is waited out" do
    brain = Iexcat.Live.groq_brain()
    keys = [brain.api_key]
    prompt = String.duplicate("hello ", 1_700)

    call = fn key ->
      case Req.post(brain.base_url <> "/chat/completions",
             auth: {:bearer, key},
             retry: false,
             json: %{
               model: brain.model,
               max_completion_tokens: 1,
               messages: [%{role: "user", content: prompt}]
             }
           ) do
        {:ok, %{status: 200}} ->
          :ok

        {:ok, %{status: status, body: body}} ->
          {:error, ProviderError.from_response(:groq, status, body)}

        {:error, e} ->
          {:error, ProviderError.network(:groq, e)}
      end
    end

    runs = for _ <- 1..5, do: rotate("groq", keys, call)

    assert Enum.map(runs, &elem(&1, 0)) == List.duplicate(:ok, 5)
    # 8,500 tokens within seconds: at least one call was limited, waited and tried again.
    assert runs |> Enum.map(&length(elem(&1, 1))) |> Enum.sum() >= 6
  end

  @tag :groq
  test "a rejected key hands over to the next, which is then tried first" do
    keys = ["gsk_invalid_backup_test", System.get_env("GROQ_API_KEY")]

    assert {{:ok, %{ears: [_ | _]}}, [0, 1]} =
             rotate("groq", keys, &retrying(fn -> Groq.list_models(&1) end))

    assert Keys.in_use("groq", keys) == 1
    assert Keys.in_use("groq", [hd(keys)]) == nil

    assert {{:ok, _}, [1]} = rotate("groq", keys, &retrying(fn -> Groq.list_models(&1) end))
  end

  @tag :groq
  test "when every key is rejected, each is tried once and the error returned" do
    keys = ["gsk_invalid_backup_one", "gsk_invalid_backup_two"]

    assert {{:error, %ProviderError{provider: :groq, kind: :auth}}, [0, 1]} =
             rotate("groq", keys, &Groq.list_models/1)

    assert Keys.in_use("groq", keys) == nil
  end

  @tag :groq
  test "a key saved twice is tried once" do
    keys = ["gsk_invalid_backup_one", "gsk_invalid_backup_one"]

    assert {{:error, %ProviderError{kind: :auth}}, [0]} =
             rotate("groq", keys, &Groq.list_models/1)
  end

  # Needs a second Groq key to rotate to.
  @tag :groq_old
  test "a model whose terms aren't accepted rotates too" do
    keys = [System.get_env("GROQ_API_KEY"), System.get_env("GROQ_API_KEY_OLD")]

    speak = fn key ->
      retrying(fn -> Groq.speak(key, "Hi.", "canopylabs/orpheus-v1-english", "autumn") end)
    end

    assert {{:error, %ProviderError{kind: :terms_required}}, [0, 1]} =
             rotate("groq", keys, speak)
  end

  @tag :groq
  test "an error the key can't fix is returned without trying another key" do
    keys = [System.get_env("GROQ_API_KEY"), System.get_env("GROQ_API_KEY_OLD")]
    config = %{Iexcat.Live.groq_brain() | model: "no-such/model-for-iexcat-tests"}
    request = %Request{messages: [%{role: :user, content: "Say OK."}]}

    assert {{:error, %ProviderError{kind: kind}}, [0]} =
             rotate("brain", keys, fn key ->
               retrying(fn ->
                 Brain.stream(%{config | api_key: key}, request, fn _ -> :ok end)
               end)
             end)

    assert kind in [:not_found, :bad_request]
  end

  @tag :elevenlabs
  test "elevenlabs hands over from a rejected key" do
    keys = ["sk_invalid_backup_test", System.get_env("ELEVENLABS_API_KEY")]

    assert {{:ok, %{tier: tier}}, [0, 1]} = rotate("elevenlabs", keys, &ElevenLabs.user_info/1)
    assert is_binary(tier)
    assert Keys.in_use("elevenlabs", keys) == 1
  end

  @tag :groq
  test "a brain stream hands over from a rejected key before anything streamed" do
    keys = ["gsk_invalid_backup_test", System.get_env("GROQ_API_KEY")]
    config = Iexcat.Live.groq_brain() |> Map.delete(:api_key) |> Map.put(:api_keys, keys)
    request = %Request{messages: [%{role: :user, content: "Say OK."}]}
    parent = self()

    assert {:ok, %{text: text}} =
             retrying(fn ->
               Brain.stream(config, request, fn
                 {:text, delta} -> send(parent, {:delta, delta})
                 _ -> :ok
               end)
             end)

    assert text != ""
    assert_received {:delta, _}
    assert Keys.in_use("brain", keys) == 1
  end
end
