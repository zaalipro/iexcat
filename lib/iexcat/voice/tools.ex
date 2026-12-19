defmodule Iexcat.Voice.Tools do
  @moduledoc """
  The assistant's tools: `save_memory` appends a bullet to `MEMORY.md` and
  `update_notes` replaces `AGENTS.md`. Both write through `Iexcat.Projects`,
  which broadcasts the change.
  """

  alias Iexcat.Projects

  @save_memory %{
    name: "save_memory",
    description:
      "Save a durable fact or preference to the project's memory (MEMORY.md). " <>
        "Use it when the user asks you to remember something or states a lasting fact about the project.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "text" => %{"type" => "string", "description" => "The fact to remember, in one line."}
      },
      "required" => ["text"]
    }
  }

  @update_notes %{
    name: "update_notes",
    description:
      "Replace the project's notes (AGENTS.md). Use it only when the user asks to change the notes.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "content" => %{"type" => "string", "description" => "the complete new AGENTS.md"}
      },
      "required" => ["content"]
    }
  }

  @spec definitions() :: [Iexcat.Brain.Request.tool()]
  def definitions, do: [@save_memory, @update_notes]

  @doc false
  def save_memory, do: @save_memory

  @doc "Runs a tool call. Returns the result for the Brain and the toast for the user."
  @spec run(Iexcat.Projects.Project.t(), String.t(), map()) ::
          {:ok, result :: String.t(), toast :: String.t()} | {:error, String.t()}
  def run(project, "save_memory", %{"text" => text}) when is_binary(text) do
    case String.trim(text) do
      "" ->
        {:error, "save_memory needs non-empty text."}

      text ->
        :ok = Projects.append_memory(project, text)
        {:ok, "Saved to memory.", "Saved to memory: #{text}"}
    end
  end

  def run(project, "update_notes", %{"content" => content}) when is_binary(content) do
    :ok = Projects.write_notes(project, content)
    {:ok, "Notes updated.", "Notes updated"}
  end

  def run(_project, name, _args) when name in ["save_memory", "update_notes"],
    do: {:error, "#{name} was called with missing or invalid arguments."}

  def run(_project, name, _args), do: {:error, "There is no tool called #{name}."}
end
