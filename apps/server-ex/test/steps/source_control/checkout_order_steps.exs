defmodule HalC2.Steps.SourceControl.CheckoutOrder do
  @moduledoc """
  Steps for the scenarios in `features/source-control/git-actions.feature` where a git
  action and a branch change meet in one checkout (`HalC2.Vcs.CheckoutLock`, upstream
  #24473). Two clients share the checkout. The first one's work is held on a fifo (the
  commit message writer's, or `gh pr checkout`'s), the second sends its change, and
  the lock's receipts say when each one queued, got the checkout and let it go.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.PullRequestThreads
  alias HalC2.Test.{Fifo, Mc}
  alias HalC2.Test.Mc.World
  alias HalC2.Vcs.CheckoutLock

  @actions %{
    "Commit" => "commit",
    "Commit & push" => "commit_push",
    "Commit, push & PR" => "commit_push_pr"
  }

  @doc false
  def forward(_event, _measurements, meta, test), do: send(test, {:checkout_lock, meta})

  # The lock's receipts for this scenario's checkout reach this process.
  defp receipts(context) do
    Mc.ensure(HalC2.Vcs.CheckoutLock)
    id = "checkout-order-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach(id, CheckoutLock.event(), &__MODULE__.forward/4, self())
    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(id) end)
    Map.put(context, :lock_key, CheckoutLock.key(context.cwd))
  end

  defp fifo(context, name) do
    path = Path.join(Mc.tmp_dir(context.mc, "order"), name)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # Raw: a fifo's open waits for its reader, which is already on its way to it.
  defp release(fifo), do: File.write!(fifo, "go\n", [:raw])

  # This checkout's receipts up to `op` doing `event`, as `{event, op}`, oldest first, or
  # a failure saying what did not happen.
  defp await_receipt(context, event, op, failure, acc \\ []) do
    key = context.lock_key

    receive do
      {:checkout_lock, %{key: ^key, event: ^event, op: ^op}} ->
        Enum.reverse([{event, op} | acc])

      {:checkout_lock, %{key: ^key, event: seen, op: by}} ->
        await_receipt(context, event, op, failure, [{seen, by} | acc])
    after
      10_000 -> flunk(failure)
    end
  end

  # Every receipt for this checkout so far, as `{event, op}`, oldest first.
  defp drain(context, acc \\ []) do
    key = context.lock_key

    receive do
      {:checkout_lock, %{key: ^key, event: event, op: op}} -> drain(context, [{event, op} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp start_action(context, name, action, extra) do
    id = System.unique_integer([:positive])

    input =
      Map.merge(%{"actionId" => "act-#{id}", "cwd" => context.cwd, "action" => action}, extra)

    client =
      Mc.sub(World.client(context, name), id, %{
        "type" => "gitAction",
        "mc" => Atom.to_string(node()),
        "input" => input
      })

    {id, World.put_client(context, name, client)}
  end

  defp action_events(context, name, id, acc \\ []) do
    {frame, client} =
      Mc.await(World.client(context, name), &(&1["t"] == "gitAction" and &1["id"] == id))

    context = World.put_client(context, name, client)
    acc = [frame["event"] | acc]

    if frame["event"]["kind"] in ["action_finished", "action_failed"],
      do: {Enum.reverse(acc), World.put_client(context, name, Mc.unsub(client, id))},
      else: action_events(context, name, id, acc)
  end

  defp send_rpc(context, name, method, payload) do
    id = System.unique_integer([:positive])
    client = Mc.rpc(World.client(context, name), context.mc.environment, id, method, payload)
    {id, World.put_client(context, name, client)}
  end

  defp await_reply(context, name, id) do
    {frame, client} = Mc.await(World.client(context, name), Mc.reply?(id))
    reply = if frame["t"] == "rpc.result", do: {:ok, frame["result"]}, else: {:error, frame}
    {reply, World.put_client(context, name, client)}
  end

  defp finished!(events) do
    last = List.last(events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    last["result"]
  end

  defp branch(cwd), do: World.git!(cwd, ~w(branch --show-current))

  # --- A commit action and a branch change in the same checkout wait for each other ---

  step "two clients share a checkout on {string}", %{args: [branch]} = context do
    # Pull request 42 comes from another branch, so checking it out moves the checkout.
    context =
      context
      |> PullRequestThreads.answer_view(%{"headRefName" => "feature/receipts"})
      |> receipts()

    World.git!(context.cwd, ["checkout", "-q", "-b", branch])
    File.write!(Path.join(context.cwd, "receipt.txt"), "tax on the receipt\n")

    context
    |> World.put_client("other", World.client(context, "other"))
    |> Map.merge(%{
      branch: branch,
      main_before: World.git!(context.cwd, ~w(rev-parse main)),
      bare_main_before: World.git!(context.bare, ~w(rev-parse main))
    })
  end

  step ~r/^one client runs "(?<action>[^"]+)" and the other (?<change>.+) before it finishes$/,
       %{args: [label, change]} = context do
    started = fifo(context, "started")
    hold = fifo(context, "hold")
    World.put_env("FAKE_TEXT_STARTED", started)
    World.put_env("FAKE_TEXT_HOLD", hold)

    action = @actions[label] || flunk("no git action is labelled #{inspect(label)}")
    {action_id, context} = start_action(context, "default", action, %{})
    # The action is waiting on its generated commit message.
    "started" = Fifo.read!(started)

    {op, method, payload, moved_to} =
      case change do
        ~s(switches the checkout to "main") ->
          {"vcs.switchRef", "vcs.switchRef", %{"cwd" => context.cwd, "refName" => "main"}, "main"}

        "checks out pull request 42 there" ->
          {"git.preparePullRequestThread", "git.preparePullRequestThread",
           %{"cwd" => context.cwd, "reference" => "42", "mode" => "local"}, "feature/receipts"}
      end

    {rpc_id, context} = send_rpc(context, "other", method, payload)

    seen =
      await_receipt(
        context,
        :queued,
        op,
        "the other client's #{op} never queued behind the action: it ran at once"
      )

    release(hold)
    {events, context} = action_events(context, "default", action_id)
    {reply, context} = await_reply(context, "other", rpc_id)

    Map.merge(context, %{
      git_events: events,
      change_reply: reply,
      change_op: op,
      moved_to: moved_to,
      action_label: label,
      lock_receipts: seen ++ drain(context)
    })
  end

  step "the commit, and any push and pull request, are made on {string}",
       %{args: [branch]} = context do
    result = finished!(context.git_events)
    cwd = context.cwd
    assert %{"status" => "created", "commitSha" => sha} = result["commit"]
    assert World.git!(cwd, ["rev-parse", branch]) == sha
    assert World.git!(cwd, ["show", "--name-only", "--format=", sha]) == "receipt.txt"
    assert World.git!(cwd, ~w(rev-parse main)) == context.main_before
    assert World.git!(context.bare, ~w(rev-parse main)) == context.bare_main_before

    if context.action_label in ["Commit & push", "Commit, push & PR"],
      do: assert(World.git!(context.bare, ["rev-parse", branch]) == sha)

    if context.action_label == "Commit, push & PR" do
      assert [call] = World.cli_calls(context, "pr create")
      assert Enum.join(call["args"], " ") =~ "--head #{branch}"
    else
      assert World.cli_calls(context, "pr create") == []
    end

    context
  end

  step "the other client's change happens once the action has finished", context do
    op = context.change_op
    assert {:ok, _} = context.change_reply

    assert [
             {:queued, "git.runStackedAction"},
             {:acquired, "git.runStackedAction"},
             {:queued, ^op},
             {:released, "git.runStackedAction"},
             {:acquired, ^op},
             {:released, ^op}
           ] = context.lock_receipts

    assert branch(context.cwd) == context.moved_to
    context
  end

  # --- A commit started during a branch switch lands on the switched-to branch ---

  step "one client is checking out pull request 42 in the project's folder", context do
    context = context |> PullRequestThreads.answer_view() |> receipts()
    started = fifo(context, "started")
    hold = fifo(context, "hold")
    [checkout | _] = pr_checkout_rule(context)

    # Held between its start and the checkout itself; rules added later win.
    context =
      World.cli_rules(context, [
        Map.put(
          checkout,
          "run",
          "echo started > #{started} && cat #{hold} >/dev/null && " <> checkout["run"]
        )
      ])

    {rpc_id, context} =
      send_rpc(context, "default", "git.preparePullRequestThread", %{
        "cwd" => context.cwd,
        "reference" => "42",
        "mode" => "local"
      })

    "started\n" = Fifo.read!(started)

    context
    |> World.put_client("other", World.client(context, "other"))
    |> Map.merge(%{checkout_rpc: rpc_id, hold: hold})
  end

  step "another client runs {string} before the checkout finishes", %{args: [label]} = context do
    File.write!(Path.join(context.cwd, "receipt.txt"), "tax on the receipt\n")
    action = @actions[label] || flunk("no git action is labelled #{inspect(label)}")

    {action_id, context} =
      start_action(context, "other", action, %{"commitMessage" => "Print tax on the receipt"})

    seen =
      await_receipt(
        context,
        :queued,
        "git.runStackedAction",
        "the commit never queued behind the checkout: it ran at once"
      )

    release(context.hold)
    {reply, context} = await_reply(context, "default", context.checkout_rpc)
    {events, context} = action_events(context, "other", action_id)

    Map.merge(context, %{
      reply: reply,
      git_events: events,
      lock_receipts: seen ++ drain(context)
    })
  end

  step "the commit starts once the checkout has finished", context do
    assert {:ok, %{"branch" => "feature/tax"}} = context.reply

    assert [
             {:queued, "git.preparePullRequestThread"},
             {:acquired, "git.preparePullRequestThread"},
             {:queued, "git.runStackedAction"},
             {:released, "git.preparePullRequestThread"},
             {:acquired, "git.runStackedAction"},
             {:released, "git.runStackedAction"}
           ] = context.lock_receipts

    context
  end

  step "it lands on the pull request's branch", context do
    result = finished!(context.git_events)
    assert %{"status" => "created", "commitSha" => sha} = result["commit"]
    cwd = context.cwd
    assert branch(cwd) == "feature/tax"
    assert World.git!(cwd, ~w(rev-parse feature/tax)) == sha
    assert World.git!(cwd, ["rev-parse", "#{sha}^"]) == context.pr_head
    assert World.git!(cwd, ["log", "-1", "--format=%s", sha]) == "Print tax on the receipt"
    context
  end

  # The `gh pr checkout 42` rule `answer_view/2` added.
  defp pr_checkout_rule(context) do
    context.cli.rules
    |> File.read!()
    |> JSON.decode!()
    |> Enum.filter(&(&1["args"] == ["pr checkout 42"]))
  end
end
