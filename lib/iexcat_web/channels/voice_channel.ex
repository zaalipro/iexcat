defmodule IexcatWeb.VoiceChannel do
  @moduledoc """
  The live voice channel, topic `"voice:<session_id>"`.

  Client pushes: `text` (`%{"text" => message, "audio_response" => boolean}`),
  `start`, `ptt_start`, `pause`, `turn_start`, binary `audio` (16 kHz
  PCM16LE), `turn_end`, `interrupt` and `played` (`%{"turn", "idx"}`). From
  the main screen's list of web searches, `read_search` reads one out now
  and `cancel_search` removes one (`%{"id" => search_id}`, an integer). From
  Activity, `replay` speaks a saved answer again (`%{"id" => message_id}`).
  `text`, `read_search`, `cancel_search` and `replay` reply `:ok` or
  `{:error, %{reason: text}}`.

  Server pushes: `state`, `caption` (`role`, `text`, `final`),
  `sentence_done` (`turn`, `idx`), `toast`, `error`, `taken_over`, and binary
  `audio` as `<<turn::32, idx::16, rate::32, pcm::binary>>` (big-endian
  header, PCM16LE body). The join reply is `%{state, turn}`: audio from a
  lower turn is stale.
  """

  use IexcatWeb, :channel

  alias Iexcat.{Auth, Sessions}
  alias Iexcat.Voice.SessionServer

  @events %{
    "start" => :start,
    "ptt_start" => :ptt_start,
    "pause" => :pause,
    "turn_start" => :turn_start,
    "turn_end" => :turn_end,
    "interrupt" => :interrupt
  }

  # An id the session may look up: SQLite's integer range. The
  # database can't take a bigger one, so it would crash the lookup.
  @max_id 9_223_372_036_854_775_807

  defguardp is_id(id) when is_integer(id) and id in 1..@max_id

  @impl true
  def join("voice:" <> id, _payload, socket) do
    if socket.assigns.gen == Auth.generation() do
      join_session(id, socket)
    else
      {:error, %{reason: "unauthorized"}}
    end
  end

  defp join_session(id, socket) do
    with {id, ""} <- Integer.parse(id),
         %Sessions.Session{} <- Sessions.get_session(id),
         {:ok, socket, reply} <- attach(assign(socket, :session_id, id)) do
      {:ok, reply, socket}
    else
      _ -> {:error, %{reason: "not found"}}
    end
  end

  @impl true
  def handle_in("text", %{"text" => text} = params, socket) when is_binary(text),
    do: call(socket, &SessionServer.text(&1, text, params["audio_response"] == true))

  def handle_in("read_search", %{"id" => id}, socket) when is_id(id),
    do: call(socket, &SessionServer.read_search(&1, id))

  def handle_in("cancel_search", %{"id" => id}, socket) when is_id(id),
    do: call(socket, &SessionServer.cancel_search(&1, id))

  def handle_in("replay", %{"id" => id}, socket) when is_id(id),
    do: call(socket, &SessionServer.replay(&1, id))

  def handle_in(event, _payload, socket) when event in ["read_search", "cancel_search", "replay"],
    do: {:reply, {:error, %{reason: "Bad request."}}, socket}

  def handle_in("audio", {:binary, pcm}, socket), do: forward(socket, {:audio, pcm})

  def handle_in("played", %{"turn" => turn, "idx" => idx}, socket)
      when is_integer(turn) and is_integer(idx),
      do: forward(socket, {:played, turn, idx})

  def handle_in(event, _payload, socket) when is_map_key(@events, event),
    do: forward(socket, Map.fetch!(@events, event))

  def handle_in(_event, _payload, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:session_event, :taken_over}, socket) do
    push(socket, "taken_over", %{})
    {:stop, {:shutdown, :taken_over}, socket}
  end

  def handle_info({:session_event, event}, socket) do
    deliver(socket, event)
    {:noreply, socket}
  end

  # The session process stopped or crashed: the next client event starts it again.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{server_ref: ref}} = socket) do
    push(socket, "state", %{state: "idle"})
    {:noreply, assign(socket, server: nil, server_ref: nil)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp attach(socket) do
    with {:ok, pid} <- SessionServer.ensure_started(socket.assigns.session_id) do
      %{state: state, turn: turn} = SessionServer.attach(pid, self())
      socket = assign(socket, server: pid, server_ref: Process.monitor(pid))
      {:ok, socket, %{state: Atom.to_string(state), turn: turn}}
    end
  end

  defp ensure_attached(%{assigns: %{server: nil}} = socket) do
    case attach(socket) do
      {:ok, socket, _reply} -> {:ok, socket}
      error -> error
    end
  end

  defp ensure_attached(socket), do: {:ok, socket}

  # A request the session process answers with `:ok` or `{:error, text}`,
  # given its pid. Only the attached channel is served, so attach first.
  defp call(socket, request) do
    case ensure_attached(socket) do
      {:ok, socket} ->
        case request.(socket.assigns.server) do
          :ok -> {:reply, :ok, socket}
          {:error, reason} -> {:reply, {:error, %{reason: reason}}, socket}
        end

      _error ->
        {:reply, {:error, %{reason: "Could not open this session."}}, socket}
    end
  end

  defp forward(socket, event) do
    case ensure_attached(socket) do
      {:ok, socket} ->
        SessionServer.client(socket.assigns.server, event)
        {:noreply, socket}

      _error ->
        {:noreply, socket}
    end
  end

  defp deliver(socket, {:state, state}),
    do: push(socket, "state", %{state: Atom.to_string(state)})

  defp deliver(socket, {:caption, role, text, final?}),
    do: push(socket, "caption", %{role: Atom.to_string(role), text: text, final: final?})

  defp deliver(socket, {:audio, turn, idx, rate, pcm}),
    do: push(socket, "audio", {:binary, <<turn::32, idx::16, rate::32, pcm::binary>>})

  defp deliver(socket, {:sentence_done, turn, idx}),
    do: push(socket, "sentence_done", %{turn: turn, idx: idx})

  defp deliver(socket, {:toast, text}), do: push(socket, "toast", %{text: text})
  defp deliver(socket, {:error, text}), do: push(socket, "error", %{text: text})
end
