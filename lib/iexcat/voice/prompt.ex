defmodule Iexcat.Voice.Prompt do
  @moduledoc """
  The Brain's system prompt and message history for a session.

  The system prompt is, in order: the base prompt, the project's notes, its
  memory and, once the session has been compacted, the summary.
  """

  alias Iexcat.Projects
  alias Iexcat.Sessions
  alias Iexcat.Sessions.Message

  @voice """
  You are iexcat, a voice assistant. Everything you write is spoken aloud.
  Answer in short, natural spoken sentences. Don't use markdown, lists, headings, code blocks or emoji unless the user asks for them.
  """
  @text "You are iexcat, a conversational assistant. Reply in clear, concise text.\n"
  @base """
  When the user asks you to remember something, or states a lasting preference or fact about the project, call save_memory with one short line.
  Call update_notes only when the user asks you to change the project notes, and pass the complete new notes.
  """

  @interrupted " [interrupted by the user]"

  @spec system(Iexcat.Projects.Project.t(), Iexcat.Sessions.Session.t(), :voice | :text) ::
          String.t()
  def system(project, session, mode \\ :voice) do
    intro = if mode == :text, do: @text, else: @voice

    [
      String.trim(intro <> @base),
      "## Project notes (AGENTS.md)\n" <> String.trim(Projects.read_notes(project)),
      "## Memory (MEMORY.md)\n" <> String.trim(Projects.read_memory(project)),
      if(present?(session.summary),
        do: "## Earlier in this conversation\n" <> String.trim(session.summary)
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc """
  Active messages as `Iexcat.Brain.Request` messages. Consecutive tool rows
  become one assistant message carrying their calls, followed by the results.
  """
  @spec messages(integer()) :: [Iexcat.Brain.Request.msg()]
  def messages(session_id) do
    session_id
    |> Sessions.active_messages()
    |> Enum.chunk_by(&(&1.role == "tool"))
    |> Enum.flat_map(fn
      [%Message{role: "tool"} | _] = tools -> tool_messages(tools)
      messages -> Enum.map(messages, &message/1)
    end)
  end

  defp message(%Message{role: "user", content: content}),
    do: %{role: :user, content: content || ""}

  defp message(%Message{role: "assistant"} = m) do
    content = (m.content || "") <> if(m.interrupted, do: @interrupted, else: "")
    %{role: :assistant, content: content, tool_calls: []}
  end

  defp tool_messages(tools) do
    calls =
      for t <- tools,
          do: %{id: call_id(t), name: t.tool_name, arguments: t.tool_args || %{}}

    results =
      for t <- tools,
          do: %{
            role: :tool,
            tool_call_id: call_id(t),
            name: t.tool_name,
            content: t.content || ""
          }

    [%{role: :assistant, content: "", tool_calls: calls} | results]
  end

  defp call_id(%Message{tool_call_id: id}) when is_binary(id) and id != "", do: id
  defp call_id(%Message{id: id}), do: "call_#{id}"

  defp present?(text), do: is_binary(text) and String.trim(text) != ""
end
