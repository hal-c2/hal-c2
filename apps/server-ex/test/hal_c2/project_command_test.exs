defmodule HalC2.ProjectCommandTest do
  use ExUnit.Case, async: false

  alias HalC2.ProjectCommand

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    saved = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      case saved do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)
  end

  # With the MC stopped no shell answers for the project's threads, so they are read
  # from the store: without force, a project that has threads stays.
  test "with the MC stopped a project that has threads is removed only with force",
       %{tmp_dir: dir} do
    root = Path.join(dir, "api")
    File.mkdir_p!(root)
    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    {:ok, ["Added " <> line]} = ProjectCommand.perform(%{"command" => "add", "folder" => root})
    [id | _] = String.split(line, "\t")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "th-1",
        "projectId" => id,
        "title" => "Work",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    for service <- [HalC2.Shell, HalC2.Streams, HalC2.Store], do: stop_supervised!(service)

    assert {:error, "Project #{id} is not empty. Pass --force to remove its threads too."} ==
             ProjectCommand.run(["remove", "api"], dir, dir)

    assert {:ok, [_]} = ProjectCommand.run(["list"], dir, dir)
    assert {:ok, ["Removed " <> _]} = ProjectCommand.run(["remove", "api", "--force"], dir, dir)
    assert {:ok, []} = ProjectCommand.run(["list"], dir, dir)
  end

  test "adding an archived project's folder unarchives it", %{tmp_dir: dir} do
    root = Path.join(dir, "api")
    File.mkdir_p!(root)
    {:ok, ["Added " <> line]} = ProjectCommand.run(["add", "api"], dir, dir)
    [id | _] = String.split(line, "\t")

    assert {:error, "An active project already" <> _} =
             ProjectCommand.run(["add", root], dir, dir)

    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(HalC2.Streams)
    archive = %{"type" => "project.update", "projectId" => id, "archived" => true}
    {:ok, _} = HalC2.Projects.mutate(archive)

    assert {:ok, ["Unarchived " <> ^line]} =
             ProjectCommand.perform(%{"command" => "add", "folder" => root})

    assert [%{"id" => ^id} = project] = HalC2.Projects.stored()
    refute Map.has_key?(project, "archivedAt")
  end

  # With the MC stopped no Settings runs to drop the removed project's overrides; the
  # MC drops them as it starts, and keeps those of ids that are not projects here.
  test "overrides of a project removed with the MC stopped are dropped when the MC starts",
       %{tmp_dir: dir} do
    root = Path.join(dir, "api")
    File.mkdir_p!(root)
    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    {:ok, ["Added " <> line]} = ProjectCommand.perform(%{"command" => "add", "folder" => root})
    [id | _] = String.split(line, "\t")
    for service <- [HalC2.Shell, HalC2.Streams, HalC2.Store], do: stop_supervised!(service)

    settings = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(settings))

    File.write!(
      settings,
      Jason.encode!(%{
        "projectSettingsOverrides" => %{
          id => %{"defaultAutoPull" => true, "worktreeCleanup" => %{"mode" => "off"}},
          "other" => %{}
        }
      })
    )

    assert {:ok, ["Removed " <> _]} = ProjectCommand.run(["remove", "api"], dir, dir)

    start_supervised!({HalC2.Store, path: HalC2.Store.home_path()})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Settings)
    assert Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"], id)

    assert :ok = HalC2.Projects.drop_deleted_overrides()
    # Its worktrees are still here, so their cleanup rule stays (upstream #36649).
    assert HalC2.Settings.settings()["projectSettingsOverrides"] == %{
             id => %{"worktreeCleanup" => %{"mode" => "off"}},
             "other" => %{}
           }
  end
end
