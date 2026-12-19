defmodule Iexcat.Voice.MouthTest do
  import Iexcat.Live, only: [retrying: 1]
  use Iexcat.DataCase

  # Rate-limit retries can wait up to a minute.
  @moduletag timeout: 300_000

  alias Iexcat.Settings
  alias Iexcat.Voice.Mouth

  @tag :groq_tts
  test "groq mouth speaks a 450-char unpunctuated text in <=200-char pieces" do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    :ok = Settings.put(["mouth", "provider"], "groq")
    settings = Settings.get()
    assert Mouth.max_chars(settings) == 200

    text =
      "the quick brown fox jumps over the lazy dog while the band plays on "
      |> String.duplicate(8)
      |> String.slice(0, 450)
      |> String.trim()

    assert String.length(text) >= 440
    refute text =~ ~r/[.!?…\n]/u

    me = self()

    result =
      retrying(fn ->
        Mouth.speak_text(settings, text, fn rate, pcm -> send(me, {:audio, rate, pcm}) end)
      end)

    assert result == :ok

    calls = collect_audio([])
    assert length(calls) >= 3

    for {rate, pcm} <- calls do
      assert rate > 8000
      assert byte_size(pcm) > 0
    end
  end

  defp collect_audio(acc) do
    receive do
      {:audio, rate, pcm} -> collect_audio([{rate, pcm} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
