defmodule Iexcat.KeysTest do
  # Not async: which key worked last is remembered per provider for the whole node.
  use ExUnit.Case

  import Iexcat.Live, only: [retrying: 1]

  alias Iexcat.{Brain, Keys, ProviderError}
  alias Iexcat.Brain.Request
  alias Iexcat.Providers.{ElevenLabs, Groq}

  @moduletag timeout: 300_000

  setup do
    for name <- ~w(groq elevenlabs brain), do: :ets.delete(Keys, name)
    :ok
  end

  # Runs with_rotation and returns its result plus the indexes (never the
  # keys, so a failing assertion prints no key) of the keys `fun` was given.
  defp rotate(name, keys, fun) do
    ref = make_ref()

    result =
      Keys.with_rotation(name, keys, fn key ->
        send(self(), {ref, Enum.find_index(keys, &(&1 == key))})
        fun.(key)
      end)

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

    assert {:error, %ProviderError{provider: :brain, kind: :auth}} =
             Keys.with_rotation("brain", [], fn _ -> :ok end)

    assert Keys.in_use("groq", []) == nil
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

  @tag :groq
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
