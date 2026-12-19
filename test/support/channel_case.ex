defmodule IexcatWeb.ChannelCase do
  @moduledoc """
  The test case for channel tests: a real endpoint, the SQL sandbox and real
  project files. Session processes run under the application's supervisor,
  so every one still running is stopped before the sandbox owner goes away.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import IexcatWeb.ChannelCase

      @endpoint IexcatWeb.Endpoint
    end
  end

  setup tags do
    Iexcat.DataCase.setup_sandbox(tags)
    File.rm_rf!(Path.join(Application.fetch_env!(:iexcat, :data_dir), "projects"))
    # Registered after the sandbox, so it runs before the sandbox owner stops.
    on_exit(&stop_sessions/0)
    :ok
  end

  defp stop_sessions do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Iexcat.Voice.SessionSupervisor),
        is_pid(pid) do
      DynamicSupervisor.terminate_child(Iexcat.Voice.SessionSupervisor, pid)
    end
  end
end
