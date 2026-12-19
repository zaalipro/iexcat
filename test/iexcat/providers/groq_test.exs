defmodule Iexcat.Providers.GroqTest do
  use ExUnit.Case, async: true

  alias Iexcat.Providers.Groq

  @moduletag :groq

  defp key, do: System.get_env("GROQ_API_KEY")

  test "list_models classifies whisper and orpheus" do
    assert {:ok, %{ears: ears, mouth: mouth, chat: chat}} = Groq.list_models(key())
    assert "whisper-large-v3-turbo" in ears
    assert "canopylabs/orpheus-v1-english" in mouth
    assert is_list(chat)
  end

  @tag :groq_tts
  test "speak returns pcm and a sample rate" do
    assert {:ok, %{pcm: pcm, rate: rate}} =
             Groq.speak(key(), "Hello there.", "canopylabs/orpheus-v1-english", "troy")

    assert rate > 8000
    assert byte_size(pcm) > rate
  end

  @tag :groq_tts
  test "speech round-trips through whisper" do
    %{wav16k: wav} = Test.Speech.say("Hello there, how are you today?")

    assert {:ok, text} = Groq.transcribe(key(), wav, "whisper-large-v3-turbo", "en")
    assert String.contains?(String.downcase(text), "hello")
  end

  test "bad key is classified as auth" do
    assert {:error, %{kind: :auth}} = Groq.list_models("gsk_invalid")
  end
end
