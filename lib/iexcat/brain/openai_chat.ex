defmodule Iexcat.Brain.OpenAIChat do
  @moduledoc """
  OpenAI Chat Completions: `POST {base}/chat/completions` with SSE chunks.
  Effort maps to `reasoning_effort`. Reasoning deltas (`reasoning`,
  `reasoning_content`) are ignored.
  """

  @behaviour Iexcat.Brain

  alias Iexcat.Brain
  alias Iexcat.Brain.Request

  @impl true
  def headers(config), do: Brain.bearer(config.api_key)

  @impl true
  def request(config, request) do
    body =
      %{
        model: config.model,
        stream: true,
        stream_options: %{include_usage: true},
        messages: system(request.system) ++ Enum.map(request.messages, &message/1)
      }
      |> Brain.put_if(:tools, Enum.map(request.tools, &tool/1))
      |> Brain.put_if(:reasoning_effort, request.effort)

    {"/chat/completions", body}
  end

  @impl true
  def handle(%{"error" => _} = data, _acc, _on_event), do: {:error, data}

  def handle(data, acc, on_event) do
    acc =
      case data do
        %{"usage" => %{} = u} ->
          Brain.usage(acc, u["prompt_tokens"], u["completion_tokens"])

        %{"x_groq" => %{"usage" => %{} = u}} ->
          Brain.usage(acc, u["prompt_tokens"], u["completion_tokens"])

        _ ->
          acc
      end

    case data do
      %{"choices" => [%{"delta" => %{} = delta} | _]} -> {:ok, delta(delta, acc, on_event)}
      _ -> {:ok, acc}
    end
  end

  defp delta(delta, acc, on_event) do
    acc = Brain.text(acc, delta["content"], on_event)

    Enum.reduce(delta["tool_calls"] || [], acc, fn call, acc ->
      function = call["function"] || %{}
      Brain.call(acc, call["index"] || 0, call["id"], function["name"], function["arguments"])
    end)
  end

  defp system(text) when text in [nil, ""], do: []
  defp system(text), do: [%{role: "system", content: text}]

  defp message(%{role: :user, content: parts}) when is_list(parts),
    do: %{role: "user", content: Enum.map(parts, &part/1)}

  defp message(%{role: :user, content: content}), do: %{role: "user", content: content}

  defp message(%{role: :assistant} = msg) do
    case Map.get(msg, :tool_calls) || [] do
      [] ->
        %{role: "assistant", content: msg.content}

      calls ->
        %{
          role: "assistant",
          content: if(msg.content in [nil, ""], do: nil, else: msg.content),
          tool_calls: Enum.map(calls, &tool_call/1)
        }
    end
  end

  defp message(%{role: :tool} = msg),
    do: %{role: "tool", tool_call_id: msg.tool_call_id, content: msg.content}

  defp part(%{type: :text, text: text}), do: %{type: "text", text: text}

  defp part(%{type: :image} = file),
    do: %{type: "image_url", image_url: %{url: Request.data_url(file)}}

  # OpenRouter and Meta take videos this way.
  defp part(%{type: :video} = file),
    do: %{type: "video_url", video_url: %{url: Request.data_url(file)}}

  defp part(%{type: :pdf} = file),
    do: %{type: "file", file: %{filename: file.name, file_data: Request.data_url(file)}}

  defp tool_call(call) do
    %{
      id: call.id,
      type: "function",
      function: %{name: call.name, arguments: Jason.encode!(call.arguments || %{})}
    }
  end

  defp tool(tool) do
    %{
      type: "function",
      function: %{name: tool.name, description: tool.description, parameters: tool.parameters}
    }
  end
end
