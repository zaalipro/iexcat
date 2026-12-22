defmodule Iexcat.ProjectsTest do
  use Iexcat.DataCase

  alias Iexcat.{Projects, Searches, Sessions}
  alias Iexcat.Voice.SessionServer

  defp names(projects), do: Enum.map(projects, & &1.name)

  test "creating, renaming and pinning a project tell every rail" do
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

    {:ok, project} = Projects.create_project("Draft")
    assert_receive {:workspace_changed}
    assert {:ok, %{name: "Final", slug: "draft"}} = Projects.rename_project(project, " Final ")
    assert_receive {:workspace_changed}
    assert {:ok, %{pinned_at: %DateTime{}}} = Projects.pin_project(project, true)
    assert_receive {:workspace_changed}
    assert Projects.get_project(project.id).name == "Final"
    assert Projects.get_project(project.id + 1) == nil
  end

  test "pinned projects come first, the latest pin on top; unpinning restores the order" do
    projects = for name <- ~w(A B C), do: elem(Projects.create_project(name), 1)
    [a, b, _c] = projects
    assert names(Projects.list_projects()) == ~w(C B A)

    {:ok, _} = Projects.pin_project(a, true)
    {:ok, _} = Projects.pin_project(b, true)
    assert names(Projects.list_projects()) == ~w(B A C)

    {:ok, _} = Projects.pin_project(b, false)
    assert names(Projects.list_projects()) == ~w(A C B)
  end

  test "deleting a project stops its live sessions, then deletes them, their messages, searches and its folder" do
    {:ok, project} = Projects.create_project("Doomed")
    {:ok, other} = Projects.create_project("Kept")
    {:ok, talked} = Sessions.create_session(project.id)
    {:ok, live} = Sessions.create_session(project.id)
    {:ok, kept} = Sessions.create_session(other.id)
    {:ok, _} = Sessions.add_message(talked.id, %{role: "user", content: "gone soon"})
    _ = Searches.start(talked.id, "best-selling car")
    _ = Searches.start(live.id, "tallest tower")
    pid = start_supervised!({SessionServer, live.id})
    ref = Process.monitor(pid)
    dir = Projects.project_dir(project)
    assert File.dir?(dir)
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "workspace")

    assert :ok = Projects.delete_project(project)
    assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}
    assert_receive {:workspace_changed}
    assert Projects.get_project(project.id) == nil
    assert Sessions.list_sessions(project.id) == []
    assert Repo.aggregate(where(Iexcat.Sessions.Message, session_id: ^talked.id), :count) == 0
    assert Repo.aggregate(Iexcat.Searches.Search, :count) == 0
    refute File.exists?(dir)

    assert [%{id: kept_id}] = Sessions.list_sessions(other.id)
    assert kept_id == kept.id
    assert names(Projects.list_projects()) == ["Kept"]
    assert File.dir?(Projects.project_dir(other))
  end

  test "create_project writes AGENTS.md and MEMORY.md" do
    {:ok, project} = Projects.create_project("Rising SaaS ideas")
    dir = Projects.project_dir(project)

    assert File.read!(Path.join(dir, "AGENTS.md")) == "# Rising SaaS ideas\n\n"
    assert File.read!(Path.join(dir, "MEMORY.md")) == ""
    assert Projects.read_notes(project) == "# Rising SaaS ideas\n\n"
    assert Projects.read_memory(project) == ""
  end

  test "slugs are unique and filesystem safe" do
    {:ok, a} = Projects.create_project("TikTok recommendation")
    {:ok, b} = Projects.create_project("TikTok recommendation")
    {:ok, c} = Projects.create_project("ქართული")

    assert a.slug == "tiktok-recommendation"
    assert b.slug == "tiktok-recommendation-2"
    assert c.slug == "project"

    for p <- [a, b, c], do: assert(File.dir?(Projects.project_dir(p)))
  end

  test "append_memory adds a bullet and broadcasts" do
    {:ok, project} = Projects.create_project("Memory")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "project:#{project.id}")

    assert :ok = Projects.append_memory(project, "  likes short hooks \n")
    assert_receive {:project_files_changed, _, :memory}
    assert Projects.read_memory(project) =~ "- likes short hooks\n"

    assert :ok = Projects.append_memory(project, "posts at 6pm")
    assert Projects.read_memory(project) == "- likes short hooks\n- posts at 6pm\n"
  end

  test "write_notes is atomic" do
    {:ok, project} = Projects.create_project("Atomic")
    Phoenix.PubSub.subscribe(Iexcat.PubSub, "project:#{project.id}")

    assert :ok = Projects.write_notes(project, "# Atomic\n\nBe brief.\n")
    assert_receive {:project_files_changed, _, :notes}
    assert Projects.read_notes(project) == "# Atomic\n\nBe brief.\n"

    files = File.ls!(Projects.project_dir(project))
    assert Enum.sort(files) == ["AGENTS.md", "MEMORY.md"]
    refute Enum.any?(files, &String.contains?(&1, ".tmp"))
  end
end
