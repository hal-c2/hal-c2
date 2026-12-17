defmodule HalC2.Steps.SourceControl.IssueTrackerFlow do
  @moduledoc """
  Steps for the shipped triage flow scenarios in
  `features/source-control/issue-tracker.feature`: `trigger.github` →
  `issue-tracker.triage` → `proposal` → `issue-tracker.apply`.

  Uses a small in-process fake GitHub REST feed for `HalC2.Flows.GitHubPoll`
  (cleaning up its Application env keys on scenario exit) while letting
  `issue-tracker.apply` write through the real `gh` CLI stub used by the rest
  of the feature.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Flows, StreamState}
  alias HalC2.Flows.{GitHubPoll, Shipped}
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.Support.GitHubIssues
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @flow_id Shipped.id("issue-tracker", "triage")
  @stream_id Flows.stream_id(@flow_id)
  @fake_feed HalC2IssueTrackerFlowGitHub
  @github_package Path.expand("../../../../../plugins/github", __DIR__)

  step "the shipped triage flow is present and turned off", context do
    Mc.ensure(HalC2.Flows.Supervisor)
    Shipped.refresh()

    flow =
      World.await_stream(
        Flows.index(),
        fn state -> StreamState.get(state, "flow")[@flow_id] end,
        5_000
      )

    assert flow["id"] == @flow_id
    assert flow["owner"]["pluginId"] == "issue-tracker"
    assert flow["enabled"] == false
    assert flow["held"] == nil
    context
  end

  step "the shipped triage flow is enabled for {string}", %{args: [repository]} = context do
    context =
      context
      |> ensure_github_plugin()
      |> install_fake_github()

    Mc.ensure(HalC2.Flows.Supervisor)
    Shipped.refresh()

    World.await_stream(
      Flows.index(),
      fn state -> StreamState.get(state, "flow")[@flow_id] end,
      5_000
    )

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "opened",
        "config" => %{"repository" => repository, "events" => ["opened"]}
      })

    {_, context} =
      World.call!(context, "flow.setEnabled", %{
        "flowId" => @flow_id,
        "enabled" => true
      })

    # Establish the trigger's baseline cursor so only items opened next fire.
    :ok = GitHubPoll.poll_now()
    context
  end

  step "issue \#{int} {string} by {string} saying {string} is opened on {string}",
       %{args: [number, title, author, body, repository]} = context do
    issue =
      GitHubIssues.issue(repository, number, %{
        "title" => title,
        "body" => body,
        "author" => %{"login" => author}
      })

    context = GitHubIssues.answers(context, repository, [issue])
    open_item(repository, number, title, author, body, false)
    :ok = GitHubPoll.poll_now()
    Map.put(context, :flow_issue, number)
  end

  step "pull request \#{int} {string} by {string} is opened on {string}",
       %{args: [number, title, author, repository]} = context do
    open_item(repository, number, title, author, "", true)
    :ok = GitHubPoll.poll_now()
    Map.put(context, :flow_issue, number)
  end

  step "the triage flow starts a triage agent on \#{int}", %{args: [number]} = context do
    {run, node} =
      World.await_stream(
        @stream_id,
        fn state ->
          with run when not is_nil(run) <- latest_run(state),
               %{"threadId" => thread_id} = node when is_binary(thread_id) <-
                 run_node(run, "triage") do
            {run, node}
          else
            _ -> nil
          end
        end,
        15_000
      )

    thread_id = node["threadId"]
    World.await_row(thread_id, & &1, 10_000)

    prompt =
      World.await_stream(thread_id, fn state ->
        state
        |> StreamState.list("message")
        |> Enum.find_value(&(&1["role"] == "user" and &1["text"]))
      end)

    assert prompt =~ "##{number}"
    Map.merge(context, %{flow_run_id: run["id"], thread: thread_id})
  end

  step "the flow's triage agent reports the follow-up comment {string} on \#{int}",
       %{args: [comment, number]} = context do
    report_via_mcp!(context.thread, %{
      "summary" => "Follow-up needed on ##{number}.",
      "items" => [
        %{
          "repository" => context.repository,
          "number" => number,
          "comment" => comment
        }
      ]
    })

    context
  end

  step "the flow's triage agent reports that \#{int} needs no follow-up",
       %{args: [number]} = context do
    report_via_mcp!(context.thread, %{
      "summary" => "##{number} already has everything needed.",
      "items" => [%{"repository" => context.repository, "number" => number}]
    })

    context
  end

  step "the triage flow waits on a proposal naming \#{int} and {string}",
       %{args: [number, text]} = context do
    proposal =
      World.await_stream(
        @stream_id,
        fn state ->
          with %{"status" => "waiting"} = run <-
                 StreamState.get(state, "flowRun")[context.flow_run_id],
               %{"status" => "waiting", "proposal" => body} when is_binary(body) <-
                 run_node(run, "propose") do
            body
          else
            _ -> nil
          end
        end,
        15_000
      )

    assert proposal =~ "##{number}"
    assert proposal =~ text
    context
  end

  step "the user approves the triage flow's proposal", context do
    {_, context} =
      World.call!(context, "flow.run.decide", %{
        "flowId" => @flow_id,
        "runId" => context.flow_run_id,
        "nodeId" => "propose",
        "decision" => "approved"
      })

    context
  end

  step "the user rejects the triage flow's proposal", context do
    {_, context} =
      World.call!(context, "flow.run.decide", %{
        "flowId" => @flow_id,
        "runId" => context.flow_run_id,
        "nodeId" => "propose",
        "decision" => "rejected"
      })

    context
  end

  step "the triage flow finishes", context do
    run = await_run_completed(context.flow_run_id)
    assert run["status"] == "completed", inspect(run)
    context
  end

  step "the triage flow finishes without proposing", context do
    run = await_run_completed(context.flow_run_id)
    assert run["status"] == "completed", inspect(run)
    assert proposals_for(run) == []
    context
  end

  step "the triage flow finishes without starting a triage agent", context do
    run =
      World.await_stream(
        @stream_id,
        fn state ->
          case latest_run(state) do
            %{"status" => "completed"} = run -> run
            _ -> nil
          end
        end,
        15_000
      )

    triage_node = run_node(run, "triage")
    assert triage_node == nil or triage_node["status"] == "skipped"
    assert proposals_for(run) == []
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  defp latest_run(state) do
    state
    |> StreamState.list("flowRun")
    |> Enum.max_by(& &1["startedAt"], fn -> nil end)
  end

  defp run_node(run, node_id), do: get_in(run, ["nodes", node_id])

  defp await_run_completed(run_id) do
    World.await_stream(
      @stream_id,
      fn state ->
        case StreamState.get(state, "flowRun")[run_id] do
          %{"status" => status} = run when status in ["completed", "failed", "cancelled"] -> run
          _ -> nil
        end
      end,
      15_000
    )
  end

  defp proposals_for(run) do
    (run["nodes"] || %{})
    |> Map.values()
    |> Enum.filter(&Map.has_key?(&1, "proposal"))
  end

  defp report_via_mcp!(thread_id, arguments) do
    %{authorization: auth} = HalC2.Mcp.server(thread_id, "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "issue_tracker_report", "arguments" => arguments}
      })

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, body)
    assert result["isError"] != true, inspect(result)
    result
  end

  defp ensure_github_plugin(context) do
    dir = Path.join([context.mc.home, "plugins", "github"])

    unless File.exists?(dir) do
      File.mkdir_p!(Path.dirname(dir))
      File.cp_r!(@github_package, dir)
    end

    context = Fixtures.rescan(context)

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => "github", "acceptPermissions" => []})

    assert %{"status" => "running"} = Fixtures.entry("github")
    context
  end

  defp install_fake_github(context) do
    if Process.whereis(@fake_feed) == nil do
      {:ok, _} = Agent.start_link(fn -> %{seq: 0, items: %{}} end, name: @fake_feed)

      ExUnit.Callbacks.on_exit(fn ->
        for key <- [:flow_github_api, :flow_github_clock, :flow_github_poll_ms],
            do: Application.delete_env(:hal_c2, key)
      end)
    else
      Agent.update(@fake_feed, fn _ -> %{seq: 0, items: %{}} end)
    end

    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      seq = Agent.get(@fake_feed, & &1.seq)
      DateTime.from_unix!(timestamp(seq) + 30)
    end)

    Application.put_env(:hal_c2, :flow_github_api, fn repo, endpoint, _etag ->
      Agent.get(@fake_feed, &answer(&1, repo, endpoint))
    end)

    context
  end

  defp open_item(repository, number, title, author, body, pr?) do
    Agent.update(@fake_feed, fn state ->
      seq = state.seq + 1
      at = DateTime.from_unix!(timestamp(seq)) |> DateTime.to_iso8601()

      row = %{
        "id" => 10_000 + number,
        "number" => number,
        "title" => title,
        "body" => body,
        "state" => "open",
        "html_url" =>
          "https://github.com/#{repository}/#{if(pr?, do: "pull", else: "issues")}/#{number}",
        "user" => %{"login" => author},
        "labels" => [],
        "created_at" => at,
        "updated_at" => at
      }

      row = if pr?, do: Map.put(row, "pull_request", %{"url" => row["html_url"]}), else: row
      items = Map.update(state.items, repository, [row], &[row | &1])
      %{state | seq: seq, items: items}
    end)
  end

  defp answer(state, repo, endpoint) do
    [path | query] = String.split(endpoint, "?", parts: 2)
    query = URI.decode_query(hd(query ++ [""]))
    since = query["since"]
    key = repo["owner"] <> "/" <> repo["name"]

    cond do
      String.ends_with?(path, "/issues/comments") ->
        {:ok, []}

      String.ends_with?(path, "/issues") ->
        rows =
          state.items
          |> Map.get(key, [])
          |> Enum.filter(&(since == nil or &1["updated_at"] >= since))
          |> Enum.sort_by(&{&1["updated_at"], &1["number"]})

        {:ok, rows}

      true ->
        {:ok, []}
    end
  end

  defp timestamp(seq), do: 1_750_000_000 + seq * 60
end
