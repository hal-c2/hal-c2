defmodule HalC2.WorkspaceSkillsPropTest do
  @moduledoc """
  What Codex, Pi and Grok offer in a project's folder (`refresh_workspace/2`), read by starting
  them there in the project's agent sandbox, on a machine whose sandbox comes and goes.

  The model is the skill each last said it offers. A read replaces it, once, in the
  sandbox. A read the sandbox refuses starts nothing, says why and leaves what was read
  before, for the next read to replace.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Test.FakeBwrap

  @moduletag timeout: :infinity
  @support Path.expand("../../test/support", __DIR__)
  @agents %{
    codex: {HalC2.Codex.Provider, "codex", "fake_codex.py"},
    pi: {HalC2.Pi, "pi", "fake_pi_rpc.py"},
    grok: {HalC2.Acp.GrokSkills, "grok", "fake_acp_scripted.py"}
  }

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a refused read keeps what was read before, until the next read",
    numtests: HalC2.Prop.numtests(15),
    max_size: 12 do
    forall reads <- reads() do
      HalC2.Prop.explain(
        fn ->
          ctx = start_case()

          {_kept, wrong} =
            reads
            |> Enum.with_index()
            |> Enum.reduce({Map.new(@agents, fn {agent, _} -> {agent, nil} end), []}, fn read,
                                                                                         {kept,
                                                                                          wrong} ->
              {kept, faults} = read(ctx, read, kept)
              {kept, wrong ++ faults}
            end)

          File.rm_rf!(Application.get_env(:hal_c2, :agent_sandbox_socket_dir))
          HalC2.Prop.stop_services()
          forget()

          (wrong == [])
          |> when_fail(
            IO.puts("Reads: #{inspect(reads)}\nWrong: #{inspect(wrong, pretty: true)}")
          )
          |> aggregate(for {agent, sandbox} <- reads, do: {agent, sandbox})
        end,
        fn -> %{reads: reads} end
      )
    end
  end

  # Each case holds the order the property is about, for each agent, among any others.
  defp reads do
    let {before, rest} <- {list(a_read()), list(a_read())} do
      each =
        for sandbox <- [:there, :gone, :there], agent <- Map.keys(@agents), do: {agent, sandbox}

      before ++ each ++ rest
    end
  end

  defp a_read, do: {oneof(Map.keys(@agents)), oneof([:there, :gone])}

  # One read, of a skill no other read offers: what is then kept, and what is wrong.
  defp read(ctx, {{agent, sandbox}, n}, kept) do
    {module, id, _fake} = @agents[agent]
    skill = "skill-#{n}"
    offer(ctx.home, skill)
    log = Path.join(ctx.home, "starts")
    File.rm(log)

    {expected, starts, kept} =
      case sandbox do
        :there ->
          Application.put_env(:hal_c2, :bwrap_paths, ctx.programs)
          {:ok, [true], Map.put(kept, agent, skill)}

        :gone ->
          {{:error, FakeBwrap.missing()}, [], kept}
      end

    result = module.refresh_workspace(id, ctx.app)
    started = for start <- FakeBwrap.starts(log, ctx.app), do: start.contained
    held = Map.new(@agents, fn {name, _} -> {name, held(name, ctx.app)} end)

    faults =
      for {what, is, should} <- [
            {:result, result, expected},
            {:started, started, starts},
            {:kept, held, kept}
          ],
          is != should,
          do: %{read: n, what: what, is: is, should_be: should}

    {kept, faults}
  end

  defp offer(home, skill) do
    path = "/skills/#{skill}"
    pi = %{"name" => "skill:" <> skill, "source" => "skill", "path" => path}
    grok = %{"name" => skill, "source" => %{"path" => path}}
    config = %{"commands" => [pi], "skills" => [grok]}
    File.write!(Path.join(home, "config.json"), JSON.encode!(config))
    codex = %{"name" => skill, "path" => path, "enabled" => true, "description" => skill}
    HalC2.Prop.put_system_env("FAKE_CODEX_SKILLS", JSON.encode!([codex]))
  end

  # The one skill `agent` is known to offer in `app`, nil before any read.
  defp held(agent, app) do
    snapshots =
      case agent do
        :codex ->
          Map.values(:persistent_term.get({HalC2.Codex.Provider, "codex", :workspaces}, %{}))

        _ ->
          HalC2.Acp.workspaces(elem(@agents[agent], 1))
      end

    case snapshots do
      [] -> nil
      [%{"cwd" => ^app, "skills" => [%{"name" => name}]}] -> name
      other -> other
    end
  end

  defp forget do
    for {_, {module, id, _}} <- @agents,
        key <- [{module, id, :workspaces}, {HalC2.Acp, id, :workspaces}],
        do: :persistent_term.erase(key)
  end

  defp start_case do
    forget()
    home = HalC2.Prop.scratch_home("workspace_skills")
    app = Path.join(home, "shop.app")
    File.mkdir_p!(app)
    HalC2.Prop.put_system_env("FAKE_DIR", home)
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex-home"))
    HalC2.Prop.put_env(:os_type, {:unix, :linux})
    programs = FakeBwrap.programs(home)
    HalC2.Prop.put_env(:bwrap_paths, programs)
    sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
    HalC2.Prop.put_env(:agent_sandbox_socket_dir, sockets)
    offer(home, "none")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Settings,
      HalC2.Streams,
      HalC2.Shell,
      HalC2.AgentSandbox.Proxy
    ])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => app
      })

    HalC2.Streams.flush_shell("p1")
    log = Path.join(home, "starts")

    providers =
      for {_, {_, id, fake}} <- @agents, into: %{} do
        command = ["python3", "-u", Path.join(@support, fake)]
        {id, %{"binaryPath" => FakeBwrap.logged_program(Path.join(home, id), command, log)}}
      end

    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        Map.merge(settings, %{
          "providers" => providers,
          "projectSettingsOverrides" => %{"p1" => %{"agentSandbox" => "os"}}
        }),
        version
      )

    %{home: home, app: app, programs: programs}
  end
end
