defmodule Iexcat.Voice.Tools do
  @moduledoc """
  The assistant's tools, offered per feature.

  Memory (`definitions/0`): `save_memory` appends a bullet to `MEMORY.md`,
  `forget_memory` removes or corrects lines and `update_notes` replaces
  `AGENTS.md`. They write through `Iexcat.Projects`, which broadcasts the
  change, and `run/3` runs them.

  Web search (`search/0`): `web_search` starts a search in the background
  and `search_details` reads the results of finished ones. Only their
  definitions are here: they belong to the session, so `run/3` doesn't run
  them.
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

  # A list, for models that make one tool call per response. A correction is one
  # call too: asked to remove a line and save another, a model forgot to save.
  @forget_memory %{
    name: "forget_memory",
    description:
      "Remove lines from the project's memory (MEMORY.md). Call it when the user asks you to " <>
        "forget something, or, with a replacement, when they correct what is saved.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "lines" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "The lines to remove, each copied exactly from MEMORY.md without its dash."
        },
        "replacement" => %{
          "type" => "string",
          "description" =>
            "Only for a correction: the corrected line, which takes the place of those lines."
        }
      },
      "required" => ["lines"]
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

  # Both search tools take a list, since some models make one tool call per
  # response (Groq's gpt-oss): one call has to be able to ask for several
  # searches, or to read all their results.
  @web_search %{
    name: "web_search",
    description:
      "Search the web in the background. Use it when the user asks you to search the web or " <>
        "look something up, or asks about something current you can't know. Each result " <>
        "arrives later as an automatic notice.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "queries" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Exactly one query for each thing the user asked about, so usually just one. " <>
              "Never two queries for the same thing. Several run at the same time."
        },
        "say" => %{
          "type" => "string",
          "description" =>
            "One short sentence in the user's language telling them you're searching " <>
              "and will report back."
        }
      },
      "required" => ["queries", "say"]
    }
  }

  @search_details %{
    name: "search_details",
    description:
      "Read the results of finished web searches in this conversation, to answer a " <>
        "question about them.",
    parameters: %{
      "type" => "object",
      "properties" => %{
        "ids" => %{
          "type" => "array",
          "items" => %{"type" => "integer"},
          "description" => "The numbers of the searches to read, all in one call."
        }
      },
      "required" => ["ids"]
    }
  }

  @doc "The memory tools."
  @spec definitions() :: [Iexcat.Brain.Request.tool()]
  def definitions, do: [@save_memory, @forget_memory, @update_notes]

  @doc "The web search tools."
  @spec search() :: [Iexcat.Brain.Request.tool()]
  def search, do: [@web_search, @search_details]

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

  def run(project, "forget_memory", %{"lines" => [_ | _] = lines} = args) do
    if Enum.all?([args["replacement"] || "" | lines], &(is_binary(&1) or is_number(&1))) do
      lines = Enum.map(lines, &to_string/1)
      new = replacement(args)

      case Projects.forget_memory(project, lines, new) do
        :ok when new != nil ->
          {:ok, "Corrected in memory.", "Memory corrected: #{new}"}

        :ok ->
          {:ok, "Removed from memory.", "Forgot: #{Enum.join(lines, ", ")}"}

        {:error, line} ->
          {:error,
           "Nothing was changed: MEMORY.md has no line \"#{line}\". Copy each line exactly."}
      end
    else
      {:error, "Nothing was changed: each line and the replacement has to be a text."}
    end
  end

  def run(project, "update_notes", %{"content" => content}) when is_binary(content) do
    :ok = Projects.write_notes(project, content)
    {:ok, "Notes updated.", "Notes updated"}
  end

  def run(_project, name, _args) when name in ["save_memory", "forget_memory", "update_notes"],
    do: {:error, "#{name} was called with missing or invalid arguments."}

  def run(_project, name, _args), do: {:error, "There is no tool called #{name}."}

  @doc "The corrected line of a `forget_memory` call, or nil when it only forgets."
  @spec replacement(map()) :: String.t() | nil
  def replacement(%{"replacement" => new}) when is_binary(new) or is_number(new) do
    new = new |> to_string() |> String.trim()
    if new != "", do: new
  end

  def replacement(_args), do: nil
end
