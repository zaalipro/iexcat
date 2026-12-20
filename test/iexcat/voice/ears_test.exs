defmodule Iexcat.Voice.EarsTest do
  # Not async: it reads Settings and the node-wide Keys table.
  use Iexcat.DataCase

  alias Iexcat.{Keys, ProviderError, Settings}
  alias Iexcat.Voice.Ears

  @fake "iexcat-fake-key-0000"
  @green "Please remember that my favourite colour is green."

  setup do
    :ets.delete(Keys, "cohere")
    :ok
  end

  defp cohere(model, language) do
    Ears.begin(
      %{"ears" => %{"provider" => "cohere", "model" => model, "language" => language}},
      self()
    )
  end

  defp groq do
    Ears.begin(
      %{
        "ears" => %{"provider" => "groq", "model" => "whisper-large-v3-turbo", "language" => nil}
      },
      self()
    )
  end

  defp loud(n), do: :binary.copy(<<1000::signed-little-16>>, n)

  test "a Cohere turn uses a 2.0 transcribe model whatever was stored" do
    assert %{provider: :cohere, model: "cohere-transcribe-2.0"} =
             cohere("whisper-large-v3-turbo", nil)

    assert cohere("cohere-transcribe-03-2026", nil).model == "cohere-transcribe-2.0"
    assert cohere(nil, nil).model == "cohere-transcribe-2.0"

    assert %{model: "cohere-transcribe-2.0-nano", language: "es"} =
             cohere("cohere-transcribe-2.0-nano", "es")
  end

  # No key is stored, so a request would end in a missing-key error.
  test "a silent or short Cohere turn is empty, with no request" do
    silent = cohere("cohere-transcribe-2.0", nil) |> Ears.audio(:binary.copy(<<0, 0>>, 16_000))
    assert {:ok, ""} = Ears.finish(silent)

    short = cohere("cohere-transcribe-2.0", nil) |> Ears.audio(loud(3_000))
    assert {:ok, ""} = Ears.finish(short)
  end

  test "a loud Cohere turn with no key stored is a missing Cohere key" do
    state = cohere("cohere-transcribe-2.0", nil) |> Ears.audio(loud(16_000))

    assert {:error, %ProviderError{provider: :cohere, kind: :auth, detail: "no key stored"}} =
             Ears.finish(state)
  end

  # A request with the made-up key would come back as :auth with status 401.
  test "a language Cohere can't transcribe fails the turn without a request" do
    :ok = Settings.put_secret("cohere", @fake)

    for language <- ["ka", "ru"] do
      state = cohere("cohere-transcribe-2.0", language) |> Ears.audio(loud(16_000))

      assert {:error, %ProviderError{provider: :cohere, kind: :bad_request, status: nil}} =
               Ears.finish(state)
    end
  end

  test "Groq turns still buffer and ask for a Groq key" do
    groq = fn ->
      Ears.begin(
        %{
          "ears" => %{
            "provider" => "groq",
            "model" => "whisper-large-v3-turbo",
            "language" => nil
          }
        },
        self()
      )
    end

    assert %{provider: :groq} = groq.()

    assert {:ok, ""} = groq.() |> Ears.audio(:binary.copy(<<0, 0>>, 16_000)) |> Ears.finish()

    assert {:error, %ProviderError{provider: :groq, kind: :auth, detail: "no key stored"}} =
             groq.() |> Ears.audio(loud(16_000)) |> Ears.finish()
  end

  # No ElevenLabs key is stored, so no socket opens; a relay keeps no audio either.
  test "Groq and Cohere turns keep their audio, ElevenLabs turns none" do
    assert groq() |> Ears.audio(loud(8_000)) |> Ears.audio(loud(8_000)) |> Ears.pcm() ==
             loud(16_000)

    assert cohere("cohere-transcribe-2.0", nil) |> Ears.audio(loud(8_000)) |> Ears.pcm() ==
             loud(8_000)

    elevenlabs =
      Ears.begin(
        %{"ears" => %{"provider" => "elevenlabs", "model" => nil, "language" => nil}},
        self()
      )

    assert Ears.pcm(elevenlabs) == nil
  end

  # No key is stored: a request would end in that provider's missing-key error.
  test "a turn joined after earlier audio may hold 60 s in all; more is too long, with no request" do
    for {state, provider} <- [{groq(), :groq}, {cohere("cohere-transcribe-2.0", nil), :cohere}] do
      state = Ears.audio(state, loud(16_000))

      assert :too_long = Ears.finish_joined(state, loud(59 * 16_000 + 1))

      assert {:error, %ProviderError{provider: ^provider, kind: :auth, detail: "no key stored"}} =
               Ears.finish_joined(state, loud(59 * 16_000))
    end
  end

  @tag :groq
  test "a Groq turn joined after earlier speech is transcribed as one, in order" do
    :ok = Settings.put_secret("groq", System.get_env("GROQ_API_KEY"))
    %{pcm16k: front} = Test.Speech.say("Front, center.")
    %{pcm16k: green} = Test.Speech.say(@green)

    assert {:ok, text} = groq() |> Ears.audio(green) |> Ears.finish_joined(front)
    assert text =~ ~r/center.*green/is
  end

  @tag :cohere
  test "a rejected main Cohere key hands over to the backup, with the language detected" do
    :ok = Settings.put_secret("cohere", @fake)
    :ok = Settings.add_backup_key("cohere", System.get_env("COHERE_API_KEY"))
    %{pcm16k: pcm} = Test.Speech.say(@green)

    state = cohere("cohere-transcribe-2.0", nil) |> Ears.audio(pcm)

    assert {:ok, text} = Ears.finish(state)
    assert String.downcase(text) =~ "green"
    assert Keys.in_use("cohere", Settings.keys("cohere")) == 1
  end
end
