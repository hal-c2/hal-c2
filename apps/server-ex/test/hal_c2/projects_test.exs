defmodule HalC2.ProjectsTest do
  use ExUnit.Case, async: false

  alias HalC2.Projects

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  test "a project is created, renamed, and deleted, and its sidebar row follows", %{tmp_dir: dir} do
    :ok = HalC2.Shell.subscribe(self())
    root = Path.join(dir, "app")

    assert {:error, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root
             })

    assert {:ok, %{"id" => "p1", "title" => "app", "deletedAt" => nil}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root,
               "createWorkspaceRootIfMissing" => true
             })

    assert File.dir?(root)
    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"title" => "app"}}}]}}, 1_000

    # Results are complete `Project`s, null fields included.
    assert {:ok, %{"title" => "Renamed", "deletedAt" => nil, "scripts" => []}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "title" => "Renamed"
             })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"title" => "Renamed"}}}]}},
                   1_000

    assert {:ok, %{"deletedAt" => deleted}} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    assert deleted

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"deletedAt" => ^deleted}}}]}},
                   1_000
  end

  # A delete that tombstones the project and then drops its settings overrides can
  # stop between the two, leaving the entry behind. A repeated delete is refused as
  # unknown, but it must still drop that leftover entry.
  test "a repeated delete of a deleted project drops its leftover settings overrides", %{
    tmp_dir: dir
  } do
    previous_home = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "mc-home"))

    on_exit(fn ->
      case previous_home do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    start_supervised!(HalC2.Settings)
    root = Path.join(dir, "app")
    File.mkdir_p!(root)

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => root
             })

    put_override = fn ->
      {:ok, _} =
        HalC2.Settings.update(fn settings ->
          overrides =
            (settings["projectSettingsOverrides"] || %{})
            |> Map.put("p1", %{"defaultAutoPull" => true})
            |> Map.put("p2", %{"defaultAutoPull" => false})

          Map.put(settings, "projectSettingsOverrides", overrides)
        end)
    end

    put_override.()

    assert {:ok, %{"deletedAt" => deleted}} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    assert deleted
    refute Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"] || %{}, "p1")

    # The crash window: tombstoned, with its overrides entry still present.
    put_override.()
    assert Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"], "p1")

    # An update of the deleted project is still refused and drops nothing.
    assert {:error, "unknown project p1"} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "title" => "Renamed"
             })

    assert Map.has_key?(HalC2.Settings.settings()["projectSettingsOverrides"], "p1")

    # The repeated delete keeps the same refusal, and the leftover entry goes.
    assert {:error, "unknown project p1"} =
             Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})

    overrides = HalC2.Settings.settings()["projectSettingsOverrides"] || %{}
    refute Map.has_key?(overrides, "p1")
    assert overrides["p2"] == %{"defaultAutoPull" => false}
  end

  test "a monogram over two characters and a new script id that cannot be a shortcut are refused",
       %{tmp_dir: dir} do
    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    update = %{"type" => "project.update", "projectId" => "p1"}

    assert {:error, "Project monograms must contain at most two characters."} =
             Projects.mutate(
               Map.put(update, "projectIcon", %{
                 "kind" => "monogram",
                 "text" => "ABC",
                 "color" => "violet"
               })
             )

    # Two graphemes, one of them with a combining mark, are fine.
    assert {:ok, _} =
             Projects.mutate(
               Map.put(update, "projectIcon", %{
                 "kind" => "monogram",
                 "text" => "e\u0301x",
                 "color" => "violet"
               })
             )

    script = %{
      "name" => "Build",
      "command" => "make",
      "icon" => "build",
      "runOnWorktreeCreate" => false
    }

    for id <- [
          "Build",
          "-build",
          "build_all",
          String.duplicate("a", 25),
          "build\n",
          String.duplicate("a", 24) <> "\n"
        ] do
      assert {:error, message} =
               Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", id)]))

      assert message ==
               "Script ID '#{id}' must be 1-24 lowercase letters, digits or hyphens, " <>
                 "starting with a letter or digit."
    end

    assert {:ok, _} =
             Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", "build-2")]))

    # An id that is not a string at all is not one either.
    assert {:error, message} =
             Projects.mutate(Map.put(update, "scripts", [Map.put(script, "id", 42)]))

    assert message ==
             "Script ID '42' must be 1-24 lowercase letters, digits or hyphens, " <>
               "starting with a letter or digit."
  end

  # Scripts saved before an update checked their shape are no shape at all;
  # repairing such a project by clearing its scripts must not crash.
  test "a project whose saved scripts are not maps can still be updated", %{tmp_dir: dir} do
    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir,
               "scripts" => ["build"]
             })

    assert {:ok, _} =
             Projects.mutate(%{"type" => "project.update", "projectId" => "p1", "scripts" => []})
  end

  test "new projects are untrusted and trust can be reversed", %{tmp_dir: dir} do
    assert {:ok, %{"trusted" => false}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    assert {:ok, %{"trusted" => true}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "trusted" => true
             })

    assert Projects.trusted?("p1")

    assert {:ok, %{"trusted" => false}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "trusted" => false
             })

    refute Projects.trusted?("p1")
    # Event-log records from before workspace trust have no flag.
    assert Projects.trusted?(%{"id" => "legacy"})
  end

  # Regression (#1922 review): the gate failed open on a lookup it could not make.
  test "trust fails closed when the project cannot be read or found" do
    # An id naming no project is untrusted; no project at all has nothing to defer.
    refute Projects.trusted?("missing")
    assert Projects.trusted?(nil)

    # A store that cannot be read is untrusted for an id and a record alike, even a
    # record that would be trusted by its own flag.
    stop_supervised!(HalC2.Store)
    refute Projects.trusted?("p1")
    refute Projects.trusted?(%{"id" => "p1", "trusted" => true})
  end

  # Regression (#1922 merge queue): a read that raised, rather than exited, crashed the
  # provider runtime asking mid-turn instead of failing closed.
  test "trust fails closed when the store's file cannot be opened", %{tmp_dir: dir} do
    trusted = %{"id" => "p1", "trusted" => true}
    File.rm!(Path.join(dir, "hal-c2.sqlite"))

    refute Projects.trusted?("p1")
    refute Projects.trusted?(trusted)
  end

  # Regression (#1965): a lookup that fails is unknown, which a live session reads as
  # the trust it launched with and anything starting now reads as untrusted.
  test "a trust lookup that fails is unknown, not untrusted", %{tmp_dir: dir} do
    {:ok, _} =
      Projects.mutate(
        %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir},
        trusted: true
      )

    assert Projects.trust("p1") == true
    assert Projects.trust("missing") == false
    assert Projects.trusted?("p1", false)

    stop_supervised!(HalC2.Store)
    assert Projects.trust("p1") == :unknown
    assert Projects.trust(%{"id" => "p1", "trusted" => true}) == :unknown
    refute Projects.trusted?("p1")
    assert Projects.trusted?("p1", true)
    refute Projects.trusted?("p1", false)
    refute Projects.trusted?("p1", nil)
  end

  test "browse lists matching folders, hiding dot-folders unless asked", %{tmp_dir: dir} do
    for name <- ~w(alpha alps beta .hidden), do: File.mkdir_p!(Path.join(dir, name))
    File.write!(Path.join(dir, "alpine.txt"), "")

    assert {:ok, %{"entries" => entries}} =
             Projects.browse(%{"partialPath" => Path.join(dir, "al")})

    assert Enum.map(entries, & &1["name"]) == ~w(alpha alps)

    assert {:ok, %{"entries" => all}} = Projects.browse(%{"partialPath" => dir <> "/"})
    assert ".hidden" in Enum.map(all, & &1["name"])
  end

  test "no folder is refused, not read as the MC's working directory", %{tmp_dir: dir} do
    assert {:error, "a workspace folder is required"} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "e",
               "workspaceRoot" => ""
             })

    assert {:ok, _} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => dir
             })

    assert {:error, "a workspace folder is required"} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "workspaceRoot" => ""
             })
  end

  test "a folder another project owns is refused with that project's id for a client", %{
    tmp_dir: dir
  } do
    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => dir}
    assert {:ok, _} = Projects.mutate_for_client(create)

    typed = Path.join([dir, "x", ".."])

    assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "p1", "message" => message}} =
             Projects.mutate_for_client(%{create | "projectId" => "p2", "workspaceRoot" => typed})

    assert message =~ "already belongs to project p1"

    assert {:error, ^message} =
             Projects.mutate(%{create | "projectId" => "p3", "workspaceRoot" => typed})
  end

  test "a project folder is expanded and canonical, and a relative one is refused", %{
    tmp_dir: dir
  } do
    home = System.get_env("HOME")
    messy = Path.join([dir, "a", "..", "b", "."])

    assert {:ok, %{"workspaceRoot" => root}} =
             Projects.mutate(%{
               "type" => "project.create",
               "projectId" => "p1",
               "workspaceRoot" => messy,
               "createWorkspaceRootIfMissing" => true
             })

    assert root == Path.join(dir, "b")

    for relative <- ["shop", "./shop", "../shop", "~sam/shop"] do
      assert {:error, "Workspace " <> _ = error} =
               Projects.mutate(%{
                 "type" => "project.create",
                 "projectId" => "r",
                 "workspaceRoot" => relative,
                 "createWorkspaceRootIfMissing" => true
               })

      assert error =~ "is not an absolute path"

      assert {:error, ^error} =
               Projects.mutate(%{
                 "type" => "project.update",
                 "projectId" => "p1",
                 "workspaceRoot" => relative
               })
    end

    assert {:ok, %{"workspaceRoot" => expanded}} =
             Projects.mutate(%{
               "type" => "project.update",
               "projectId" => "p1",
               "workspaceRoot" => "~/../" <> Path.basename(home)
             })

    assert expanded == home
  end

  test "browse refuses Windows paths and relative paths without a project, and names unreadable folders",
       %{tmp_dir: dir} do
    assert {:error, "Windows-style workspace path 'C:\\code' is not supported on" <> _} =
             Projects.browse(%{"partialPath" => "C:\\code"})

    assert {:error, "A current project is required to browse relative workspace path './x'."} =
             Projects.browse(%{"partialPath" => "./x"})

    File.mkdir_p!(Path.join(dir, "proj/shop-api"))

    assert {:ok, %{"entries" => [%{"name" => "shop-api"}]}} =
             Projects.browse(%{"partialPath" => "./sh", "cwd" => Path.join(dir, "proj")})

    missing = Path.join(dir, "nowhere")

    assert {:error, "The folder '" <> _ = message} =
             Projects.browse(%{"partialPath" => missing <> "/"})

    assert message =~ missing
  end
end
