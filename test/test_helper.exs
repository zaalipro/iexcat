# Live provider tests are tagged by the key they need. A tag whose key is
# missing is excluded and listed here, never silently skipped.
present? = fn vars -> Enum.all?(vars, &(System.get_env(&1) not in [nil, ""])) end

live_tags = [
  groq: ["GROQ_API_KEY"],
  groq_old: ["GROQ_API_KEY", "GROQ_API_KEY_OLD"],
  groq_responses: ["GROQ_API_KEY"],
  elevenlabs: ["ELEVENLABS_API_KEY"],
  cohere: ["COHERE_API_KEY"],
  anthropic: ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL"],
  responses_live: ["RESPONSES_API_KEY", "RESPONSES_BASE_URL", "RESPONSES_MODEL"],
  tavily_mcp: ["TAVILY_HIKARI_TOKEN", "TAVILY_MCP_URL"],
  brave: ["BRAVE_API_KEY"]
]

missing = for {tag, vars} <- live_tags, not present?.(vars), do: tag

# Groq text-to-speech needs the Orpheus terms accepted once on the Groq account.
missing =
  cond do
    :groq in missing ->
      [:groq_tts | missing]

    Iexcat.Live.groq_tts?() ->
      missing

    true ->
      IO.puts(
        "Excluded :groq_tts tests: accept the Orpheus terms at " <>
          "https://console.groq.com/playground?model=canopylabs%2Forpheus-v1-english"
      )

      [:groq_tts | missing]
  end

# ElevenLabs speech and transcription spend account credits, so tests that
# use them (:elevenlabs_credits) run only with IEXCAT_TEST_ELEVENLABS_CREDITS=1.
# :tts tests make the session speak: Groq Orpheus when it works, otherwise
# ElevenLabs, which needs the same opt-in.
elevenlabs_credits? =
  System.get_env("IEXCAT_TEST_ELEVENLABS_CREDITS") == "1" and :elevenlabs not in missing

missing = if elevenlabs_credits?, do: missing, else: [:elevenlabs_credits | missing]

missing =
  if :groq_tts not in missing or elevenlabs_credits?,
    do: missing,
    else: [:tts | missing]

if missing != [] do
  IO.puts(
    "Excluded live tests (missing keys or access): #{Enum.map_join(missing, ", ", &inspect/1)}"
  )
end

ExUnit.start(exclude: missing, timeout: 120_000)
Ecto.Adapters.SQL.Sandbox.mode(Iexcat.Repo, :manual)
