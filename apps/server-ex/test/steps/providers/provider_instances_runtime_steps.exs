defmodule HalC2.Steps.Providers.ProviderInstancesRuntime do
  @moduledoc """
  Steps for `features/providers/provider-instances.feature`: what an instance's agent
  inherits from the MC. Agents are the fakes of `HalC2.Test.Mc.World.fake_providers/2`
  behind a CLI that writes down its environment, as a command it runs would see it.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Terminal, World}

  @drivers %{"codex" => "codex", "claude" => "claudeAgent", "grok" => "grok"}
  @cookie "the-cluster-cookie"
  @asked ~w(PATH ELIXIR_ERL_OPTIONS MY_EDITOR WORK_ACCOUNT)

  # --- the release's own variables ------------------------------------------------------

  step "the MC runs as a release that sets its own runtime variables, its cluster cookie among them",
       context do
    context = World.fake_providers(context)
    root = Path.join(context.mc.home, "release")
    World.put_app_env(:release_root, root)

    release = %{
      "RELEASE_ROOT" => root,
      "RELEASE_COOKIE" => @cookie,
      "RELEASE_NODE" => "hal_c2",
      "RELEASE_DISTRIBUTION" => "none",
      "ROOTDIR" => root,
      "BINDIR" => Path.join(root, "erts-16.0/bin"),
      "EMU" => "beam",
      "PROGNAME" => "erl"
    }

    for {name, value} <- release, do: World.put_os_env(name, value)
    World.put_os_env("PATH", "#{root}/erts-16.0/bin:#{root}/bin:#{System.get_env("PATH")}")
    World.put_os_env("MY_EDITOR", "vim")

    # As `rel/env.sh.eex` leaves it for a user who sets a flag of their own.
    World.put_os_env(
      "ELIXIR_ERL_OPTIONS",
      "+fnu -proto_dist inet_tls -ssl_dist_optfile #{root}/ssl_dist.conf -shutdown_time 120000 +zhft 5000"
    )

    Map.merge(context, %{release_root: root, release_vars: Map.keys(release)})
  end

  step "the agent of a thread runs a command", context do
    dir = Mc.tmp_dir(context.mc, "environments")

    context =
      for {name, driver} <- @drivers, reduce: context do
        context ->
          cli = Path.join(context.mc.home, "recording/#{name}")
          fake = if name == "grok", do: context.fakes.acp, else: context.fakes[:"#{name}"]
          recording_cli(cli, fake, Path.join(dir, name))

          Acp.put_instance("#{name}_work", %{
            "driver" => driver,
            "enabled" => true,
            "config" => %{"binaryPath" => cli},
            # The instance's own say, over a name the release uses too.
            "environment" => [
              %{"name" => "WORK_ACCOUNT", "value" => name},
              %{"name" => "RELEASE_NODE", "value" => "mine"}
            ]
          })

          context = Acp.launch(context, "on #{name}", "#{name}_work", "hello")
          assert [%{"status" => "completed"}] = Acp.await_runs(context.threads["on #{name}"], 1)
          context
      end

    Map.put(context, :agent_environments, agent_environments(context, dir))
  end

  step "the command sees none of the MC's runtime variables", context do
    for {agent, env} <- context.agent_environments,
        do: assert_no_release(context, agent, Map.delete(env, "RELEASE_NODE"))

    # Nor does what a person or the project runs in a terminal.
    {terminal, context} = terminal_environment(context)
    {script, context} = script_environment(context)
    assert_no_release(context, "terminal", terminal)
    assert_no_release(context, "project script", script)
    Map.put(context, :shell_environments, %{"terminal" => terminal, "script" => script})
  end

  step "it still sees the user's environment and the instance's own variables", context do
    for {_, env} <-
          Map.to_list(context.agent_environments) ++ Map.to_list(context.shell_environments) do
      assert env["MY_EDITOR"] == "vim"
      assert env["ELIXIR_ERL_OPTIONS"] == "+fnu"
      assert env["PATH"] =~ "/bin"
    end

    for {agent, env} <- context.agent_environments do
      assert env["WORK_ACCOUNT"] == agent
      assert env["RELEASE_NODE"] == "mine"
    end

    context
  end

  # `cli` runs `fake`, each start first writing its folder and environment to a file.
  defp recording_cli(cli, fake, dir) do
    File.mkdir_p!(Path.dirname(cli))
    File.mkdir_p!(dir)

    File.write!(cli, """
    #!/bin/sh
    { pwd -P; printf '\\0'; env -0; } > #{sh(dir)}/$$
    exec #{sh(fake)} "$@"
    """)

    File.chmod!(cli, 0o755)
  end

  # What each agent's thread ran with: its starts in the project's folder, not the MC's
  # own checks of the CLI.
  defp agent_environments(context, dir) do
    root = World.project(context).root

    for name <- Map.keys(@drivers), into: %{} do
      starts =
        for file <- Path.wildcard(Path.join([dir, name, "*"])) do
          [cwd, env] = file |> File.read!() |> String.split("\0", parts: 2)
          {World.logical(String.trim(cwd)), parse(env, context)}
        end

      assert [env | _] = for({^root, env} <- starts, do: env), "#{name} never ran in #{root}"
      {name, env}
    end
  end

  # Only the names these steps ask about, and the names (`:leaks`) of the others that hold
  # the cookie or lead into the release: a failing scenario prints its context, and the
  # rest of the environment is that of whoever runs it, credentials and all.
  defp parse(env, context) do
    env =
      for line <- String.split(env, "\0", trim: true), into: %{} do
        [name, value] = String.split(line, "=", parts: 2)
        {name, value}
      end

    leaks =
      for {name, value} <- env, value =~ @cookie or value =~ context.release_root, do: name

    env |> Map.take(@asked ++ context.release_vars) |> Map.put(:leaks, leaks)
  end

  defp terminal_environment(context) do
    file = Path.join(Mc.tmp_dir(context.mc, "environments"), "terminal")
    {_, context} = Terminal.open!(context)
    {_, context} = Terminal.attach!(context, "default")
    {_, context} = Terminal.run(context, "default", "env -0 > #{sh(file)}")
    {parse(File.read!(file), context), context}
  end

  defp script_environment(context) do
    file = Path.join(Mc.tmp_dir(context.mc, "environments"), "script")
    project = World.project(context)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "scripts" => [
          %{
            "id" => "setup",
            "name" => "Setup",
            "command" => "env -0 > #{sh(file)}",
            "icon" => "configure",
            "runOnWorktreeCreate" => true,
            "async" => false
          }
        ]
      })

    World.await_row(project.id, &match?([_], &1["scripts"]))
    context = World.launch_in_worktree(context)
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert World.setup_stage(snapshot, "setup-script") == "done"
    {parse(File.read!(file), context), context}
  end

  defp assert_no_release(context, who, env) do
    seen = for name <- context.release_vars, Map.has_key?(env, name), do: name
    assert seen == [], "the #{who} sees #{inspect(seen)}"
    assert env.leaks == [], "the #{who} finds the release in #{inspect(env.leaks)}"
    refute env["ELIXIR_ERL_OPTIONS"] =~ ~r/dist|shutdown_time|zhft/
  end
end
