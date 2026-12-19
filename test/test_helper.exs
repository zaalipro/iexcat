# Live provider tests are tagged by the key they need. A tag whose key is
# missing is excluded and listed here, never silently skipped.
present? = fn vars -> Enum.all?(vars, &(System.get_env(&1) not in [nil, ""])) end

live_tags = [
  groq: ["GROQ_API_KEY"],
  groq_responses: ["GROQ_API_KEY"],
  elevenlabs: ["ELEVENLABS_API_KEY"],
  anthropic: ["ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL"],
  responses_live: ["RESPONSES_API_KEY", "RESPONSES_BASE_URL", "RESPONSES_MODEL"]
]

missing = for {tag, vars} <- live_tags, not present?.(vars), do: tag

if missing != [] do
  IO.puts("Excluded live tests (missing keys): #{Enum.map_join(missing, ", ", &inspect/1)}")
end

ExUnit.start(exclude: missing, timeout: 120_000)
Ecto.Adapters.SQL.Sandbox.mode(Iexcat.Repo, :manual)
