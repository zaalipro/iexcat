defmodule Test.SessionHelpers do
  @moduledoc """
  Helpers for the session process tests. Import it.

  The test process is the session's client: `start_session/1` attaches it,
  so it gets the session's `{:session_event, event}` messages. Brain
  requests go to `Test.FakeBrain`, which the test starts and answers, and
  Groq's speech and transcription to `Test.FakeSpeech` (`put_speech/1`).
  """

  import ExUnit.Assertions, only: [assert_receive: 2, flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Iexcat.{Keys, Mcp, Settings}
  alias Iexcat.Voice.SessionServer

  # One second of 16 kHz PCM16 alternating ±10,000: loud enough for the Ears
  # to send it to be transcribed.
  @words :binary.copy(<<10_000::signed-little-16, -10_000::signed-little-16>>, 8_000)

  @doc "Starts the session's process and attaches the test process as its client."
  @spec start_session(Iexcat.Sessions.Session.t()) :: pid()
  def start_session(session) do
    pid = start_supervised!({SessionServer, session.id})
    %{state: :idle} = SessionServer.attach(pid, self())
    pid
  end

  @doc "Points the Brain at `base_url`, an OpenAI Chat Completions endpoint, with `model`."
  @spec put_brain(String.t(), String.t()) :: :ok
  def put_brain(base_url, model \\ "test-model") do
    brain = %{
      "format" => "openai_chat",
      "base_url" => base_url,
      "model" => model,
      "effort" => nil
    }

    :ok = Settings.put(["brain"], brain)
  end

  @doc """
  Sets up Tavily for web search: the MCP server at `url`, with the first of
  `tokens` as the main token and the rest as backups. `Iexcat.Keys` and
  `Iexcat.Mcp` remember things node-wide, and ports are reused between
  tests, so what they knew about this provider and URL is forgotten.
  """
  @spec put_search(String.t(), [String.t(), ...]) :: :ok
  def put_search(url, [main | backups]) do
    :ok = Settings.put(["search", "tavily_url"], url)
    :ok = Settings.put_secret("tavily", main)
    for token <- backups, do: :ok = Settings.add_backup_key("tavily", token)
    :ok = Keys.forget("tavily")
    :ok = Mcp.forget(url)
  end

  @doc """
  Groq for the Ears and the Mouth, at `url` (`Test.FakeSpeech`), with a fake
  key of its own: `Iexcat.Catalog` remembers a key whose speech was refused.
  `:groq_base_url` is app env, so call it from an `async: false` test; the
  old value is put back when the test exits.
  """
  @spec put_speech(String.t()) :: :ok
  def put_speech(url) do
    previous = Application.fetch_env(:iexcat, :groq_base_url)
    on_exit(fn -> restore_groq_base_url(previous) end)
    Application.put_env(:iexcat, :groq_base_url, url)
    :ok = Settings.put(["ears", "provider"], "groq")
    :ok = Settings.put(["mouth", "provider"], "groq")
    :ok = Settings.put_secret("groq", "gsk_fake_#{System.unique_integer([:positive])}")
  end

  defp restore_groq_base_url({:ok, url}), do: Application.put_env(:iexcat, :groq_base_url, url)
  defp restore_groq_base_url(:error), do: Application.delete_env(:iexcat, :groq_base_url)

  @doc """
  Sets web search timings (`Iexcat.Voice.Delivery.timing/0`), such as
  `gap_ms: 1_000`, over the test config's. `:web_search_timing` is app env,
  so call it from an `async: false` test; the old timings are put back when
  the test exits.
  """
  @spec put_timing(keyword()) :: :ok
  def put_timing(timings) do
    previous = Application.fetch_env(:iexcat, :web_search_timing)
    on_exit(fn -> restore_timing(previous) end)
    timing = Application.get_env(:iexcat, :web_search_timing, [])
    Application.put_env(:iexcat, :web_search_timing, Keyword.merge(timing, timings))
  end

  defp restore_timing({:ok, timing}), do: Application.put_env(:iexcat, :web_search_timing, timing)
  defp restore_timing(:error), do: Application.delete_env(:iexcat, :web_search_timing)

  @doc """
  Plays what the session says: acknowledges every `{:sentence_done, turn,
  idx}` until `{:state, until}` arrives, skipping the other events. Flunks on
  an earlier `{:state, :idle}` unless `until` is `:idle`. So first assert any
  state sent before the reply speaks, such as the `{:state, :thinking}` of
  `SessionServer.text/3`.
  """
  @spec play(pid(), atom()) :: :ok
  def play(pid, until \\ :listening) do
    receive do
      {:session_event, {:sentence_done, turn, idx}} ->
        SessionServer.client(pid, {:played, turn, idx})
        play(pid, until)

      {:session_event, {:state, ^until}} ->
        :ok

      {:session_event, {:state, :idle}} ->
        flunk("idle before #{until}")

      {:session_event, _event} ->
        play(pid, until)
    after
      5_000 -> flunk("no #{until} state")
    end
  end

  @doc "A spoken turn of 1 s, loud enough to be transcribed: `turn_start`, the audio, `turn_end`."
  @spec speak_words(pid()) :: :ok
  def speak_words(pid) do
    SessionServer.client(pid, :turn_start)
    SessionServer.client(pid, {:audio, @words})
    SessionServer.client(pid, :turn_end)
  end

  @doc "The session's events to the test process, up to and including `{:state, state}`."
  @spec events_until(atom()) :: [term()]
  def events_until(state) do
    receive do
      {:session_event, {:state, ^state} = event} -> [event]
      {:session_event, event} -> [event | events_until(state)]
    after
      5_000 -> flunk("no #{state} state")
    end
  end

  @doc """
  Answers Brain request `n` with `reply`, as `Test.FakeBrain.answer/2` takes
  it, and waits until the session has the reply task's result.
  """
  @spec answer_and_end(pid(), pos_integer(), term()) :: :ok
  def answer_and_end(pid, n, reply) do
    %{task: %Task{pid: task}} = :sys.get_state(pid)
    ref = Process.monitor(task)
    :ok = Test.FakeBrain.answer(n, reply)
    assert_receive {:DOWN, ^ref, :process, ^task, :normal}, 5_000
    _ = :sys.get_state(pid)
    :ok
  end
end
