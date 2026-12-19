defmodule Iexcat.Voice.CompactorTest do
  import Iexcat.Live, only: [retrying: 1]
  use Iexcat.DataCase

  # Rate-limit retries can wait up to a minute per Brain call.
  @moduletag timeout: 300_000

  alias Iexcat.{Projects, Sessions, Settings}
  alias Iexcat.Voice.Compactor

  @groq %{
    format: "openai_chat",
    base_url: "https://api.groq.com/openai/v1",
    api_key: System.get_env("GROQ_API_KEY"),
    model: "openai/gpt-oss-120b"
  }

  @conversation [
    {"user", "I'm planning a small launch party for the new skincare line."},
    {"assistant", "Nice. How many guests are you expecting, and what's the budget?"},
    {"user", "About thirty people. The budget is 500 dollars, no more."},
    {"assistant", "Got it, thirty guests and a budget of 500 dollars."},
    {"user", "Snacks or a proper dinner?"},
    {"assistant", "With 500 dollars for thirty people, snacks and drinks fit best."},
    {"user", "Okay, snacks it is. Remind me to book the rooftop by Friday."},
    {"assistant", "Snacks it is, and book the rooftop by Friday."}
  ]

  @tag :groq
  test "compactor summarizes and keeps the last N" do
    {:ok, project} = Projects.create_project("Launch party")
    {:ok, session} = Sessions.create_session(project.id)

    for {role, content} <- @conversation,
        do: {:ok, _} = Sessions.add_message(session.id, %{role: role, content: content})

    settings = put_in(Settings.get(), ["memory", "keep_recent"], 2)
    refute Compactor.due?(nil, settings)
    refute Compactor.due?(499_999, settings)
    assert Compactor.due?(500_000, settings)

    assert {:ok, summary} =
             retrying(fn -> Compactor.compact(session, project, settings, @groq) end)

    assert summary =~ "500"
    assert length(Sessions.active_messages(session.id)) == 2
    assert Sessions.get_session!(session.id).summary =~ "500"
  end
end
