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
end
