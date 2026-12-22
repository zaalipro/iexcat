defmodule Iexcat.Brain.Request do
  @moduledoc """
  The provider-neutral input to `Iexcat.Brain.stream/3`.

  Messages are `%{role: :user, content}`,
  `%{role: :assistant, content, tool_calls: [%{id, name, arguments}]}` or
  `%{role: :tool, tool_call_id, name, content}`. Tools are
  `%{name, description, parameters}` where `parameters` is a JSON schema map.
  `effort` is `nil` (send nothing) or `"low" | "medium" | "high" | "xhigh" | "max"`.
  """

  @type tool_call :: %{id: String.t(), name: String.t(), arguments: map()}
  @type msg ::
          %{role: :user, content: String.t()}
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
end
