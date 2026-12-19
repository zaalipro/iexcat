defmodule Iexcat.Live do
  @moduledoc """
  Helpers for live provider tests.

  Groq's free tier allows about 10 requests a minute and 100 a day per model,
  shared by every live test on the key. `retrying/2` waits out a per-minute
  429, gives up at once on a spent daily quota, and returns any other result
  unchanged, so assertions still see real failures.
  """

  def retrying(fun, attempts \\ 6) do
    case fun.() do
      # A spent daily quota won't come back within a test run.
      {:error, %{kind: :rate_limited, detail: "Rate limit reached" <> _ = detail}} = error
      when attempts > 1 ->
        if String.contains?(detail, "per day"), do: error, else: wait_and_retry(fun, attempts)

      {:error, %{kind: :rate_limited}} when attempts > 1 ->
        wait_and_retry(fun, attempts)

      result ->
        result
    end
  end

  defp wait_and_retry(fun, attempts) do
    Process.sleep(10_000)
    retrying(fun, attempts - 1)
  end

  @doc """
  Groq Brain config for live session tests. Groq's free tier allows 100
  requests a day per model, so session tests default to openai/gpt-oss-20b
  (override with IEXCAT_TEST_BRAIN_MODEL) and leave gpt-oss-120b to the Brain
  adapter tests.
  """
  def groq_brain do
    %{
      format: "openai_chat",
      base_url: "https://api.groq.com/openai/v1",
      api_key: System.get_env("GROQ_API_KEY"),
      model: System.get_env("IEXCAT_TEST_BRAIN_MODEL", "openai/gpt-oss-20b")
    }
  end

  @doc """
  Whether Groq text-to-speech works for this key (the Orpheus terms must be
  accepted once on the Groq account). Probed once per test run.
  """
  def groq_tts? do
    case :persistent_term.get({__MODULE__, :groq_tts}, nil) do
      nil ->
        ok? =
          match?(
            {:ok, _},
            System.get_env("GROQ_API_KEY") &&
              retrying(fn ->
                Iexcat.Providers.Groq.speak(
                  System.get_env("GROQ_API_KEY"),
                  "Hi.",
                  "canopylabs/orpheus-v1-english",
                  "autumn"
                )
              end)
          )

        :persistent_term.put({__MODULE__, :groq_tts}, ok?)
        ok?

      ok? ->
        ok?
    end
  end

  @doc """
  Mouth settings for live session tests: Groq Orpheus when it works, else
  ElevenLabs Flash with the premade voice Jessica (the free plan can't use
  library voices). Tests that make the mouth speak carry the :tts tag, which
  test_helper excludes unless Groq speech works or IEXCAT_TEST_ELEVENLABS_CREDITS=1
  allows spending ElevenLabs characters.
  """
  def test_mouth do
    base = Iexcat.Settings.get()["mouth"]

    if groq_tts?() do
      %{base | "provider" => "groq", "groq_voice" => "troy"}
    else
      %{
        base
        | "provider" => "elevenlabs",
          "model" => "eleven_flash_v2_5",
          "voice_id" => "cgSgspJ2msm6clMCkdW9",
          "voice_name" => "Jessica"
      }
    end
  end
end
