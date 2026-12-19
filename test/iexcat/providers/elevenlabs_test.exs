defmodule Iexcat.Providers.ElevenLabsTest do
  # Total ElevenLabs synthesis in this file: "Hi there." (9 characters).
  use ExUnit.Case, async: true

  alias Iexcat.Audio.Wav
  alias Iexcat.Providers.{ElevenLabs, ElevenLabsSTT}

  @moduletag :elevenlabs

  # "Front, center" spoken by a person (ALSA's Front_Center.wav), 16 kHz mono.
  @speech "test/fixtures/speech/front_center_16k.wav"

  defp key, do: System.get_env("ELEVENLABS_API_KEY")

  test "list_models includes flash v2.5 and hides turbo" do
    assert {:ok, models} = ElevenLabs.list_models(key())
    ids = Enum.map(models, & &1.id)

    assert "eleven_flash_v2_5" in ids
    refute "eleven_turbo_v2" in ids
    refute "eleven_turbo_v2_5" in ids
    assert Enum.all?(models, &(is_binary(&1.name) and is_list(&1.languages)))
  end

  test "list_voices returns every account voice with a preview" do
    assert {:ok, voices} = ElevenLabs.list_voices(key())

    assert length(voices) > 0
    assert Enum.all?(voices, &is_binary(&1.preview_url))
    assert "Jessica" in Enum.map(voices, & &1.name)
  end

  test "user_info reports characters left" do
    assert {:ok, %{tier: tier, chars_left: left}} = ElevenLabs.user_info(key())
    assert is_binary(tier)
    assert is_integer(left) and left >= 0
  end

  @tag :elevenlabs_credits
  test "speak_stream yields whole-sample pcm" do
    # The free plan can only use premade voices through the API.
    {:ok, voices} = ElevenLabs.list_voices(key())
    voice = Enum.find(voices, &(&1.category == "premade"))
    me = self()

    settings = %{
      model: "eleven_flash_v2_5",
      voice_id: voice.id,
      speed: 1.0,
      stability: 0.5,
      similarity: 0.75
    }

    assert :ok =
             ElevenLabs.speak_stream(key(), "Hi there.", settings, &send(me, {:chunk, &1}))

    sizes = collect_chunk_sizes([])
    assert Enum.sum(sizes) > 0
    assert Enum.all?(sizes, &(rem(&1, 2) == 0))
  end

  # A crash report prints the process state. The key here is made up, so the
  # socket is refused before any audio: nothing is spent.
  test "realtime STT keeps its key out of the process state" do
    Process.flag(:trap_exit, true)
    fake = "sk_state_check_#{System.unique_integer([:positive])}"
    {:ok, stt} = ElevenLabsSTT.start_link(fake, %{model: "scribe_v2_realtime"}, self())

    refute inspect(:sys.get_state(stt), limit: :infinity, printable_limit: :infinity) =~ fake
    assert_receive {:stt_error, %{provider: :elevenlabs}}, 15_000
  end

  @tag :elevenlabs_credits
  test "realtime STT commits a transcript" do
    {:ok, %{pcm: pcm, rate: 16_000}} = Wav.decode(File.read!(@speech))

    {:ok, stt} =
      ElevenLabsSTT.start_link(key(), %{model: "scribe_v3_live", language: nil}, self())

    # 100 ms frames at 16 kHz PCM16: 3,200 bytes each, sent in real time.
    for <<frame::binary-size(3200) <- pcm>> do
      ElevenLabsSTT.send_audio(stt, frame)
      Process.sleep(100)
    end

    ElevenLabsSTT.commit(stt)

    assert_receive {:stt_committed, text}, 15_000
    text = String.downcase(text)
    assert String.contains?(text, "front") or String.contains?(text, "center")

    ElevenLabsSTT.close(stt)
  end

  defp collect_chunk_sizes(acc) do
    receive do
      {:chunk, chunk} -> collect_chunk_sizes([byte_size(chunk) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
