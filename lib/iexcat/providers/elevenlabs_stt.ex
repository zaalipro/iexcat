defmodule Iexcat.Providers.ElevenLabsSTT do
  @moduledoc """
  ElevenLabs realtime speech to text over a `Mint.WebSocket`, one process
  per socket.

  Message shapes come from the official API reference:
  https://elevenlabs.io/docs/api-reference/speech-to-text/v-1-speech-to-text-realtime

    * Client: `{"message_type": "input_audio_chunk", "audio_base_64": …,
      "commit": false, "sample_rate": 16000}`. A commit is the same message
      with empty audio and `"commit": true`.
    * Server: `session_started`, `partial_transcript` and
      `committed_transcript` (each with `text`), and error events shaped
      `{"message_type": <type>, "error": …}`.

  The socket is opened with `audio_format=pcm_16000` and
  `commit_strategy=manual`. Audio sent before the socket is up is queued.

  On 2026-12-19 the free plan accepted both `scribe_v3_live` and
  `scribe_v2_realtime`. A commit after silence only answers
  `committed_transcript` with `""`, so empty turns need no special case.

  It sends `notify` `{:stt_ready, pid}` once the session has started, then
  `{:stt_partial, text}`, `{:stt_committed, text}` and
  `{:stt_error, %Iexcat.ProviderError{}}`. The process stops (normally)
  after a connection failure, when the server closes the socket, or on
  `close/1`.
  """

  use GenServer

  alias Iexcat.ProviderError

  @host "api.elevenlabs.io"
  @path "/v1/speech-to-text/realtime"

  @spec start_link(
          String.t(),
          %{model: String.t(), language: String.t() | nil},
          pid
        ) :: GenServer.on_start()
  def start_link(key, %{model: _} = opts, notify) when is_pid(notify),
    do: GenServer.start_link(__MODULE__, {key, opts, notify})

  @doc "Sends 16 kHz mono PCM16 audio."
  @spec send_audio(pid, binary) :: :ok
  def send_audio(pid, pcm16k), do: GenServer.cast(pid, {:send, audio(pcm16k, false)})

  @doc "Ends the utterance; the server answers with a committed transcript."
  @spec commit(pid) :: :ok
  def commit(pid), do: GenServer.cast(pid, {:send, audio("", true)})

  @spec close(pid) :: :ok
  def close(pid), do: GenServer.cast(pid, :close)

  defp audio(pcm, commit?) do
    %{
      message_type: "input_audio_chunk",
      audio_base_64: Base.encode64(pcm),
      commit: commit?,
      sample_rate: 16_000
    }
  end

  @impl true
  # The key only opens the socket, so it never sits in the state: a crash
  # report prints the state.
  def init({key, opts, notify}) do
    state = %{
      opts: opts,
      notify: notify,
      conn: nil,
      ref: nil,
      ws: nil,
      status: nil,
      body: "",
      queue: [],
      errored?: false
    }

    {:ok, state, {:continue, {:connect, key}}}
  end

  @impl true
  def handle_continue({:connect, key}, state) do
    params =
      [
        model_id: state.opts.model,
        audio_format: "pcm_16000",
        commit_strategy: "manual"
      ] ++
        case Map.get(state.opts, :language) do
          lang when lang in [nil, ""] -> []
          lang -> [language_code: lang]
        end

    path = @path <> "?" <> URI.encode_query(params)

    with {:ok, conn} <- Mint.HTTP.connect(:https, @host, 443, protocols: [:http1]),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(:wss, conn, path, [{"xi-api-key", key}]) do
      {:noreply, %{state | conn: conn, ref: ref}}
    else
      {:error, reason} ->
        fail(state, ProviderError.network(:elevenlabs, reason))

      {:error, conn, reason} ->
        fail(%{state | conn: conn}, ProviderError.network(:elevenlabs, reason))
    end
  end

  @impl true
  def handle_cast({:send, msg}, %{ws: nil} = state),
    do: {:noreply, %{state | queue: [msg | state.queue]}}

  def handle_cast({:send, msg}, state), do: send_frame(state, {:text, Jason.encode!(msg)})

  def handle_cast(:close, state) do
    state =
      case state.ws && send_frame(state, :close) do
        {:noreply, state} -> state
        _ -> state
      end

    if state.conn, do: Mint.HTTP.close(state.conn)
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(message, %{conn: conn} = state) when conn != nil do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        handle_responses(responses, %{state | conn: conn})

      {:error, conn, reason, responses} ->
        case handle_responses(responses, %{state | conn: conn}) do
          {:noreply, state} -> fail(state, ProviderError.network(:elevenlabs, reason))
          stop -> stop
        end

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp handle_responses([], state), do: {:noreply, state}

  defp handle_responses([response | rest], state) do
    case handle_response(response, state) do
      {:noreply, state} -> handle_responses(rest, state)
      stop -> stop
    end
  end

  defp handle_response({:status, ref, status}, %{ref: ref} = state),
    do: {:noreply, %{state | status: status}}

  defp handle_response({:headers, ref, headers}, %{ref: ref, status: 101} = state) do
    case Mint.WebSocket.new(state.conn, ref, 101, headers) do
      {:ok, conn, ws} ->
        flush(%{state | conn: conn, ws: ws})

      {:error, conn, reason} ->
        fail(%{state | conn: conn}, ProviderError.network(:elevenlabs, reason))
    end
  end

  defp handle_response({:data, ref, data}, %{ref: ref, ws: nil} = state),
    do: {:noreply, %{state | body: state.body <> data}}

  defp handle_response({:data, ref, data}, %{ref: ref} = state) do
    case Mint.WebSocket.decode(state.ws, data) do
      {:ok, ws, frames} -> handle_frames(frames, %{state | ws: ws})
      {:error, ws, reason} -> fail(%{state | ws: ws}, ProviderError.network(:elevenlabs, reason))
    end
  end

  # The upgrade was refused with a plain HTTP response (401, 403, ...).
  defp handle_response({:done, ref}, %{ref: ref, ws: nil} = state) do
    body =
      case Jason.decode(state.body) do
        {:ok, decoded} -> decoded
        {:error, _} -> state.body
      end

    fail(state, ProviderError.from_response(:elevenlabs, state.status, body))
  end

  defp handle_response(_response, state), do: {:noreply, state}

  defp flush(state) do
    state.queue
    |> Enum.reverse()
    |> Enum.reduce_while({:noreply, %{state | queue: []}}, fn msg, {:noreply, state} ->
      case send_frame(state, {:text, Jason.encode!(msg)}) do
        {:noreply, _} = ok -> {:cont, ok}
        stop -> {:halt, stop}
      end
    end)
  end

  defp handle_frames([], state), do: {:noreply, state}

  defp handle_frames([frame | rest], state) do
    case handle_frame(frame, state) do
      {:noreply, state} -> handle_frames(rest, state)
      stop -> stop
    end
  end

  defp handle_frame({:text, json}, state) do
    case Jason.decode(json) do
      {:ok, event} -> handle_event(event, state)
      {:error, _} -> {:noreply, state}
    end
  end

  defp handle_frame({:ping, data}, state), do: send_frame(state, {:pong, data})

  defp handle_frame({:close, code, reason}, state) do
    if code != 1000 and not state.errored? do
      notify_error(state, %ProviderError{
        provider: :elevenlabs,
        kind: :unknown,
        detail: "socket closed (#{code}) #{reason}"
      })
    end

    Mint.HTTP.close(state.conn)
    {:stop, :normal, state}
  end

  defp handle_frame(_frame, state), do: {:noreply, state}

  defp handle_event(%{"message_type" => "session_started"}, state) do
    send(state.notify, {:stt_ready, self()})
    {:noreply, state}
  end

  defp handle_event(%{"message_type" => "partial_transcript", "text" => text}, state) do
    send(state.notify, {:stt_partial, text})
    {:noreply, state}
  end

  defp handle_event(%{"message_type" => "committed_transcript", "text" => text}, state) do
    send(state.notify, {:stt_committed, text})
    {:noreply, state}
  end

  defp handle_event(%{"message_type" => type, "error" => detail}, state) do
    notify_error(state, %ProviderError{
      provider: :elevenlabs,
      kind: error_kind(type),
      detail: "#{type}: #{detail}"
    })

    {:noreply, %{state | errored?: true}}
  end

  defp handle_event(_event, state), do: {:noreply, state}

  defp error_kind("auth_error"), do: :auth
  defp error_kind("quota_exceeded"), do: :quota
  defp error_kind("unaccepted_terms"), do: :terms_required

  defp error_kind(type)
       when type in ~w(rate_limited commit_throttled queue_overflow resource_exhausted),
       do: :rate_limited

  defp error_kind(type) when type in ~w(input_error invalid_request chunk_size_exceeded),
    do: :bad_request

  defp error_kind(_type), do: :unknown

  defp send_frame(state, frame) do
    with {:ok, ws, data} <- Mint.WebSocket.encode(state.ws, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:noreply, %{state | ws: ws, conn: conn}}
    else
      {:error, %Mint.WebSocket{} = ws, reason} ->
        fail(%{state | ws: ws}, ProviderError.network(:elevenlabs, reason))

      {:error, conn, reason} ->
        fail(%{state | conn: conn}, ProviderError.network(:elevenlabs, reason))
    end
  end

  defp fail(state, error) do
    notify_error(state, error)
    if state.conn, do: Mint.HTTP.close(state.conn)
    {:stop, :normal, %{state | errored?: true}}
  end

  defp notify_error(%{errored?: true}, _error), do: :ok
  defp notify_error(state, error), do: send(state.notify, {:stt_error, error})
end
