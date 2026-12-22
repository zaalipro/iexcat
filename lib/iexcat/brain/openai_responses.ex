defmodule Iexcat.Brain.OpenAIResponses do
  @moduledoc """
  OpenAI Responses: `POST {base}/responses` with SSE events. The system prompt
  goes in `instructions`, tool calls and results are `function_call` and
  `function_call_output` input items, and effort maps to
  `reasoning: %{effort: …}`. Reasoning events are ignored.
  """

  @behaviour Iexcat.Brain

  alias Iexcat.Brain
  alias Iexcat.Brain.Request

  @impl true
  def headers(config), do: Brain.bearer(config.api_key)

  @impl true
  def request(config, request) do
    body =
      %{model: config.model, stream: true, input: Enum.flat_map(request.messages, &items/1)}
      |> Brain.put_if(:instructions, request.system)
      |> Brain.put_if(:tools, Enum.map(request.tools, &tool/1))
      |> Brain.put_if(:reasoning, request.effort && %{effort: request.effort})

    {"/responses", body}
  end

  @impl true
  def handle(%{"type" => "error"} = data, _acc, _on_event), do: {:error, data}

  def handle(%{"type" => "response.failed", "response" => response}, _acc, _),
    do: {:error, %{"error" => response["error"] || response}}

  def handle(%{"type" => "response.output_text.delta", "delta" => delta}, acc, on_event),
    do: {:ok, Brain.text(acc, delta, on_event)}

  def handle(
        %{
          "type" => "response.output_item.added",
          "output_index" => i,
          "item" => %{"type" => "function_call"} = item
        },
        acc,
        _
      ),
      do: {:ok, Brain.call(acc, i, item["call_id"], item["name"], item["arguments"])}

  def handle(
        %{"type" => "response.function_call_arguments.delta", "output_index" => i} = d,
        acc,
        _
      ),
      do: {:ok, Brain.call(acc, i, nil, nil, d["delta"])}

  def handle(
        %{
          "type" => "response.output_item.done",
          "output_index" => i,
          "item" => %{"type" => "function_call"} = item
        },
        acc,
        _
      ),
      do: {:ok, Brain.call_done(acc, i, item["call_id"], item["name"], item["arguments"])}

  def handle(%{"type" => type, "response" => %{"usage" => %{} = u}}, acc, _)
      when type in ["response.completed", "response.incomplete"],
      do: {:ok, Brain.usage(acc, u["input_tokens"], u["output_tokens"])}

  def handle(_data, acc, _on_event), do: {:ok, acc}

  defp items(%{role: :user, content: parts}) when is_list(parts),
    do: [%{role: "user", content: Enum.map(parts, &part/1)}]

  defp items(%{role: :user, content: content}), do: [%{role: "user", content: content}]

  defp items(%{role: :assistant} = msg) do
    text = if msg.content in [nil, ""], do: [], else: [%{role: "assistant", content: msg.content}]

    calls =
      for call <- Map.get(msg, :tool_calls) || [] do
        %{
          type: "function_call",
          call_id: call.id,
          name: call.name,
          arguments: Jason.encode!(call.arguments || %{})
        }
      end

    text ++ calls
  end

  defp items(%{role: :tool} = msg),
    do: [%{type: "function_call_output", call_id: msg.tool_call_id, output: msg.content}]

  defp part(%{type: :text, text: text}), do: %{type: "input_text", text: text}

  defp part(%{type: :image} = file),
    do: %{type: "input_image", image_url: Request.data_url(file)}

  # Meta's; OpenAI has no video input.
  defp part(%{type: :video} = file),
    do: %{type: "input_video", video_url: Request.data_url(file)}

  defp part(%{type: :pdf} = file),
    do: %{type: "input_file", filename: file.name, file_data: Request.data_url(file)}

  # strict: false because OpenAI defaults Responses tools to strict schemas.
  defp tool(tool) do
    %{
      type: "function",
      name: tool.name,
      description: tool.description,
      parameters: tool.parameters,
      strict: false
    }
  end
end
