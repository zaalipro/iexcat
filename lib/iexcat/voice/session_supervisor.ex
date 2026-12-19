defmodule Iexcat.Voice.SessionSupervisor do
  @moduledoc "Runs one `Iexcat.Voice.SessionServer` per live session."

  use DynamicSupervisor

  def start_link(arg), do: DynamicSupervisor.start_link(__MODULE__, arg, name: __MODULE__)

  @spec start_session(integer()) :: DynamicSupervisor.on_start_child()
  def start_session(session_id),
    do: DynamicSupervisor.start_child(__MODULE__, {Iexcat.Voice.SessionServer, session_id})

  @impl true
  def init(_arg), do: DynamicSupervisor.init(strategy: :one_for_one)
end
