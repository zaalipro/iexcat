defmodule Iexcat.Projects do
  @moduledoc """
  Projects and their `AGENTS.md` (notes) and `MEMORY.md` (memory) files under
  `<data_dir>/projects/<slug>/`. Every write is atomic and broadcasts
  `{:project_files_changed, project_id, :notes | :memory}` on `"project:<id>"`.

  Creating, renaming, pinning and deleting a project broadcasts
  `{:workspace_changed}` on `"workspace"`, so every open rail reloads.
  """

  import Ecto.Query

  require Logger

  alias Iexcat.Repo
  alias Iexcat.Projects.Project
  alias Iexcat.Sessions.Session
  alias Iexcat.Voice.SessionServer

  @files %{notes: "AGENTS.md", memory: "MEMORY.md"}

  @doc """
  All projects with session count and last activity: pinned first, the most
  recently pinned on top, then newest activity first.
  """
  @spec list_projects() :: [Project.t()]
  def list_projects do
    from(p in Project,
      left_join: s in Session,
      on: s.project_id == p.id,
      group_by: p.id,
      order_by: [
        asc: is_nil(p.pinned_at),
        desc: p.pinned_at,
        desc: coalesce(max(s.updated_at), p.inserted_at),
        desc: p.id
      ],
      select_merge: %{
        session_count: count(s.id),
        last_active_at: type(max(s.updated_at), :naive_datetime_usec)
      }
    )
    |> Repo.all()
  end

  @spec get_project!(integer() | String.t()) :: Project.t()
  def get_project!(id), do: Repo.get!(Project, id)

  @spec get_project(integer() | String.t()) :: Project.t() | nil
  def get_project(id), do: Repo.get(Project, id)

  @doc "Creates the project, its folder, `AGENTS.md` (`# name`) and an empty `MEMORY.md`."
  @spec create_project(String.t()) :: {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def create_project(name) when is_binary(name) do
    changeset = Project.changeset(%Project{}, %{name: name, slug: unique_slug(name)})

    with {:ok, project} <- Repo.insert(changeset) do
      File.mkdir_p!(project_dir(project))
      :ok = write_notes(project, "# #{project.name}\n\n")
      :ok = write_memory(project, "")
      workspace_changed()
      {:ok, project}
    end
  end

  @doc "Renames the project. The slug and folder stay the same."
  @spec rename_project(Project.t(), String.t()) ::
          {:ok, Project.t()} | {:error, Ecto.Changeset.t()}
  def rename_project(%Project{} = project, name) do
    with {:ok, project} <- project |> Project.changeset(%{name: name}) |> Repo.update() do
      workspace_changed()
      {:ok, project}
    end
  end

  @doc "Pins the project on top of the pinned ones, or unpins it."
  @spec pin_project(Project.t(), boolean()) :: {:ok, Project.t()}
  def pin_project(%Project{} = project, pinned?) do
    pinned_at = if pinned?, do: DateTime.utc_now()
    Repo.update_all(where(Project, id: ^project.id), set: [pinned_at: pinned_at])
    workspace_changed()
    {:ok, %{project | pinned_at: pinned_at}}
  end

  @doc """
  Deletes the project, its sessions and their messages (`ON DELETE CASCADE`)
  and its folder with `AGENTS.md` and `MEMORY.md`. The sessions' live
  processes are stopped first, so none of them writes afterwards.
  """
  @spec delete_project(Project.t()) :: :ok
  def delete_project(%Project{id: id} = project) do
    session_ids = Repo.all(from(s in Session, where: s.project_id == ^id, select: s.id))
    Enum.each(session_ids, &SessionServer.stop/1)
    Repo.delete_all(where(Project, id: ^id))
    remove_dir(project)
    workspace_changed()
    :ok
  end

  # The slug comes from slugify/1, so the folder is always inside projects/.
  defp remove_dir(%Project{slug: slug} = project) do
    with true <- slug =~ ~r/\A[a-z0-9-]+\z/,
         {:error, reason, _path} <- File.rm_rf(project_dir(project)) do
      Logger.warning("Could not remove the folder of deleted project #{slug}: #{reason}")
    end
  end

  defp workspace_changed,
    do: Phoenix.PubSub.broadcast(Iexcat.PubSub, "workspace", {:workspace_changed})

  @spec project_dir(Project.t()) :: Path.t()
  def project_dir(%Project{slug: slug}) do
    Path.join([Application.fetch_env!(:iexcat, :data_dir), "projects", slug])
  end

  @spec read_notes(Project.t()) :: String.t()
  def read_notes(project), do: read(project, :notes)

  @spec write_notes(Project.t(), String.t()) :: :ok
  def write_notes(project, content), do: write(project, :notes, content)

  @spec read_memory(Project.t()) :: String.t()
  def read_memory(project), do: read(project, :memory)

  @spec write_memory(Project.t(), String.t()) :: :ok
  def write_memory(project, content), do: write(project, :memory, content)

  @doc "Appends the line `- <text>` to `MEMORY.md`."
  @spec append_memory(Project.t(), String.t()) :: :ok
  def append_memory(project, text) do
    current = read_memory(project)
    sep = if current == "" or String.ends_with?(current, "\n"), do: "", else: "\n"
    write_memory(project, current <> sep <> "- " <> String.trim(text) <> "\n")
  end

  @doc """
  Removes these lines from `MEMORY.md`, with or without their bullets and in
  any case, and puts `new`, if any, in their place. If one isn't there, nothing
  changes and it is returned.
  """
  @spec forget_memory(Project.t(), [String.t()], String.t() | nil) :: :ok | {:error, String.t()}
  def forget_memory(project, lines, new \\ nil) do
    saved = project |> read_memory() |> String.split("\n")
    known = for line <- saved, bare(line) != "", do: bare(line)

    if missing = Enum.find(lines, &(bare(&1) not in known)) do
      {:error, missing}
    else
      gone? = &(bare(&1) in Enum.map(lines, fn line -> bare(line) end))
      {above, rest} = Enum.split_while(saved, &(not gone?.(&1)))
      new = if new, do: ["- " <> unbullet(new)], else: []
      write_memory(project, Enum.join(above ++ new ++ Enum.reject(rest, gone?), "\n"))
    end
  end

  defp bare(line), do: line |> unbullet() |> String.downcase()
  defp unbullet(line), do: line |> String.replace(~r/^\s*[-*]\s+/, "") |> String.trim()

  defp read(project, kind) do
    case File.read(path(project, kind)) do
      {:ok, content} -> content
      {:error, :enoent} -> ""
    end
  end

  defp write(%Project{id: id} = project, kind, content) do
    target = path(project, kind)
    File.mkdir_p!(Path.dirname(target))
    tmp = "#{target}.#{System.unique_integer([:positive])}.tmp"

    try do
      File.write!(tmp, content)
      File.rename!(tmp, target)
    after
      File.rm(tmp)
    end

    Phoenix.PubSub.broadcast(Iexcat.PubSub, "project:#{id}", {:project_files_changed, id, kind})
    :ok
  end

  defp path(project, kind), do: Path.join(project_dir(project), Map.fetch!(@files, kind))

  defp unique_slug(name) do
    base = slugify(name)
    taken = MapSet.new(Repo.all(from p in Project, select: p.slug))

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}-#{n}"
    end)
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "project"
      slug -> slug
    end
  end
end
