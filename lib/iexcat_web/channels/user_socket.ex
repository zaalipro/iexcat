defmodule IexcatWeb.UserSocket do
  @moduledoc """
  The voice socket. The signed-in page gets a token from
  `Phoenix.Token.sign(IexcatWeb.Endpoint, "voice", %{gen: Iexcat.Auth.generation()})`.
  It is valid for a day and only for the current session generation. The
  socket id is `"auth:<gen>"`, the same id the signed-in LiveView uses, so the
  "disconnect" broadcast sent by "Sign out of other devices" closes open voice
  sockets too.
  """

  use Phoenix.Socket

  alias Iexcat.Auth

  channel "voice:*", IexcatWeb.VoiceChannel

  @max_age 86_400

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) when is_binary(token) do
    with {:ok, %{gen: gen}} <-
           Phoenix.Token.verify(IexcatWeb.Endpoint, "voice", token, max_age: @max_age),
         true <- gen == Auth.generation() do
      {:ok, assign(socket, :gen, gen)}
    else
      _ -> :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "auth:#{socket.assigns.gen}"
end
