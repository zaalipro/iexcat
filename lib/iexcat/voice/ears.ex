defmodule Iexcat.Voice.Ears do
  @moduledoc """
  Speech to text for one turn, with the configured Ears.

    * Groq and Cohere buffer the turn's 16 kHz PCM and transcribe it as one
      WAV at `finish/1`.
    * ElevenLabs streams audio over a fresh realtime socket per turn (the
      socket process stops after an error or close). A small relay process
      owns it: partials go to `notify` as `{:ears_partial, text}`, and
      `finish/1` commits and waits up to 10 s for the committed transcript.

  A turn with under 0.3 s of audio, or with no sample louder than about
  -50 dBFS (digital silence, a muted mic), returns `""` without a request:
  Whisper turns silence into "Thank you." and similar.

  Each provider's keys are tried in turn (`Iexcat.Keys`): Groq and Cohere per
  upload, ElevenLabs when the socket opens, before it takes any audio. Audio
  sent meanwhile waits in the relay's mailbox.

  Cohere asks for `auto` when no language is set; a language it can't
  transcribe fails the turn without a request.

  A turn holds at most 60 s of audio; later audio is dropped and `full?/1`
  turns true, so a turn whose end never comes can't grow without bound.
  `finish_joined/2` transcribes a Groq or Cohere turn joined after earlier
  audio of the same user turn, under the same 60 s cap.

  Call `begin/2` at the start of every turn and `finish/1` or `cancel/1` at
  its end.
  """

  alias Iexcat.{Keys, ProviderError, Settings}
  alias Iexcat.Audio.Wav
  alias Iexcat.Providers.{Cohere, ElevenLabsSTT, Groq}

  @rate 16_000
  # ElevenLabs refuses a commit with under 0.3 s of audio, and Groq refuses
  # very short clips, so a shorter turn counts as empty: no request at all.
  @min_bytes div(@rate * 2 * 3, 10)
  @max_bytes @rate * 2 * 60
  @commit_timeout 10_000
  @default_stt_model "scribe_v2_realtime"
  @default_cohere_model "cohere-transcribe-2.0"
  @connect_timeout 10_000
  # Peak sample level (of 32767) at or below which a turn counts as silent.
  @silence_peak 100

  @type ears_state :: map()

  @spec begin(map(), pid()) :: ears_state()
  def begin(%{"ears" => %{"provider" => "elevenlabs"} = ears}, notify) do
    case Settings.keys("elevenlabs") do
      [] ->
        %{provider: :elevenlabs, error: no_key(:elevenlabs)}

      keys ->
        model =
          if String.starts_with?(ears["model"] || "", "scribe"),
            do: ears["model"],
            else: @default_stt_model

        opts = %{model: model, language: ears["language"]}
        owner = self()
        relay = spawn(fn -> relay_init(owner, keys, opts, notify) end)
        %{provider: :elevenlabs, relay: relay, bytes: 0, loud: false}
    end
  end

  def begin(%{"ears" => %{"provider" => "cohere"} = ears}, _notify) do
    model =
      if String.starts_with?(ears["model"] || "", "cohere-transcribe-2.0"),
        do: ears["model"],
        else: @default_cohere_model

    %{provider: :cohere, model: model, language: ears["language"], pcm: [], bytes: 0, loud: false}
  end

  def begin(%{"ears" => ears}, _notify) do
    %{
      provider: :groq,
      model: ears["model"],
      language: ears["language"],
      pcm: [],
      bytes: 0,
      loud: false
    }
  end

  @spec audio(ears_state(), binary()) :: ears_state()
  def audio(%{bytes: bytes} = state, chunk) when bytes < @max_bytes do
    chunk = binary_part(chunk, 0, min(byte_size(chunk), @max_bytes - bytes))
    state = %{state | bytes: bytes + byte_size(chunk), loud: state.loud or loud?(chunk)}

    case state do
      %{pcm: pcm} ->
        %{state | pcm: [pcm, chunk]}

      %{relay: relay} ->
        send(relay, {:audio, chunk})
        state
    end
  end

  def audio(state, _chunk), do: state

  @doc "Whether the turn holds its maximum of 60 s of audio."
  @spec full?(ears_state()) :: boolean()
  def full?(%{bytes: bytes}), do: bytes >= @max_bytes
  def full?(_state), do: false

  @spec finish(ears_state()) :: {:ok, String.t()} | {:error, ProviderError.t()}
  def finish(%{error: error}), do: {:error, error}

  def finish(%{provider: provider} = state) when provider in [:groq, :cohere] do
    case IO.iodata_to_binary(state.pcm) do
      pcm when byte_size(pcm) < @min_bytes or not state.loud -> {:ok, ""}
      pcm -> transcribe(state, Wav.encode(pcm, @rate))
    end
  end

  def finish(%{provider: :elevenlabs, relay: relay, bytes: bytes, loud: loud})
      when bytes < @min_bytes or not loud do
    send(relay, :cancel)
    {:ok, ""}
  end

  def finish(%{provider: :elevenlabs, relay: relay}) do
    ref = make_ref()
    mon = Process.monitor(relay)
    send(relay, {:finish, self(), ref})

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, _, _} ->
        {:error, stt_ended()}
    after
      @commit_timeout + 1_000 ->
        Process.demonitor(mon, [:flush])
        send(relay, :cancel)
        {:error, timeout()}
    end
  end

  @doc """
  Transcribes a Groq or Cohere turn's audio joined after `prior`, earlier
  audio of the same user turn, as one WAV. Joined audio over 60 s returns
  `:too_long` without a request. It only improves words the caller already
  has, so a rate limit is not waited out.
  """
  @spec finish_joined(ears_state(), binary()) ::
          {:ok, String.t()} | {:error, ProviderError.t()} | :too_long
  def finish_joined(%{pcm: pcm} = state, prior) do
    case IO.iodata_to_binary([prior, pcm]) do
      joined when byte_size(joined) > @max_bytes -> :too_long
      joined -> transcribe(state, Wav.encode(joined, @rate), max_wait_ms: 0)
    end
  end

  @doc "The turn's audio so far, or nil when the provider keeps none (ElevenLabs)."
  @spec pcm(ears_state()) :: binary() | nil
  def pcm(%{pcm: pcm}), do: IO.iodata_to_binary(pcm)
  def pcm(_state), do: nil

  defp transcribe(state, wav, opts \\ [])

  defp transcribe(%{provider: :groq} = state, wav, opts) do
    Keys.with_rotation(
      "groq",
      Settings.keys("groq"),
      fn key -> Groq.transcribe(key, wav, state.model, state.language) end,
      opts
    )
  end

  defp transcribe(%{provider: :cohere} = state, wav, opts) do
    Keys.with_rotation(
      "cohere",
      Settings.keys("cohere"),
      fn key -> Cohere.transcribe(key, wav, state.model, state.language) end,
      opts
    )
  end

  @spec cancel(ears_state()) :: :ok
  def cancel(%{relay: relay}) do
    send(relay, :cancel)
    :ok
  end

  def cancel(_state), do: :ok

  defp loud?(<<sample::signed-little-16, rest::binary>>),
    do: abs(sample) > @silence_peak or loud?(rest)

  defp loud?(_), do: false

  # The relay monitors its owner (so the owner never sees exit signals) and
  # traps exits from the socket process it links, recording an unexpected end
  # as an error. It stops after finish, cancel or the owner's exit.
  defp relay_init(owner, keys, opts, notify) do
    Process.flag(:trap_exit, true)
    Process.monitor(owner)

    state = %{owner: owner, stt: nil, notify: notify, error: nil, committed: []}

    case Keys.with_rotation("elevenlabs", keys, &open_stt(&1, opts)) do
      {:ok, stt} -> relay(%{state | stt: stt})
      {:error, error} -> relay(%{state | error: error})
    end
  end

  # Waits for the socket's session to start (or fail) before any audio is
  # sent; audio, finish and cancel stay in the mailbox until then.
  defp open_stt(key, opts) do
    {:ok, stt} = ElevenLabsSTT.start_link(key, opts, self())

    receive do
      {:stt_ready, ^stt} ->
        {:ok, stt}

      {:stt_error, error} ->
        await_exit(stt)
        {:error, error}

      {:EXIT, ^stt, _reason} ->
        {:error, stt_ended()}
    after
      @connect_timeout ->
        ElevenLabsSTT.close(stt)
        await_exit(stt)

        {:error,
         %ProviderError{provider: :elevenlabs, kind: :network, detail: "no session within 10 s"}}
    end
  end

  # A failed socket stops by itself; its exit must not reach the next one's relay.
  defp await_exit(stt) do
    receive do
      {:EXIT, ^stt, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp relay(state) do
    receive do
      {:stt_partial, text} ->
        send(state.notify, {:ears_partial, text})
        relay(state)

      {:audio, chunk} ->
        if state.stt, do: ElevenLabsSTT.send_audio(state.stt, chunk)
        relay(state)

      {:stt_error, error} ->
        relay(%{state | error: state.error || error})

      # The socket commits by itself after about 36 s of speech, with manual commits too.
      {:stt_committed, text} ->
        relay(%{state | committed: [String.trim(text) | state.committed]})

      {:DOWN, _mon, :process, pid, _reason} when pid == state.owner ->
        if state.stt, do: ElevenLabsSTT.close(state.stt)

      {:EXIT, pid, _reason} when pid == state.stt ->
        relay(%{state | error: state.error || stt_ended(), stt: nil})

      {:finish, from, ref} ->
        send(from, {ref, commit(state)})
        if state.stt, do: ElevenLabsSTT.close(state.stt)

      :cancel ->
        if state.stt, do: ElevenLabsSTT.close(state.stt)

      _other ->
        relay(state)
    end
  end

  defp commit(%{error: %ProviderError{} = error}), do: {:error, error}
  defp commit(%{stt: nil}), do: {:error, stt_ended()}

  defp commit(state) do
    ElevenLabsSTT.commit(state.stt)
    deadline = System.monotonic_time(:millisecond) + @commit_timeout

    with {:ok, last} <- await_commit(state, deadline) do
      {:ok,
       [last | state.committed] |> Enum.reverse() |> Enum.reject(&(&1 == "")) |> Enum.join(" ")}
    end
  end

  defp await_commit(state, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:stt_committed, text} ->
        {:ok, String.trim(text)}

      {:stt_partial, text} ->
        send(state.notify, {:ears_partial, text})
        await_commit(state, deadline)

      {:stt_error, error} ->
        {:error, error}

      {:EXIT, pid, _reason} when pid == state.stt ->
        {:error, stt_ended()}
    after
      left -> {:error, timeout()}
    end
  end

  defp no_key(provider),
    do: %ProviderError{provider: provider, kind: :auth, detail: "no key stored"}

  defp stt_ended,
    do: %ProviderError{provider: :elevenlabs, kind: :network, detail: "speech socket closed"}

  defp timeout,
    do: %ProviderError{provider: :elevenlabs, kind: :network, detail: "no transcript within 10 s"}
end
