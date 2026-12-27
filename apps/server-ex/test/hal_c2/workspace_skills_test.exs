defmodule HalC2.WorkspaceSkillsTest do
  # What Codex, Pi and Grok offer in a project's folder is read by starting them there, where
  # they load its configuration (hal-c2#3993).
  use ExUnit.Case, async: false

  alias HalC2.Test.{Env, FakeBwrap}

  @moduletag :tmp_dir
  @support Path.expand("../support", __DIR__)
  @agents [
    codex: {HalC2.Codex.Provider, "codex", "fake_codex.py"},
    pi: {HalC2.Pi, "pi", "fake_pi_rpc.py"},
    grok: {HalC2.Acp.GrokSkills, "grok", "fake_acp_scripted.py"}
  ]

  setup %{tmp_dir: dir} do
    # A dot in the folder's name: Codex splits the key of an override at every one.
    app = Path.join(dir, "shop.app")
    File.mkdir_p!(app)
    Env.put_app(:home, dir)
    Env.put_system("FAKE_DIR", dir)
    Env.put_system("CODEX_HOME", Path.join(dir, "codex-home"))
    config = %{"commands" => [tidy()], "skills" => [grok_tidy()]}
    File.write!(Path.join(dir, "config.json"), JSON.encode!(config))
    log = Path.join(dir, "starts")

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    providers =
      for {_, {_, id, fake}} <- @agents, into: %{} do
        command = ["python3", "-u", Path.join(@support, fake)]
        {id, %{"binaryPath" => FakeBwrap.logged_program(Path.join(dir, id), command, log)}}
      end

    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "providers", providers), version)

    on_exit(fn ->
      for {_, {module, id, _}} <- @agents,
          key <- [{module, id, :workspaces}, {HalC2.Acp, id, :workspaces}],
          do: :persistent_term.erase(key)
    end)

    {:ok, app: app, log: log}
  end

  # The folders kept as read.
  defp read(HalC2.Codex.Provider = provider, id),
    do: Map.values(:persistent_term.get({provider, id, :workspaces}, %{}))

  defp read(_agent, id), do: HalC2.Acp.workspaces(id)

  defp tidy, do: %{"name" => "skill:tidy", "source" => "skill", "path" => "/skills/tidy"}
  defp grok_tidy, do: %{"name" => "tidy", "source" => %{"path" => "/skills/tidy"}}

  # The composer of a new draft shows them before a thread records its worktree.
  defp worktree(ctx) do
    worktree = Path.join(ctx.tmp_dir, "feature")
    git = &System.cmd("git", &1, cd: ctx.app, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    who = ~w(-c user.name=t -c user.email=t@example.com)
    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(who ++ ~w(commit -q --allow-empty -m init))
    {_, 0} = git.(["worktree", "add", "-q", "-b", "feature", worktree])
    worktree
  end

  for {name, {module, id, _}} <- @agents do
    @tag agent: module, id: id
    test "#{name} reads them so in a worktree no thread is recorded in", ctx do
      worktree = worktree(ctx)
      FakeBwrap.sandbox(ctx.tmp_dir, "p1")

      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.update",
          "projectId" => "p1",
          "trusted" => false
        })

      assert ctx.agent.refresh_workspace(ctx.id, worktree) == :ok
      assert [%{contained: true, command: command}] = FakeBwrap.starts(ctx.log, worktree)
      untrusted = %{"pi" => "--no-approve", "codex" => ~s(trust_level="untrusted")}
      assert command =~ Map.get(untrusted, ctx.id, "inspect --json")
    end

    @tag agent: module, id: id
    test "#{name} reads them in the project's sandbox", %{agent: agent, id: id} = ctx do
      app = ctx.app
      FakeBwrap.sandbox(ctx.tmp_dir, "p1")

      assert agent.refresh_workspace(id, app) == :ok
      assert [%{contained: true}] = FakeBwrap.starts(ctx.log, app)
      assert [%{"cwd" => ^app, "skills" => [%{"name" => "tidy"}]}] = read(agent, id)
    end

    @tag agent: module, id: id
    test "#{name} is not started when the sandbox cannot be made", ctx do
      FakeBwrap.sandbox(ctx.tmp_dir, "p1")
      reason = FakeBwrap.missing()

      assert ctx.agent.refresh_workspace(ctx.id, ctx.app) == {:error, reason}
      assert FakeBwrap.starts(ctx.log, ctx.app) == []
      assert read(ctx.agent, ctx.id) == []
    end
  end

  # Grok's list takes no word on trust.
  for {name, {module, id, _}} <- Keyword.delete(@agents, :grok) do
    @tag agent: module, id: id
    test "#{name} is told whether the project is trusted", ctx do
      for {trusted, told} <- [{true, false}, {false, true}] do
        {:ok, _} =
          HalC2.Projects.mutate(%{
            "type" => "project.update",
            "projectId" => "p1",
            "trusted" => trusted
          })

        assert ctx.agent.refresh_workspace(ctx.id, ctx.app) == :ok
        %{command: command, contained: false} = List.last(FakeBwrap.starts(ctx.log, ctx.app))

        untrusted =
          if ctx.id == "pi",
            do: "--no-approve",
            else: ~s(--config projects={"#{ctx.app}"={trust_level="untrusted"}})

        assert String.contains?(command, untrusted) == told
      end
    end
  end
end
