defmodule HalC2.Steps.Threads.MissingWorktree do
  @moduledoc """
  Steps for a thread whose worktree folder is gone (`features/threads/sidebar-list.feature`),
  against real worktrees: what the MC says of the checkout, from which a client drops the
  row's branch and worktree icon (`isRepo` false) or keeps them (a detached HEAD, true).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # The sidebar watches the checkout while its folder goes.
  step "a thread points at a worktree folder that has been deleted from disk", context do
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    context = World.worktree_thread(context, "Stale work", "shop")
    context = World.watch_vcs(context, context.worktree.path)
    assert %{"isRepo" => true, "refName" => branch} = context.vcs.local
    assert World.row(context, "Stale work")["branch"] == branch
    File.rm_rf!(context.worktree.path)
    context
  end

  step "the sidebar refreshes the thread's branch status", context do
    cwd = %{"cwd" => context.worktree.path}
    # Asked on a connection of its own: a call passes over the events that come before
    # its answer.
    {status, context} = World.call!(context, "vcs.refreshStatus", cwd, "refresher")
    {event, context} = World.await_vcs(context, &(&1["_tag"] == "localUpdated"))
    Map.put(context, :told, [status, event["local"]])
  end

  step "the sidebar row hides the stale branch name and worktree icon", context do
    # A client that connects later is told the same at once.
    context = World.watch_vcs(context, context.worktree.path)

    for status <- [context.vcs.local | context.told],
        do: assert(%{"isRepo" => false, "refName" => nil} = status)

    context
  end

  step "a thread in an existing repository on a detached HEAD keeps its repository indicator",
       context do
    context = World.worktree_thread(context, "Detached work", "shop")
    path = context.worktree.path
    World.git!(path, ["checkout", "-q", "--detach"])

    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => path})
    context = World.watch_vcs(context, path)

    for status <- [status, context.vcs.local],
        do: assert(%{"isRepo" => true, "refName" => nil} = status)

    assert World.row(context, "Detached work")["worktreePath"] == path
    context
  end
end
