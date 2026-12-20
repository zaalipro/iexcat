defmodule IexcatWeb.VoiceChannel do
  @moduledoc """
  The live voice channel, topic `"voice:<session_id>"`.

  Client pushes: `text` (`%{"text" => message, "audio_response" => boolean}`),
  `start`, `ptt_start`, `pause`, `turn_start`, binary `audio` (16 kHz
  PCM16LE), `turn_end`, `interrupt` and `played` (`%{"turn", "idx"}`).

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
  def handle_in("text", %{"text" => text} = params, socket) when is_binary(text) do
    with {:ok, socket} <- ensure_attached(socket) do
      case SessionServer.text(socket.assigns.server, text, params["audio_response"] == true) do
        :ok -> {:reply, :ok, socket}
        {:error, reason} -> {:reply, {:error, %{reason: reason}}, socket}
      end
    else
      _ -> {:reply, {:error, %{reason: "Could not open this session."}}, socket}
    end
  end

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
