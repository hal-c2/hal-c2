defmodule HalC2Plugins.IssueTracker.TriageNode do
  @moduledoc """
  The `issue-tracker.triage` flow node: runs one of the issue tracker's triage
  actions (`followUp`, `summarise` or `prioritise`) using the plugin's agent
  settings and structured `issue_tracker_report` validation, then hands the
  validated proposal on for a `proposal` node and `issue-tracker.apply`.
  """

  alias HalC2Plugins.IssueTracker
  alias HalC2Plugins.IssueTracker.Triage

  @repository ~r{^[\w.-]+/[\w.-]+$}
  @actions [
    %{"value" => "followUp", "label" => "Ask for follow-up"},
    %{"value" => "summarise", "label" => "Summarise"},
    %{"value" => "prioritise", "label" => "Prioritise queue"}
  ]
  @cap_ms :timer.hours(1)

  def spec do
    %{
      "type" => "triage",
      "label" => "Triage issue",
      "description" =>
        "Runs the issue tracker's triage agent on an issue (or a repository's queue) and validates its structured report.",
      "category" => "ai",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "issue", "label" => "Issue", "type" => "issue", "optional" => true}
      ],
      "outputs" => [
        %{"id" => "proposal", "label" => "Proposal", "type" => "json"},
        %{"id" => "report", "label" => "Report", "type" => "json"},
        %{"id" => "summary", "label" => "Summary", "type" => "text"},
        %{"id" => "applicable", "label" => "Has changes", "type" => "boolean"}
      ],
      "config" => [
        %{
          "key" => "action",
          "label" => "Action",
          "type" => "choice",
          "options" => @actions,
          "default" => "followUp",
          "description" => "Which triage action and agent setting to run."
        },
        %{
          "key" => "repository",
          "label" => "Repository",
          "type" => "text",
          "description" =>
            "owner/name, used when prioritising a queue or when the input issue names none."
        },
        %{
          "key" => "prompt",
          "label" => "Prompt override",
          "type" => "longText",
          "description" =>
            "Optional prompt template. Empty uses the plugin's setting for this action."
        }
      ],
      "permissions" => ["projects:read", "issues:read", "threads:create", "agentTools"]
    }
  end

  def run(inputs, config, ctx) do
    with :ok <- running?(),
         {:ok, action} <- action(config),
         issue = if(is_map(inputs["issue"]), do: inputs["issue"], else: %{}),
         {:ok, repository} <- repository(issue, config),
         {:ok, number} <- number(action, issue) do
      prompt =
        case config["prompt"] do
          text when is_binary(text) -> String.trim(text)
          _ -> ""
        end

      opts = [
        issue: issue,
        prompt: if(prompt == "", do: nil, else: prompt),
        watcher: self(),
        on_thread: fn thread_id ->
          if is_function(ctx[:thread], 1), do: ctx.thread.(thread_id)
        end
      ]

      case IssueTracker.triage_for_flow(action, repository, number, opts) do
        {:ok, run} ->
          if is_function(ctx[:waiting], 0), do: ctx.waiting.()
          await(run["id"], action, repository, number, ctx[:timeout_ms] || @cap_ms)

        {:error, message} ->
          {:error, message}
      end
    end
  end

  defp await(run_id, action, repository, number, timeout_ms) do
    ref = Process.monitor(IssueTracker)

    try do
      receive do
        {:issue_tracker_run_settled, ^run_id, %{"status" => status} = run}
        when status in ["proposed", "done"] ->
          report = run["report"] || %{}
          applicable = Triage.applicable?(report)

          proposal = %{
            "runId" => run_id,
            "action" => action,
            "repository" => repository,
            "number" => number,
            "summary" => report["summary"] || "",
            "proposalText" => Triage.proposal_text(report),
            "report" => report,
            "applicable" => applicable
          }

          {:ok,
           %{
             "proposal" => proposal,
             "report" => report,
             "summary" => report["summary"] || "",
             "applicable" => applicable
           }}

        {:issue_tracker_run_settled, ^run_id, %{"status" => "failed"} = run} ->
          {:error, run["error"] || "The triage agent failed."}

        {:DOWN, ^ref, :process, _pid, _reason} ->
          {:error, "The issue-tracker plugin stopped while triaging."}
      after
        timeout_ms ->
          IssueTracker.unwatch_run(run_id, self())
          {:error, "The triage agent did not report in time."}
      end
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp running? do
    if Process.whereis(IssueTracker),
      do: :ok,
      else: {:error, "The issue-tracker plugin is not running."}
  end

  defp action(config) do
    action =
      case config["action"] do
        value when is_binary(value) and value != "" -> value
        _ -> "followUp"
      end

    if action in Triage.actions(),
      do: {:ok, action},
      else: {:error, "There is no triage action #{inspect(action)}."}
  end

  defp repository(issue, config) do
    raw =
      case {issue["repository"], config["repository"]} do
        {repo, _} when is_binary(repo) and repo != "" -> repo
        {_, repo} when is_binary(repo) and repo != "" -> repo
        _ -> nil
      end

    case normalize_repository(raw) do
      nil -> {:error, "Connect an issue or set the repository as owner/name."}
      repo -> {:ok, repo}
    end
  end

  defp normalize_repository(nil), do: nil

  defp normalize_repository(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    candidate =
      case String.split(trimmed, "/") do
        [_host, owner, name] -> "#{owner}/#{name}"
        _ -> trimmed
      end

    if Regex.match?(@repository, candidate), do: candidate
  end

  defp number("prioritise", _issue), do: {:ok, nil}

  defp number(_action, %{"number" => number}) when is_integer(number) and number > 0,
    do: {:ok, number}

  defp number(_action, _issue),
    do: {:error, "Connect an issue with a number, or set action to prioritise."}
end

defmodule HalC2Plugins.IssueTracker.ApplyNode do
  @moduledoc """
  The `issue-tracker.apply` flow node: applies an approved triage proposal's
  labels and comments to GitHub through the issue tracker's crash-safe,
  idempotent apply path (per-operation persistence and hidden retry markers).
  """

  alias HalC2Plugins.IssueTracker
  alias HalC2Plugins.IssueTracker.Triage

  def spec do
    %{
      "type" => "apply",
      "label" => "Apply triage proposal",
      "description" =>
        "Applies an approved triage proposal's labels and comments to GitHub with crash-safe idempotency.",
      "category" => "action",
      "role" => "step",
      "pluginId" => nil,
      "inputs" => [
        %{"id" => "proposal", "label" => "Proposal", "type" => "any", "optional" => false}
      ],
      "outputs" => [
        %{"id" => "applied", "label" => "Applied", "type" => "boolean"},
        %{"id" => "runId", "label" => "Run id", "type" => "text"},
        %{"id" => "operations", "label" => "Operations", "type" => "number"},
        %{"id" => "summary", "label" => "Summary", "type" => "text"}
      ],
      "config" => [],
      "permissions" => ["projects:read", "issues:read", "issues:write"]
    }
  end

  def run(inputs, _config, ctx) do
    with :ok <- running?(),
         {:ok, result} <- apply_input(inputs["proposal"], ctx) do
      {:ok, result}
    end
  end

  defp apply_input(%{"runId" => run_id} = proposal, _ctx)
       when is_binary(run_id) and run_id != "" do
    report = Map.get(proposal, "report")

    if proposal["applicable"] == false and (is_nil(report) or not Triage.applicable?(report)) do
      {:ok,
       %{
         "applied" => false,
         "runId" => run_id,
         "operations" => 0,
         "summary" => proposal["summary"] || ""
       }}
    else
      case IssueTracker.apply_run(run_id) do
        {:ok, run} ->
          {:ok, applied_output(run)}

        {:error, "There is no run " <> _} when is_map(report) ->
          apply_report(run_id, report, proposal["action"] || "followUp")

        {:error, message} ->
          {:error, message}
      end
    end
  end

  defp apply_input(%{"report" => %{} = report} = proposal, ctx) do
    apply_report(flow_run_id(ctx), report, proposal["action"] || "followUp")
  end

  defp apply_input(%{"summary" => _, "items" => _} = report, ctx) do
    apply_report(flow_run_id(ctx), report, "followUp")
  end

  defp apply_input(_other, _ctx) do
    {:error, "Give issue-tracker.apply a proposal from issue-tracker.triage or a triage report."}
  end

  defp apply_report(run_id, raw_report, action) do
    action = if action in Triage.actions(), do: action, else: "followUp"

    with {:ok, report} <- Triage.report(raw_report, action, nil) do
      if Triage.applicable?(report) do
        with {:ok, _run} <- IssueTracker.ensure_flow_run(run_id, report, action),
             {:ok, run} <- IssueTracker.apply_run(run_id) do
          {:ok, applied_output(run)}
        end
      else
        {:ok,
         %{
           "applied" => false,
           "runId" => run_id,
           "operations" => 0,
           "summary" => report["summary"] || ""
         }}
      end
    end
  end

  defp applied_output(run) do
    %{
      "applied" => true,
      "runId" => run["id"],
      "operations" => length(run["done"] || []),
      "summary" => run["summary"] || ""
    }
  end

  defp flow_run_id(ctx) do
    "flow:#{ctx[:run_id] || "run"}:#{ctx[:node_id] || "apply"}"
  end

  defp running? do
    if Process.whereis(IssueTracker),
      do: :ok,
      else: {:error, "The issue-tracker plugin is not running."}
  end
end
