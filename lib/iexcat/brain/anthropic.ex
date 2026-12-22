defmodule Iexcat.Brain.Anthropic do
  @moduledoc """
  Anthropic Messages: `POST {base}/messages` with `x-api-key` and
  `anthropic-version`, streamed as SSE. Effort maps to
  `thinking: %{type: "adaptive"}` plus `output_config: %{effort: …}`: current
  Claude models (4.6 and later) reject `budget_tokens` with a 400. Thinking
  deltas are ignored and thinking blocks are not sent back (the API accepts
  their omission). Consecutive tool results are merged into one user message,
  as the API requires.
  """

  @behaviour Iexcat.Brain

  alias Iexcat.Brain

  @version "2023-06-01"
  # Thinking counts toward max_tokens, and current models think by default, so
  # leave room for it plus a spoken reply or a compaction summary. Streaming
  # keeps a large value safe from HTTP timeouts.
  @max_tokens 32_000

  @impl true
  def headers(config) do
    key = if config.api_key in [nil, ""], do: [], else: [{"x-api-key", config.api_key}]
    [{"anthropic-version", @version} | key]
  end

  @impl true
  def request(config, request) do
    effort = request.effort

    body =
      %{
        model: config.model,
        stream: true,
        max_tokens: @max_tokens,
        messages: messages(request.messages)
      }
      |> Brain.put_if(:system, request.system)
      |> Brain.put_if(:tools, Enum.map(request.tools, &tool/1))
      |> Brain.put_if(:thinking, effort && %{type: "adaptive"})
      |> Brain.put_if(:output_config, effort && %{effort: effort})

    {"/messages", body}
  end

  @impl true
  def handle(%{"type" => "error"} = data, _acc, _on_event), do: {:error, data}

  def handle(%{"type" => "message_start", "message" => %{"usage" => %{} = u}}, acc, _),
    do: {:ok, Brain.usage(acc, input_tokens(u), u["output_tokens"])}

  def handle(%{"type" => "message_delta", "usage" => %{} = u}, acc, _),
    do: {:ok, Brain.usage(acc, input_tokens(u), u["output_tokens"])}

  def handle(
        %{
          "type" => "content_block_start",
          "index" => i,
          "content_block" => %{"type" => "tool_use"} = b
        },
        acc,
        _
      ),
      do: {:ok, Brain.call(acc, i, b["id"], b["name"], nil)}

  def handle(
        %{"type" => "content_block_delta", "delta" => %{"type" => "text_delta"} = d},
        acc,
        on_event
      ),
      do: {:ok, Brain.text(acc, d["text"], on_event)}

  def handle(
        %{
          "type" => "content_block_delta",
          "index" => i,
          "delta" => %{"type" => "input_json_delta"} = d
        },
        acc,
        _
      ),
      do: {:ok, Brain.call(acc, i, nil, nil, d["partial_json"])}

  def handle(_data, acc, _on_event), do: {:ok, acc}

  # Cached input counts toward the context too.
  defp input_tokens(%{"input_tokens" => n} = u) when is_integer(n),
    do: n + (u["cache_creation_input_tokens"] || 0) + (u["cache_read_input_tokens"] || 0)

  defp input_tokens(_), do: nil

  defp messages(messages) do
    messages
    |> Enum.map(&message/1)
    |> Enum.reject(&(&1.content == []))
    |> Enum.reduce([], fn
      %{role: role, content: content}, [%{role: role} = prev | rest] ->
        [%{prev | content: prev.content ++ content} | rest]

      msg, acc ->
        [msg | acc]
    end)
    |> Enum.reverse()
  end

  defp message(%{role: :user, content: parts}) when is_list(parts),
    do: %{role: "user", content: Enum.map(parts, &part/1)}

  defp message(%{role: :user, content: content}), do: %{role: "user", content: text(content)}

  defp message(%{role: :assistant} = msg) do
    uses =
      for call <- Map.get(msg, :tool_calls) || [] do
        %{type: "tool_use", id: call.id, name: call.name, input: call.arguments || %{}}
      end

    %{role: "assistant", content: text(msg.content) ++ uses}
  end

  defp message(%{role: :tool} = msg) do
    result = %{type: "tool_result", tool_use_id: msg.tool_call_id, content: msg.content}
    %{role: "user", content: [result]}
  end

  defp part(%{type: :text, text: text}), do: %{type: "text", text: text}

  # Anthropic has no video input; Meta's endpoint of this format does.
  defp part(%{type: type, media_type: media_type, data: data}) do
    type = if type == :pdf, do: "document", else: Atom.to_string(type)
    %{type: type, source: %{type: "base64", media_type: media_type, data: data}}
  end

  defp text(content) when content in [nil, ""], do: []
  defp text(content), do: [%{type: "text", text: content}]

  defp tool(tool),
    do: %{name: tool.name, description: tool.description, input_schema: tool.parameters}
end
