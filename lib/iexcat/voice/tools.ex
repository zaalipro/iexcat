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
      "Save a fact or preference to the project's memory (MEMORY.md). " <>
        "Call it in the same reply whenever the user asks you to save or remember something, " <>
        "or states a lasting fact about the project.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "text" => %{"type" => "string", "description" => "What to remember, in one line."}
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
  # A model asked to save a number can send it unquoted.
  def run(project, "save_memory", %{"text" => text}) when is_binary(text) or is_number(text) do
    case text |> to_string() |> String.trim() do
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
