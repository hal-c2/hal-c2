defmodule HalC2.PullRequests.DiscoveryForgejoTest do
  @moduledoc """
  What `HalC2.PullRequests.Discovery` records of a Forgejo repository's list, in the shape
  Forgejo documents for `GET /repos/{owner}/{repo}/pulls`
  (https://codeberg.org/api/swagger#/repository/repoListPullRequests). No server and no
  CLI is asked: the list and who reads it are the test's.
  """
  # Not async: discovery and what it reads are named processes.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Settlement
  alias HalC2.PullRequests.{Branches, Discovery}

  # The plugin host with every plugin switched off.
  defmodule PluginsOff do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: HalC2.Plugins)
    def init(nil), do: {:ok, nil}
    def handle_call({:running?, _id}, _from, nil), do: {:reply, false, nil}
  end

  @moduletag :tmp_dir
  @url "https://codeberg.org/acme/widgets/pulls/"

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    # This machine's own, whatever is signed in there, are never run.
    for cli <- [:fj_command, :tea_command],
        do: HalC2.Test.Env.put_app(cli, Path.join(dir, "no-such-cli"))

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    root = Path.join(dir, "p1")
    File.mkdir_p!(root)
    git!(root, ~w(init -q -b main))
    git!(root, ~w(remote add origin https://codeberg.org/acme/widgets.git))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => root
      })

    await_row("p1", & &1)
    {:ok, list} = Agent.start_link(fn -> {:ok, %{pulls: [], complete: true}} end)
    start_supervised!({Discovery, interval: nil})
    %{list: list, root: root}
  end

  test "a branch's open pull request is taken before a finished one, and never a fork's", ctx do
    id = thread!("t1", "feature")

    sweep(ctx, [
      nil,
      pull(9, "feature", %{"head" => head("feature", "someone/widgets")}),
      merged(8, "feature"),
      pull(5, "feature"),
      pull(4, "other")
    ])

    assert %{"number" => 5, "repository" => "acme/widgets", "url" => @url <> "5"} = shown(id)

    sweep(ctx, [merged(8, "feature"), merged(5, "feature")])
    assert %{"number" => 8} = shown(id)
  end

  test "a list cut short lets a pull request go only when it says whose it is", ctx do
    kept = thread!("t-kept", "feature", Path.join(ctx.root, "gone"))
    moved = thread!("t-moved", "side")
    sweep(ctx, [pull(5, "feature"), pull(6, "side")])

    switch(moved, "next")

    # #5 is past the pages read; #6 is there, and is not of the branch the thread is on now.
    sweep(ctx, [pull(6, "side")], complete: false)
    assert %{"number" => 5} = shown(kept)
    assert shown(moved) == nil

    # The whole list, without #5.
    sweep(ctx, [pull(6, "side")])
    assert shown(kept) == nil
  end

  # Found by `HalC2.PullRequestForgejoDiscoveryPropTest`.
  test "a thread lets another branch's pull request go whatever its neighbour shows", ctx do
    moved = thread!("t-moved", "side")
    neighbour = thread!("t-neighbour", "feature")
    sweep(ctx, [pull(5, "feature"), pull(6, "side")])

    # The switch is not looked at by itself, as when the server did not answer then.
    :ok = stop_supervised(Discovery)
    switch(moved, "feature")
    start_supervised!({Discovery, interval: nil})
    sweep(ctx, [pull(6, "side")], complete: false)
    assert shown(moved) == nil
    assert %{"number" => 5} = shown(neighbour)
  end

  test "a server nobody is signed in to leaves the thread as it is and is not asked again", ctx do
    id = thread!("t1", "feature")
    sweep(ctx, [pull(5, "feature")])
    answer(ctx, {:error, {:unauthenticated, "Sign in."}})
    assert %{"number" => 5} = shown(id)
    assert retried() == []

    # One that did not answer is asked again until it does.
    answer(ctx, {:error, {:failed, "Bad gateway"}})
    assert %{"number" => 5} = shown(id)
    assert retried() == [id]
  end

  test "a server is not asked while the Forgejo plugin is off", ctx do
    id = thread!("t1", "feature")
    start_supervised!(PluginsOff)
    sweep(ctx, [pull(5, "feature")])
    assert shown(id) == nil

    :ok = stop_supervised(PluginsOff)
    sweep(ctx, [pull(5, "feature")])
    assert %{"number" => 5} = shown(id)
  end

  test "a thread settles from its branch's pull request, not while a newer one is open", ctx do
    # Before discovery has recorded either.
    :ok = stop_supervised(Discovery)
    id = thread!("t1", "feature")
    start_supervised!(HalC2.Settings)
    start_supervised!({Settlement, interval: nil})
    settle = fn _ -> :ok = Settlement.sweep() end
    both = [merged(5, "feature"), pull(6, "feature")]
    answer(ctx, {:ok, %{pulls: both, complete: true}}, settle)
    refute settled?(id)

    answer(ctx, {:ok, %{pulls: [merged(6, "feature") | both], complete: true}}, settle)
    refute settled?(id)

    answer(ctx, {:ok, %{pulls: [merged(5, "feature")], complete: true}}, settle)
    assert settled?(id)
  end

  # Discovery's look at `pulls`, the most recently updated first as the list is read.
  defp sweep(ctx, pulls, opts \\ []),
    do: answer(ctx, {:ok, %{pulls: pulls, complete: Keyword.get(opts, :complete, true)}})

  # The next look finds `answer`, with nothing held of the one before.
  defp answer(ctx, answer, look \\ fn _ -> :ok = Discovery.sweep() end) do
    Agent.update(ctx.list, fn _ -> answer end)
    stop_supervised(Branches)

    start_supervised!(
      {Branches,
       resolve: fn _cwd, remote ->
         {:ok, Map.merge(remote, %{api: "https://codeberg.org:443", login: {:fj, "octocat"}})}
       end,
       fetch_list: fn _cwd, _remote, _deadline -> Agent.get(ctx.list, & &1) end}
    )

    # Discovery and settlement go by the sidebar's rows, which the last writes reach later.
    for {{_mc, id}, {"thread", _}} <- HalC2.Shell.query(mc: :local, kind: "thread"),
        do: :ok = HalC2.Streams.flush_shell(id)

    :ok = HalC2.Shell.sync()
    look.(ctx)
  end

  defp pull(number, branch, fields \\ %{}) do
    Map.merge(
      %{
        "number" => number,
        "title" => "PR #{number}",
        "html_url" => "#{@url}#{number}",
        "state" => "open",
        "merged" => false,
        "merged_at" => nil,
        "closed_at" => nil,
        "updated_at" => "2030-01-01T00:00:00Z",
        "head" => head(branch, "acme/widgets"),
        "base" => %{"ref" => "main", "repo" => %{"full_name" => "acme/widgets"}}
      },
      fields
    )
  end

  defp merged(number, branch) do
    at = DateTime.to_iso8601(DateTime.utc_now())
    pull(number, branch, %{"state" => "closed", "merged" => true, "merged_at" => at})
  end

  defp head(branch, repository),
    do: %{"ref" => branch, "sha" => "abc", "repo" => %{"full_name" => repository}}

  defp retried, do: MapSet.to_list(:sys.get_state(Discovery).retry)

  defp shown(id), do: thread(id)["branchPullRequest"]
  defp settled?(id), do: thread(id)["settledOverride"] == "settled"

  defp thread(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    HalC2.StreamState.get(state, "thread")[id]
  end

  defp thread!(id, branch, worktree \\ nil) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "p1",
        "title" => id,
        "branch" => branch,
        "worktreePath" => worktree,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    await_row(id, & &1)
    id
  end

  defp switch(id, branch) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => id,
        "branch" => branch
      })

    await_row(id, &(&1["branch"] == branch))
  end

  # Waits on the sidebar until the stream's row satisfies `fun`.
  defp await_row(id, fun) do
    row = with {_kind, row} <- HalC2.Shell.row(node(), id), do: row

    if row && fun.(row) do
      row
    else
      receive do
        {:hal_c2_shell, {:rows, _, _rows}} -> await_row(id, fun)
      after
        30_000 -> flunk("#{id}'s row never changed as expected")
      end
    end
  end

  defp git!(cwd, args) do
    {_, 0} =
      System.cmd("git", args,
        cd: cwd,
        env: HalC2.Subprocess.Env.overlay([{"GIT_CONFIG_GLOBAL", "/dev/null"}]),
        stderr_to_stdout: true
      )
  end
end
