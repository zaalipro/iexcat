defmodule Iexcat.Brain.Request do
  @moduledoc """
  The provider-neutral input to `Iexcat.Brain.stream/3`.

  Messages are `%{role: :user, content}`, where the content is a text or a
  list of parts: `%{type: :text, text}`, which has an `id` and a `name` too if
  it is a text file, and other files,
  `%{type: :image | :video | :pdf, id, name, media_type, data}` with the data
  in Base64,
  `%{role: :assistant, content, tool_calls: [%{id, name, arguments}]}` or
  `%{role: :tool, tool_call_id, name, content}`. Tools are
  `%{name, description, parameters}` where `parameters` is a JSON schema map.
  `effort` is `nil` (send nothing) or `"low" | "medium" | "high" | "xhigh" | "max"`.
  """

  @type tool_call :: %{id: String.t(), name: String.t(), arguments: map()}
  @type part ::
          %{
            required(:type) => :text,
            required(:text) => String.t(),
            optional(:id) => integer(),
            optional(:name) => String.t()
          }
          | %{
              type: :image | :video | :pdf,
              id: integer(),
              name: String.t(),
              media_type: String.t(),
              data: String.t()
            }
  @type msg ::
          %{role: :user, content: String.t() | [part()]}
          | %{role: :assistant, content: String.t(), tool_calls: [tool_call()]}
          | %{role: :tool, tool_call_id: String.t(), name: String.t(), content: String.t()}
  @type tool :: %{name: String.t(), description: String.t(), parameters: map()}

  @type t :: %__MODULE__{
          system: String.t(),
          messages: [msg()],
          tools: [tool()],
          effort: nil | String.t()
        }

  defstruct system: "", messages: [], tools: [], effort: nil

  @doc "The request with each list of nothing but texts as one text: some models take no list."
  @spec join_texts(t()) :: t()
  def join_texts(%__MODULE__{} = request) do
    messages =
      Enum.map(request.messages, fn
        %{role: :user, content: [_ | _] = parts} = message ->
          if Enum.all?(parts, &(&1.type == :text)),
            do: %{message | content: Enum.map_join(parts, "\n\n", & &1.text)},
            else: message

        message ->
          message
      end)

    %{request | messages: messages}
  end

  @doc "A file part as a `data:` URL."
  @spec data_url(part()) :: String.t()
  def data_url(%{media_type: type, data: data}), do: "data:#{type};base64,#{data}"
end
