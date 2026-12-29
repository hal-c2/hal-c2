defmodule HalC2.OpenCodePlacementPropTest do
  @moduledoc """
  Threads with an OpenCode session brought to one machine (`HalC2.ThreadArchive`), into
  either of two projects of one repository, to work in the project's checkout or in a
  worktree made for the thread, while the projects' sandbox and trust change in between
  and bubblewrap comes and goes.

  Whatever the order, every OpenCode the placement starts is contained exactly when the
  thread's project asks for the sandbox, and reads the project's own configuration
  exactly when the project is trusted; the other project always asks for the opposite.
  Where the sandbox cannot be made none is started, and neither is git: the thread comes to
  the project's checkout, with a note of why instead of its session and one of the worktree
  it did not get. Where a later step of the import fails, OpenCode is started
  the same way to take the session back, and none is left.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Test.{FakeBwrap, Machines, OpenCodeArchive}
  alias HalC2.{Projects, Streams, ThreadArchive}

  @moduletag timeout: :infinity
  @projects ~w(shop store)

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a placed session's OpenCode runs as the thread's project asks",
    numtests: HalC2.Prop.numtests(12),
    max_size: 6 do
    forall placements <- non_empty(list(placement())) do
      HalC2.Prop.explain(
        fn ->
          home = start_case()

          wrong =
            for {placement, n} <- Enum.with_index(placements),
                fault <- place(home, placement, n),
                do: Map.put(fault, :placement, n)

          File.rm_rf!(Application.get_env(:hal_c2, :agent_sandbox_socket_dir))
          HalC2.Prop.stop_services()

          (wrong == [])
          |> when_fail(
            IO.puts(
              "Placements: #{inspect(placements, pretty: true)}\n" <>
                "Wrong: #{inspect(wrong, pretty: true)}"
            )
          )
          |> aggregate(for p <- placements, do: {p.in, contained: p.sandbox, fails: p.fails})
        end,
        fn -> %{placements: placements} end
      )
    end
  end

  defp placement do
    let {project, where, version, sandbox, trusted, bwrap, fails} <-
          {oneof(@projects), oneof([:checkout, :worktree]), oneof(["1.19.0", "2.4.5"]), boolean(),
           boolean(), frequency([{4, true}, {1, false}]), frequency([{2, false}, {1, true}])} do
      %{
        project: project,
        in: where,
        version: version,
        sandbox: sandbox,
        trusted: trusted,
        bwrap: bwrap,
        fails: fails
      }
    end
  end

  # Brings thread `n` here, and says what is wrong with how it came.
  defp place(home, %{project: project} = placement, n) do
    [other] = @projects -- [project]
    ask(%{project => placement.sandbox, other => not placement.sandbox})
    trust(project, placement.trusted)
    trust(other, not placement.trusted)

    # The laptop can read its own checkout, whatever this machine lacks.
    Application.put_env(:hal_c2, :bwrap_paths, FakeBwrap.programs(home))

    archive =
      OpenCodeArchive.build(home, root(home, project), "th-#{n}", placement.version,
        worktree: placement.in == :worktree
      )

    missing = FakeBwrap.missing()
    if placement.bwrap, do: Application.put_env(:hal_c2, :bwrap_paths, FakeBwrap.programs(home))
    refused? = placement.sandbox and not placement.bwrap

    log = Path.join(home, "starts-#{n}")
    store = Path.join(home, "opencode-#{n}")
    File.mkdir_p!(store)
    command = FakeBwrap.logged(OpenCodeArchive.agent(store, placement.version), log)
    HalC2.Prop.put_env(:acp_commands, %{"opencode" => command})
    Machines.refuse_changes(if(placement.fails, do: "th-#{n}"))
    imported = ThreadArchive.import_archive(archive, project: project)
    Machines.refuse_changes(nil)
    folder = imported_in(store) || ThreadArchive.local_thread("th-#{n}")["worktreePath"]
    root = root(home, project)
    starts = FakeBwrap.starts(log, folder || root)

    elsewhere =
      for path <- Enum.map(@projects, &root(home, &1)) -- [folder || root],
          start <- FakeBwrap.starts(log, path),
          do: start

    worktree? = placement.in == :worktree and not refused?

    no_worktree =
      "Cart could not get its own worktree on the branch feature-th-#{n} in #{project} on " <>
        "#{ThreadArchive.label()}; it works in the project's checkout."

    notes =
      if(refused? and placement.in == :worktree, do: [no_worktree], else: []) ++
        if refused?, do: ["OpenCode's session was not carried. #{missing}"], else: []

    answer =
      if placement.fails,
        do: {:error, "The import of Cart failed: the disk is full. Nothing was imported."},
        else: {:ok, not refused?, notes}

    for {what, is, should} <- [
          {:in_worktree, folder not in [nil, root], worktree?},
          {:answer, with({:ok, %{session: s, notes: n}} <- imported, do: {:ok, s, n}), answer},
          {:kept, Path.wildcard(Path.join(store, "ses_*.json")) != [],
           not (refused? or placement.fails)},
          {:started, starts != [], not refused?},
          {:contained, said(starts, :contained), said(refused?, placement.sandbox)},
          {:project_config, said(starts, :project_config), said(refused?, placement.trusted)},
          {:started_elsewhere, elsewhere, []}
        ],
        is != should,
        do: %{what: what, is: is, should_be: should}
  end

  # The folder OpenCode imported the session in, nil when it imported none.
  defp imported_in(store) do
    with {:ok, import} <- File.read(Path.join(store, "imports.jsonl")),
         do: JSON.decode!(import)["cwd"],
         else: (_ -> nil)
  end

  defp said(starts, key) when is_list(starts), do: starts |> Enum.map(& &1[key]) |> Enum.uniq()
  defp said(true, _asked), do: []
  defp said(false, asked), do: [asked]

  defp root(home, project), do: Path.join(home, project)

  defp ask(sandboxes) do
    {settings, version} = HalC2.Settings.get()

    overrides =
      for {id, on} <- sandboxes, into: %{} do
        {id, %{"agentSandbox" => if(on, do: "os", else: "off")}}
      end

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)
  end

  defp trust(id, trusted) do
    {:ok, _} =
      Projects.mutate(%{"type" => "project.update", "projectId" => id, "trusted" => trusted})
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("opencode_placement")
    HalC2.Prop.put_system_env("GIT_CONFIG_GLOBAL", "/dev/null")
    HalC2.Prop.put_system_env("HAL_C2_TMPDIR", Path.join(home, "scratch"))
    HalC2.Prop.put_env(:os_type, {:unix, :linux})
    HalC2.Prop.put_env(:bwrap_paths, FakeBwrap.programs(home))
    HalC2.Prop.put_env(:acp_commands, %{"opencode" => ["false"]})
    sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
    HalC2.Prop.put_env(:agent_sandbox_socket_dir, sockets)

    for id <- @projects do
      root = root(home, id)
      git!(home, ["init", "-q", "-b", "main", root])
      git!(root, ~w(remote add origin git@github.com:acme/shop.git))
      git!(root, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init))
    end

    HalC2.Prop.start_services([
      {HalC2.Store, path: HalC2.Store.home_path()},
      HalC2.Settings,
      Streams,
      HalC2.Shell,
      HalC2.AgentSandbox.Proxy
    ])

    for id <- @projects, do: :ok = Machines.create_project(id, id, root(home, id))
    home
  end

  defp git!(cwd, args) do
    {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
  end
end
