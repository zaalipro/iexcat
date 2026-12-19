defmodule Iexcat.ProjectsTest do
  use Iexcat.DataCase

  alias Iexcat.Projects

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
