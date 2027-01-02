defmodule HalC2.Steps.Orchestration.PullRequestWakes do
  @moduledoc """
  Steps for `features/mc/orchestration/pull-request-wakes.feature`, and for the watches
  of `features/source-control/pull-request-threads.feature`, whose thread "t1" watches
  pull request 42 of its background's "acme/shop" (`watching/2`).

  The one step of `features/source-control/agent-code-review.feature` about what a watch
  reads is here too.

  The project is a GitHub checkout and `gh` is a fake whose batched summary read
  (`summaries` in `test/support/fake_gh.py`) answers from the pull requests the
  scenario keeps in `context.prs`, signed in as "monalisa". "The MC reads" is a sync
  sweep (`HalC2.PullRequests.Sync`) followed by a wake check of every thread
  (`HalC2.PullRequests.Wakes`). A wake is a message whose notification comes from a
  pull request; `context.heard` holds the ones a scenario has already counted.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @busy ~w(preparing starting running waiting queued)

  # The pull requests a scenario watches on hosts other than GitHub: the host's name,
  # its address and the pull request's URL.
  @azure "https://dev.azure.com/acme/shop/_git/shop"
  @gitlab_mr "projects/acme%2Fapp/merge_requests/12"
  @forge_url "https://codeberg.org/acme/forge/pulls/7"
  @away %{
    "acme/app!12" => {"GitLab", "gitlab.com", "https://gitlab.com/acme/app/-/merge_requests/12"},
    "acme/forge#7" => {"Forgejo", "codeberg.org", @forge_url},
    "acme/shop#5" =>
      {"Bitbucket", "bitbucket.org", "https://bitbucket.org/acme/shop/pull-requests/5"},
    "acme/shop/_git/shop#42" => {"Azure DevOps", "dev.azure.com", "#{@azure}/pullrequest/42"}
  }

  # 196 characters, a joined family emoji where a wake's 200-character quote is cut
  # (at 197, before its "..."), then more.
  @long_comment_kept String.duplicate("x", 196) <> "👨‍👩‍👧"
  @long_comment @long_comment_kept <> " and the rest of the review"

  # --- arranging --------------------------------------------------------------------

  step "an MC with a project {string} on GitHub {string}",
       %{args: [title, repository]} = context do
    context = World.create_project(context, title)
    World.github_remote(context, World.project(context, title).root, repository)
    # A wake reads the user's switch from the settings and wakes nothing
    # while they cannot say.
    Mc.ensure(HalC2.Settings)
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    Mc.ensure(HalC2.PullRequests.Wakes)

    context
    |> Map.merge(%{prs: %{}, heard: MapSet.new(), clock: 0})
    |> World.cli_rules([%{"args" => ["stacks?pull_request="], "stdout" => []}])
    |> serve()
  end

  step ~r/^thread "(?<thread>[^"]+)" in "(?<project>[^"]+)" (?:also )?links pull request "(?<pr>[^"]+)", which the MC has read once$/,
       %{args: [thread, project, pr]} = context do
    context
    |> World.named_thread(thread, project)
    |> open(pr)
    |> link(thread, pr)
    |> read()
    |> tap(&assert(wakes(&1, thread) == []))
  end

  # A task's child as `delegate_task` records it, without a provider behind it: the
  # task's result is disposed of, so its end wakes nobody and only hands links over.
  step ~r/^thread "(?<thread>[^"]+)" works on a task "(?<parent>[^"]+)" delegated and links pull request "(?<pr>[^"]+)", which the MC has read once$/,
       %{args: [thread, parent, pr]} = context do
    parent_id = World.thread_id(context, parent)
    at = World.iso_from_now(0)

    context = context |> World.named_thread(thread, "demo") |> Map.put(:task_parent, parent)
    child_id = World.thread_id(context, thread)
    task = "task-#{thread}"

    context
    |> World.put_entity(thread, "thread", child_id, %{
      "s" =>
        Map.put(World.thread(context, thread), "lineage", %{
          "relationshipToParent" => "subagent",
          "parentThreadId" => parent_id,
          "rootThreadId" => parent_id
        })
    })
    |> World.put_entity(parent, "subagent", task, %{
      "s" => %{
        "id" => task,
        "threadId" => parent_id,
        "origin" => "app_owned",
        "childThreadId" => child_id,
        "title" => thread,
        "completionWake" => "always",
        "completionDelivery" => %{"state" => "disposed", "observedByRunId" => nil},
        "status" => "running",
        "startedAt" => at,
        "updatedAt" => at
      }
    })
    |> World.put_entity(parent, "node", task, %{
      "s" => %{
        "id" => task,
        "threadId" => parent_id,
        "kind" => "subagent",
        "status" => "running",
        "startedAt" => at,
        "completedAt" => nil
      }
    })
    |> then(&if(&1.prs[pr], do: &1, else: open(&1, pr)))
    |> link(thread, pr)
    |> read()
    |> tap(&assert(wakes(&1, thread) == []))
  end

  step ~r/^the task of "(?<thread>[^"]+)" (?:ends|ended)$/, %{args: [thread]} = context do
    {context, at} = tick(context)

    context =
      case context[:working] do
        nil ->
          World.add_run(context, thread, "completed", at)

        run ->
          World.put_entity(context, thread, "run", run, %{
            "s" => %{"status" => "completed", "completedAt" => at}
          })
      end

    :ok = HalC2.Orchestration.Delegation.settle_if_quiet(World.thread_id(context, thread))
    context |> Map.delete(:working) |> check()
  end

  # The task ended, but the MC stopped before the child's links reached its caller.
  step "the task of {string} ended without handing its pull requests over",
       %{args: [thread]} = context do
    {context, at} = tick(context)

    context
    |> World.add_run(thread, "completed", at)
    |> World.put_entity(context.task_parent, "subagent", "task-#{thread}", %{
      "s" => %{"status" => "completed", "completedAt" => at}
    })
  end

  step "pull request {string} has failing checks, a conflict and a comment from its owner",
       %{args: [pr]} = context do
    context
    |> open(pr)
    |> change(pr, "its checks start failing")
    |> change(pr, "it comes to conflict with its base branch")
    |> change(pr, "it leaves the merge queue because its checks failed there")
    |> change(pr, "the owner comments")
  end

  step "the agent of {string} was woken because the checks of {string} failed",
       %{args: [thread, pr]} = context do
    context
    |> change(pr, "its checks start failing")
    |> read()
    |> woken_once(thread, pr)
  end

  # The thread runs on the fake Claude, which logs each message it is sent, so the
  # wake is seen reaching the agent. The emoji (a joined family, one character of
  # five code points) straddles the cut: a cut by code point or byte keeps part of it.
  step "a trusted reviewer comments on {string} at length with an emoji where the wake shortens it",
       %{args: [pr]} = context do
    context
    |> World.providers()
    |> World.log_claude_prompts()
    |> World.patch_thread("t1", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku"},
      "providerInstanceId" => "claudeAgent"
    })
    |> change(pr, "a collaborator comments at length with an emoji where the wake shortens it")
  end

  # The agent's turn on the fake Codex, still running, asked to settle its own thread.
  step "a running turn asked to settle the thread at turn end", context do
    context =
      context
      |> World.providers()
      |> World.patch_thread("t1", %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "providerInstanceId" => "codex"
      })
      |> World.running_turn("t1")

    assert {:ok, %{"settlesWhenTurnEnds" => true}} =
             World.mcp_tool(context, "t1", "hal_c2_thread_organize", %{"action" => "settle"})

    assert %{"requestedAt" => _} = World.thread(context, "t1")["settleRequest"]
    Map.put(context, :working, context.running)
  end

  step "the agent of {string} is working", %{args: [thread]} = context do
    context = World.add_run(context, thread, "running")
    [run] = context |> World.entities(thread, "run") |> Enum.filter(&(&1["status"] == "running"))
    Map.put(context, :working, run["id"])
  end

  step "the user keeps {string} active", %{args: [thread]} = context do
    context
    |> World.command(%{
      "type" => "thread.unsettle",
      "threadId" => World.thread_id(context, thread)
    })
    |> tap(&assert({:ok, _} = &1.reply))
    |> tap(fn _ ->
      World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "active"))
    end)
  end

  # The user's switch for the wakes: the MC's settings document, as a client
  # writes it. Turning them on is left to the wakes' own settings watch: no
  # check or sweep is asked for here, only a drain of what the change sent
  # them, so the scenario fails if the notification does not sweep by itself.
  step "the user has turned pull request wakes off", context do
    Mc.ensure(HalC2.Settings)
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", false))
    context
  end

  step "the user turns pull request wakes on", context do
    Mc.ensure(HalC2.Settings)
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "pullRequestWakesEnabled", true))
    _ = :sys.get_state(HalC2.PullRequests.Wakes)
    await_turns(context)
  end

  step "the host cannot be reached", context do
    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1
    })
  end

  step "the agent of {string} was woken because {string} conflicts with its base branch",
       %{args: [thread, pr]} = context do
    context
    |> change(pr, "it comes to conflict with its base branch")
    |> read()
    |> woken_once(thread, pr)
  end

  step "the agent of {string} was woken because the checks of {string} passed",
       %{args: [thread, pr]} = context do
    context
    |> change(pr, "its checks start failing")
    |> read()
    |> woken_once(thread, pr)
    |> change(pr, "its checks pass")
    |> read()
    |> woken_once(thread, pr)
  end

  # A thread watches a pull request's checks once it heard they failed: what it waits
  # for is their passing again.
  step "{string} watches {string}", %{args: [thread, pr]} = context do
    watch_failing(context, thread, pr)
  end

  # A watch of `pr` on another host (`@away`), linked to `thread` and read once, which
  # wakes nothing: Forgejo's on codeberg.org (the "forge" checkout's fake server),
  # Bitbucket's (its fake API, read with no checkout), Azure DevOps' (the "shop"
  # checkout's fake `az`) or GitLab's (the "lab" checkout's fake `glab`). On GitHub it
  # is the watch above.
  step ~r/^"(?<thread>[^"]+)" watches "(?<pr>[^"]+)" on (?<host>GitHub|Forgejo|Bitbucket|Azure DevOps|GitLab)$/,
       %{args: [thread, pr, host]} = context do
    if host == "GitHub" do
      watch_failing(context, thread, pr)
    else
      assert {^host, _, _} = @away[pr]

      context
      |> away(pr)
      |> Map.update(:away, [pr], &[pr | &1])
      |> link(thread, pr)
      |> read()
      |> tap(fn context ->
        assert [%{"snapshot" => %{"title" => _}}] =
                 Enum.filter(links(context, thread), &(name(&1) == pr))

        assert wakes(context, thread) == []
      end)
    end
  end

  step "{string} is merged on GitLab and the MC reads it", %{args: [pr]} = context do
    assert {"GitLab", _, _} = @away[pr]
    context |> gitlab_answers(:merged) |> read()
  end

  step "the agent of {string} is woken about {string} by that name",
       %{args: [thread, pr]} = context do
    context = woken_once(context, thread, pr)
    {_, _, url} = @away[pr]
    assert context.wake["notification"]["summary"] == "#{pr}: merged"
    assert context.wake["text"] =~ "Merge request #{pr} #{url} needs your attention:"
    refute context.wake["text"] =~ String.replace(pr, "!", "#")
    context
  end

  # A read a minute, as the sync sweeps, each refused for want of a connection;
  # upstream's watch gave up after eight (#29450).
  step "the host cannot be reached for {int} minutes", %{args: [minutes]} = context do
    context =
      World.cli_rules(context, %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "stderr" => "error connecting to api.github.com\n",
        "exit" => 1,
        "outage" => true
      })

    Enum.reduce(1..minutes, context, fn _, context ->
      context |> read() |> tap(&assert(wakes(&1, "t1") == []))
    end)
  end

  step "the host answers again and the checks of {string} have passed",
       %{args: [pr]} = context do
    rules = context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["outage"])
    File.write!(context.cli.rules, JSON.encode!(rules))
    context |> change(pr, "its checks pass") |> read()
  end

  # A second project, "enterprise", on a GitHub Enterprise host gh is signed in to,
  # whose pull request thread "t2" links; the fake answers both hosts from `serve/1`.
  step ~r/^"(?<t1>[^"]+)" watches "(?<pr1>[^"]+)" on github.com and "(?<t2>[^"]+)" watches "(?<pr2>[^"]+)" on a GitHub Enterprise host$/,
       %{args: [_t1, _pr1, t2, pr2]} = context do
    {repository, number} = parse(pr2)
    context = World.create_project(context, "enterprise")
    root = World.project(context, "enterprise").root
    World.git!(root, ["remote", "add", "origin", "git@github.example.com:#{repository}.git"])
    context = World.gh_sign_in_enterprise(context, "github.example.com")
    context = context |> World.named_thread(t2, "enterprise") |> open(pr2)

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, t2),
        "host" => "github.example.com",
        "repository" => repository,
        "number" => number,
        "url" => "https://github.example.com/#{repository}/pull/#{number}",
        "source" => "manual"
      })

    assert {:ok, _} = context.reply
    context |> read() |> tap(&assert(wakes(&1, t2) == []))
  end

  # Its reads wait on a fifo the scenario opens once it has seen what it waits for.
  step "the GitHub Enterprise host is taking many seconds to answer", context do
    fifo = Path.join(Mc.tmp_dir(context.mc, "slow-host"), "answer")
    {_, 0} = System.cmd("mkfifo", [fifo])

    # However the scenario ends, open the fifo read-write (it never blocks) and close
    # it, so the fake host's `cat` is released instead of outliving the deleted dir.
    ExUnit.Callbacks.on_exit(fn ->
      with {:ok, fd} <- File.open(fifo, [:read, :write, :raw]), do: File.close(fd)
    end)

    context
    |> World.cli_rules(%{
      "args" => ["api graphql", "github.example.com"],
      "stdin" => ["PullRequestSummaries"],
      "run" => "cat '#{fifo}' > /dev/null",
      "slow" => true
    })
    |> Map.put(:slow_host, fifo)
  end

  # github.com's read is synced while the Enterprise host's still waits; the host
  # answers once the thread on github.com has been woken.
  step ~r/^the checks of "(?<pr>[^"]+)" start failing and the MC reads both again$/,
       %{args: [pr]} = context do
    context = change(context, pr, "its checks start failing")
    flush(context)

    for {pr, _} <- context.prs, {repository, number} = parse(pr) do
      HalC2.PullRequests.Sync.request(%{"repository" => repository, "number" => number})
    end

    reading = Task.async(fn -> HalC2.PullRequests.Sync.sweep() end)
    {repository, number} = parse(pr)

    # "t1" links the github.com pull request (the background's).
    World.await_thread(context, "t1", fn state ->
      thread = StreamState.get(state, "thread")[World.thread_id(context, "t1")]

      Enum.any?(
        HalC2.Projection.PullRequests.of(thread),
        &(&1["repository"] == repository and &1["number"] == number and
            get_in(&1, ["snapshot", "checksState"]) == "failing")
      )
    end)

    context = check(context)
    woken = wakes(context, "t1")
    File.write!(context.slow_host, "")
    :ok = Task.await(reading, :infinity)
    Map.put(context, :woken_meanwhile, woken)
  end

  step "the agent of {string} is woken without waiting for the GitHub Enterprise host",
       %{args: [_thread]} = context do
    assert [wake] = context.woken_meanwhile
    assert wake["text"] =~ "Checks are failing."
    context
  end

  # A turn the fake Codex keeps running while the checks fail; the wake waits for it.
  step "a wake about {string} is queued for {string} while it works on Codex",
       %{args: [pr, thread]} = context do
    context =
      context
      |> World.providers()
      |> World.patch_thread(thread, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "providerInstanceId" => "codex"
      })
      |> World.running_turn(thread)

    context =
      context |> Map.put(:working, context.running) |> change(pr, "its checks start failing")

    context = read(context)
    assert wakes(context, thread) == []
    context
  end

  # The thread's agent switches it to Claude, with options of its own, and then the
  # Codex turn ends.
  step "Claude takes over {string} before the wake is delivered", %{args: [thread]} = context do
    selection = %{
      "instanceId" => "claudeAgent",
      "model" => "claude-haiku",
      "options" => [%{"id" => "effort", "value" => "high"}]
    }

    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, thread),
        "modelSelection" => selection
      })

    assert {:ok, _} = context.reply, "provider.switch failed: #{inspect(context.reply)}"
    {_pid, state} = World.codex_runtime(context, thread)

    World.codex_notify(context, thread, "turn/completed", %{
      "turn" => %{"id" => state.turn.native_turn_id, "status" => "completed"}
    })

    World.await_thread(
      context,
      thread,
      &(&1.entities["run"][context.running]["status"] == "completed")
    )

    context
    |> Map.delete(:working)
    |> Map.put(:selection, selection)
    |> check()
  end

  step "the wake runs on Claude with the thread's current model and options", context do
    [pr | _] = Map.keys(context.prs)
    context = woken_once(context, "t1", pr)
    run = World.state(context, "t1").entities["run"][context.wake["runId"]]
    assert run["providerInstanceId"] == "claudeAgent"
    assert run["modelSelection"] == context.selection
    context
  end

  step "{string} stays on Claude", %{args: [thread]} = context do
    assert %{"providerInstanceId" => "claudeAgent", "modelSelection" => selection} =
             World.thread(context, thread)

    assert selection == context.selection
    context
  end

  # --- acting -----------------------------------------------------------------------

  step ~r/^(?<change>.+) and the MC reads "(?<pr>[^"]+)" again$/,
       %{args: [description, pr]} = context do
    context |> change(pr, description) |> read()
  end

  step "the MC reads {string} again", context do
    read(context)
  end

  step "the MC reads {string} again with nothing changed", context do
    read(context)
  end

  step "the MC restarts and reads {string} again", context do
    read(%{context | mc: Mc.restart(context.mc), clients: %{}})
  end

  step "a client links pull request {string} to {string} and the MC reads it",
       %{args: [pr, thread]} = context do
    context |> link(thread, pr) |> read()
  end

  # The turn ends after every change so far, so what the agent posted falls within it. After
  # a Force stop it is what the stop did.
  step "the turn of {string} ends", %{args: [thread]} = context do
    case context do
      %{working: run} ->
        {context, at} = tick(context)

        context
        |> World.put_entity(thread, "run", run, %{
          "s" => %{"status" => "completed", "completedAt" => at}
        })
        |> Map.delete(:working)
        |> check()

      _ ->
        HalC2.Steps.Orchestration.RunsForceStopPlugin.turn_ended(context, thread)
    end
  end

  # The owner's comment already woke the thread once, and that wake was counted.
  step "the agent of {string} was woken for a comment from the owner",
       %{args: [thread]} = context do
    [pr] = Map.keys(context.prs)
    context |> change(pr, "the owner comments") |> read() |> woken_once(thread, pr)
  end

  # CodeRabbit's summary comment already woke the thread once, and that wake was counted.
  step "the agent of {string} was woken for CodeRabbit's summary comment",
       %{args: [thread]} = context do
    [pr] = Map.keys(context.prs)
    context |> change(pr, "CodeRabbit comments") |> read() |> woken_once(thread, pr)
  end

  # --- outcomes ---------------------------------------------------------------------

  step "the agent starts watching a pull request later in the same turn", context do
    context = open(context, "acme/app#13")

    assert {:ok, %{"events" => [_ | _]}} =
             World.mcp_tool(context, "t1", "subscribe_pull_request", %{
               "url" => "https://github.com/acme/app/pull/13"
             })

    context
  end

  step "the message quotes the comment shortened to end on a whole character", context do
    context = woken_once(context, "t1", "acme/app#12")
    text = context.wake["text"]
    assert String.valid?(text)
    assert text =~ ~s("#{@long_comment_kept}..."), "the message was:\n#{text}"
    refute text =~ "and the rest"

    # The comment's text was read as news; sweeps once the link's snapshot holds it
    # read none.
    reads = fn ->
      context
      |> World.cli_calls("api graphql")
      |> Enum.count(&(&1["stdin"] =~ "PullRequestBodies"))
    end

    read_as_news = reads.()
    assert read_as_news > 0
    context = read(context)
    assert reads.() == read_as_news
    context
  end

  step "the agent of {string} receives the wake", %{args: [thread]} = context do
    run = World.state(context, thread).entities["run"][context.wake["runId"]]
    assert run["status"] == "completed"
    assert Enum.any?(World.claude_prompts(context), &(&1 =~ ~s("#{@long_comment_kept}...")))
    context
  end

  step "the deferred settle is cancelled", context do
    assert World.thread(context, "t1")["settleRequest"] == nil
    context
  end

  # The asking turn completes; the watch then still wakes the thread with news.
  step "when the turn ends, the thread stays open and the pull request watch stays active",
       context do
    context = World.complete_codex_turn(context, "t1")

    World.await_thread(
      context,
      "t1",
      &(&1.entities["run"][context.running]["status"] == "completed")
    )

    context = context |> Map.delete(:working) |> check()
    thread = World.thread(context, "t1")
    assert thread["settledAt"] == nil and thread["settledOverride"] != "settled"
    assert [link] = Enum.filter(Links.visible(links(context, "t1")), &(name(&1) == "acme/app#13"))
    assert HalC2.PullRequests.Wakes.subscribed(link) != []

    context
    |> read()
    |> change("acme/app#13", "its checks start failing")
    |> read()
    |> woken_once("t1", "acme/app#13")
  end

  step "the running turn asks to settle the thread again before it ends", context do
    assert {:ok, %{"settlesWhenTurnEnds" => true}} =
             World.mcp_tool(context, "t1", "hal_c2_thread_organize", %{"action" => "settle"})

    context
  end

  step "when the turn ends, the thread settles", context do
    context = World.complete_codex_turn(context, "t1")
    id = World.thread_id(context, "t1")

    World.await_thread(
      context,
      "t1",
      &(HalC2.StreamState.get(&1, "thread")[id]["settledOverride"] == "settled")
    )

    assert World.thread(context, "t1")["settleRequest"] == nil
    Map.delete(context, :working)
  end

  step "the agent of {string} is woken once about {string}", %{args: [thread, pr]} = context do
    woken_once(context, thread, pr)
  end

  step ~r/^the agent of "(?<thread>[^"]+)" is not woken(?: again)?$/,
       %{args: [thread]} = context do
    assert wakes(context, thread) == [],
           "woken: #{inspect(Enum.map(wakes(context, thread), & &1["text"]))}"

    context
  end

  step "the message says {string}", %{args: [text]} = context do
    # A wake's text, or (in the delegation scenarios) a tool refusal's message.
    case {context[:wake], context[:mcp_result]} do
      {%{"text" => wake}, _} -> assert wake =~ text, "the message was:\n#{wake}"
      {_, {:error, _code, message}} -> assert message == text
      _ -> assert context.wake["text"] =~ text
    end

    context
  end

  step ~r/^the message to the agent of "(?<thread>[^"]+)" says "(?<pr>[^"]+)" stays linked and watched$/,
       %{args: [thread, pr]} = context do
    context = woken_once(context, thread, pr)
    assert context.wake["text"] =~ "#{pr} stays linked and watched"
    context
  end

  step "it tells the agent not to link, watch or list it again", context do
    assert context.wake["text"] =~ "do not link, watch or list it again"
    context
  end

  step "the agent of {string} is woken again about the conflict", %{args: [thread]} = context do
    [pr | _] = Map.keys(context.prs)
    context = woken_once(context, thread, pr)
    assert context.wake["text"] =~ "It conflicts with its base branch."
    context
  end

  step "the agent of {string} is not woken until the host says it conflicts",
       %{args: [thread]} = context do
    assert wakes(context, thread) == []
    [pr | _] = Map.keys(context.prs)

    context
    |> change(pr, "the host says the new head conflicts")
    |> read()
    |> woken_once(thread, pr)
  end

  step "the agent of {string} is woken once to say the checks passed",
       %{args: [thread]} = context do
    [pr | _] = Map.keys(context.prs)
    context = woken_once(context, thread, pr)
    assert context.wake["text"] =~ "Checks pass again."
    context
  end

  # --- a watch that asked to hear of checks that pass --------------------------------

  step "the agent of {string} watches {string} and asked to be woken when its checks pass",
       %{args: [thread, pr]} = context do
    context |> subscribe(thread, url(pr), true) |> read() |> tap(&assert(wakes(&1, thread) == []))
  end

  step "the agent of {string} watches {string} again without asking for that",
       %{args: [thread, pr]} = context do
    subscribe(context, thread, url(pr), false)
  end

  # "t1" watches as its agent asks, "t2" as a client's Watch for changes does, which
  # links the pull request. The sync runs on the timer the MC starts it with.
  step "a thread linked to a pull request", context do
    sync = Mc.ensure(HalC2.PullRequests.Sync)
    context |> watching("t1", "acme/shop#42") |> Map.put(:sync, sync)
  end

  step "the agent calls subscribe_pull_request, or the user picks Watch for changes", context do
    context
    |> subscribe("t1", url("acme/shop#42"), false)
    |> World.named_thread("t2", "acme/shop")
    |> link("t2", "acme/shop#42")
    |> read()
    |> tap(&for thread <- ["t1", "t2"], do: assert(wakes(&1, thread) == []))
  end

  step "the MC checks it every minute", context do
    assert :sys.get_state(context.sync).interval == 60_000

    for _ <- 1..2 do
      asked = length(summary_reads(context))
      send(context.sync, :tick)
      _ = :sys.get_state(context.sync)
      assert [read] = Enum.drop(summary_reads(context), asked)
      assert read["stdin"] =~ "pullRequest(number: 42)"
    end

    check(context)
  end

  step "it wakes the thread when a check fails, someone else comments or reviews, or it starts to conflict",
       context do
    for {change, line} <- [
          {"its checks start failing", "Checks are failing."},
          {"the owner comments", "owner-1"},
          {"a member publishes a review that asks for changes", "member-1"},
          {"it comes to conflict with its base branch", "It conflicts with its base branch."}
        ],
        reduce: context do
      context ->
        context |> change("acme/shop#42", change) |> read() |> both_woken(line) |> none_woken()
    end
  end

  # Passing after a failure wakes both; a new commit that passes wakes only a thread whose
  # agent asked for it, which hears of the checks that passed before it asked too.
  step "it wakes the thread when the required checks pass only if the watch asked for that",
       context do
    context =
      context
      |> change("acme/shop#42", "its checks pass")
      |> read()
      |> both_woken("Checks pass again.")
      |> change("acme/shop#42", "a new commit's checks pass")
      |> none_woken()
      |> subscribe("t1", url("acme/shop#42"), true)
      |> passed_for_t1()

    context |> change("acme/shop#42", "a new commit's checks pass") |> passed_for_t1()
  end

  step "each change is reported once", context do
    none_woken(context)
    none_woken(%{context | mc: Mc.restart(context.mc), clients: %{}})
  end

  # The branch requires every `ci/*` check, which only Forgejo's read tells from the rest.
  step "a watched pull request whose required checks all passed", context do
    context
    |> hosted()
    |> forge("ci/*")
    |> World.named_thread("fj", "forge")
    |> subscribe("fj", @forge_url, true)
    |> report([{"ci/test", "success"}, {"docs", "pending"}])
    |> forge_passed("All checks passed.")
  end

  step "a required check appears and finishes between two reads", context do
    report(context, [{"ci/test", "success"}, {"docs", "pending"}, {"ci/lint", "success"}])
  end

  step "the agent is told the required checks passed again, with the new count", context do
    context = context |> forge_passed("All 2 checks passed.") |> read()
    assert wakes(context, "fj") == []
    context
  end

  step "changing the head commit or a failing gate clears what the watch remembers", context do
    passing = [{"ci/test", "success"}, {"ci/lint", "success"}]
    context = report(context, [{"ci/test", "success"}, {"ci/lint", "failure"}])
    context = woken_once(context, "fj", "acme/forge#7")
    assert context.wake["text"] =~ "Checks are failing."

    context = context |> report(passing) |> forge_passed("All 2 checks passed.")
    Agent.update(context.forge, &%{&1 | sha: "beef"})
    context |> read() |> forge_passed("All 2 checks passed.")
  end

  step "the message does not say {string}", %{args: [text]} = context do
    refute context.wake["text"] =~ text, "the message was:\n#{context.wake["text"]}"
    context
  end

  step "the timeline of {string} shows the notification {string}",
       %{args: [thread, summary]} = context do
    item = World.state(context, thread) |> StreamState.get("turn-item")
    item = item["turn-item:user:#{context.wake["id"]}"]
    assert %{"type" => "notification", "summary" => ^summary} = item
    assert item["source"]["kind"] == "pull_request"
    context
  end

  step "thread {string} settles", %{args: [thread]} = context do
    Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    :ok = HalC2.Orchestration.Settlement.sweep()
    World.await_row(World.thread_id(context, thread), &(&1["settledAt"] != nil))
    context
  end

  step "thread {string} links {string}", %{args: [thread, pr]} = context do
    assert [_] = Enum.filter(Links.visible(links(context, thread)), &(name(&1) == pr))
    context
  end

  step "thread {string} no longer links {string}", %{args: [thread, pr]} = context do
    refute Enum.any?(Links.visible(links(context, thread)), &(name(&1) == pr))
    context
  end

  step "thread {string} still shows {string} as open", %{args: [thread, pr]} = context do
    link = Enum.find(links(context, thread), &(name(&1) == pr))
    assert link["snapshot"]["state"] == "open"
    context
  end

  step "thread {string} shows {string} with failing checks", %{args: [thread, pr]} = context do
    link = Enum.find(links(context, thread), &(name(&1) == pr))
    assert link["snapshot"]["checksState"] == "failing"
    context
  end

  # --- what a wake quotes, and what it is woken for --------------------------------------

  # CodeRabbit's comments open with a badge longer than the quote: a link around a
  # picture with its dark and light sources (upstream #37032).
  @badge ~s(<a href="https://app.coderabbit.ai/change-stack/acme/app/pull/12?utm_source=review_comment"><picture><source media="\(prefers-color-scheme: dark\)" srcset="https://storage.googleapis.com/coderabbit-public/badges/potential-issue-dark.svg"><img alt="Potential issue" src="https://storage.googleapis.com/coderabbit-public/badges/potential-issue.svg"></picture></a>)
  @warning "_⚠️ Potential issue_ | _🟠 Major_\n\n**`run` must return `Promise<void>`.** " <>
             "The handler awaits it, so a callback that returns nothing leaves the queue " <>
             "waiting on a promise that never settles; return the promise from every " <>
             "branch so the caller can await it and its errors reach the catch."

  step "a review bot starts a comment with a long HTML badge followed by a warning about `Promise<void>`",
       context do
    assert String.length(@badge) > 200
    context = change(context, "acme/app#12", "CodeRabbit comments")

    context
    |> update_in([:prs, "acme/app#12", "comments", "nodes"], fn nodes ->
      List.update_at(nodes, -1, &Map.put(&1, "body", "#{@badge}\r\n\r\n#{@warning}"))
    end)
    |> serve()
  end

  step "the comment wakes the thread", context do
    read(context)
  end

  step "the quote omits the badge before shortening the text and keeps `Promise<void>` intact",
       context do
    context = woken_once(context, "t1", "acme/app#12")
    text = context.wake["text"]
    quote = String.replace(@warning, ~r/\s+/u, " ")

    assert text =~ ~s(New comment from coderabbitai. "#{String.slice(quote, 0, 197)}..."),
           "the message was:\n#{text}"

    assert text =~ "`Promise<void>`"
    refute text =~ ~r/<(a|picture|source|img)\b|badges\//
    context
  end

  # The last ten comments are read, so nine hidden ones leave room for the new one.
  step "a new comment after the hidden ones in a long thread still wakes the thread watching it",
       context do
    context = watching(context, "t1", "acme/shop#42")

    context =
      Enum.reduce(1..9, context, fn _, context ->
        {context, at} = tick(context)

        update_in(context, [:prs, "acme/shop#42"], fn pr ->
          pr
          |> comment(at, "hubot", "User", "MEMBER")
          |> update_in(
            ["comments", "nodes", Access.at(-1)],
            &Map.put(&1, "isMinimized", true)
          )
        end)
      end)

    context = context |> serve() |> read()
    assert wakes(context, "t1") == []

    context
    |> change("acme/shop#42", "the owner comments")
    |> read()
    |> woken_once("t1", "acme/shop#42")
  end

  # Every link watches checks unless subscribed otherwise.
  step "the agent watches a pull request for check changes", context do
    assert [link] = links(context, "t1")
    assert "checks" in HalC2.PullRequests.Wakes.subscribed(link)
    context
  end

  # GitHub answers the summary with the comments field failed (upstream #33452).
  step "a check finishes and the MC can read the checks but cannot read comments", context do
    context
    |> change("acme/app#12", "its checks start failing")
    |> put_in([:prs, "acme/app#12", "commentsUnreadable"], true)
    |> serve()
    |> read()
  end

  step "the agent wakes with the new check result", context do
    context = woken_once(context, "t1", "acme/app#12")
    assert context.wake["text"] =~ "Checks are failing. Failing checks: ci/test"
    assert [%{"snapshot" => %{"checksState" => "failing"}}] = links(context, "t1")
    context
  end

  step "a pull request already has completed check results or merge conflicts on its current head commit",
       context do
    context
    |> open("acme/app#13")
    |> change("acme/app#13", "its checks start failing")
    |> change("acme/app#13", "it comes to conflict with its base branch")
  end

  step "a thread starts watching that pull request", context do
    assert {:ok, %{"events" => [_ | _]}} =
             World.mcp_tool(context, "t1", "subscribe_pull_request", %{
               "url" => "https://github.com/acme/app/pull/13"
             })

    read(context)
  end

  step "the first read establishes a baseline without waking the thread for results that already existed",
       context do
    assert [link] = Enum.filter(links(context, "t1"), &(name(&1) == "acme/app#13"))
    assert %{"checksState" => "failing", "mergeability" => "conflicting"} = link["snapshot"]
    assert %{"checksState" => "failing", "mergeability" => "conflicting"} = link["heard"]
    assert wakes(context, "t1") == []
    context = read(context)
    assert wakes(context, "t1") == []
    context
  end

  step "a thread is watching a pull request queued in GitHub's merge queue whose head checks remain green",
       context do
    context
    |> change("acme/app#12", "its checks pass without having failed")
    |> change("acme/app#12", "it enters the merge queue")
    |> read()
    |> tap(&assert(wakes(&1, "t1") == []))
  end

  step "GitHub removes the pull request from the merge queue", context do
    context
    |> change("acme/app#12", "it leaves the merge queue because its checks failed there")
    |> read()
  end

  step "the watch wakes the thread once with the merge queue removal reason", context do
    context = woken_once(context, "t1", "acme/app#12")
    assert context.wake["text"] =~ "It left the merge queue: its checks failed there."
    assert [%{"snapshot" => %{"checksState" => "passing"}}] = links(context, "t1")
    context = read(context)
    assert wakes(context, "t1") == []
    context
  end

  step "a thread watches the checks of a GitHub pull request", context do
    assert [%{"snapshot" => snapshot} = link] = links(context, "t1")
    assert "checks" in HalC2.PullRequests.Wakes.subscribed(link)
    assert snapshot["checksState"] == nil and snapshot["headSha"] == "head-0"
    assert is_binary(snapshot["checksMissingSince"]) and snapshot["noChecks"] == nil
    context
  end

  # The sync times the wait from when it first read the head without checks; that
  # time is put 16 minutes back, as the link's own sync would write it.
  step "no check appears on its latest commit for more than 15 minutes", context do
    [link] = links(context, "t1")

    context =
      World.command(context, %{
        "type" => "thread.pull-request-link.sync",
        "threadId" => World.thread_id(context, "t1"),
        "host" => "github.com",
        "repository" => link["repository"],
        "number" => link["number"],
        "snapshot" =>
          Map.put(link["snapshot"], "checksMissingSince", World.iso_from_now(-16 * 60_000)),
        "stack" => link["stack"]
      })

    assert {:ok, _} = context.reply
    read(context)
  end

  step "the thread is woken once, told no checks have reported", context do
    context = woken_once(context, "t1", "acme/app#12")
    assert context.wake["text"] =~ "No checks have reported on its latest commit (head-0)"
    assert context.wake["notification"]["summary"] == "acme/app#12: no checks reported"
    context
  end

  step "the message does not say the checks passed", context do
    refute context.wake["text"] =~ ~r/checks pass|checks passed/i,
           "the message was:\n#{context.wake["text"]}"

    assert context.wake["notification"]["outcome"] == "updated"
    context
  end

  step "neither a restart nor watching it again wakes the thread for that commit again",
       context do
    context = read(context)
    assert wakes(context, "t1") == []
    context = read(%{context | mc: Mc.restart(context.mc), clients: %{}})
    assert wakes(context, "t1") == []

    assert {:ok, %{"alreadyLinked" => true}} =
             World.mcp_tool(context, "t1", "subscribe_pull_request", %{
               "url" => "https://github.com/acme/app/pull/12"
             })

    context = read(context)
    assert wakes(context, "t1") == []
    assert [%{"heard" => %{"noChecksHead" => "head-0"}}] = links(context, "t1")
    context
  end

  # --- a Forgejo pull request ---------------------------------------------------------

  # A second project, "forge" on codeberg.org, whose pull request "acme/forge#7"
  # thread "fj" links (a thread and a project must not share a sidebar row id); the
  # fake server (`Shared.forgejo_api/3`) answers from `context.forge`'s Agent, the
  # base branch's protection requiring `required` (none when nil).
  step ~r/^a thread watches the checks of a Forgejo pull request(?: whose branch requires "(?<pattern>[^"]+)")?$/,
       %{args: args} = context do
    context = context |> forge(List.first(args)) |> World.named_thread("fj", "forge")

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, "fj"),
        "host" => "codeberg.org",
        "repository" => "acme/forge",
        "number" => 7,
        "url" => @forge_url,
        "source" => "agent"
      })

    assert {:ok, _} = context.reply
    context |> read() |> tap(&assert(wakes(&1, "fj") == []))
  end

  step "a thread watches the checks of a Forgejo pull request and asked to be woken when they pass",
       context do
    context
    |> forge(nil)
    |> World.named_thread("fj", "forge")
    |> subscribe("fj", @forge_url, true)
    |> read()
    |> tap(&assert(wakes(&1, "fj") == []))
  end

  # The final status is listed first, so the pending one that shares its second is the
  # last the read sees.
  step "{string} reports pending and then success in the same second",
       %{args: [name]} = context do
    at = "2030-01-01T10:00:00Z"
    row = &%{"context" => name, "status" => &1, "id" => &2, "updated_at" => at}
    Agent.update(context.forge, &%{&1 | statuses: [row.("success", 2), row.("pending", 1)]})
    read(context)
  end

  step ~r/^the watch counts "(?<name>[^"]+)" as passed$/, %{args: [name]} = context do
    assert [%{"status" => "success"}] = Enum.filter(forge_checks(context), &(&1["name"] == name))

    assert %{"checksState" => "passing", "checksPassed" => 1} = forge_link(context)["snapshot"]
    context
  end

  step "the thread is woken with {string}", %{args: [text]} = context do
    forge_passed(context, text)
  end

  # Every context is the same 200 characters, which the pattern's stars must try to
  # place in every way a backtracking match would; a client asks the MC something
  # while the read runs.
  step "the MC compares it with check names 200 characters long", context do
    name = String.duplicate("a", 200)

    Agent.update(context.forge, fn pr ->
      %{pr | statuses: for(i <- 1..5, do: %{"context" => name, "status" => "success", "id" => i})}
    end)

    flush(context)
    HalC2.PullRequests.Sync.request(%{"repository" => "acme/forge", "number" => 7})
    reading = Task.async(fn -> HalC2.PullRequests.Sync.sweep() end)
    {reply, context} = World.call(context, "server.getSettings")
    :ok = Task.await(reading, :infinity)
    Map.put(context, :answered_meanwhile, reply)
  end

  step "the comparison finishes at once", context do
    :ok = HalC2.PullRequests.Sync.sweep()
    flush(context)
    link = Enum.find(links(context, "fj"), &(name(&1) == "acme/forge#7"))
    # No context matches the pattern, so the required check has not reported.
    assert link["snapshot"]["checksState"] == "pending"
    context
  end

  step "other clients of the MC are answered meanwhile", context do
    assert {:ok, %{}} = context.answered_meanwhile
    context
  end

  step "{string} passes and an optional {string} fails",
       %{args: [required, optional]} = context do
    report(context, [{required, "success"}, {optional, "failure"}])
  end

  step "the thread hears that the required checks passed", context do
    link = forge_link(context)
    assert link["snapshot"]["checksState"] == "passing"
    assert link["heard"]["checksState"] == "passing"
    refute Map.has_key?(link["snapshot"], "failedChecks")
    assert wakes(context, "fj") == []
    context
  end

  step "a check named {string} reports", %{args: [name]} = context do
    report(context, [{name, "success"}])
  end

  # A matching requirement is met by the check; one that does not match is still
  # waiting for a check; one that is not evaluable is left out, so it holds nothing.
  step ~r/^the requirement (?<result>matches it|does not match it|is reported as not evaluable)$/,
       %{args: [result]} = context do
    [pattern] = Agent.get(context.forge, & &1.required) |> List.wrap()
    [%{"context" => name}] = Agent.get(context.forge, & &1.statuses)
    state = forge_link(context)["snapshot"]["checksState"]

    {glob, state_after} =
      case result do
        "matches it" -> {true, "passing"}
        "does not match it" -> {false, "pending"}
        "is reported as not evaluable" -> {:unevaluable, "passing"}
      end

    assert HalC2.PullRequests.Glob.match(pattern, name) == glob
    assert state == state_after
    context
  end

  step "{string} passes and {string} reports {string}",
       %{args: [name, other, state]} = context do
    report(context, [{name, "success"}, {other, state}])
  end

  step ~r/^the watch counts "(?<name>[^"]+)" as (?<counted>\w+) and the checks as finished$/,
       %{args: [name, counted]} = context do
    assert %{"status" => ^counted} = Enum.find(forge_checks(context), &(&1["name"] == name))
    assert forge_link(context)["snapshot"]["checksState"] == "passing"
    context
  end

  # The head's statuses become `statuses` (`{context, state}`, each with an id) and the
  # MC reads the pull request again.
  defp report(context, statuses) do
    rows =
      for {{name, state}, id} <- Enum.with_index(statuses, 1),
          do: %{"context" => name, "status" => state, "id" => id}

    Agent.update(context.forge, &%{&1 | statuses: rows})
    read(context)
  end

  # The checks the pull request's page shows.
  defp forge_checks(context) do
    assert {:ok, %{"checks" => checks}} =
             HalC2.PullRequests.Forgejo.detail(%{
               cwd: World.project(context, "forge").root,
               remote_url: "https://codeberg.org/acme/forge.git",
               repository: "acme/forge",
               number: 7
             })

    checks
  end

  # "fj" was woken once, told `text`.
  defp forge_passed(context, text) do
    context = woken_once(context, "fj", "acme/forge#7")
    assert context.wake["text"] =~ text, "the message was:\n#{context.wake["text"]}"
    context
  end

  # The agent of `thread` watches the pull request at `url` for every kind of news.
  defp subscribe(context, thread, url, passing?) do
    arguments = if passing?, do: %{"url" => url, "passingChecks" => true}, else: %{"url" => url}

    assert {:ok, %{"passingChecks" => ^passing?}} =
             World.mcp_tool(context, thread, "subscribe_pull_request", arguments)

    context
  end

  # "t1" and "t2" were each woken once, told `line`.
  defp both_woken(context, line) do
    for thread <- ["t1", "t2"], reduce: context do
      context ->
        context = woken_once(context, thread, "acme/shop#42")
        assert context.wake["text"] =~ line, "the message was:\n#{context.wake["text"]}"
        context
    end
  end

  # The next read tells "t1" alone that the checks passed.
  defp passed_for_t1(context) do
    context = context |> read() |> woken_once("t1", "acme/shop#42")
    assert context.wake["text"] =~ "All checks passed."
    assert wakes(context, "t2") == []
    context
  end

  # Another read wakes neither of them.
  defp none_woken(context) do
    context = read(context)
    for thread <- ["t1", "t2"], do: assert(wakes(context, thread) == [])
    context
  end

  defp forge_link(context),
    do: Enum.find(links(context, "fj"), &(name(&1) == "acme/forge#7"))

  # A second project, "forge" on codeberg.org, whose fake server (`Shared.forgejo_api/3`)
  # answers from `context.forge`'s Agent, the base branch's protection requiring
  # `required` (none when nil), and from `routes` besides.
  defp forge(context, required, routes \\ %{}) do
    context = World.create_project(context, "forge")
    root = World.project(context, "forge").root

    {_, 0} =
      System.cmd("git", ["remote", "add", "origin", "https://codeberg.org/acme/forge.git"],
        cd: root
      )

    pr =
      ExUnit.Callbacks.start_supervised!(
        {Agent,
         fn ->
           %{statuses: [], required: required, title: "Forge it", hidden: false, sha: "f00d"}
         end},
        id: :forgejo_watch
      )

    context
    |> Map.put(:forge, pr)
    |> HalC2.Steps.SourceControl.Shared.forgejo_api(
      Map.merge(forgejo_routes(pr), routes),
      "codeberg.org"
    )
  end

  # A repository the server hides from this account answers 404, its collaborators and
  # pull requests too, as Forgejo and Gitea answer one that is private.
  defp forgejo_routes(pr) do
    base = "/api/v1/repos/acme/forge"
    hidden = {404, %{"message" => "The target couldn't be found."}}

    status = fn _conn ->
      statuses = Agent.get(pr, & &1.statuses)
      {200, %{"total_count" => length(statuses), "statuses" => statuses}}
    end

    visible = fn answer ->
      fn _conn -> if Agent.get(pr, & &1.hidden), do: hidden, else: answer end
    end

    %{
      "/api/v1/user" => {200, %{"login" => "octocat"}},
      base => visible.({200, %{"full_name" => "acme/forge", "private" => true}}),
      "#{base}/collaborators" => visible.({200, [%{"login" => "maint"}]}),
      "#{base}/pulls/7" => fn conn ->
        visible.(
          {200,
           %{
             "number" => 7,
             "title" => Agent.get(pr, & &1.title),
             "html_url" => @forge_url,
             "state" => "open",
             "merged" => false,
             "mergeable" => true,
             "head" => %{"ref" => "forge-it", "sha" => Agent.get(pr, & &1.sha)},
             "base" => %{"ref" => "main", "repo" => %{"owner" => %{"login" => "acme"}}},
             "updated_at" => "2030-01-01T10:00:00Z",
             "user" => %{"login" => "octocat"}
           }}
        ).(conn)
      end,
      "#{base}/pulls/7/reviews" => {200, []},
      "#{base}/issues/7/comments" => {200, []},
      "#{base}/branch_protections" => fn _conn ->
        case Agent.get(pr, & &1.required) do
          nil ->
            {200, []}

          required ->
            {200,
             [
               %{
                 "rule_name" => "main",
                 "enable_status_check" => true,
                 "status_check_contexts" => [required]
               }
             ]}
        end
      end,
      "#{base}/commits/f00d/status" => status,
      "#{base}/commits/beef/status" => status
    }
  end

  # --- a provider at its usage limit --------------------------------------------------

  step "{string} is on Codex and Codex has reached its usage limit",
       %{args: [thread]} = context do
    context
    |> World.providers()
    |> World.patch_thread(thread, %{
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "providerInstanceId" => "codex"
    })
    |> World.running_turn(thread)
    |> World.reach_codex_limit(thread)
  end

  # The news waits on the link, unheard, rather than as a message in the queue.
  step "a wake about {string} is queued for {string}", %{args: [pr, thread]} = context do
    context = context |> change(pr, "its checks start failing") |> read()
    assert wakes(context, thread) == []
    assert untold?(context, thread, pr)
    Map.merge(context, %{waiting: {thread, pr}})
  end

  step "the queue resumes", context do
    {thread, _pr} = context.waiting

    World.command(context, %{
      "type" => "queue.resume",
      "threadId" => World.thread_id(context, thread)
    })
    |> check()
  end

  # Codex named no reset, so nothing says it is usable. Then it does, and the wake goes at
  # the reset with no sweep and no other news.
  step "the wake stays queued until Codex is usable again", context do
    {thread, pr} = context.waiting
    assert wakes(context, thread) == []
    assert untold?(context, thread, pr)

    [item] =
      for %{"failure" => %{"class" => "usage_limit"}} = item <-
            World.entities(context, thread, "turn-item"),
          do: item

    resets = fn context, ms ->
      failure = Map.put(item["failure"], "resetAt", World.iso_from_now(ms))

      World.put_entity(context, thread, "turn-item", item["id"], %{"s" => %{"failure" => failure}})
    end

    context = context |> resets.(:timer.hours(1)) |> check()
    assert wakes(context, thread) == []

    context = resets.(context, 1_000)
    World.await_state(context, thread, fn _ -> wakes(context, thread) != [] end)
    context = woken_once(context, thread, pr)
    assert context.wake["text"] =~ "Checks are failing."
    run = Enum.find(World.entities(context, thread, "run"), &(&1["id"] == context.wake["runId"]))
    assert run["providerInstanceId"] == "codex"
    context
  end

  # --- the checks a branch does not require -------------------------------------------

  step "a thread watches the checks of a pull request whose branch requires {string}",
       %{args: [required]} = context do
    context
    |> forge(required)
    |> World.named_thread("fj", "forge")
    |> subscribe("fj", @forge_url, true)
    |> read()
    |> tap(&assert(wakes(&1, "fj") == []))
  end

  step "the thread heard that {string} passed while {string} was still running",
       %{args: [required, other]} = context do
    context
    |> report([{required, "success"}, {other, "pending"}])
    |> forge_passed("All checks passed.")
    |> Map.put(:required, required)
  end

  step "{string} passes on the same commit", %{args: [other]} = context do
    report(context, [{context.required, "success"}, {other, "success"}])
  end

  step "the thread is woken once with {string}", %{args: [text]} = context do
    context = context |> forge_passed(text) |> read()
    assert wakes(context, "fj") == []
    context
  end

  step "a later optional job on that commit does not wake it again", context do
    done = [{context.required, "success"}, {"ci/e2e", "success"}]

    for state <- ~w(pending success), reduce: context do
      context ->
        context = report(context, done ++ [{"docs", state}])
        assert wakes(context, "fj") == []
        context
    end
  end

  # --- GitHub's workflow runs the rollup leaves out -----------------------------------

  step "the agent watches pull request {int}", %{args: [number]} = context do
    pr = "acme/app##{number}"

    context
    |> open(pr)
    |> subscribe("t1", url(pr), true)
    |> read()
    |> tap(&assert(wakes(&1, "t1") == []))
    |> Map.put(:watched, pr)
  end

  step "the workflows of its head commit are waiting for a maintainer to approve them",
       context do
    head_checks(context, nil, [{"COMPLETED", "ACTION_REQUIRED"}])
  end

  step "the MC checks the pull request", context do
    read(context)
  end

  step "the agent is woken once for that head, told the checks await approval", context do
    context = woken_once(context, "t1", context.watched)
    assert context.wake["text"] =~ "Its checks are held for approval"
    refute context.wake["text"] =~ "checks passed."
    context = read(context)
    assert wakes(context, "t1") == []
    context
  end

  step "the hold stays through a failed read or an MC restart", context do
    held = fn context ->
      assert wakes(context, "t1") == []
      link = Enum.find(links(context, "t1"), &(name(&1) == context.watched))
      assert link["snapshot"]["checksAwaitingApproval"] == "head-0"
      assert link["snapshot"]["checksState"] == "pending"
      context
    end

    context
    |> World.cli_rules(%{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stderr" => "error connecting to api.github.com\n",
      "exit" => 1,
      "pr-wakes" => true
    })
    |> read()
    |> held.()
    |> then(&%{&1 | mc: Mc.restart(&1.mc), clients: %{}})
    |> serve()
    |> read()
    |> held.()
  end

  # The jobs the rollup lists have passed, and whether a run is still to come was not said.
  step "checks that could not be read never count as passing", context do
    context = context |> head_checks("SUCCESS", nil) |> read()
    assert wakes(context, "t1") == []

    context =
      context
      |> head_checks("SUCCESS", [{"COMPLETED", "SUCCESS"}])
      |> read()
      |> woken_once("t1", context.watched)

    assert context.wake["text"] =~ "All checks passed."
    context
  end

  step "a pull request watch is waiting for checks to finish on a GitHub pull request",
       context do
    pr = "acme/app#42"

    context
    |> open(pr)
    |> subscribe("t1", url(pr), true)
    |> Map.put(:watched, pr)
    |> head_checks("PENDING", [{"IN_PROGRESS", nil}])
    |> read()
    |> tap(&assert(wakes(&1, "t1") == []))
  end

  step "a GitHub Actions workflow run for the pull request head is queued with no check runs created yet",
       context do
    head_checks(context, "SUCCESS", [{"COMPLETED", "SUCCESS"}, {"QUEUED", nil}])
  end

  step "the MC polls the pull request", context do
    read(context)
  end

  step "the watch keeps waiting until the queued workflow run completes instead of waking as all checks passed",
       context do
    assert wakes(context, "t1") == []
    link = Enum.find(links(context, "t1"), &(name(&1) == context.watched))
    assert link["snapshot"]["checksState"] == "pending"

    context =
      context
      |> head_checks("SUCCESS", [{"COMPLETED", "SUCCESS"}, {"COMPLETED", "SUCCESS"}])
      |> read()
      |> woken_once("t1", context.watched)

    assert context.wake["text"] =~ "All checks passed."
    context
  end

  # The head commit of `context.watched` as GitHub gives it: its rollup's state (nil for
  # none) and the check suites of its workflow runs, or nil for suites it could not read.
  defp head_checks(context, rollup, suites) do
    {context, at} = tick(context)

    nodes =
      for {status, conclusion} <- suites || [],
          do: %{
            "app" => %{"slug" => "github-actions"},
            "status" => status,
            "conclusion" => conclusion
          }

    contexts =
      for {state, name} <- [{rollup, "lint"}],
          state != nil,
          do: %{"__typename" => "StatusContext", "context" => name, "state" => state}

    commit = %{
      "statusCheckRollup" => rollup && %{"state" => rollup, "contexts" => %{"nodes" => contexts}},
      "checkSuites" => suites && %{"nodes" => nodes}
    }

    context
    |> update_in(
      [:prs, context.watched],
      &Map.merge(&1, %{"updatedAt" => at, "commits" => %{"nodes" => [%{"commit" => commit}]}})
    )
    |> serve()
  end

  # --- a GitLab merge request ----------------------------------------------------------

  step "a thread is watching an open GitLab merge request whose state and checks have not changed",
       context do
    watch_gitlab(context)
  end

  step "a thread is watching an open GitLab merge request whose head SHA and CI checks stay unchanged",
       context do
    watch_gitlab(context)
  end

  step "the watcher polls the merge request", context do
    asked = length(gitlab_reads(context))
    context = read(context)
    Map.put(context, :polled, Enum.drop(gitlab_reads(context), asked))
  end

  # The way back: what the fingerprint covers changes, and the merge request is read whole.
  step "it checks a single-query GraphQL fingerprint first and skips the full multi-call read when nothing changed",
       context do
    assert [_ | _] = context.polled
    assert Enum.all?(context.polled, &(&1 =~ "diffHeadSha"))

    asked = length(gitlab_reads(context))
    context = context |> gitlab_answers("Retitled") |> read()
    [first | rest] = Enum.drop(gitlab_reads(context), asked)
    assert first =~ "diffHeadSha"
    assert Enum.any?(rest, &(&1 =~ @gitlab_mr))
    assert [%{"title" => "Retitled"}] = gitlab_snapshots(context)
    context
  end

  step "GitLab begins reporting that the merge request requires a rebase", context do
    [before] = gitlab_snapshots(context)

    context
    |> gitlab_answers("MR 12", "opened", "need_rebase")
    |> read()
    |> Map.put(:before, before)
  end

  step "the watch detects the change and wakes the thread with the rebase-required update",
       context do
    [now] = gitlab_snapshots(context)
    same = &Map.take(&1, ~w(headSha checksState))
    assert same.(now) == same.(context.before)

    context = woken_once(context, "t1", "acme/app!12")
    assert context.wake["text"] =~ "It needs a rebase onto its base branch"
    context = read(context)
    assert wakes(context, "t1") == []
    context
  end

  defp watch_gitlab(context) do
    pr = "acme/app!12"

    context
    |> away(pr)
    |> Map.update(:away, [pr], &[pr | &1])
    |> link("t1", pr)
    |> read()
    |> tap(&assert(wakes(&1, "t1") == []))
  end

  defp gitlab_snapshots(context),
    do: for(%{"host" => "gitlab.com"} = link <- links(context, "t1"), do: link["snapshot"])

  # What GitLab was asked so far, oldest first; `glab config` is answered on this machine.
  defp gitlab_reads(context) do
    for %{"cmd" => "glab", "args" => ["api" | _] = args} <- World.cli_calls(context),
        do: Enum.join(args, " ")
  end

  # --- every reply of a review thread --------------------------------------------------

  # GitHub makes each reply a review of its own, so the newest few of a pull request's
  # reviews hold the newest reply however long its thread is.
  step "an inline review thread has more than ten replies", context do
    context =
      if context[:threads]["t1"],
        do: context,
        else: World.named_thread(hosted(context), "t1", "api")

    pr = "acme/api#7"
    context = context |> open(pr) |> link("t1", pr) |> read()

    context =
      Enum.reduce(1..12, context, fn _, context -> review_reply(context, pr) end)
      |> read()
      |> woken_once("t1", pr)

    Map.put(context, :watched, pr)
  end

  step "the watch looks for new remarks", context do
    context |> review_reply(context.watched) |> read()
  end

  step "replies on later pages count too, and a failed page holds the watermark", context do
    pr = context.watched
    context = woken_once(context, "t1", pr)
    assert context.wake["text"] =~ "New review from member-1"
    [%{"heard" => heard}] = links(context, "t1")

    unread =
      context |> review_reply(pr) |> put_in([:prs, pr, "commentsUnreadable"], true) |> serve()

    unread = read(unread)
    assert wakes(unread, "t1") == []
    assert [%{"heard" => ^heard}] = links(unread, "t1")

    unread
    |> update_in([:prs, pr], &Map.delete(&1, "commentsUnreadable"))
    |> serve()
    |> read()
    |> woken_once("t1", pr)
  end

  # A member's reply in an inline thread, on the page of the last ten reviews GitHub gives.
  defp review_reply(context, pr) do
    {context, at} = tick(context)

    context
    |> update_in([:prs, pr], fn state ->
      state
      |> Map.put("updatedAt", at)
      |> review(at, "COMMENTED", "member-1", "User", "MEMBER")
      |> update_in(["reviews", "nodes"], &Enum.take(&1, -10))
    end)
    |> serve()
  end

  # --- a wake that went stale while the thread worked ---------------------------------

  # HAL-C2 composes a wake when the thread is free, from what the links say then: the
  # news waits on the link (unheard) behind the running turn, which the fake Codex
  # keeps going, rather than as a message in the queue (upstream #21239).
  step ~r/^a wake about "(?<pr>[^"]+)" is queued behind the running turn of "(?<thread>[^"]+)"$/,
       %{args: [pr, thread]} = context do
    context = context |> open(pr) |> link(thread, pr) |> read()
    assert wakes(context, thread) == []

    context =
      context
      |> World.providers()
      |> World.patch_thread(thread, %{
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "providerInstanceId" => "codex"
      })
      |> World.running_turn(thread)

    context =
      context
      |> Map.put(:working, [context.running])
      |> change(pr, "its checks start failing")
      |> read()

    assert wakes(context, thread) == []
    assert untold?(context, thread, pr)
    Map.put(context, :thread, thread)
  end

  step "{string} is queued after it", %{args: [text]} = context do
    context = World.queue_message(context, context.thread, text)
    [later] = context.queued
    Map.merge(context, %{working: context.working ++ [later], later: later})
  end

  step ~r/^(?<change>.+) before the running turn ends$/, %{args: [change]} = context do
    url = fn pr ->
      {repository, number} = parse(pr)
      "https://github.com/#{repository}/pull/#{number}"
    end

    case Regex.run(
           ~r/^(?:the user stops watching "(.+)"|"(.+)" is unlinked from "(.+)"|a new commit is pushed to "(.+)")$/,
           change
         ) do
      [_, pr] ->
        assert {:ok, %{"wasSubscribed" => true, "events" => []}} =
                 World.mcp_tool(context, context.thread, "unsubscribe_pull_request", %{
                   "url" => url.(pr)
                 })

        read(context)

      [_, "", pr, thread] ->
        assert {:ok, _} =
                 World.mcp_tool(context, thread, "unlink_pull_request", %{"url" => url.(pr)})

        read(context)

      [_, "", "", "", pr] ->
        {context, at} = tick(context)

        context
        |> update_in([:prs, pr], fn state ->
          state
          |> Map.merge(%{"headRefOid" => "head-#{at}", "updatedAt" => at})
          |> put_in(["commits", "nodes"], [])
        end)
        |> serve()
        |> read()
    end
    |> tap(&assert(wakes(&1, &1.thread) == []))
  end

  # The running turn ends and the queue moves on; once it is done, the thread is free.
  step "the wake is dropped without reaching the agent", context do
    thread = context.thread
    World.complete_codex_turn(context, thread)

    for id <- context.working do
      World.await_thread(context, thread, &(&1.entities["run"][id]["status"] == "completed"))
    end

    context = context |> Map.delete(:working) |> check()
    assert wakes(context, thread) == []
    context = read(context)
    assert wakes(context, thread) == []
    context
  end

  step "{string} runs next", %{args: [_text]} = context do
    [first, next | _] =
      context |> World.entities(context.thread, "run") |> Enum.sort_by(& &1["ordinal"])

    assert first["id"] == context.running
    assert next["id"] == context.later
    assert next["status"] == "completed"
    context
  end

  # --- a closed pull request, and a watch that ends -----------------------------------

  step ~r/^"(?<pr>[^"]+)" was closed and its activity cannot be read$/,
       %{args: [pr]} = context do
    context
    |> change(pr, "it is closed without merging")
    |> put_in([:prs, pr, "commentsUnreadable"], true)
    |> serve()
  end

  step "the watch reads {string}", context do
    read(context)
  end

  # The close is told once; what a read cannot see of a closed pull request wakes
  # nothing after it.
  step "the watch ends as closed", context do
    [pr] = for {pr, %{"state" => "CLOSED"}} <- context.prs, do: pr
    context = woken_once(context, "t1", pr)
    assert context.wake["text"] =~ "It was closed without merging."
    assert context.wake["notification"]["outcome"] == "cancelled"
    assert [%{"snapshot" => %{"state" => "closed"}}] = links(context, "t1")

    context = context |> change(pr, "the owner comments") |> read()
    assert wakes(context, "t1") == []
    context
  end

  # The only watch that gives up is one the host keeps refusing: its message sends the
  # agent back to it only if it is still open (upstream #27953).
  step "a watch that gives up tells the agent to watch again only a pull request that is still open",
       context do
    context = context |> open("acme/app#13") |> link("t1", "acme/app#13") |> read()
    assert wakes(context, "t1") == []
    context = refuse(context, "acme/app#13")
    context = woken_once(context, "t1", "acme/app#13")

    assert context.wake["text"] =~
             "acme/app#13 stays linked, but no longer watched: call subscribe_pull_request " <>
               "on it again only if it is still open."

    refute context.wake["text"] =~ "do not link, watch or list it again"
    context
  end

  step ~r/^the host refuses access to "(?<pr>[^"]+)" read after read$/,
       %{args: [pr]} = context do
    refuse(context, pr)
  end

  # Linking reads it at once and each sweep reads it after, as one never read, until the
  # eighth refusal in a row ends its watch; none of those reads wakes anything, nor
  # gives the link a snapshot.
  step ~r/^"(?<thread>[^"]+)" links "(?<pr>[^"]+)", which the host refuses from its first read on$/,
       %{args: [thread, pr]} = context do
    context = context |> open(pr) |> put_in([:prs, pr, "accessRefused"], true) |> serve()
    context = link(context, thread, pr)
    flush(context)

    ended? = fn ->
      link = Enum.find(links(context, thread), &(name(&1) == pr))
      assert link["snapshot"] == nil
      link["accessRefused"] != nil
    end

    swept =
      Enum.take_while(1..8, fn _ -> not ended?.() and :ok == HalC2.PullRequests.Sync.sweep() end)

    assert ended?.(), "still watched after #{length(swept)} sweeps"
    assert wakes(context, thread) == []
    check(context)
  end

  # Ended: the link is marked refused, its snapshot (if it was ever read) kept as it was,
  # and news on the host wakes nothing, as the sweep no longer reads it.
  step ~r/^the watch of "(?<pr>[^"]+)" ends$/, %{args: [pr]} = context do
    assert [%{"accessRefused" => at, "snapshot" => snapshot}] =
             Enum.filter(links(context, "t1"), &(name(&1) == pr))

    assert is_binary(at)
    told = wakes(context, "t1")

    context = refused(context, pr, false)

    for _ <- 1..2, do: :ok = HalC2.PullRequests.Sync.sweep()
    context = check(context)
    assert wakes(context, "t1") == told

    assert [%{"accessRefused" => ^at, "snapshot" => ^snapshot}] =
             Enum.filter(links(context, "t1"), &(name(&1) == pr))

    context
  end

  step "the agent of {string} is told the watch stopped because the host refused access",
       %{args: [thread]} = context do
    [%{"notification" => %{"source" => %{"pullRequests" => [key]}}}] = wakes(context, thread)
    away = List.wrap(context[:away])
    [pr] = for pr <- Map.keys(context.prs) ++ away, key_of(pr) == key, do: pr
    context = woken_once(context, thread, pr)

    assert context.wake["text"] =~
             "The host kept refusing access to it, so it is no longer watched."

    assert context.wake["text"] =~
             "call subscribe_pull_request on it again only if it is still open"

    assert context.wake["notification"]["summary"] == "#{pr}: stopped watching, access refused"

    context
  end

  # --- the ends of a watch ------------------------------------------------------------

  step "a watched pull request", context do
    context |> watching("t1", "acme/shop#42") |> Map.put(:ended, %{})
  end

  # One pull request for each end, all watched by "t1", which does not settle while some are
  # open. The refused one is last: `read/1` asks for it by name, which watches it again.
  step "it merges or closes, is unwatched, brings ten comment-only wakes in a row, or cannot be read eight times in a row",
       context do
    context =
      for n <- 43..46, pr = "acme/shop##{n}", reduce: context do
        context -> context |> open(pr) |> link("t1", pr) |> read()
      end

    assert wakes(context, "t1") == []

    context =
      context
      |> change("acme/shop#43", "it is merged")
      |> read()
      |> ended("acme/shop#43", "It was merged.")
      |> change("acme/shop#44", "it is closed without merging")
      |> read()
      |> ended("acme/shop#44", "It was closed without merging.")

    # The agent that asks for it is told by the tool's answer.
    assert {:ok, %{"wasSubscribed" => true, "events" => []}} =
             World.mcp_tool(context, "t1", "unsubscribe_pull_request", %{
               "url" => url("acme/shop#46")
             })

    context =
      for _ <- 1..9, reduce: context do
        context ->
          context = context |> change("acme/shop#42", "the owner comments") |> read()
          context = woken_once(context, "t1", "acme/shop#42")
          assert context.wake["text"] =~ "acme/shop#42 stays linked and watched"
          context
      end

    context
    |> change("acme/shop#42", "the owner comments")
    |> read()
    |> ended(
      "acme/shop#42",
      "HAL-C2 stopped watching it: its last 10 messages in a row brought nothing but comments."
    )
    |> refuse("acme/shop#45")
    |> ended("acme/shop#45", "The host kept refusing access to it, so it is no longer watched.")
  end

  step "watching stops and the agent is told why", context do
    for {pr, {why, text}} <- context.ended do
      assert text =~ why
      assert text =~ "#{pr} stays linked, but no longer watched"
      refute text =~ "linked and watched"
    end

    assert map_size(context.ended) == 4

    # The refused one is no longer read, though the host would answer again.
    context =
      context |> refused("acme/shop#45", false) |> change("acme/shop#45", "the owner comments")

    for _ <- 1..2, do: :ok = HalC2.PullRequests.Sync.sweep()
    context = check(context)
    assert wakes(context, "t1") == [], "still watching acme/shop#45"

    # The rest are read, and what comes next of them wakes nothing.
    for pr <- ~w(acme/shop#42 acme/shop#43 acme/shop#44 acme/shop#46),
        reduce: update_in(context.prs, &Map.delete(&1, "acme/shop#45")) do
      context ->
        context = context |> change(pr, "the owner comments") |> read()

        assert %{"snapshot" => %{"activity" => %{"at" => at}}} =
                 Enum.find(links(context, "t1"), &(name(&1) == pr))

        assert at == context.prs[pr]["updatedAt"], "the comment on #{pr} was not read"
        assert wakes(context, "t1") == [], "still watching #{pr}"
        context
    end
  end

  # The one wake since the last says why the watch of `pr` ended.
  defp ended(context, pr, why) do
    context = woken_once(context, "t1", pr)
    put_in(context, [:ended, pr], {why, context.wake["text"]})
  end

  # --- several pull requests in one pass ----------------------------------------------

  # Two more pull requests beside "acme/app#12", and a host slow to say each one's
  # stack, so one pass writes them further apart than a sidebar row waits (upstream
  # #35109).
  step "a thread watches three pull requests that all change in the same sync pass", context do
    context =
      Enum.reduce(~w(acme/app#13 acme/app#14), context, fn pr, context ->
        context |> open(pr) |> link("t1", pr)
      end)
      |> read()

    assert wakes(context, "t1") == []

    context
    |> World.cli_rules(%{
      "args" => ["stacks?pull_request="],
      "stdout" => [],
      "sleep" => 0.4,
      "slow" => true
    })
    |> serve()
    |> Map.put(:three, ~w(acme/app#12 acme/app#13 acme/app#14))
  end

  step "the watch pass runs while the thread is idle or busy", context do
    idle =
      context
      |> fail_all(context.three)
      |> read()
      |> woken_once("t1", "acme/app#12")

    context = pass_all(idle, context.three)
    busy = busy_pass(context, context.three, fn context -> context end)

    # The host is quick again: the passes after these are not about how far apart it answers.
    rules = context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["slow"])
    File.write!(context.cli.rules, JSON.encode!(rules))
    Map.put(busy, :combined, [idle.wake, busy.wake])
  end

  step "the thread receives a single combined wake covering all three pull requests", context do
    for wake <- context.combined do
      assert Enum.sort(wake["notification"]["source"]["pullRequests"]) ==
               Enum.sort(Enum.map(context.three, &key_of/1))

      for pr <- context.three, do: assert(wake["text"] =~ "Pull request #{pr} ")
    end

    context
  end

  step "if one of those pull requests is unwatched, closed, merged or moves to a new head before a queued combined wake runs, the delivered wake is rebuilt with only the remaining current pull requests",
       context do
    [a, b, c] = context.three

    # A new head without checks yet: its failure was the old head's.
    context = context |> pass_all(context.three) |> busy_pass(context.three, &new_head(&1, a))
    assert told(context) == %{b => :failing, c => :failing}

    # Unwatched, then watched again for what follows.
    context =
      context
      |> pass_all(context.three)
      |> busy_pass(context.three, fn context ->
        assert {:ok, %{"events" => []}} =
                 World.mcp_tool(context, "t1", "unsubscribe_pull_request", %{"url" => url(b)})

        read(context)
      end)

    assert told(context) == %{a => :failing, c => :failing}

    assert {:ok, _} =
             World.mcp_tool(context, "t1", "subscribe_pull_request", %{"url" => url(b)})

    # Closed and merged: told as what they are now, without the failure that went before.
    context =
      context
      |> pass_all(context.three)
      |> busy_pass(context.three, &(&1 |> change(c, "it is closed without merging") |> read()))

    assert told(context) == %{a => :failing, b => :failing, c => :closed}

    context =
      context
      |> pass_all([a, b])
      |> busy_pass([a, b], &(&1 |> change(a, "it is merged") |> read()))

    assert told(context) == %{a => :merged, b => :failing}
    context
  end

  step "if all of them have become stale before promotion, the queued wake is cancelled",
       context do
    three = ~w(acme/app#15 acme/app#16 acme/app#17)

    context =
      Enum.reduce(three, context, fn pr, context -> context |> open(pr) |> link("t1", pr) end)
      |> read()

    assert wakes(context, "t1") == []
    [a, b, c] = three
    context = World.add_run(context, "t1", "running")
    [run] = context |> World.entities("t1", "run") |> Enum.filter(&(&1["status"] == "running"))
    context = context |> Map.put(:working, run["id"]) |> fail_all(three) |> read()
    assert wakes(context, "t1") == []

    assert {:ok, _} =
             World.mcp_tool(context, "t1", "unsubscribe_pull_request", %{"url" => url(a)})

    assert {:ok, _} = World.mcp_tool(context, "t1", "unlink_pull_request", %{"url" => url(b)})
    context = context |> new_head(c) |> end_turn()
    assert wakes(context, "t1") == []
    context
  end

  # --- checks that were seen ----------------------------------------------------------

  step "a thread watches a GitHub pull request whose checks were seen running on its latest commit",
       context do
    context = context |> change("acme/app#12", "its checks start running") |> read()
    assert wakes(context, "t1") == []

    assert [%{"snapshot" => %{"checksState" => "pending", "headSha" => "head-0"} = snapshot}] =
             links(context, "t1")

    assert snapshot["checksSeenHead"] == "head-0"
    context
  end

  # GitHub lists no check on the head it listed running ones on; the wait for checks is
  # put 16 minutes back, as an earlier sync would have written it.
  step "no check is listed for more than 15 minutes", context do
    context =
      context
      |> put_in([:prs, "acme/app#12", "commits", "nodes"], [])
      |> serve()
      |> read()

    [link] = links(context, "t1")

    context =
      World.command(context, %{
        "type" => "thread.pull-request-link.sync",
        "threadId" => World.thread_id(context, "t1"),
        "host" => "github.com",
        "repository" => link["repository"],
        "number" => link["number"],
        "snapshot" =>
          Map.put(link["snapshot"], "checksMissingSince", World.iso_from_now(-16 * 60_000)),
        "stack" => link["stack"]
      })

    assert {:ok, _} = context.reply
    read(context)
  end

  step "the thread is not told no checks have reported", context do
    refute Enum.any?(wakes(context, "t1"), &(&1["text"] =~ "No checks have reported")),
           "woken: #{inspect(Enum.map(wakes(context, "t1"), & &1["text"]))}"

    assert [%{"snapshot" => %{"noChecks" => nil}}] = links(context, "t1")
    context
  end

  # --- what a watch holds, and the Stop that ends it (upstream #33214) ----------------

  # Two ways for the last check to end, so two threads, each waiting on its own.
  step "the agent has finished and only its pull request watch is keeping the thread working",
       context do
    context =
      for {thread, pr} <- [{"t1", "acme/shop#42"}, {"t2", "acme/shop#43"}], reduce: context do
        context ->
          context
          |> watching(thread, pr)
          |> change(pr, "its checks start running")
          |> World.add_run(thread, "completed")
      end

    context = read(context)
    assert_waits(context, "t1", [42])
    assert_waits(context, "t2", [43])
    {seen, []} = alerts(context, %{})
    Map.put(context, :alerts_seen, seen)
  end

  step "the last check finishes or needs human approval", context do
    context
    |> change("acme/shop#42", "its checks pass without having failed")
    |> change("acme/shop#43", "its last check waits for approval")
    |> read()
  end

  step "the thread returns to the inbox with a completion alert", context do
    assert_waits(context, "t1", [])
    assert_waits(context, "t2", [])
    {seen, due} = alerts(context, context.alerts_seen)

    assert Enum.sort(for(alert <- due, do: {alert.thread_id, alert.kind})) ==
             [{"t1", "completed"}, {"t2", "completed"}]

    assert {^seen, []} = alerts(context, seen)
    context
  end

  step "the watch can still wake the agent for comments or conflicts", context do
    assert wakes(context, "t1") ++ wakes(context, "t2") == []

    context
    |> change("acme/shop#42", "the owner comments")
    |> change("acme/shop#43", "it comes to conflict with its base branch")
    |> read()
    |> woken_once("t1", "acme/shop#42")
    |> woken_once("t2", "acme/shop#43")
  end

  # The read of the host has begun, and answers of the commit before, whose checks have
  # passed, only once `context.answer` is closed.
  step "the agent pushes a fix while an earlier check read is in flight", context do
    pr = "acme/shop#42"

    context =
      context
      |> World.running_turn("t1")
      |> then(&Map.put(&1, :working, &1.running))
      |> watching("t1", pr)
      |> change(pr, "its checks start running")
      |> read()

    fifo = Path.join(Mc.tmp_dir(context.mc, "slow-host"), "answer")
    {_, 0} = System.cmd("mkfifo", [fifo])

    ExUnit.Callbacks.on_exit(fn ->
      with {:ok, fd} <- File.open(fifo, [:read, :write, :raw]), do: File.close(fd)
    end)

    context = change(context, pr, "its checks pass without having failed")

    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "run" => "cat '#{fifo}' > /dev/null",
      "summaries" => context.prs,
      "slow" => true
    })

    flush(context)
    HalC2.PullRequests.Sync.request(%{"repository" => "acme/shop", "number" => 42})
    reading = Task.async(fn -> HalC2.PullRequests.Sync.sweep() end)
    # Opens once the host's end of it is open: the read is under way.
    {:ok, answer} = File.open(fifo, [:write, :raw])

    command = %{"type" => "commandExecution", "id" => "cmd-push", "command" => "git push"}

    for {method, item} <- [
          {"item/started", command},
          {"item/completed", Map.merge(command, %{"status" => "completed", "exitCode" => 0})}
        ],
        do: World.codex_notify(context, "t1", method, %{"item" => item})

    World.await_state(context, "t1", fn state ->
      state.entities["turn-item"]["turn-item:codex:cmd-push"]["status"] == "completed"
    end)

    Map.merge(context, %{answer: answer, reading: reading})
  end

  step "the old result arrives as the agent finishes", context do
    # Only the read in flight is slow: one after it is answered at once.
    rules = context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["slow"])
    File.write!(context.cli.rules, JSON.encode!(rules))
    File.close(context.answer)
    :ok = Task.await(context.reading, :infinity)
    assert [%{"snapshot" => %{"headSha" => "head-0"} = old}] = links(context, "t1")
    assert old["checksState"] == "passing"
    World.complete_codex_turn(context, "t1")
    World.await_latest_run(context, "t1", "completed")
    Map.delete(context, :working)
  end

  step "the thread keeps waiting for checks on the new head", context do
    pr = "acme/shop#42"
    flush(context)
    assert_waits(context, "t1", [42])

    # A read begun before the push, or right after it, may be of the commit before.
    context = context |> pushed("t1", 1) |> read()
    assert_waits(context, "t1", [42])

    # One a while after it shows the new head, first before its checks are listed.
    context = context |> pushed("t1", -1) |> new_head(pr)

    assert [%{"snapshot" => %{"headSha" => "head-" <> _ = head} = new} = link] =
             links(context, "t1")

    assert head != "head-0" and new["checksState"] == nil and link["pushedAt"] == nil
    assert_waits(context, "t1", [42])
    context = context |> change(pr, "its checks start running") |> read()
    assert_waits(context, "t1", [42])
    context = context |> change(pr, "its checks pass without having failed") |> read()
    assert_waits(context, "t1", [])
    context
  end

  # "t1" works on, with a task whose subagent works on too and one whose subagent is done,
  # each of the three with a pull request of its own.
  step "a thread with delegated tasks still running and a pull request watch", context do
    context =
      context
      |> World.running_turn("t1")
      |> then(&Map.put(&1, :working, [&1.running]))
      |> watching("t1", "acme/shop#42")
      |> delegated("child", "acme/shop#43")
      |> delegated("finished", "acme/shop#44")
      |> World.complete_codex_turn("finished")

    World.await_state(context, "t1", fn state ->
      StreamState.get(state, "subagent")[context.tasks["finished"]]["status"] == "completed"
    end)

    Map.put(context, :thread, "t1")
  end

  step "the delegated tasks stop and their watches end", context do
    assert {:ok, _} = context.reply
    context = context |> Map.delete(:working) |> await_turns()
    task = context.tasks["child"]

    World.await_state(context, "t1", fn state ->
      StreamState.get(state, "subagent")[task]["status"] == "cancelled"
    end)

    assert World.await_latest_run(context, "child", "interrupted")
    context = context |> Map.put(:runs, run_ids(context)) |> news_for_all()
    assert run_ids(context) == context.runs
    assert Enum.flat_map(~w(t1 child finished), &wakes(context, &1)) == []
    context
  end

  step "no watch wake starts another turn on the stopped thread", context do
    for change <- ["the owner comments", "it comes to conflict with its base branch"],
        reduce: context do
      context ->
        context = context |> change("acme/shop#42", change) |> read()
        assert run_ids(context) == context.runs
        assert_waits(context, "t1", [])
        context
    end
  end

  step "cancelling a finished task also ends the watches its thread left", context do
    World.mcp_tool(context, "t1", "task_cancel", %{"taskId" => context.tasks["finished"]})
    # Its pull request passed to the thread that delegated it, which is stopped.
    assert Links.visible(links(context, "finished")) == []
    context = context |> change("acme/shop#44", "the owner comments") |> read()
    assert run_ids(context) == context.runs
    assert Enum.flat_map(~w(t1 child finished), &wakes(context, &1)) == []
    context
  end

  # --- a host's rate limit ------------------------------------------------------------

  @rate_limited %{
    "args" => ["api graphql"],
    "stderr" => "GraphQL: API rate limit exceeded for user ID 7.\n",
    "exit" => 1,
    "slow" => true
  }

  step "a watched pull request whose host refuses reads until a reset time", context do
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, 1, System.system_time(:millisecond))
    World.put_app_env(:github_clock, fn -> :atomics.get(ref, 1) end)

    context
    |> Map.put(:github_time, ref)
    |> watching("t1", "acme/shop#42")
    |> rate_limited()
  end

  # Ten sweeps come due before the reset, the last of them a second ahead of it.
  step "the watch comes due before the reset", context do
    :atomics.put(context.github_time, 1, context.reset - 1_000)
    asked = length(World.cli_calls(context))
    for _ <- 1..10, do: :ok = HalC2.PullRequests.Sync.sweep()
    Map.put(context, :asked, length(World.cli_calls(context)) - asked)
  end

  step "no read is made and the watch carries on", context do
    assert context.asked == 0
    context = check(context)
    assert wakes(context, "t1") == []
    assert [%{"snapshot" => %{"state" => "open"}} = link] = links(context, "t1")
    assert link["accessRefused"] == nil

    # The news that waited behind the reset is told once the host answers again.
    context |> reset() |> read() |> woken_once("t1", "acme/shop#42")
  end

  # Ten more reads held back by a limit, then refused ones: it takes all eight of them.
  step "reads that fail for another reason are the only ones that count toward giving up",
       context do
    context = rate_limited(context)
    for _ <- 1..10, do: :ok = HalC2.PullRequests.Sync.sweep()
    context = context |> reset() |> refuse("acme/shop#42")
    assert [%{"accessRefused" => refused}] = links(context, "t1")
    assert refused != nil
    woken_once(context, "t1", "acme/shop#42")
  end

  # GitHub turns every read away until ten minutes from now, with news waiting; the read
  # that learns it is made here.
  defp rate_limited(context) do
    reset = div(:atomics.get(context.github_time, 1), 1_000) + 600
    budget = &%{"limit" => 5000, "remaining" => &1, "reset" => reset}

    context =
      context
      |> change("acme/shop#42", "the owner comments")
      |> World.cli_rules([
        @rate_limited,
        %{
          "args" => ["api rate_limit"],
          "stdout" => %{"resources" => %{"graphql" => budget.(0), "core" => budget.(4999)}},
          "slow" => true
        }
      ])

    before = length(World.cli_calls(context, "api graphql"))
    :ok = HalC2.PullRequests.Sync.sweep()
    assert length(World.cli_calls(context, "api graphql")) == before + 1
    Map.put(context, :reset, reset * 1_000)
  end

  # The reset passes and GitHub answers again.
  defp reset(context) do
    :atomics.put(context.github_time, 1, context.reset + 1_000)
    rules = context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["slow"])
    File.write!(context.cli.rules, JSON.encode!(rules))
    context
  end

  # --- what a read asks of the host -----------------------------------------------------

  # The merge commit's list of files alone is larger than the MC takes from a host
  # (`HalC2.SourceControl.Http`, 8 MB).
  step "a watched Forgejo pull request with a merge commit that touches thousands of files",
       context do
    files = for n <- 1..60_000, do: %{"filename" => String.duplicate("d/", 70) <> "#{n}.ex"}
    commits = [%{"sha" => "f00d", "files" => files}]
    assert byte_size(JSON.encode!(commits)) > 8 * 1024 * 1024

    Mc.ensure(HalC2.Settings)
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    Mc.ensure(HalC2.PullRequests.Wakes)

    context =
      context
      |> Map.merge(%{prs: %{}, heard: MapSet.new(), clock: 0})
      |> forge(nil, %{"/api/v1/repos/acme/forge/pulls/7/commits" => {200, commits}})
      |> World.named_thread("fj", "forge")
      |> link("fj", "acme/forge#7")
      |> read()

    assert %{"snapshot" => %{"title" => "Forge it"}} = forge_link(context)
    context
  end

  step "the watch comes due", context do
    Agent.update(context.forge, &%{&1 | title: "Retitled"})
    asked = length(HalC2.Test.FakeHttp.requests(context.forgejo))
    :ok = HalC2.PullRequests.Sync.sweep()
    Map.put(context, :asked, Enum.drop(HalC2.Test.FakeHttp.requests(context.forgejo), asked))
  end

  step "the pull request is read", context do
    assert "/api/v1/repos/acme/forge/pulls/7" in Enum.map(context.asked, & &1["path"])
    assert %{"snapshot" => %{"title" => "Retitled"}} = forge_link(context)
    context
  end

  # Nothing asks for the commits, and the watch goes on past the reads that would end it.
  step "the watch does not fail because the host's answer was too large", context do
    refute Enum.any?(context.asked, &(&1["path"] =~ "/pulls/7/commits"))
    for _ <- 1..8, do: :ok = HalC2.PullRequests.Sync.sweep()
    assert forge_link(context)["accessRefused"] == nil
    context = report(context, [{"ci/build", "failure"}])
    assert [_] = wakes(context, "fj")
    context
  end

  step "two threads in one project watch the same pull request", context do
    context = context |> watching("t1", "acme/shop#42") |> World.named_thread("t2", "acme/shop")
    context = context |> link("t2", "acme/shop#42") |> read()
    change(context, "acme/shop#42", "its checks start failing")
  end

  step "the watches are checked", context do
    asked = length(summary_reads(context))
    :ok = HalC2.PullRequests.Sync.sweep()
    context |> check() |> Map.put(:asked, Enum.drop(summary_reads(context), asked))
  end

  step "the pull request is read once for both", context do
    assert [read] = context.asked
    assert [_] = Regex.scan(~r/pullRequest\(number: 42\)/, read["stdin"])
    context |> woken_once("t1", "acme/shop#42") |> woken_once("t2", "acme/shop#42")
  end

  # The batched questions the MC asked GitHub about its linked pull requests.
  defp summary_reads(context),
    do:
      context
      |> World.cli_calls("api graphql")
      |> Enum.filter(&(&1["stdin"] =~ "PullRequestSummaries"))

  step "a watched open GitHub pull request is mergeable", context do
    context = watching(context, "t1", "acme/shop#42")
    assert [%{"snapshot" => %{"mergeability" => "mergeable"}}] = links(context, "t1")
    context
  end

  step "GitHub reports its mergeability as unknown and then mergeable again, and the pull request was not updated",
       context do
    id = World.thread_id(context, "t1")
    before = HalC2.Streams.sequence(id)

    seen =
      for says <- ~w(UNKNOWN MERGEABLE) do
        context |> put_in([:prs, "acme/shop#42", "mergeable"], says) |> serve() |> read()
        [link] = links(context, "t1")
        link["snapshot"]["mergeability"]
      end

    Map.merge(context, %{seen: seen, recorded: HalC2.Streams.sequence(id) - before})
  end

  step "the pull request is still shown as mergeable", context do
    assert context.seen == ~w(mergeable mergeable)
    context
  end

  step "no change to it is recorded", context do
    assert context.recorded == 0
    assert wakes(context, "t1") == []
    context
  end

  # --- an edited comment ----------------------------------------------------------------

  step "a watched pull request with a bot's summary comment the agent has already seen",
       context do
    context
    |> watching("t1", "acme/shop#42")
    |> change("acme/shop#42", "CodeRabbit comments")
    |> read()
    |> woken_once("t1", "acme/shop#42")
  end

  step "the bot edits that comment, which keeps its id and creation time", context do
    kept = fn context ->
      for node <- context.prs["acme/shop#42"]["comments"]["nodes"],
          do: Map.take(node, ~w(id createdAt))
    end

    edited = change(context, "acme/shop#42", "CodeRabbit edits its summary comment")
    assert [_] = kept.(edited)
    assert kept.(edited) == kept.(context)
    read(edited)
  end

  step "the agent is woken once for the edit", context do
    context = context |> woken_once("t1", "acme/shop#42") |> read()
    assert wakes(context, "t1") == []
    context
  end

  step "a reaction on the comment wakes nothing", context do
    context = context |> change("acme/shop#42", "someone reacts to the comment") |> read()
    assert wakes(context, "t1") == []
    context
  end

  # --- a thread put away ----------------------------------------------------------------

  step "a thread watching a pull request", context do
    context =
      context
      |> watching("t1", "acme/shop#42")
      |> World.add_run("t1", "completed", World.iso_from_now(-World.days(4)))
      |> change("acme/shop#42", "its checks start running")
      |> read()

    assert_waits(context, "t1", [42])
    Map.merge(context, %{thread: "t1", runs: run_ids(context)})
  end

  step "the thread is settled by the user", context do
    assert {:ok, _} = command(context, "thread.settle")
    context
  end

  # Checks still running keep a thread from settling by itself, so they finish first.
  step "the thread is settled automatically", context do
    context = context |> change("acme/shop#42", "its checks pass without having failed") |> read()
    Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "sidebarAutoSettleAfterDays", 3), version)

    at = World.iso_from_now(-World.days(4))

    context =
      context
      |> World.patch_thread("t1", %{"createdAt" => at})
      |> World.add_message("t1", "user", "Ship it", at)

    flush(context)
    :ok = HalC2.Orchestration.Settlement.sweep()

    World.await_row(World.thread_id(context, "t1"), &(&1["settledOverride"] == "settled"))
    context
  end

  step "every watch stops and the pull request links stay", context do
    context = context |> change("acme/shop#42", "its checks start running") |> read()
    assert_waits(context, "t1", [])
    context = news_for_all(context)
    assert wakes(context, "t1") == []
    assert run_ids(context) == context.runs
    assert [%{"number" => 42}] = Links.visible(links(context, "t1"))
    context
  end

  # A pull request the agent asks to watch meanwhile is linked and nothing more; its news
  # is told from when the thread is back.
  step "no new watch can start until the thread is brought back", context do
    context = open(context, "acme/shop#43")

    World.mcp_tool(context, "t1", "subscribe_pull_request", %{"url" => url("acme/shop#43")})
    context = context |> read() |> change("acme/shop#43", "its checks start running") |> read()
    assert_waits(context, "t1", [])
    context = context |> change("acme/shop#43", "the owner comments") |> read()
    assert wakes(context, "t1") == []
    row = World.thread(context, "t1")
    assert row["archivedAt"] != nil or row["settledAt"] != nil

    back = if row["archivedAt"], do: "thread.unarchive", else: "thread.unsettle"
    assert {:ok, _} = command(context, back)
    context = read(context)

    context =
      update_in(
        context.heard,
        &MapSet.union(&1, MapSet.new(wakes(context, "t1"), fn w -> w["id"] end))
      )

    assert_waits(context, "t1", [43])
    context = context |> change("acme/shop#43", "its checks start failing") |> read()
    woken_once(context, "t1", "acme/shop#43")
  end

  defp command(context, type) do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => type,
        "commandId" => "steps:#{type}:#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, "t1"),
        "reason" => "user"
      })

    flush(context)
    reply
  end

  # --- a new subagent -------------------------------------------------------------------

  step "a parent thread linked to pull request {int}", %{args: [number]} = context do
    context
    |> World.running_turn("t1")
    |> then(&Map.put(&1, :working, [&1.running]))
    |> watching("t1", "acme/shop##{number}")
  end

  step "it delegates a task", context do
    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(context, "t1", "delegate_task", %{
               "mode" => "async",
               "title" => "child",
               "task" => "wait for it"
             })

    child = StreamState.get(World.state(context, "t1"), "subagent")[task]["childThreadId"]
    context = put_in(context, [:threads, "child"], child)
    run = World.await_latest_run(context, "child", "running")
    context |> Map.update!(:working, &[run["id"] | &1]) |> read()
  end

  step "the child thread starts with no pull request links", context do
    assert [%{"number" => 123}] = links(context, "t1")
    assert links(context, "child") == []
    {_, row} = HalC2.Shell.row(node(), World.thread_id(context, "child"))
    assert (row["pullRequests"] || []) == []
    assert row["linkedPullRequest"] == nil
    context
  end

  # --- a host whose command is missing --------------------------------------------------

  step "the MC has no glab command", context do
    World.put_app_env(:glab_command, Path.join(context.cli.bin, "no-glab-here"))
    context
  end

  step "an agent asks to watch a GitLab merge request", context do
    context = World.named_thread(context, "t1", "acme/shop")

    Map.put(
      context,
      :reply,
      World.mcp_tool(context, "t1", "subscribe_pull_request", %{
        "url" => "https://gitlab.com/acme/app/-/merge_requests/12"
      })
    )
  end

  step "the request names the missing command and saves no watch", context do
    assert {:error, "invalid_request", message} = context.reply
    assert message =~ "glab is not installed"
    assert links(context, "t1") == []
    context
  end

  # --- a host whose plugin is off ----------------------------------------------------

  # `features/plugins/git-hosts.feature`: "t1" is linked to pull request 42 and
  # subscribed to its news, the real host packages gating both.
  step ~r/^(?:a project whose repository is on GitHub|a thread linked to a pull request on GitHub)$/,
       context do
    context
    |> HalC2.Steps.Plugins.GitHosts.github_project()
    |> World.named_thread("t1", "shop")
    |> watching("t1", "acme/shop#42")
    |> subscribe("t1", url("acme/shop#42"), false)
  end

  step "its linked threads are not woken by pull request news", context do
    context |> change("acme/shop#42", "its checks start failing") |> read() |> not_woken()
  end

  step "its linked pull requests and subscriptions are still there", context do
    still_watched(context)
  end

  step "its link and subscription are still there", context do
    still_watched(context)
  end

  # Read while its agent works, so the news waits for the turn's end.
  step "the MC has read news of it the thread has not been told", context do
    context = World.add_run(context, "t1", "running")
    [run] = World.entities(context, "t1", "run")

    context =
      context
      |> Map.put(:working, run["id"])
      |> change("acme/shop#42", "its checks start failing")
      |> read()

    assert untold?(context, "t1", "acme/shop#42")
    not_woken(context)
  end

  step "the thread becomes idle", context do
    end_turn(context)
  end

  # Turning the plugin on is what tells it: nothing is read or swept for here, only what
  # the plugin host sent the wakes is waited for.
  step "the thread is woken with that news", context do
    _ = :sys.get_state(HalC2.PullRequests.Wakes)
    context = context |> await_turns() |> woken_once("t1", "acme/shop#42")
    assert context.wake["text"] =~ "Checks are failing."
    context
  end

  step "a thread and a pull request on GitHub", context do
    context
    |> HalC2.Steps.Plugins.GitHosts.github_project()
    |> World.named_thread("t1", "shop")
    |> hosted()
    |> open("acme/shop#42")
  end

  step "the agent links the pull request to the thread and subscribes to its news", context do
    assert links(context, "t1") == []

    assert {:ok, _} =
             World.mcp_tool(context, "t1", "link_pull_request", %{"url" => url("acme/shop#42")})

    context |> subscribe("t1", url("acme/shop#42"), false) |> read()
  end

  step "the pull request is linked and its news wakes the thread", context do
    context = still_watched(context)
    assert wakes(context, "t1") == []
    context = context |> change("acme/shop#42", "its checks start failing") |> read()
    context = woken_once(context, "t1", "acme/shop#42")
    assert context.wake["text"] =~ "Checks are failing."
    context
  end

  @doc "No pull request has woken `t1` that the scenario has not counted."
  def not_woken(context) do
    assert wakes(context, "t1") == []
    context
  end

  # As the thread shows the link and as its agent is told what it watches.
  defp still_watched(context) do
    assert ["acme/shop#42"] = context |> links("t1") |> Links.visible() |> Enum.map(&name/1)

    assert {:ok, %{"subscriptions" => [%{"url" => url}]}} =
             World.mcp_tool(context, "t1", "list_pull_request_subscriptions")

    assert url == url("acme/shop#42")
    context
  end

  # Thread `thread` of the background's project watches `pr`, which the MC has read once.
  defp watching(context, thread, pr) do
    context = hosted(context)

    context =
      if context[:threads][thread],
        do: context,
        else: World.named_thread(context, thread, "acme/shop")

    context |> open(pr) |> link(thread, pr) |> read()
  end

  # The services a watch needs run, and the fake host has no pull request yet. `clock` is
  # this file's own: another file's background may hold pull requests of its own (`prs`).
  defp hosted(%{clock: _} = context), do: context

  defp hosted(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    Mc.ensure(HalC2.PullRequests.Wakes)

    context
    |> Map.merge(%{prs: %{}, heard: MapSet.new(), clock: 0})
    |> World.cli_rules([%{"args" => ["stacks?pull_request="], "stdout" => []}])
  end

  # A task "t1" delegates to a subagent that works on, known as `name`, watching `pr`.
  defp delegated(context, name, pr) do
    {:ok, %{"taskId" => task}} =
      World.mcp_tool(context, "t1", "delegate_task", %{
        "mode" => "async",
        "title" => name,
        "task" => "wait for it"
      })

    child = StreamState.get(World.state(context, "t1"), "subagent")[task]["childThreadId"]

    context =
      context
      |> put_in([:threads, name], child)
      |> put_in([Access.key(:tasks, %{}), name], task)

    run = World.await_latest_run(context, name, "running")
    context |> Map.update!(:working, &[run["id"] | &1]) |> watching(name, pr)
  end

  # Every pull request's checks start failing, and the MC reads them.
  defp news_for_all(context),
    do:
      context.prs
      |> Map.keys()
      |> Enum.reduce(context, &change(&2, &1, "its checks start failing"))
      |> read()

  defp run_ids(context),
    do:
      Map.new(context.threads, fn {title, _} ->
        {title, context |> World.entities(title, "run") |> Enum.map(& &1["id"]) |> Enum.sort()}
      end)

  # The pull requests `thread`'s sidebar row waits on, by number; nothing else holds it.
  defp assert_waits(context, thread, numbers) do
    flush(context)
    {_, row} = HalC2.Shell.row(node(), World.thread_id(context, thread))

    assert for(task <- row["pendingBackgroundTasks"], do: task["description"]) ==
             for(number <- numbers, do: "Watching pull request ##{number}")
  end

  # The alerts now due, by every thread's sidebar row (`HalC2.Push.Alerts`).
  defp alerts(context, seen) do
    threads =
      for {_, id} <- Enum.sort(context.threads) do
        {_, row} = HalC2.Shell.row(node(), id)
        HalC2.Push.Alerts.thread("mc", row, "acme/shop")
      end

    HalC2.Push.Alerts.observe(seen, threads, 0)
  end

  # The agent's push was `minutes` from now: a read now began well before it, or after.
  defp pushed(context, thread, minutes) do
    at = World.iso_from_now(:timer.minutes(minutes))

    World.patch_thread(context, thread, %{
      "pullRequests" => for(link <- links(context, thread), do: Map.put(link, "pushedAt", at))
    })
  end

  # `thread`'s watch of `pr` once it heard the checks failed: what it waits for is their
  # passing again.
  defp watch_failing(context, thread, pr) do
    context
    |> change(pr, "its checks start failing")
    |> read()
    |> woken_once(thread, pr)
  end

  # Whether the host refuses `pr` from now on (`refused?`). When it answers again it
  # answers with news, which a watch still running would read.
  defp refused(context, pr, refused?) do
    case @away[pr] do
      nil when refused? ->
        context |> put_in([:prs, pr, "accessRefused"], true) |> serve()

      nil ->
        context
        |> update_in([:prs, pr], &Map.delete(&1, "accessRefused"))
        |> change(pr, "its checks pass")

      {"Forgejo", _, _} ->
        Agent.update(context.forge, &%{&1 | hidden: refused?, title: "Retitled"})
        context

      {"Bitbucket", _, _} ->
        bitbucket_answers(
          if(refused?,
            do: {403, %{"type" => "error", "error" => %{"message" => "Access denied."}}},
            else: bitbucket_pull("Retitled")
          )
        )

        context

      {"Azure DevOps", _, _} ->
        azure_answers(context, if(refused?, do: :refused, else: "Retitled"))

      {"GitLab", _, _} ->
        gitlab_answers(context, if(refused?, do: :refused, else: "Retitled"))
    end
  end

  # The host behind `pr` (`@away`) answering it as open.
  defp away(context, pr) do
    case @away[pr] do
      {"Forgejo", _, _} ->
        forge(context, nil)

      {"Bitbucket", _, _} ->
        context = HalC2.Steps.SourceControl.Shared.fake_bitbucket(context)
        bitbucket_answers(bitbucket_pull("PR 5"))
        context

      {"Azure DevOps", _, _} ->
        context = World.create_project(context, "shop")
        World.git!(World.project(context, "shop").root, ["remote", "add", "origin", @azure])
        context |> World.fake_cli(["az"]) |> azure_answers("PR 42")

      {"GitLab", _, _} ->
        context = World.create_project(context, "lab")

        World.git!(World.project(context, "lab").root, [
          "remote",
          "add",
          "origin",
          "https://gitlab.com/acme/app.git"
        ])

        context |> World.fake_cli(["glab"]) |> gitlab_answers("MR 12")
    end
  end

  # The fake `glab`'s answer for merge request 12 of the "lab" checkout: open under
  # `title` with no pipeline, or GitLab's 403 for a project this account may not read.
  defp gitlab_answers(context, :refused) do
    put_watch_rules(context, "glab", [
      %{
        "args" => ["api", @gitlab_mr],
        "exit" => 1,
        "stderr" => "glab: 403 Forbidden (HTTP 403)\n"
      }
    ])
  end

  defp gitlab_answers(context, :merged), do: gitlab_answers(context, "MR 12", "merged")
  defp gitlab_answers(context, title), do: gitlab_answers(context, title, "opened")

  defp gitlab_answers(context, title, state, merge_status \\ "mergeable") do
    at = World.iso_from_now(0)

    mr = %{
      "iid" => 12,
      "title" => title,
      "description" => "",
      "state" => state,
      "draft" => false,
      "source_branch" => "feature/12",
      "target_branch" => "main",
      "sha" => "head-12",
      "detailed_merge_status" => merge_status,
      "updated_at" => at,
      "web_url" => "https://gitlab.com/acme/app/-/merge_requests/12",
      "author" => %{"username" => "ann"},
      "head_pipeline" => nil
    }

    print = %{
      "state" => state,
      "updatedAt" => at,
      "diffHeadSha" => "head-12",
      "detailedMergeStatus" => String.upcase(merge_status),
      "conflicts" => false,
      "headPipeline" => nil
    }

    put_watch_rules(context, "glab", [
      %{"args" => ["config get token"], "stdout" => "glpat-fake\n"},
      %{
        "args" => ["api graphql", "diffHeadSha"],
        "stdout" => %{"data" => %{"project" => %{"mergeRequest" => print}}}
      },
      %{"args" => ["api", @gitlab_mr], "stdout" => mr}
    ])
  end

  defp bitbucket_answers(answer),
    do: HalC2.Steps.SourceControl.FakeBitbucket.put_pull_request("acme/shop", 5, answer)

  defp bitbucket_pull(title),
    do: %{
      "id" => 5,
      "title" => title,
      "state" => "OPEN",
      "draft" => false,
      "updated_on" => World.iso_from_now(0),
      "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/shop/pull-requests/5"}},
      "source" => %{"branch" => %{"name" => "feature/5"}, "commit" => %{"hash" => "abc123"}},
      "destination" => %{"branch" => %{"name" => "main"}}
    }

  # The fake `az`'s answers for pull request 42 of the "shop" checkout: open under
  # `title` with no policies, or refused as Azure DevOps refuses a repository this
  # account may not read.
  defp azure_answers(context, :refused) do
    put_watch_rules(context, "az", [
      %{
        "cmd" => "az",
        "args" => ["repos pr show", "--id 42"],
        "exit" => 1,
        "stderr" =>
          "ERROR: TF401019: The Git repository with name or identifier shop does not exist or you do not have permissions for the operation you are attempting.\n"
      }
    ])
  end

  defp azure_answers(context, title) do
    pr = %{
      "pullRequestId" => 42,
      "title" => title,
      "description" => "",
      "status" => "active",
      "isDraft" => false,
      "sourceRefName" => "refs/heads/feature/42",
      "targetRefName" => "refs/heads/main",
      "creationDate" => World.iso_from_now(0),
      "createdBy" => %{"uniqueName" => "monalisa@example.com", "displayName" => "Mona"},
      "reviewers" => [],
      "lastMergeSourceCommit" => %{"commitId" => "head-42"},
      "repository" => %{
        "id" => "shop-guid",
        "name" => "shop",
        "webUrl" => @azure,
        "project" => %{"id" => "project-guid", "name" => "shop"}
      },
      "_links" => %{"web" => %{"href" => "#{@azure}/pullrequest/42"}}
    }

    put_watch_rules(context, "az", [
      %{"cmd" => "az", "args" => ["repos pr show", "--id 42"], "stdout" => pr},
      %{"cmd" => "az", "args" => ["repos pr policy list", "--id 42"], "stdout" => []}
    ])
  end

  # Replaces the fake's earlier watch answers from `cmd`, ahead of every other rule.
  defp put_watch_rules(context, cmd, rules) do
    existing =
      context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(&(&1["watch"] == cmd))

    rules = Enum.map(rules, &Map.merge(&1, %{"cmd" => cmd, "watch" => cmd}))
    File.write!(context.cli.rules, JSON.encode!(rules ++ existing))
    context
  end

  # The host refuses `pr` from now on, read after read, until the sync ends its watch
  # (eight in a row, as upstream's): no read before that wakes anything.
  defp refuse(context, pr) do
    context = refused(context, pr, true)

    for _ <- 1..7 do
      :ok = HalC2.PullRequests.Sync.sweep()
      link = Enum.find(links(context, "t1"), &(name(&1) == pr))
      assert link["accessRefused"] == nil
    end

    :ok = HalC2.PullRequests.Sync.sweep()
    check(context)
  end

  # Whether the thread has news of `pr` it has not been told.
  defp untold?(context, thread, pr) do
    link = Enum.find(links(context, thread), &(name(&1) == pr))
    HalC2.PullRequests.Wakes.changes(link["heard"], link["snapshot"]) != []
  end

  defp fail_all(context, prs),
    do: Enum.reduce(prs, context, &change(&2, &1, "its checks start failing"))

  # Every one of `prs` passes again, the wake saying so counted.
  defp pass_all(context, prs) do
    context = prs |> Enum.reduce(context, &change(&2, &1, "its checks pass")) |> read()

    Map.update!(
      context,
      :heard,
      &MapSet.union(&1, MapSet.new(wakes(context, "t1"), fn w -> w["id"] end))
    )
  end

  # A turn runs while `prs` start failing and `meanwhile` happens; its end delivers
  # one wake, kept as `context.wake`.
  defp busy_pass(context, prs, meanwhile) do
    context = World.add_run(context, "t1", "running")
    [run] = context |> World.entities("t1", "run") |> Enum.filter(&(&1["status"] == "running"))
    context = context |> Map.put(:working, run["id"]) |> fail_all(prs) |> read()
    assert wakes(context, "t1") == []
    context = meanwhile.(context)
    assert wakes(context, "t1") == []
    context = end_turn(context)
    [wake] = wakes(context, "t1")
    context |> Map.update!(:heard, &MapSet.put(&1, wake["id"])) |> Map.put(:wake, wake)
  end

  defp end_turn(context) do
    {context, at} = tick(context)

    context
    |> World.put_entity("t1", "run", context.working, %{
      "s" => %{"status" => "completed", "completedAt" => at}
    })
    |> Map.delete(:working)
    |> check()
  end

  defp new_head(context, pr) do
    {context, at} = tick(context)

    context
    |> update_in([:prs, pr], fn state ->
      state
      |> Map.merge(%{"headRefOid" => "head-#{at}", "updatedAt" => at})
      |> put_in(["commits", "nodes"], [])
    end)
    |> serve()
    |> read()
  end

  # What the last wake told of each pull request it named.
  defp told(context) do
    text = context.wake["text"]

    for key <- context.wake["notification"]["source"]["pullRequests"], into: %{} do
      [pr] = for pr <- Map.keys(context.prs), key_of(pr) == key, do: pr
      [section] = Regex.run(~r/Pull request #{Regex.escape(pr)} .*?(?=\n\n|\z)/s, text)

      {pr,
       cond do
         section =~ "It was merged." -> :merged
         section =~ "It was closed without merging." -> :closed
         section =~ "Checks are failing." -> :failing
       end}
      |> tap(fn {_, told} ->
        if told != :failing, do: refute(section =~ "Checks are failing.")
      end)
    end
  end

  defp key_of(pr) do
    {repository, number} = parse(pr)
    {_, host, _} = Map.get(@away, pr, {"GitHub", "github.com", nil})
    Links.key(%{"host" => host, "repository" => repository, "number" => number})
  end

  defp url(pr) do
    {repository, number} = parse(pr)
    "https://github.com/#{repository}/pull/#{number}"
  end

  # --- the host ---------------------------------------------------------------------

  # A pull request as GitHub first says it is: open, mergeable, no checks yet.
  defp open(context, pr) do
    {repository, number} = parse(pr)

    state = %{
      "number" => number,
      "title" => "PR #{number}",
      "url" => "https://github.com/#{repository}/pull/#{number}",
      "state" => "OPEN",
      "isDraft" => false,
      "mergeable" => "MERGEABLE",
      "headRefName" => "feature/#{number}",
      "headRefOid" => "head-0",
      "baseRefName" => "main",
      "updatedAt" => World.iso_from_now(0),
      "mergedAt" => nil,
      "closedAt" => nil,
      "author" => %{"__typename" => "User", "login" => "monalisa"},
      "commits" => %{"nodes" => []},
      "comments" => %{"nodes" => []},
      "reviews" => %{"nodes" => []},
      "mergeQueueEntry" => nil,
      "mergeQueueRemoval" => %{"nodes" => []}
    }

    context |> put_in([:prs, pr], state) |> serve()
  end

  defp change(context, pr, description) do
    {context, at} = tick(context)
    pr_state = Map.put(context.prs[pr], "updatedAt", at)

    pr_state =
      case description do
        "its checks start failing" ->
          checks(pr_state, "FAILURE")

        "its checks pass" ->
          checks(pr_state, "SUCCESS")

        "its checks pass without having failed" ->
          checks(pr_state, "SUCCESS")

        "a new commit's checks pass" ->
          pr_state
          |> Map.merge(%{"headRefOid" => "head-#{at}", "mergeable" => "MERGEABLE"})
          |> checks("SUCCESS")

        "its checks start running" ->
          checks(pr_state, "PENDING")

        # GitHub counts a job held for a deployment's approval as pending.
        "its last check waits for approval" ->
          pr_state
          |> checks("PENDING")
          |> put_in(
            ["commits", "nodes", Access.at(0), "commit", "statusCheckRollup", "contexts"],
            %{
              "nodes" => [
                %{
                  "__typename" => "CheckRun",
                  "name" => "deploy",
                  "status" => "WAITING",
                  "conclusion" => nil,
                  "startedAt" => at,
                  "completedAt" => nil,
                  "detailsUrl" => "https://github.com/acme/app/actions/runs/43",
                  "checkSuite" => %{"workflowRun" => nil}
                }
              ]
            }
          )

        "its title changes" ->
          Map.put(pr_state, "title", "A better title")

        "it comes to conflict with its base branch" ->
          Map.put(pr_state, "mergeable", "CONFLICTING")

        "the agent pushes a new head that still conflicts" ->
          Map.merge(pr_state, %{"headRefOid" => "head-#{at}", "mergeable" => "CONFLICTING"})

        "the host reports no head for " <> _ ->
          Map.put(pr_state, "headRefOid", nil)

        "the host has not yet worked out whether the new head merges" ->
          Map.merge(pr_state, %{"headRefOid" => "head-#{at}", "mergeable" => "UNKNOWN"})

        "the host says the new head conflicts" ->
          Map.put(pr_state, "mergeable", "CONFLICTING")

        "it enters the merge queue" ->
          Map.put(pr_state, "mergeQueueEntry", %{"state" => "QUEUED", "position" => 1})

        "it leaves the merge queue because its checks failed there" ->
          left_queue(pr_state, at)

        "it is merged after leaving the merge queue" ->
          pr_state |> left_queue(at) |> Map.merge(%{"state" => "MERGED", "mergedAt" => at})

        "it is merged" ->
          Map.merge(pr_state, %{"state" => "MERGED", "mergedAt" => at})

        "it is closed without merging" ->
          Map.merge(pr_state, %{"state" => "CLOSED", "closedAt" => at})

        "the owner comments" ->
          comment(pr_state, at, "owner-1", "User", "OWNER")

        "the owner edits that comment" ->
          update_in(pr_state, ["comments", "nodes"], fn nodes ->
            Enum.map(nodes, fn node ->
              if get_in(node, ["author", "login"]) == "owner-1",
                do: Map.put(node, "lastEditedAt", at),
                else: node
            end)
          end)

        "a collaborator comments" ->
          comment(pr_state, at, "collaborator-1", "User", "COLLABORATOR")

        "a collaborator comments at length with an emoji where the wake shortens it" ->
          comment(pr_state, at, "collaborator-1", "User", "COLLABORATOR")
          |> update_in(["comments", "nodes"], fn nodes ->
            List.update_at(nodes, -1, &Map.put(&1, "body", @long_comment))
          end)

        "the account the MC is signed in as comments" ->
          comment(pr_state, at, "monalisa", "User", "NONE")

        "the agent comments as the account the MC is signed in as" ->
          comment(pr_state, at, "monalisa", "User", "OWNER")

        "Copilot comments" ->
          review(pr_state, at, "COMMENTED", "copilot-pull-request-reviewer", "Bot", "NONE")

        "Codex comments" ->
          comment(pr_state, at, "chatgpt-codex-connector", "Bot", "NONE")

        "CodeRabbit reviews" ->
          review(pr_state, at, "COMMENTED", "coderabbitai", "Bot", "NONE")

        "CodeRabbit comments" ->
          comment(pr_state, at, "coderabbitai", "Bot", "NONE")

        "CodeRabbit edits its summary comment" ->
          update_in(pr_state, ["comments", "nodes"], fn nodes ->
            Enum.map(nodes, fn node ->
              if get_in(node, ["author", "login"]) == "coderabbitai",
                do: Map.put(node, "lastEditedAt", at),
                else: node
            end)
          end)

        # The comment itself is as it was: neither edited nor new.
        "someone reacts to the comment" ->
          update_in(
            pr_state,
            ["comments", "nodes"],
            &Enum.map(&1, fn node ->
              Map.put(node, "reactionGroups", [
                %{"content" => "THUMBS_UP", "reactors" => %{"totalCount" => 1}}
              ])
            end)
          )

        "a contributor from outside the repository comments" ->
          comment(pr_state, at, "outsider", "User", "CONTRIBUTOR")

        "a member publishes a review that asks for changes" ->
          review(pr_state, at, "CHANGES_REQUESTED", "member-1", "User", "MEMBER")

        "a member starts a review without publishing it" ->
          review(pr_state, at, "PENDING", "member-1", "User", "MEMBER")
      end

    context |> put_in([:prs, pr], pr_state) |> serve()
  end

  # Each change happens a second after the one before it, all after the thread began.
  defp tick(context) do
    clock = context.clock + 1
    {%{context | clock: clock}, World.iso_from_now(clock * 1_000)}
  end

  defp left_queue(pr, at) do
    pr
    |> Map.put("mergeQueueEntry", nil)
    |> Map.put("mergeQueueRemoval", %{
      "nodes" => [%{"createdAt" => at, "reason" => "failed_checks"}]
    })
  end

  # A failing rollup names its failed check, as GitHub's contexts do.
  defp checks(pr, state) do
    rollup = %{"state" => state}

    rollup =
      if state == "FAILURE" do
        Map.put(rollup, "contexts", %{
          "nodes" => [
            %{
              "__typename" => "CheckRun",
              "name" => "ci/test",
              "status" => "COMPLETED",
              "conclusion" => "FAILURE",
              "startedAt" => pr["updatedAt"],
              "completedAt" => pr["updatedAt"],
              "detailsUrl" => "https://github.com/acme/app/actions/runs/42",
              "checkSuite" => %{"workflowRun" => nil}
            }
          ]
        })
      else
        rollup
      end

    put_in(pr, ["commits", "nodes"], [%{"commit" => %{"statusCheckRollup" => rollup}}])
  end

  defp comment(pr, at, login, type, association) do
    node = %{
      "id" => "comment-#{login}-#{at}",
      "createdAt" => at,
      "authorAssociation" => association,
      "author" => %{"__typename" => type, "login" => login}
    }

    update_in(pr, ["comments", "nodes"], &(&1 ++ [node]))
  end

  defp review(pr, at, state, login, type, association) do
    node = %{
      "id" => "review-#{login}-#{at}",
      "state" => state,
      "submittedAt" => if(state == "PENDING", do: nil, else: at),
      "authorAssociation" => association,
      "author" => %{"__typename" => type, "login" => login}
    }

    update_in(pr, ["reviews", "nodes"], &(&1 ++ [node]))
  end

  # The fake's summary rule, and the one answering the read of a comment's or review's
  # text, replaced each time a pull request changes.
  defp serve(context) do
    rules = [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "summaries" => context.prs,
        "viewer" => "monalisa",
        "pr-wakes" => true
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestBodies"],
        "bodies" => context.prs,
        "pr-wakes" => true
      }
    ]

    existing =
      context.cli.rules |> File.read!() |> JSON.decode!() |> Enum.reject(& &1["pr-wakes"])

    # A slow host's rule stays ahead of the one answering every host.
    {slow, rest} = Enum.split_with(existing, & &1["slow"])
    File.write!(context.cli.rules, JSON.encode!(slow ++ rules ++ rest))
    context
  end

  # --- the MC -----------------------------------------------------------------------

  defp link(context, thread, pr) do
    {repository, number} = parse(pr)

    {host, url} =
      case @away[pr] do
        {_, host, url} -> {host, url}
        nil -> {"github.com", "https://github.com/#{repository}/pull/#{number}"}
      end

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, thread),
        "host" => host,
        "repository" => repository,
        "number" => number,
        "url" => url,
        "source" => "manual"
      })

    assert {:ok, _} = context.reply
    context
  end

  # Every link is read, on the sidebar rows that hold what the scenario changed; the
  # second sweep takes the reads the first one asked for.
  defp read(context) do
    flush(context)

    for pr <- Map.keys(context.prs) ++ List.wrap(context[:away]),
        {repository, number} = parse(pr) do
      HalC2.PullRequests.Sync.request(%{"repository" => repository, "number" => number})
    end

    if context[:forge],
      do: HalC2.PullRequests.Sync.request(%{"repository" => "acme/forge", "number" => 7})

    :ok = HalC2.PullRequests.Sync.sweep()
    :ok = HalC2.PullRequests.Sync.sweep()
    check(context)
  end

  # Every thread is checked for news on rows that hold what the sync wrote, and every
  # turn a wake started has ended.
  defp check(context) do
    flush(context)
    :ok = HalC2.PullRequests.Wakes.sweep()
    await_turns(context)
  end

  # Every turn a wake started has ended.
  defp await_turns(context) do
    for {title, _id} <- context.threads do
      World.await_thread(context, title, fn state ->
        not Enum.any?(
          StreamState.list(state, "run"),
          &(&1["status"] in @busy and &1["id"] not in List.wrap(context[:working]))
        )
      end)
    end

    context
  end

  # The stream's sidebar row is put after a debounce (`World.put_entity/5`).
  defp flush(context) do
    for {_title, id} <- context.threads, do: :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  # --- outcomes ---------------------------------------------------------------------

  # The wakes from a pull request the scenario has not counted yet, oldest first.
  defp wakes(context, thread) do
    context
    |> World.entities(thread, "message")
    |> Enum.filter(&(get_in(&1, ["notification", "source", "kind"]) == "pull_request"))
    |> Enum.reject(&MapSet.member?(context.heard, &1["id"]))
    |> Enum.sort_by(& &1["createdAt"])
  end

  defp woken_once(context, thread, pr) do
    assert [wake] = wakes(context, thread)
    assert key_of(pr) in wake["notification"]["source"]["pullRequests"]
    assert wake["createdBy"] == "system"
    context |> Map.update!(:heard, &MapSet.put(&1, wake["id"])) |> Map.put(:wake, wake)
  end

  defp links(context, thread),
    do: HalC2.Projection.PullRequests.of(World.thread(context, thread))

  # A GitLab merge request is named as GitLab writes it, `acme/app!12`.
  defp name(%{"host" => "gitlab.com"} = link), do: "#{link["repository"]}!#{link["number"]}"
  defp name(link), do: "#{link["repository"]}##{link["number"]}"

  defp parse(pr) do
    [repository, number] = String.split(pr, ["#", "!"])
    {repository, String.to_integer(number)}
  end
end
