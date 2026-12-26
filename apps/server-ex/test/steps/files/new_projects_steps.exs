defmodule HalC2.Steps.Files.NewProjects do
  @moduledoc """
  Steps for projects started from just a name (`projects.createNew`), in
  `features/files/adding-projects.feature` and `features/settings/projects.feature`. The
  user's git settings are a file of the scenario's own, and git is the machine's.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.{Host, World}

  @identity "[user]\n\tname = Sam\n\temail = sam@example.com\n"
  @starter_files "README.md\nassets/icon.svg"

  step "the user's git refuses to stage files whose LF endings it would convert", context do
    git_config(context, @identity <> "[core]\n\tautocrlf = true\n\tsafecrlf = true\n")
  end

  step "Git has no user name or email", context do
    for name <- ~w(GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL),
        do: World.put_os_env(name, nil)

    # Nor may git make one up from the machine's user and host names.
    git_config(context, "[user]\n\tuseConfigOnly = true\n")
  end

  step "Git is not installed on the MC's machine", context do
    World.put_app_env(:git_command, Path.join(Host.home(context), "bin/git"))
    context
  end

  step "a new project {string} already exists", %{args: [name]} = context do
    context = context |> git_config(@identity) |> create_new(name)
    assert {:ok, first} = context.reply
    Map.put(context, :first, first)
  end

  step "the user creates the new project {string} by name", %{args: [name]} = context do
    create_new(context, name)
  end

  step "the user creates another new project named {string}", %{args: [name]} = context do
    create_new(context, name)
  end

  step "the user creates a new project", context do
    create_new(context, "Pinball Stats")
  end

  step "the user creates a new project {string}", %{args: [name]} = context do
    create_new(context, name)
  end

  step "its folder is {string}", %{args: [folder]} = context do
    root = created_root(context)
    assert Path.basename(root) == folder
    assert File.dir?(Path.join(root, ".git"))

    # The first project keeps its own folder, and both are listed.
    %{"projectId" => id, "workspaceRoot" => first} = context.first
    assert Path.dirname(first) == Path.dirname(root)
    assert World.await_row(id, &(&1["deletedAt"] == nil))["workspaceRoot"] == first
    assert World.git!(first, ~w(ls-files)) == @starter_files
    listed(context, root)
  end

  step "the project {string} is listed for {string} with its starter files staged in a new repository",
       %{args: [title, _env]} = context do
    root = created_root(context)
    assert listed(context, root).row["title"] == title
    # A repository of its own, not a folder in one.
    assert World.git!(root, ~w(rev-parse --show-prefix)) == ""
    assert World.git!(root, ~w(ls-files)) == @starter_files
    context
  end

  step "the user's own commits still follow that git setting", context do
    root = created_root(context)
    File.write!(Path.join(root, "notes.txt"), "one\ntwo\n")

    assert {out, 128} =
             System.cmd("git", ~w(add notes.txt), cd: root, stderr_to_stdout: true)

    assert out =~ "LF would be replaced by CRLF"
    assert World.git!(root, ~w(ls-files)) == @starter_files
    context
  end

  step "the project is still created", context do
    root = created_root(context)
    assert World.git!(root, ~w(ls-files)) == @starter_files
    listed(context, root)
  end

  step "a warning says why the first commit failed", context do
    assert {:ok, %{"commitError" => warning}} = context.reply

    assert warning ==
             "Git has no name or email on this machine. Set user.name and user.email, then commit."

    # It did fail: the branch has no commit yet.
    assert {_, status} =
             System.cmd("git", ~w(rev-parse --verify -q HEAD), cd: created_root(context))

    assert status != 0
    context
  end

  defp create_new(context, name) do
    {reply, context} = World.call(context, "projects.createNew", %{"name" => name})
    Map.put(context, :reply, reply)
  end

  defp created_root(context) do
    assert {:ok, %{"workspaceRoot" => root}} = context.reply
    root
  end

  defp listed(context, root) do
    {:ok, %{"projectId" => id}} = context.reply
    row = World.await_row(id, &(&1["deletedAt"] == nil))
    assert row["workspaceRoot"] == root
    Map.put(context, :row, row)
  end

  defp git_config(context, content) do
    path = Path.join(Host.home(context), "new-projects.gitconfig")
    File.write!(path, content)
    World.put_os_env("GIT_CONFIG_GLOBAL", path)
    World.put_os_env("GIT_CONFIG_NOSYSTEM", "1")
    context
  end
end
