defmodule Iexcat.Voice.Prompt do
  @moduledoc """
  The Brain's system prompt and message history for a session.

  The system prompt is, in order: the base prompt, the project's notes, its
  memory and, once the session has been compacted, the summary. The base
  prompt only asks for tool calls when the request carries the tools.
  """

  alias Iexcat.Projects
  alias Iexcat.Sessions
  alias Iexcat.Sessions.Message

  @voice """
  You are iexcat, a voice assistant. Everything you write is spoken aloud.
  Answer in short, natural spoken sentences. Don't use markdown, lists, headings, code blocks or emoji unless the user asks for them.
  The user's words come from speech recognition, so some may be misheard or not meant for you.
  """
  @text "You are iexcat, a conversational assistant. Reply in clear, concise text.\n"
  @base """
  When the user asks you to save or remember something, call save_memory in that same reply, before you say anything else. Pass the clearest one-line reading of what they want kept, and leave out words that look misheard or unrelated. Then tell them in one short sentence exactly what you saved.
  If you just asked what to save, their next answer is the thing to save.
  Don't save anything when no clear fact is left to keep, for example when the answer is only "thank you", or when they change their mind. If nothing clear is left, ask once what to save.
  Each save_memory call adds a line, and you can't change or remove lines. To correct one, save the corrected line and tell them the old one can be edited or deleted in the Memory tab.
  Without such a request, call save_memory only when the user states a lasting preference or fact about the project, never for greetings, small talk or questions.
  Call update_notes only when the user asks you to change the project notes, and pass the complete new notes.
  """
  # Without tools, a prompt that asks for tool calls makes the model claim a
  # save that never happens.
  @no_tools """
  Memory saving is turned off, so you can't save memories or change the project notes. If the user asks you to, tell them it is off and can be turned on in Settings.
  """

  @interrupted " [interrupted by the user]"

  @spec system(
          Iexcat.Projects.Project.t(),
          Iexcat.Sessions.Session.t(),
          :voice | :text,
          boolean()
        ) :: String.t()
  def system(project, session, mode \\ :voice, tools? \\ true) do
    intro = if mode == :text, do: @text, else: @voice
    rules = if tools?, do: @base, else: @no_tools

    [
      String.trim(intro <> rules),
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
