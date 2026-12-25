defmodule HalC2.PullRequests.CheckWaitsTest do
  @moduledoc """
  A thread waits on the checks of a pull request it watches
  (`HalC2.Projection.BackgroundWork.check_waits/3`, upstream #33214): from the sync's
  read of the host, or the push its agent made, to the row the sidebar shows, and the
  user's Stop of the wait.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Projection.{BackgroundWork, JS}
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.PullRequests.{Opened, Sync, Wakes}

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @id "t-1"
  @held [
    %{
      "taskId" => "pull-request-watch:github.com/acme/widgets#5",
      "taskType" => "pull_request_watch",
      "description" => "Watching pull request #5"
    }
  ]

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    # The project is a GitHub checkout whose host has no stacks.
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))

    File.write!(
      Path.join(dir, "rules.json"),
      JSON.encode!([
        %{"args" => ["stacks?pull_request="], "stderr" => "HTTP 404: Not Found", "exit" => 1}
      ])
    )

    root = Path.join(dir, "p1")
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://github.com/acme/widgets.git), cd: root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => root
      })

    # The host: what it answers for #5, and the reads it was asked for.
    {:ok, host} = Agent.start_link(fn -> {summary(%{}), 0} end)

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      answer = Agent.get_and_update(host, fn {answer, n} -> {answer, {answer, n + 1}} end)
      Map.new(refs, &{&1, answer})
    end)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :pull_request_reader)
      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")

      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)
    end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @id,
        "projectId" => "p1",
        "title" => "Ship",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    {:ok, _} = link()
    start_supervised!({Sync, interval: nil})
    run("run-1", 1, "completed", -60_000)
    %{host: host}
  end

  defp summary(extra),
    do:
      Map.merge(
        %{
          "number" => 5,
          "title" => "PR 5",
          "url" => "https://github.com/acme/widgets/pull/5",
          "state" => "open",
          "isDraft" => false,
          "headBranch" => "feature",
          "baseBranch" => "main",
          "updatedAt" => "2026-03-01T00:00:00Z",
          "headSha" => "h1",
          "checksState" => "pending"
        },
        extra
      )

  defp answers(host, extra), do: Agent.update(host, fn {_, n} -> {summary(extra), n} end)
  defp reads(host), do: Agent.get(host, &elem(&1, 1))

  defp link(extra \\ %{}),
    do:
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "thread.pull-request.link",
            "threadId" => @id,
            "host" => "github.com",
            "repository" => "acme/widgets",
            "number" => 5,
            "url" => "https://github.com/acme/widgets/pull/5",
            "source" => "agent"
          },
          extra
        )
      )

  defp unlink do
    {:ok, %{"wasLinked" => true}} =
      Orchestration.dispatch(%{
        "type" => "thread.pull-request.unlink",
        "threadId" => @id,
        "host" => "github.com",
        "repository" => "acme/widgets",
        "number" => 5
      })
  end

  # A sweep whose read is out while `meanwhile` runs, and then answers `extra`. Every read
  # from then on waits to be told its answer too.
  defp late_answer(extra, meanwhile) do
    test = self()

    Application.put_env(:hal_c2, :pull_request_reader, fn refs ->
      send(test, {:reading, self()})

      receive do
        {:answer, answer} -> Map.new(refs, &{&1, answer})
      after
        60_000 -> %{}
      end
    end)

    row_shows()
    sweep = Task.async(&Sync.sweep/0)
    assert_receive {:reading, reader}, 30_000
    meanwhile.()
    send(reader, {:answer, summary(extra)})
    :ok = Task.await(sweep, :infinity)
  end

  defp state, do: HalC2.Streams.state(@id)
  defp thread, do: StreamState.get(state(), "thread")[@id]
  defp the_link, do: hd(Links.of(thread()))
  defp waits, do: HalC2.Projection.Shell.thread_shell(state())["pendingBackgroundTasks"]
  defp commit(patches), do: {:ok, _} = HalC2.Streams.commit(@id, :thread, patches)
  defp from_now(ms), do: JS.iso(System.system_time(:millisecond) + ms)

  defp run(id, ordinal, status, started) do
    commit([
      {"run", id,
       %{
         "s" => %{
           "id" => id,
           "ordinal" => ordinal,
           "status" => status,
           "startedAt" => from_now(started)
         }
       }}
    ])
  end

  # A sync sweep, once the sidebar's row, which it reads, shows the link as the thread
  # has it and the sync has done what that row asked of it.
  defp sweep do
    row_shows()
    :ok = Sync.sweep()
    row_shows()
  end

  defp row_shows do
    {links, _} = Links.for_row(Links.of(thread()))

    case HalC2.Shell.row(node(), @id) do
      {_, %{"pullRequests" => ^links}} ->
        _ = :sys.get_state(HalC2.Shell, HalC2.Test.Wait.ms())
        # The rows it was sent, then the read they asked for.
        _ = :sys.get_state(Sync, HalC2.Test.Wait.ms())
        _ = :sys.get_state(Sync, HalC2.Test.Wait.ms())
        :ok

      _ ->
        assert_receive {:hal_c2_shell, {:rows, _, _}}, HalC2.Test.Wait.ms()
        row_shows()
    end
  end

  # The agent pushed `ago` ms ago.
  defp push(ago) do
    commit([Opened.pushed(state(), @id, "git push origin HEAD", from_now(-ago))])
  end

  defp stop,
    do:
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @id,
        "runId" => "run-1",
        "stopDelegated" => true
      })

  test "running checks hold the thread Waiting, and nothing else, until they end", %{host: host} do
    assert waits() == []
    :ok = sweep()
    assert waits() == @held
    # It keeps no process of the thread alive.
    assert HalC2.Projection.Shell.thread_shell(state())["runningBackgroundTasks"] == []

    for ended <- ["passing", "failing", nil] do
      answers(host, %{"checksState" => ended})
      :ok = sweep()
      assert waits() == [], inspect(ended)
      answers(host, %{})
      :ok = sweep()
      assert waits() == @held
    end

    # Its state alone does not say: one still runs beside the failed one, or the last
    # one waits for a person's approval.
    answers(host, %{"checksState" => "failing", "checksRunning" => true})
    :ok = sweep()
    assert waits() == @held
    answers(host, %{"checksRunning" => false})
    :ok = sweep()
    assert waits() == []
    answers(host, %{"state" => "merged", "mergedAt" => from_now(0)})
    :ok = sweep()
    assert waits() == []
  end

  test "a run, a question's end, putting it away or not watching the checks ends the wait" do
    :ok = sweep()
    assert [task] = waits()

    for {patch, undo} <- [
          {%{"settledOverride" => "settled"}, %{"settledOverride" => nil}},
          {%{"archivedAt" => from_now(0)}, %{"archivedAt" => nil}},
          {%{"lineage" => %{"relationshipToParent" => "subagent"}}, %{"lineage" => nil}},
          {%{"pullRequests" => [Map.put(the_link(), "notify", ["reviews"])]},
           %{"pullRequests" => [the_link()]}},
          {%{"pullRequests" => [Map.put(the_link(), "accessRefused", from_now(0))]},
           %{"pullRequests" => [the_link()]}}
        ] do
      commit([{"thread", @id, %{"s" => patch}}])
      assert waits() == [], inspect(patch)
      commit([{"thread", @id, %{"s" => undo}}])
      assert waits() == [task]
    end

    for status <- ~w(running failed interrupted) do
      run("run-2", 2, status, -1_000)
      assert waits() == [], status
    end

    run("run-2", 2, "completed", -1_000)
    assert waits() == [task]
    Application.put_env(:hal_c2, :auto_actions, false)
    on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
    assert waits() == []
  end

  test "a push holds the thread until a read that began after it, on the reads there were",
       %{host: host} do
    answers(host, %{"checksState" => "passing"})
    :ok = sweep()
    assert waits() == []
    before = reads(host)

    # A read under way as the agent pushed answers of the commit before.
    push(0)
    assert waits() == @held
    updated = thread()["updatedAt"]
    :ok = sweep()
    assert waits() == @held
    assert is_binary(the_link()["pushedAt"])

    # One begun well after it is of the new commit, though it answers the same.
    push(11_000)
    :ok = sweep()
    refute Map.has_key?(the_link(), "pushedAt")
    assert waits() == []
    assert thread()["updatedAt"] == updated
    # The push asked the host for nothing of its own: one read a sweep.
    assert reads(host) == before + 2
  end

  test "a new commit's checks are waited for until they are listed, or it is said to have none",
       %{host: host} do
    :ok = sweep()
    answers(host, %{"headSha" => "h2", "checksState" => nil})
    :ok = sweep()
    assert waits() == @held
    :ok = sweep()
    assert waits() == @held

    old = Map.put(the_link()["snapshot"], "checksMissingSince", from_now(-16 * 60_000))
    commit([{"thread", @id, %{"s" => %{"pullRequests" => [%{the_link() | "snapshot" => old}]}}}])
    :ok = sweep()
    assert the_link()["snapshot"]["noChecks"] == "h2"
    assert waits() == []
  end

  test "a pull request that never had a check is not waited for", %{host: host} do
    answers(host, %{"checksState" => nil})
    :ok = sweep()
    assert waits() == []
    # Nor does a push to it bring any.
    push(0)
    assert waits() == []
  end

  test "Stop ends the wait and the watch until the thread's next run", %{host: host} do
    :ok = sweep()
    assert Wakes.check(@id) == :quiet
    assert {:ok, _} = stop()
    assert waits() == []

    answers(host, %{"checksState" => "failing"})
    :ok = sweep()
    assert Wakes.check(@id) == :quiet
    refute the_link()["heard"]["checksState"] == "failing"

    # Nothing is left to stop, so stopping again ends nothing more.
    stopped = thread()
    stop()
    assert thread() == stopped

    # What it missed is news again after its next run.
    run("run-2", 2, "completed", 1_000)
    {_, _, [{_, news}]} = Wakes.hear([the_link()], false, true)
    assert news == [:checks_failing]
    refute Wakes.stopped?(thread(), %{"startedAt" => from_now(1_000)})
    # One that failed before it started was the user's too.
    refute Wakes.stopped?(thread(), %{"startedAt" => nil, "requestedAt" => from_now(1_000)})
    assert Wakes.stopped?(thread(), %{"startedAt" => nil, "requestedAt" => from_now(-60_000)})
  end

  test "a link added back waits by its own reads, not by a late one for the link before" do
    :ok = sweep()
    assert waits() == @held

    for checks <- ["pending", "failing"] do
      late_answer(%{"checksState" => checks}, fn ->
        unlink()
        assert waits() == []
        {:ok, _} = link()
      end)

      assert %{"snapshot" => nil} = link = the_link()
      refute Map.has_key?(link, "heard")
      assert waits() == []
      assert Wakes.check(@id) == :quiet

      # The read of its own that follows.
      assert_receive {:reading, reader}, 30_000
      send(reader, {:answer, summary(%{})})
      row_shows()
      assert waits() == @held
    end
  end

  test "a late answer for the link before leaves the push to one handed over since" do
    :ok = sweep()
    pushed = from_now(-11_000)
    passed = %{"checksState" => "passing"}

    late_answer(passed, fn ->
      unlink()
      {:ok, _} = link(%{"automatic" => true, "snapshot" => summary(passed), "pushedAt" => pushed})
    end)

    assert the_link()["pushedAt"] == pushed
    assert waits() == @held
  end

  test "the commands that push, and only those", %{} do
    :ok = sweep()

    for input <- [
          "git push",
          "git -C ../shop -c a=b push origin HEAD",
          "git add . && git push -u origin HEAD && gh pr create --fill",
          "bash -lc 'git push'",
          "gh stack submit",
          "jj git push"
        ],
        do: assert({"thread", @id, _} = Opened.pushed(state(), @id, input, from_now(0)), input)

    for input <- ["git status", "git pushx", "git stash push", "echo digit push", nil, 5],
        do: assert(Opened.pushed(state(), @id, input, from_now(0)) == nil, inspect(input))
  end

  test "a read's checks say whether any still runs" do
    running = &Links.with_running(%{"checksState" => &1}, &2)["checksRunning"]
    assert running.("failing", ["failure", "pending"]) == true
    assert running.("pending", ["success", "action-required"]) == false
    # What `checksState` says already is left to it.
    assert running.("pending", ["action-required", "pending"]) == nil
    assert running.("failing", ["failure"]) == nil
    assert running.("pending", ["success"]) == nil
  end

  test "the thread's own work leaves its watches out" do
    assert BackgroundWork.own(@held ++ [%{"taskId" => "bg"}]) == [%{"taskId" => "bg"}]
    assert BackgroundWork.own(nil) == []
  end
end
