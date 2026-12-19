defmodule Iexcat.Voice.Compactor do
  @moduledoc """
  Folds older messages into the session summary.

  One Brain call gets the compaction instructions as its system prompt and
  the previous summary plus a transcript of the messages being compacted as
  its user message. `save_memory` stays available (when memory is on) so
  facts worth keeping are saved first. The messages that were summarised (every
  active message except the last `keep_recent` at the start) are then marked
  compacted; rows added during the Brain call stay active.
  """

  alias Iexcat.{Brain, ProviderError, Sessions}
  alias Iexcat.Brain.Request
  alias Iexcat.Voice.Tools

  # Tool rounds before the Brain must answer with the summary.
  @max_rounds 3

  @spec due?(integer() | nil, map()) :: boolean()
  def due?(input_tokens, settings) when is_integer(input_tokens),
    do: input_tokens >= settings["memory"]["compact_at"]

  def due?(_input_tokens, _settings), do: false

  @spec compact(Sessions.Session.t(), Iexcat.Projects.Project.t(), map(), Brain.config()) ::
          {:ok, String.t()} | {:error, ProviderError.t()}
  def compact(session, project, settings, brain_config) do
    # One compaction per session at a time, each starting from the summary
    # the previous one wrote. The lock goes with its holder if it is killed.
    :global.trans({{__MODULE__, session.id}, self()}, fn ->
      fold(Sessions.get_session!(session.id), project, settings, brain_config)
    end)
  end

  defp fold(session, project, settings, brain_config) do
    memory = settings["memory"]
    keep = memory["keep_recent"]
    active = Sessions.active_messages(session.id)
    to_compact = Enum.take(active, max(length(active) - keep, 0))

    if to_compact == [] do
      {:ok, session.summary || ""}
    else
      request = %Request{
        system: memory["compact_prompt"],
        messages: [%{role: :user, content: input(session.summary, to_compact)}],
        tools: if(memory["enabled"], do: [Tools.save_memory()], else: []),
        effort: settings["brain"]["effort"]
      }

      with {:ok, summary} <- summarize(brain_config, request, project, @max_rounds) do
        :ok = Sessions.compact(session.id, Enum.map(to_compact, & &1.id), summary)
        {:ok, summary}
      end
    end
  end

  defp summarize(config, request, project, rounds) do
    case Brain.stream(config, request, fn _event -> :ok end) do
      {:ok, %{tool_calls: [_ | _] = calls, text: text}} when rounds > 0 ->
        results =
          for call <- calls do
            content =
              case Tools.run(project, call.name, call.arguments) do
                {:ok, result, _toast} -> result
                {:error, reason} -> reason
              end

            %{role: :tool, tool_call_id: call.id, name: call.name, content: content}
          end

        messages =
          request.messages ++ [%{role: :assistant, content: text, tool_calls: calls}] ++ results

        summarize(config, %{request | messages: messages}, project, rounds - 1)

      {:ok, %{text: text}} ->
        case String.trim(text) do
          "" ->
            {:error, %ProviderError{provider: :brain, kind: :unknown, detail: "empty summary"}}

          summary ->
            {:ok, summary}
        end

      {:error, _} = error ->
        error
    end
  end

  defp input(summary, messages) do
    previous =
      case summary do
        s when is_binary(s) and s != "" -> s
        _ -> "(none yet)"
      end

    transcript = Enum.map_join(messages, "\n", &line/1)

    "Summary so far:\n#{previous}\n\nConversation to fold into the summary:\n#{transcript}\n\n" <>
      "Reply with the new summary only."
  end

  defp line(%{role: "user", content: c}), do: "User: #{c}"

  defp line(%{role: "assistant", content: c, interrupted: i}),
    do: "Assistant: #{c}" <> if(i, do: " [interrupted by the user]", else: "")

  defp line(%{role: "tool", tool_name: name, tool_args: args, content: c}),
    do: "Tool #{name}(#{Jason.encode!(args || %{})}): #{c}"
end
