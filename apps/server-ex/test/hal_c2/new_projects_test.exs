defmodule HalC2.NewProjectsTest do
  # The MC's home, git and git's environment are the whole VM's.
  use ExUnit.Case, async: false

  alias HalC2.{NewProjects, Projects}
  import HalC2.Test.Shell, only: [sh: 1]

  @moduletag :tmp_dir
  @identity "[user]\n\tname = Sam\n\temail = sam@example.com\n"

  setup %{tmp_dir: dir} do
    put_app_env(:home, Path.join(dir, "mc-home"))
    # git refuses to guess an identity from the machine, as one with neither would.
    git_config(dir, @identity)
    put_os_env("GIT_CONFIG_NOSYSTEM", "1")

    for name <- ~w(GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL),
        do: put_os_env(name, nil)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  test "a name becomes a folder with a README, an icon and a first commit" do
    assert {:ok, %{"projectId" => id, "workspaceRoot" => folder} = created} =
             NewProjects.create(%{"name" => "  Pinball Stats "})

    refute Map.has_key?(created, "commitError")
    assert folder == Path.join(NewProjects.root(), "pinball-stats")
    assert [%{"id" => ^id, "title" => "Pinball Stats", "workspaceRoot" => ^folder}] = stored()
    assert git!(folder, ~w(ls-tree -r --name-only HEAD)) == "README.md\nassets/icon.svg"
    assert git!(folder, ~w(log --format=%an:%s)) == "Sam:Initial commit"
    assert git!(folder, ~w(status --porcelain)) == ""
    assert git!(folder, ~w(symbolic-ref --short HEAD)) == "main"
    assert File.read!(Path.join(folder, "README.md")) =~ "\n# Pinball Stats\n"
    assert File.read!(Path.join(folder, "assets/icon.svg")) =~ ">PS</text>"
  end

  # The MC's own files, which no client gets at, are around the new projects.
  test "a client lists, reads and writes a new project's files, and nothing else there" do
    start_supervised!(HalC2.Workspace)
    call = &HalC2.Rpc.handle("projects." <> &1, &2)
    assert {:ok, %{"workspaceRoot" => folder}} = call.("createNew", %{"name" => "shop"})

    for input <- [%{}, %{"directoryPath" => ""}] do
      assert {:ok, %{"entries" => entries}} =
               call.("listEntries", Map.put(input, "cwd", folder))

      assert "README.md" in Enum.map(entries, & &1["path"])
    end

    readme = %{"cwd" => folder, "relativePath" => "README.md"}
    assert {:ok, %{"contents" => "" <> contents}} = call.("readFile", readme)
    assert contents =~ "# shop"
    assert {:ok, _} = call.("writeFile", Map.put(readme, "contents", "# mine\n"))
    assert File.read!(Path.join(folder, "README.md")) == "# mine\n"

    # A folder beside it that is no project.
    other = Path.join(NewProjects.root(), "other")
    secret = Path.join(other, "secret.txt")
    File.mkdir!(other)
    File.write!(secret, "secret")

    for cwd <- [other, NewProjects.root()],
        do: assert({:error, %{"_tag" => _}} = call.("listEntries", %{"cwd" => cwd}))

    for {cwd, path} <- [
          {other, "secret.txt"},
          {NewProjects.root(), "other/secret.txt"},
          {folder, "../other/secret.txt"},
          {folder, secret}
        ] do
      input = %{"cwd" => cwd, "relativePath" => path}
      assert {:error, %{"_tag" => _}} = call.("readFile", input)
      assert {:error, %{"_tag" => _}} = call.("writeFile", Map.put(input, "contents", "x"))
    end

    assert File.read!(secret) == "secret"
  end

  test "the first branch is the one the user's git starts with", %{tmp_dir: dir} do
    git_config(dir, @identity <> "[init]\n\tdefaultBranch = trunk\n")
    assert {:ok, %{"workspaceRoot" => folder}} = NewProjects.create(%{"name" => "shop"})
    assert git!(folder, ~w(symbolic-ref --short HEAD)) == "trunk"
  end

  test "folder names are plain, and never empty or a Windows device" do
    for {name, folder} <- [
          {"Pinball Stats", "pinball-stats"},
          {"Café Été", "cafe-ete"},
          {"../../etc", "etc"},
          {"日本語", "project"},
          {"CON", "con-project"},
          {String.duplicate("a", 63) <> " b", String.duplicate("a", 63)}
        ] do
      assert NewProjects.folder_name(name) == folder
    end
  end

  test "an icon's initials are text, whatever the name" do
    assert {:ok, %{"workspaceRoot" => folder}} = NewProjects.create(%{"name" => "<&>"})
    assert File.read!(Path.join(folder, "assets/icon.svg")) =~ ">&lt;</text>"
  end

  test "a name is needed, of at most 200 characters" do
    for name <- [nil, "", "  ", 7, String.duplicate("a", 201)],
        do: assert({:error, _} = NewProjects.create(%{"name" => name}))

    refute File.exists?(NewProjects.root())
  end

  test "projects of one name made at once get a folder each" do
    created =
      1..6
      |> Task.async_stream(fn _ -> NewProjects.create(%{"name" => "shop"}) end,
        max_concurrency: 6,
        timeout: HalC2.Test.Wait.ms()
      )
      |> Enum.map(fn {:ok, {:ok, created}} -> created end)

    folders = created |> Enum.map(&Path.basename(&1["workspaceRoot"])) |> Enum.sort()
    assert folders == ~w(shop shop-2 shop-3 shop-4 shop-5 shop-6)
    assert created |> Enum.uniq_by(& &1["projectId"]) |> length() == 6
    for %{"workspaceRoot" => folder} <- created, do: git!(folder, ~w(rev-parse HEAD))
  end

  test "what stands at a folder's name is left alone, a project's missing folder too" do
    taken = Path.join(NewProjects.root(), "shop")
    File.mkdir_p!(NewProjects.root())
    File.write!(taken, "mine")
    gone = Path.join(NewProjects.root(), "shop-2")
    File.mkdir!(gone)

    {:ok, _} =
      Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "gone",
        "workspaceRoot" => gone
      })

    File.rmdir!(gone)

    assert {:ok, %{"workspaceRoot" => folder}} = NewProjects.create(%{"name" => "shop"})
    assert Path.basename(folder) == "shop-3"
    assert File.read!(taken) == "mine"
    refute File.exists?(gone)
  end

  test "without git nothing is made", %{tmp_dir: dir} do
    put_app_env(:git_command, Path.join(dir, "no-git"))

    assert NewProjects.create(%{"name" => "shop"}) ==
             {:error, "Git isn't installed on this machine. Install Git to create a project."}

    refute File.exists?(NewProjects.root())
    assert stored() == []
  end

  test "a git that refuses LF files still takes the starter files", %{tmp_dir: dir} do
    git_config(dir, @identity <> "[core]\n\tautocrlf = true\n\tsafecrlf = true\n")
    assert {:ok, %{"workspaceRoot" => folder} = created} = NewProjects.create(%{"name" => "shop"})
    refute Map.has_key?(created, "commitError")
    assert git!(folder, ~w(ls-files)) == "README.md\nassets/icon.svg"
  end

  test "an ignore rule of the user's drops no starter file", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "ignored"), "*.svg\n*.md\n")
    git_config(dir, @identity <> "[core]\n\texcludesFile = #{Path.join(dir, "ignored")}\n")
    assert {:ok, %{"workspaceRoot" => folder}} = NewProjects.create(%{"name" => "shop"})
    assert git!(folder, ~w(ls-files)) == "README.md\nassets/icon.svg"
  end

  test "a failed first commit keeps the project and says why", %{tmp_dir: dir} do
    git_config(dir, "[user]\n\tuseConfigOnly = true\n")

    assert {:ok, %{"workspaceRoot" => folder, "commitError" => error}} =
             NewProjects.create(%{"name" => "shop"})

    assert error ==
             "Git has no name or email on this machine. Set user.name and user.email, then commit."

    assert [%{"workspaceRoot" => ^folder}] = stored()
    assert git!(folder, ~w(ls-files)) == "README.md\nassets/icon.svg"
  end

  test "a commit hook's refusal is what is said, without its secrets", %{tmp_dir: dir} do
    hooks = Path.join(dir, "hooks")
    File.mkdir!(hooks)

    script(
      Path.join(hooks, "pre-commit"),
      "echo 'no push to https://sam:hunter2@example.com' >&2; exit 1"
    )

    git_config(dir, @identity <> "[core]\n\thooksPath = #{hooks}\n")
    assert {:ok, %{"commitError" => error}} = NewProjects.create(%{"name" => "shop"})
    assert error =~ "no push to"
    refute error =~ "hunter2"
  end

  test "a first commit that hangs is given up on", %{tmp_dir: dir} do
    hooks = Path.join(dir, "hooks")
    File.mkdir!(hooks)
    script(Path.join(hooks, "pre-commit"), "exec sleep 600")
    git_config(dir, @identity <> "[core]\n\thooksPath = #{hooks}\n")
    put_app_env(:first_commit_timeout, 200)

    assert {:ok, %{"commitError" => error}} = NewProjects.create(%{"name" => "shop"})
    assert error != ""
    assert [_] = stored()
  end

  test "a creation git fails takes back its own folder and no other", %{tmp_dir: dir} do
    assert {:ok, %{"workspaceRoot" => first}} = NewProjects.create(%{"name" => "shop"})
    git = System.find_executable("git")
    fake = Path.join(dir, "git-fake")

    script(
      fake,
      ~s(case " $* " in *" add "*\) echo 'fatal: disk full' >&2; exit 128;; esac\nexec #{sh(git)} "$@")
    )

    put_app_env(:git_command, fake)
    assert {:error, error} = NewProjects.create(%{"name" => "shop"})
    assert error == "Failed to create the project folder: fatal: disk full"
    assert File.ls!(NewProjects.root()) == ["shop"]
    assert File.exists?(Path.join(first, "README.md"))
    assert [_] = stored()
  end

  test "a file put in the folder meanwhile outlives a failed creation", %{tmp_dir: dir} do
    git = System.find_executable("git")
    fake = Path.join(dir, "git-fake")

    script(
      fake,
      ~s(case " $* " in *" add "*\) echo mine > notes.txt; exit 1;; esac\nexec #{sh(git)} "$@")
    )

    put_app_env(:git_command, fake)
    assert {:error, _} = NewProjects.create(%{"name" => "shop"})
    folder = Path.join(NewProjects.root(), "shop")
    assert File.ls!(folder) == ["notes.txt"]
  end

  defp stored, do: Projects.stored()

  defp git!(folder, args) do
    {out, 0} = System.cmd("git", args, cd: folder, stderr_to_stdout: true)
    String.trim(out)
  end

  defp script(path, body) do
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  defp git_config(dir, content) do
    path = Path.join(dir, "gitconfig")
    File.write!(path, content)
    put_os_env("GIT_CONFIG_GLOBAL", path)
  end

  defp put_os_env(name, value) do
    previous = System.get_env(name)
    set_os_env(name, value)
    on_exit(fn -> set_os_env(name, previous) end)
  end

  defp set_os_env(name, nil), do: System.delete_env(name)
  defp set_os_env(name, value), do: System.put_env(name, value)

  defp put_app_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
