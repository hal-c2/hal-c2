defmodule HalC2.Acp.GrokSkillsTest do
  # Grok's skills in a folder, as its command lists them, and a message that starts with one.
  use ExUnit.Case, async: false

  alias HalC2.Acp.GrokSkills
  alias HalC2.Test.{Env, Shell}

  @moduletag :tmp_dir
  @fake Path.expand("../support/fake_acp_scripted.py", __DIR__)

  # The interpreter itself: a version manager's shim needs the real home folder.
  setup_all do
    {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable)"])
    {:ok, python: String.trim(python)}
  end

  setup %{tmp_dir: dir, python: python} do
    Env.put_app(:home, dir)
    Env.put_system("HOME", dir)
    Env.put_system("FAKE_DIR", dir)
    app = Path.join(dir, "app")
    File.mkdir_p!(app)
    bin = Path.join(dir, "grok")
    File.write!(bin, "#!/bin/sh\nexec #{Shell.sh(python)} -u #{Shell.sh(@fake)} \"$@\"\n")
    File.chmod!(bin, 0o755)

    start_supervised!(HalC2.Settings)
    {settings, version} = HalC2.Settings.get()
    providers = %{"grok" => %{"binaryPath" => bin}}
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providers", providers), version)
    on_exit(fn -> HalC2.Acp.drop("grok") end)
    {:ok, app: app, bin: bin}
  end

  defp answers(ctx, config),
    do: File.write!(Path.join(ctx.tmp_dir, "config.json"), JSON.encode!(config))

  defp skill(name, more \\ %{}),
    do: Map.merge(%{"name" => name, "source" => %{"path" => "/skills/#{name}"}}, more)

  # As a read of `folder` left them.
  defp keep(folder, skills) do
    read = HalC2.Acp.workspace_read("grok")
    skills = for {name, enabled} <- skills, do: %{"name" => name, "enabled" => enabled}
    :ok = HalC2.Acp.put_workspace("grok", folder, %{"skills" => skills}, read)
  end

  test "the skills are listed by name, the last of a name, without the unusable", ctx do
    answers(ctx, %{
      "skills" => [
        skill("tidy", %{"description" => " Tidies. ", "userInvocable" => false}),
        skill("deploy", %{"description" => "old"}),
        skill(" deploy ", %{
          "source" => %{"type" => "project", "path" => "/p/deploy"},
          "description" => ""
        }),
        skill(" "),
        %{"name" => "no-file"},
        %{"name" => "odd", "source" => "file"},
        %{"name" => 7, "source" => %{"path" => "/skills/7"}},
        "junk"
      ]
    })

    assert GrokSkills.refresh_workspace("grok", ctx.app) == :ok
    app = ctx.app

    assert [%{"cwd" => ^app, "slashCommands" => [], "skills" => skills}] =
             HalC2.Acp.workspaces("grok")

    assert skills == [
             %{
               "name" => "deploy",
               "path" => "/p/deploy",
               "scope" => "project",
               "enabled" => true
             },
             %{
               "name" => "tidy",
               "path" => "/skills/tidy",
               "description" => "Tidies.",
               "enabled" => false
             }
           ]
  end

  test "a read that fails says at which step, nothing Grok wrote, and keeps the last list", ctx do
    answers(ctx, %{"skills" => [skill("deploy")]})
    assert GrokSkills.refresh_workspace("grok", ctx.app) == :ok
    kept = HalC2.Acp.workspaces("grok")

    for {config, step} <- [
          {%{"inspectOut" => "secret text", "inspectExit" => 3}, "exited with code 3"},
          {%{"inspectOut" => "secret text"}, "gave an answer that is not a list of skills"},
          {%{"skills" => %{"secret text" => 1}}, "gave an answer that is not a list of skills"},
          {%{"inspectOut" => "[\"secret text\"]"}, "gave an answer that is not a list of skills"}
        ] do
      answers(ctx, config)

      assert GrokSkills.refresh_workspace("grok", ctx.app) ==
               {:error,
                "Could not read Grok's skills for '#{ctx.app}': `grok inspect --json` #{step}."}

      assert HalC2.Acp.workspaces("grok") == kept
    end

    File.rm!(ctx.bin)
    assert {:error, message} = GrokSkills.refresh_workspace("grok", ctx.app)
    assert message =~ "`grok inspect --json` could not start."
    assert HalC2.Acp.workspaces("grok") == kept
  end

  test "a folder with no skills is read as having none", ctx do
    answers(ctx, %{"skills" => []})
    assert GrokSkills.refresh_workspace("grok", ctx.app) == :ok
    assert [%{"skills" => []}] = HalC2.Acp.workspaces("grok")
  end

  test "a message that starts with a skill starts with Grok's command for it", ctx do
    keep(ctx.app, [{"deploy", true}, {"team:ship", true}, {"hidden", false}])

    for {text, sent} <- [
          {"$deploy", "/deploy"},
          {"$deploy to staging", "/deploy to staging"},
          {"\n  $deploy\nto staging", "/deploy\nto staging"},
          {"$team:ship it", "/team:ship it"},
          {"$deployed it", "$deployed it"},
          {"$hidden now", "$hidden now"},
          {"$20 is due", "$20 is due"},
          {"run $deploy", "run $deploy"},
          {"/deploy", "/deploy"},
          {HalC2.ScheduledTasks.Webhook.inert("$deploy it"), "$\u2060deploy it"},
          {"", ""}
        ] do
      assert GrokSkills.command(text, "grok", ctx.app, nil) == sent
    end
  end

  test "the skills are the folder's or its project's, never another folder's", ctx do
    start_supervised!({HalC2.Store, path: Path.join(ctx.tmp_dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => ctx.app
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    worktree = Path.join(ctx.tmp_dir, "worktree")
    keep(ctx.app, [{"deploy", true}])

    assert GrokSkills.command("$deploy", "grok", worktree, "p1") == "/deploy"
    assert GrokSkills.command("$deploy", "grok", worktree, nil) == "$deploy"
    assert GrokSkills.command("$deploy", "grok", worktree, "p2") == "$deploy"
    assert GrokSkills.command("$deploy", "grok-work", ctx.app, "p1") == "$deploy"

    # Read, the worktree's own list is the one that counts.
    keep(worktree, [])
    assert GrokSkills.command("$deploy", "grok", worktree, "p1") == "$deploy"
  end
end
