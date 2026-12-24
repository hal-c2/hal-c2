defmodule HalC2Plugins.Maintenance do
  @moduledoc """
  Repository maintenance: the `maintain` skill run by an agent on the repositories
  it follows, on a schedule or when asked, with the user deciding what reaches
  GitHub.

  Each run is a thread of the `maintenance` kind in the repository's project. In
  report mode it works in the project's checkout and changes nothing; in fix mode
  it works in a new worktree on a `maintenance/<date>` branch, committing one
  category at a time behind the repository's own gates. Its agent ends with the
  `maintenance_report` tool (`HalC2Plugins.Maintenance.Report` checks the report
  and redacts it); the report is the pull request's body, under a note of the commits
  made after it (`HalC2Plugins.Maintenance.AfterReport`). What a run does after
  reporting is publishing's choice: keep the branch in HAL-C2, wait for the user to
  open the pull request, or open it at once. Only this plugin pushes and opens it,
  never the agent, and never from or to the default branch, nor while the worktree
  holds work its branch does not: a merge waiting on its commit, or files changed
  or untracked (ignored ones never).

  The schedule runs through the shipped `maintenance` flow (`trigger.schedule` into
  `maintenance.runDue`, `HalC2Plugins.Maintenance.RunDueNode`). Saving schedule
  settings writes the flow's `schedule` node, and canvas edits to that node are
  followed in turn. Runs and the last schedule slot handled per repository are kept
  in `state.json` in the plugin's data directory (`HalC2Plugins.Maintenance.Schedule`
  says when a slot is due, `HalC2Plugins.Maintenance.Runs` how a run moves). GitHub,
  git and the host's threads are asked outside the server, in the caller of a call,
  node or tool, or a process of its own; the server only keeps the runs and slots.
  """
  @behaviour HalC2.Plugins.Extension
  use GenServer

  alias HalC2.Plugins.Host
  alias HalC2Plugins.Maintenance.{AfterReport, Report, RunDueNode, Runs, Schedule}

  @id "maintenance"
  @flow_id "maintenance"
  @named_files 5
  @flow_stream "flow:plugin:#{@id}:#{@flow_id}"
  @schedule_node "schedule"
  @cleared_schedule_keys ~w(runAt everyMinutes everyMs webhook)
  @schedule_override_keys Enum.map(
                            ~w(timeOfDay weekdays) ++ @cleared_schedule_keys,
                            &("config." <> &1)
                          )
  @flow_sync_retry_ms 50
  @flow_sync_max_attempts 25
  @kind "maintenance"
  @report_tool "maintenance_report"
  @repository ~r{^[\w.-]+/[\w.-]+$}
  @kept_finished 50
  @skill Path.expand("../skill/SKILL.md", __DIR__)
  # A repository's own copy of the skill, preferred over the one shipped here.
  @own_skills [".agents/skills/maintain/SKILL.md", ".claude/skills/maintain/SKILL.md"]

  # --- extension ------------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

  # A save reaches the running server, so runs under way keep going.
  @impl HalC2.Plugins.Extension
  def settings_changed(pid, settings, _old), do: GenServer.call(pid, {:settings, settings})

  @impl HalC2.Plugins.Extension
  # Choices are checked by the host against plugin.json; these are what it cannot check.
  def validate_settings(settings) do
    repositories = settings["repositories"] || []
    categories = settings["categories"] || []
    instructions = settings["instructions"] || %{}

    cond do
      not (is_list(repositories) and
               Enum.all?(repositories, &(is_binary(&1) and Regex.match?(@repository, &1)))) ->
        {:error, "repositories: give each as owner/name."}

      settings["schedule"] != "manual" and not Schedule.time?(settings["time"]) ->
        {:error, "time: give the time of day as HH:MM, such as 06:00."}

      not (is_list(categories) and categories != [] and
               Enum.all?(categories, &(&1 in Report.categories()))) ->
        {:error, "categories: pick from #{Enum.join(Report.categories(), ", ")}."}

      not is_boolean(settings["securityOnly"] || false) ->
        {:error, "securityOnly: on or off."}

      not (is_binary(settings["provider"]) and String.trim(settings["provider"]) != "") ->
        {:error, "provider: name the agent that runs maintenance."}

      not is_binary(settings["model"] || "") ->
        {:error, "model: give it as text, or leave it empty for the agent's default."}

      not is_map(settings["modelOptions"] || %{}) ->
        {:error, "modelOptions: give an object such as {\"effort\": \"high\"}."}

      not (is_number(settings["concurrency"]) and settings["concurrency"] >= 1) ->
        {:error, "concurrency: at least one run at once."}

      String.trim(settings["prompt"] || "") == "" ->
        {:error, "prompt: the prompt cannot be empty."}

      not (is_map(instructions) and
               Enum.all?(instructions, fn {repo, text} ->
                 Regex.match?(@repository, repo) and is_binary(text)
               end)) ->
        {:error, "instructions: give an object of owner/name to text."}

      true ->
        :ok
    end
  end

  # The `maintenance.runDue` node the `maintenance` flow runs on its schedule.
  @impl HalC2.Plugins.Extension
  def node_types, do: [RunDueNode]

  @doc """
  Plans and starts scheduled maintenance runs for repositories whose slot is due.
  Called by `HalC2Plugins.Maintenance.RunDueNode` when the shipped `maintenance`
  flow runs.
  """
  def run_due(event \\ %{}) do
    case GenServer.call(__MODULE__, {:plan_due, event}, 30_000) do
      {:ok, starting, settings} ->
        started =
          for repository <- starting,
              scheduled(repository, settings) == :started,
              do: repository

        {:ok, started}

      error ->
        error
    end
  catch
    :exit, {:noproc, _} -> {:error, "The maintenance plugin is not running."}
    :exit, _ -> {:error, "The maintenance plugin is not responding."}
  end

  @impl HalC2.Plugins.Extension
  def call("maintenance", _input, _context), do: {:ok, GenServer.call(__MODULE__, :snapshot)}

  # What the settings page offers: the agents and models, and the repositories of
  # this MC's GitHub projects, the ones a run can start in.
  def call("settings", _input, context) do
    case Host.providers(@id) do
      {:ok, providers} ->
        {:ok,
         %{
           "settings" => context.settings,
           "providers" => providers,
           "repositories" =>
             for(
               %{"repository" => repository} <- projects(),
               uniq: true,
               do: repository
             )
         }}

      _ ->
        {:error, "The MC would not list its agents."}
    end
  end

  # Run now, and rerun: a new run of the repository with the settings as they are.
  def call("run", %{"repository" => repository}, context) when is_binary(repository),
    do: start(repository, "manual", context.settings)

  # The run is cancelled before its agent is stopped, so a report it races in with
  # is refused rather than kept.
  def call("cancel", %{"runId" => run_id}, _context) when is_binary(run_id) do
    with {:ok, run} <- GenServer.call(__MODULE__, {:cancel, run_id}) do
      try do
        Host.stop_thread(@id, run["threadId"])
      catch
        :exit, _ -> :ok
      end

      {:ok, run}
    end
  end

  def call("dismiss", %{"runId" => run_id}, _context) when is_binary(run_id),
    do: GenServer.call(__MODULE__, {:dismiss, run_id})

  def call("publish", %{"runId" => run_id}, _context) when is_binary(run_id) do
    with {:ok, run} <- GenServer.call(__MODULE__, {:claim, run_id}) do
      case publish(run) do
        {:uncommitted, message} -> {:error, message}
        result -> result
      end
    end
  end

  def call(method, _input, _context), do: {:error, "maintenance has no method #{method}."}

  # A run's turn ended: one that never reported failed, and its thread is settled
  # so it leaves the working part of the sidebar. One stopped at a usage limit is
  # left running and unsettled, for the MC to resume once the limit resets.
  @impl HalC2.Plugins.Extension
  def handle_event(%{"type" => "turn.finished", "threadId" => thread_id} = event, _context) do
    if GenServer.call(__MODULE__, {:finished, thread_id, event["error"], event["errorClass"]}) ==
         :ours,
       do: organize(thread_id, %{"settled" => true})

    :ok
  end

  def handle_event(_event, _context), do: :ok

  # --- agent tools ----------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def agent_tools(%{thread_id: thread_id}) when is_binary(thread_id) do
    if GenServer.call(__MODULE__, {:of_thread, thread_id}), do: [report_tool()], else: []
  end

  def agent_tools(_context), do: []

  defp report_tool do
    item = fn required, properties ->
      %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "required" => required,
          "properties" => Map.new(properties, &{&1, %{"type" => "string"}})
        }
      }
    end

    %{
      "name" => @report_tool,
      "description" =>
        "Report this maintenance run, once, at its end, even when nothing changed (again only if the answer asks you to). Your report becomes the pull request body. Give a summary, one entry per category of the run with what you applied (each commit's title and sha), what you deferred (the item, why, and the command a human would run) and findings to discuss, and the gate you ran with its result. Summarise tool output; never include tokens or keys.",
      "inputSchema" => %{
        "type" => "object",
        "required" => ["summary", "categories", "gate"],
        "properties" => %{
          "summary" => %{"type" => "string"},
          "categories" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["category"],
              "properties" => %{
                "category" => %{"type" => "string", "enum" => Report.categories()},
                "applied" => item.(["title"], ["title", "commit"]),
                "deferred" => item.(["item", "reason"], ["item", "reason", "command"]),
                "findings" => %{"type" => "array", "items" => %{"type" => "string"}}
              }
            }
          },
          "gate" => %{
            "type" => "object",
            "required" => ["result"],
            "properties" => %{
              "command" => %{"type" => "string"},
              "result" => %{"type" => "string", "enum" => Report.results()},
              "details" => %{"type" => "string"}
            }
          }
        }
      }
    }
  end

  # The branch's commit is read before the report is kept, so one made meanwhile counts
  # as made after it.
  @impl HalC2.Plugins.Extension
  def call_agent_tool(@report_tool, arguments, %{thread_id: thread_id}) do
    commit = commit_now(GenServer.call(__MODULE__, {:of_thread, thread_id}))

    with {:ok, run} <- GenServer.call(__MODULE__, {:report, thread_id, arguments, commit}) do
      run = if run["status"] == "publishing", do: published_now(run), else: run
      {:ok, %{"reported" => true, "status" => run["status"], "next" => next(run)}}
    end
  end

  def call_agent_tool(name, _arguments, _context),
    do: {:error, "maintenance has no tool #{name}."}

  # The commit a run's branch is at, or nil when it has none or git does not say.
  defp commit_now(%{"branch" => branch} = run) when is_binary(branch) do
    case worktree(run) do
      {:ok, path} -> AfterReport.reported_at(path, branch)
      _ -> nil
    end
  end

  defp commit_now(_run), do: nil

  # An automatic run is published by the agent's own report call, so the agent
  # hears how it went.
  defp published_now(run) do
    case publish(run) do
      {:ok, run} ->
        run

      {reason, message} ->
        Map.merge(run, %{
          "status" => "waiting",
          "publishError" => message,
          "uncommitted" => reason == :uncommitted
        })
    end
  end

  defp next(%{"status" => "published", "prUrl" => url}),
    do: "The pull request is open: #{url}. You are done; do not push or change it."

  defp next(%{"status" => "waiting", "uncommitted" => true, "publishError" => error}),
    do:
      "The pull request was not opened: #{error} Commit what belongs on your branch and delete or restore the rest, then call #{@report_tool} again with the whole report: that opens it. Do not push or open it yourself."

  defp next(%{"status" => "waiting", "publishError" => error}) when is_binary(error),
    do:
      "Opening the pull request failed (#{error}). The user can retry from the Maintenance page. Do not push or open it yourself."

  defp next(%{"status" => "waiting"}),
    do:
      "Your branch waits for the user to open its pull request. Do not push it or open a pull request."

  defp next(%{"status" => "kept"}),
    do: "Your branch stays in HAL-C2. Do not push it or open a pull request."

  defp next(_run), do: "The report is kept. You are done."

  # --- starting a run -------------------------------------------------------------------

  # A run of `repository`, in the caller: its project, then whether a maintenance
  # pull request is already open (the run is skipped), then the run is claimed
  # (refused while another holds the repository), then its thread starts.
  defp start(repository, trigger, settings) do
    thread_id = uuid()
    today = Date.to_iso8601(local_date())
    mode = settings["mode"]
    security_only = settings["securityOnly"] == true
    categories = if security_only, do: ["security-alerts"], else: ordered(settings["categories"])

    run = %{
      "id" => uuid(),
      "repository" => repository,
      "trigger" => trigger,
      "mode" => mode,
      "categories" => categories,
      "securityOnly" => security_only,
      "date" => today,
      "threadId" => thread_id,
      "status" => "running",
      "createdAt" => System.system_time(:millisecond),
      "error" => nil
    }

    with {:ok, project} <- project_for(repository),
         run = Map.put(run, "projectId", project["id"]),
         {:ok, open} <- open_maintenance(project, repository) do
      if open do
        GenServer.call(__MODULE__, {:skipped, skipped(run, open)})
      else
        launch(run, project, settings)
      end
    end
  end

  defp skipped(run, pr) do
    Map.merge(run, %{
      "status" => "skipped",
      "prUrl" => pr["url"],
      "error" =>
        "#{pr["url"] || "A maintenance pull request"} (#{pr["headBranch"]}) is still open. Merge or close it first.",
      "finishedAt" => System.system_time(:millisecond)
    })
  end

  defp launch(run, project, settings) do
    root = project["root"]

    {workspace, run} =
      if run["mode"] == "fix" do
        base = default_branch(root)
        branch = free_branch(root, "maintenance/" <> run["date"])

        {%{
           "type" => "worktree",
           "baseRef" => base,
           "branch" => branch,
           "startFromOrigin" => true
         }, Map.merge(run, %{"branch" => branch, "base" => base})}
      else
        {%{"type" => "root"}, Map.put(run, "base", default_branch(root))}
      end

    with {:ok, model} <- model(settings),
         {:ok, run} <- GenServer.call(__MODULE__, {:started, run, settings["concurrency"]}) do
      launched =
        try do
          Host.launch_thread(
            @id,
            @kind,
            %{
              "threadId" => run["threadId"],
              "projectId" => project["id"],
              "title" => "Maintain #{run["repository"]} #{run["date"]}",
              "modelSelection" => model,
              "runtimeMode" => settings["runtimeMode"],
              "interactionMode" => "default",
              "workspaceStrategy" => workspace,
              "initialMessage" => %{"text" => prompt(settings, run, root), "attachments" => []}
            },
            listed: true
          )
        rescue
          e -> {:error, Exception.message(e)}
        catch
          :exit, reason -> {:error, Exception.format_exit(reason)}
        end

      case launched do
        {:ok, _} ->
          {:ok, run}

        {:error, error} ->
          message = message(error)
          GenServer.call(__MODULE__, {:start_failed, run["id"], message})
          {:error, message}
      end
    end
  end

  # The settings' prompt, then what the plugin requires of every run, which a
  # changed prompt cannot leave out.
  defp prompt(settings, run, root) do
    values = %{
      "repository" => run["repository"],
      "mode" => run["mode"],
      "categories" => Enum.join(run["categories"], ", "),
      "branch" => run["branch"] || "",
      "base" => run["base"] || "",
      "date" => run["date"],
      "skill" => skill(root)
    }

    own = String.trim((settings["instructions"] || %{})[run["repository"]] || "")

    ([fill(settings["prompt"], values)] ++
       if(own == "", do: [], else: ["Instructions for #{run["repository"]}:\n\n" <> own]) ++
       [guardrails(run)])
    |> Enum.join("\n\n")
  end

  defp guardrails(run) do
    categories = Enum.join(run["categories"], ", ")

    mode =
      if run["mode"] == "report" do
        [
          "This is a report run: change nothing. Do not edit files, commit, make branches or push. Everything you would apply goes in the report as deferred, with the command a human would run."
        ]
      else
        [
          "You work on the branch #{run["branch"]}, made from #{run["base"]}, in this worktree. Commit only on #{run["branch"]}. Never commit to, merge into or push #{run["base"]} or any other branch. Do not push at all, and do not open a pull request: HAL-C2 does that once the user decides.",
          "Make one commit per category, titled `chore(deps): …`, `fix(security): …`, `docs: …` or `test: …`. Commit a category only after the repository's own gates pass (its test, lint and typecheck commands, from its docs, CI configuration or task runner). An item that makes a gate fail is reverted and deferred, with why.",
          "Always defer major version bumps, and any dependency pinned with a comment saying why, to the report. Never apply them.",
          "Leave nothing uncommitted: before you report, commit what belongs on the branch and delete or restore the rest, such as gate logs and scratch files. The pull request is not opened over uncommitted work."
        ]
      end

    security =
      if run["securityOnly"],
        do: [
          "Security only: fix the repository's open security advisories and nothing else, each with the smallest upgrade that resolves it. Defer an advisory that needs a major bump."
        ],
        else: []

    rules =
      mode ++
        security ++
        [
          "Summarise scanner, audit and log output in your own words; never paste it raw. Never write tokens, keys, passwords or private key blocks into files, commits or the report.",
          "End by reporting with the #{@report_tool} tool, even when nothing changed: a summary, an entry for each category (#{categories}) with what you applied (commit title and sha), what you deferred (item, reason, and the command a human would run) and findings to discuss, and the gate you ran with its result. The report is the pull request's body."
        ]

    "Rules for this run:\n\n" <> Enum.map_join(rules, "\n", &("- " <> &1))
  end

  # The skill the agent follows: the repository's own when it has one, else the copy
  # shipped with this plugin.
  defp skill(root) do
    case Enum.find(@own_skills, &File.regular?(Path.join(root || "", &1))) do
      nil -> @skill
      own -> "#{own} (this repository's own)"
    end
  end

  defp fill(template, values) do
    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn whole, key -> values[key] || whole end)
  end

  defp ordered(categories), do: Enum.filter(Report.categories(), &(&1 in (categories || [])))

  # An open pull request of the repository from a maintenance branch, or nil.
  defp open_maintenance(project, repository) do
    case Host.pull_requests(@id, "list", %{"projectIds" => [project["id"]], "state" => "open"}) do
      {:ok, list} ->
        case list["errors"] || [] do
          [] ->
            {:ok,
             Enum.find(list["entries"] || [], fn entry ->
               same?(entry["repository"], repository) and
                 String.starts_with?(entry["headBranch"] || "", "maintenance/")
             end)}

          errors ->
            {:error,
             "Could not look for an open maintenance pull request: " <>
               Enum.map_join(errors, " ", &(&1["message"] || inspect(&1)))}
        end

      {:error, error} ->
        {:error, "Could not look for an open maintenance pull request: " <> message(error)}
    end
  end

  # --- publishing -----------------------------------------------------------------------

  # Pushes a claimed run's branch and opens its pull request against its base,
  # with the report as the body, in the caller. Only a maintenance branch that is
  # checked out in the run's worktree, with nothing left uncommitted there and
  # commits on its base, is pushed. The description is made for one commit and that
  # commit is pushed, so one that lands meanwhile stays local rather than going up
  # unnamed. `{:uncommitted, message}` is the refusal a commit answers.
  defp publish(run) do
    result =
      try do
        with :ok <- writable(),
             {:ok, path} <- worktree(run),
             {:ok, _} <- branch_checked_out(path, run),
             :ok <- committed(path),
             {:ok, commit} <- AfterReport.tip(path, run["branch"]),
             {:ok, base} <- ahead(path, run, commit),
             since = AfterReport.since(path, run["reportCommit"], commit, base),
             {:ok, _} <- push(path, run["branch"], commit),
             do: open_pull_request(path, run, Report.described(run["body"] || "", since))
      rescue
        e -> {:error, "Opening the pull request raised: " <> Exception.message(e)}
      end

    case result do
      {:ok, url} ->
        GenServer.call(__MODULE__, {:published, run["id"], url})

      {reason, message} ->
        GenServer.call(
          __MODULE__,
          {:publish_failed, run["id"], message, reason == :uncommitted}
        )

        {reason, message}
    end
  end

  defp writable do
    if Host.granted?(@id, "pullRequests:write"),
      do: :ok,
      else:
        {:error,
         "maintenance was not granted the permission to open pull requests (pullRequests:write)."}
  end

  defp worktree(run) do
    case Host.thread(@id, run["threadId"]) do
      {:ok, %{"worktreePath" => path}} when is_binary(path) and path != "" -> {:ok, path}
      {:ok, _} -> {:error, "The run's thread has no worktree any more."}
      error -> error
    end
  end

  defp branch_checked_out(path, %{"branch" => "maintenance/" <> _ = branch, "base" => base})
       when branch != base do
    case git(path, ["rev-parse", "--abbrev-ref", "HEAD"]) do
      {:ok, ^branch} ->
        {:ok, branch}

      {:ok, other} ->
        {:error,
         "The worktree is on #{other}, not #{branch}. Check it out again to open the pull request."}

      error ->
        error
    end
  end

  defp branch_checked_out(_path, run),
    do: {:error, "#{run["branch"] || "No branch"} is not a maintenance branch; it is not pushed."}

  # Nothing in the worktree at `path` is left out of its branch. A merge is asked
  # for apart from the files: one resolved to HEAD's tree changes none. What counts
  # as changed is what Create PR counts: untracked files too, a submodule whatever
  # `diff.ignoreSubmodules` says, ignored files and the MC's own never. git only warns
  # of a folder it may not read, and lists nothing for it.
  # sobelow_skip ["Traversal.FileModule"]
  defp committed(path) do
    status = ~w(status --porcelain -z --no-renames --untracked-files=normal
                --ignore-submodules=none --) ++ HalC2.Workspace.git_scope(path).all

    with {:ok, git_dir, _} <- read_git(path, ["rev-parse", "--absolute-git-dir"]),
         {:ok, status, warned} <- read_git(path, status),
         :ok <- read_whole(warned) do
      files =
        for <<_::binary-size(3), file::binary>> <- :binary.split(status, <<0>>, [:global]),
            do: file

      case File.stat(Path.join(String.trim_trailing(git_dir, "\n"), "MERGE_HEAD")) do
        {:ok, _} ->
          {:uncommitted,
           "A merge in the worktree waits on its commit#{named(files)}. " <>
             "Commit it before opening the pull request."}

        {:error, :enoent} when files == [] ->
          :ok

        {:error, :enoent} ->
          {:uncommitted,
           "The worktree has uncommitted changes#{named(files)}. " <>
             "Commit or remove them before opening the pull request."}

        {:error, reason} ->
          {:error, "Could not look for a merge in the worktree: #{:file.format_error(reason)}."}
      end
    end
  end

  defp named([]), do: ""

  defp named(files) do
    {shown, rest} = Enum.split(files, @named_files)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    names =
      Enum.map_join(shown, ", ", &if(String.valid?(&1), do: Report.redact(&1), else: inspect(&1)))

    " (#{names}#{more})"
  end

  defp read_whole(warned) do
    if warned =~ "could not open directory",
      do: {:error, "git could not read the whole worktree: " <> said(warned)},
      else: :ok
  end

  # git's answer for parsing, and apart from it what it warned of, in English.
  defp read_git(cwd, args) do
    case HalC2.Git.run(cwd, args) do
      {:ok, %{status: 0, out: out, err: err}} -> {:ok, out, err}
      {:ok, %{err: err}} -> {:error, "git #{hd(args)} failed: " <> said(err)}
      {:error, reason} -> {:error, "git #{hd(args)} failed: " <> reason}
    end
  end

  # The ref of the run's base that `commit` has commits on.
  defp ahead(path, run, commit) do
    base =
      if match?({:ok, _}, git(path, ["rev-parse", "--verify", "-q", "origin/#{run["base"]}"])),
        do: "origin/#{run["base"]}",
        else: run["base"]

    case git(path, ["rev-list", "--count", "--end-of-options", "#{base}..#{commit}"]) do
      {:ok, "0"} -> {:error, "#{run["branch"]} has no commits on #{run["base"]}."}
      {:ok, _count} -> {:ok, base}
      error -> error
    end
  end

  # Pushes `commit` as `branch`. `push -u` sets no upstream when it is given a commit, so
  # what it would set is set after; a pull request does not fail for want of it.
  defp push(path, branch, commit) do
    with {:ok, _} = pushed <- git(path, ["push", "origin", "#{commit}:refs/heads/#{branch}"]) do
      git(path, ["config", "branch.#{branch}.remote", "origin"])
      git(path, ["config", "branch.#{branch}.merge", "refs/heads/#{branch}"])
      pushed
    end
  end

  # The body goes on stdin, so no file of it is left behind.
  defp open_pull_request(path, run, body) do
    fields = %{
      "repository" => run["repository"],
      "base" => run["base"],
      "head" => run["branch"],
      "title" => "chore: repository maintenance #{run["date"]}",
      "body" => body
    }

    case Host.open_pull_request(@id, path, fields) do
      {:ok, out} ->
        case Regex.run(~r{https://\S+/pull/\d+}, out) do
          [url] -> {:ok, url}
          _ -> {:error, "gh opened no pull request: " <> said(out)}
        end

      {:error, detail} ->
        {:error, "gh pr create failed: " <> said(detail)}
    end
  end

  defp git(cwd, args) do
    case System.cmd("git", args,
           cd: cwd,
           stderr_to_stdout: true,
           env: HalC2.Subprocess.Env.overlay([{"GIT_TERMINAL_PROMPT", "0"}])
         ) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, "git #{hd(args)} failed: " <> said(out)}
    end
  rescue
    e in [ErlangError, File.Error] -> {:error, "git #{hd(args)} failed: " <> Exception.message(e)}
  end

  defp said(out),
    do:
      out
      |> Report.redact()
      |> String.split("\n", trim: true)
      |> Enum.map_join(" ", &String.trim/1)

  # --- the repository -------------------------------------------------------------------

  # This MC's GitHub projects: what the settings offer, what the page lists a
  # repository's project from, and what a run starts in.
  defp projects do
    case Host.projects(@id) do
      {:ok, projects} ->
        Enum.filter(projects, &(&1["kind"] == "github" and is_binary(&1["repository"])))

      _ ->
        []
    end
  end

  # The project whose remote is `repository`: its runs work in it.
  defp project_for(repository, projects \\ projects()) do
    case Enum.find(projects, &same?(&1["repository"], repository)) do
      nil ->
        {:error,
         "No project on this MC has #{repository} as its remote. Add a checkout of it as a project."}

      project ->
        {:ok, project}
    end
  end

  defp same?(a, b), do: String.downcase(a || "") == String.downcase(b || "")

  # The branch origin's HEAD names, else the one checked out: what a fix run
  # branches from and opens its pull request against.
  defp default_branch(root) do
    case git(root, ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]) do
      {:ok, "origin/" <> branch} ->
        branch

      _ ->
        case git(root, ["rev-parse", "--abbrev-ref", "HEAD"]) do
          {:ok, branch} when branch != "HEAD" -> branch
          _ -> "main"
        end
    end
  end

  # A second run on the same day takes the next free name, `-2`, `-3`…
  defp free_branch(root, base) do
    taken =
      case git(root, ["branch", "--all", "--format=%(refname:short)"]) do
        {:ok, out} ->
          out
          |> String.split("\n", trim: true)
          |> Enum.map(&String.replace_prefix(&1, "origin/", ""))

        _ ->
          []
      end

    Enum.find([base | Enum.map(2..99, &"#{base}-#{&1}")], base, &(&1 not in taken))
  end

  # Settles a thread of ours, best effort: an MC that did not grant it, or a thread
  # already gone, changes nothing else.
  defp organize(thread_id, changes) do
    Host.organize_thread(@id, thread_id, changes)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp message(error) when is_binary(error), do: error
  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(error), do: inspect(error)

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::32, b::16, 4::4, c::12, 2::2, d::62>>, case: :lower)

    Enum.map_join([{0, 8}, {8, 4}, {12, 4}, {16, 4}, {20, 12}], "-", fn {at, length} ->
      binary_part(hex, at, length)
    end)
  end

  defp local_now, do: NaiveDateTime.from_erl!(:calendar.local_time())
  defp local_date, do: NaiveDateTime.to_date(local_now())

  # When a local or UTC time is, in milliseconds since the epoch, for the page.
  defp epoch_ms(nil), do: nil
  defp epoch_ms({:local, %NaiveDateTime{} = local}), do: epoch_ms(local)
  defp epoch_ms({:utc, %DateTime{} = utc}), do: DateTime.to_unix(utc, :millisecond)

  defp epoch_ms(%NaiveDateTime{} = local) do
    case :calendar.local_time_to_universal_time_dst(NaiveDateTime.to_erl(local)) do
      [utc | _] ->
        utc
        |> NaiveDateTime.from_erl!()
        |> DateTime.from_naive!("Etc/UTC")
        |> DateTime.to_unix(:millisecond)

      [] ->
        nil
    end
  end

  # The model selection: the picked model with the options it offers, else the
  # agent's default model.
  defp model(settings) do
    instance = settings["provider"]
    wanted = String.trim(settings["model"] || "")
    chosen = settings["modelOptions"] || %{}
    {:ok, providers} = Host.providers(@id)

    case Enum.find(providers, &(&1["instanceId"] == instance)) do
      nil ->
        {:error, "There is no agent #{instance} on this MC; pick one in the settings."}

      %{"models" => models} ->
        found = Enum.find(models, &(&1["slug"] == wanted))

        cond do
          wanted != "" and found == nil ->
            {:ok,
             selection(
               instance,
               wanted,
               Enum.map(chosen, fn {id, v} -> %{"id" => id, "value" => v} end)
             )}

          model = found || Enum.find(models, & &1["isDefault"]) || List.first(models) ->
            {:ok, selection(instance, model["slug"], options(model["options"] || [], chosen))}

          true ->
            {:error, "#{instance} has no models; pick one in the settings."}
        end
    end
  end

  defp selection(instance, slug, []), do: %{"instanceId" => instance, "model" => slug}

  defp selection(instance, slug, options),
    do: %{"instanceId" => instance, "model" => slug, "options" => options}

  defp options(descriptors, chosen) do
    for descriptor <- descriptors,
        value = chosen[descriptor["id"]],
        value != nil,
        option?(descriptor, value),
        do: %{"id" => descriptor["id"], "value" => value}
  end

  defp option?(%{"type" => "boolean"}, value), do: is_boolean(value)

  defp option?(descriptor, value),
    do: is_binary(value) and Enum.any?(descriptor["options"] || [], &(&1["id"] == value))

  # --- server ---------------------------------------------------------------------------

  @impl GenServer
  def init(settings) do
    saved = read_state()
    runs = Enum.map(saved["runs"] || [], &Runs.revive/1)
    saved_schedule = saved["schedule"]
    saved_slots = load_slots(saved["slots"], saved_schedule)

    # Slots handled under another schedule say nothing about this one. If initial
    # flow sync adopts a canvas override matching `saved_schedule`, `sync_flow/1`
    # restores `saved_slots` before the first `:plan` runs.
    {slots, deferred_schedule, deferred_slots} =
      if saved_schedule in [nil, schedule_key(settings)],
        do: {saved_slots, nil, nil},
        else: {%{}, saved_schedule, saved_slots}

    # Settings saved while the plugin was off are a save it never took (#3022): their
    # schedule goes to the node as a save's would, over a canvas edit made while it was
    # off too, since which came last cannot be known.
    saved_while_off = saved["settingsSchedule"] not in [nil, schedule_key(settings)]

    state =
      %{
        settings: settings,
        runs: runs,
        slots: slots,
        pending: %{},
        pending_monitors: %{},
        repositories: [],
        flow_watch: nil,
        flow_synced: false,
        flow_sync_timer: nil,
        flow_sync_attempts: 0,
        pending_push: saved_while_off,
        plan_deferred: false,
        schedule_override: nil,
        custom_stamp: nil,
        last_node_config: nil,
        last_node_revision: nil,
        synced_node_config: saved["syncedNodeConfig"],
        synced_node_revision: saved["syncedNodeRevision"],
        saved_schedule: deferred_schedule,
        saved_slots: deferred_slots
      }
      |> watch_flow()

    # Defer initial flow sync past `init/1` so `HalC2.Plugins.reconcile/1` can
    # populate `@flows` via `sync/1` before `Host.edit_flow/3` runs.
    send(self(), :sync_flow)

    # One plan on start: seeds slots for new repositories, refreshes `nextRunAt`
    # for the page, and runs any slot missed while the MC was off once
    # (`HalC2.ScheduledTasks` skips fixed-time runs missed by more than ten
    # minutes). Ongoing ticks come from the shipped `maintenance` flow's
    # `trigger.schedule` node, not a private timer here.
    send(self(), :plan)

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:snapshot, _from, state), do: {:reply, snapshot(state), state}

  def handle_call({:settings, settings}, _from, state) do
    same = schedule_key(settings) == schedule_key(state.settings)

    state =
      if same do
        %{state | settings: settings}
      else
        # A start still pending gives back no slot of another schedule.
        pending = Map.new(state.pending, &{elem(&1, 0), nil})

        next =
          %{
            state
            | settings: settings,
              slots: %{},
              pending: pending,
              schedule_override: nil,
              custom_stamp: nil,
              saved_schedule: nil,
              saved_slots: nil,
              plan_deferred: false,
              pending_push: true
          }
          |> push_settings_to_flow()

        next =
          if next.flow_synced do
            next |> cancel_flow_sync_timer() |> Map.put(:flow_sync_attempts, 0)
          else
            schedule_flow_sync(%{next | flow_sync_attempts: 0})
          end

        write_state(next)
        next
      end

    send(self(), :plan)
    {:reply, :ok, state}
  end

  def handle_call({:plan_due, event}, {caller_pid, _tag}, state) do
    state = if state.flow_synced, do: state, else: sync_flow(state)
    {starting, state} = plan_state(state, event || %{})
    state = monitor_pending(state, caller_pid, starting)
    {:reply, {:ok, starting, state.settings}, state}
  end

  def handle_call({:of_thread, thread_id}, _from, state),
    do: {:reply, Enum.find(state.runs, &(&1["threadId"] == thread_id)), state}

  # A scheduled start stops pending once it is decided here. One refused only for
  # the runs at once gives its slot back, so the repository stays due rather than
  # failing, and starts when a run ends.
  def handle_call({:started, run, limit}, _from, state) do
    {previous, state} = pop_pending(state, run)

    case started(run, limit, state) do
      {:busy, _message} when previous != :none ->
        state =
          %{state | slots: Schedule.give_back(state.slots, run["repository"], previous)}
          |> maybe_clear_custom_stamp()

        write_state(state)
        {:reply, {:error, :later}, state}

      {:busy, message} ->
        {:reply, {:error, message}, maybe_clear_custom_stamp(state)}

      {:ok, run} ->
        state = state |> maybe_clear_custom_stamp() |> put_runs([run | state.runs])
        {:reply, {:ok, run}, state}

      error ->
        if previous != :none, do: send(self(), :plan)
        {:reply, error, maybe_clear_custom_stamp(state)}
    end
  end

  def handle_call({:skipped, run}, _from, state) do
    {previous, state} = pop_pending(state, run)
    if previous != :none, do: send(self(), :plan)

    state =
      state
      |> maybe_clear_custom_stamp()
      |> put_runs([run | state.runs])

    {:reply, {:ok, run}, state}
  end

  def handle_call({:start_failed, run_id, message}, _from, state) do
    state =
      change(state, run_id, fn run ->
        {:ok,
         Map.merge(run, %{
           "status" => "failed",
           "error" => message,
           "finishedAt" => System.system_time(:millisecond)
         })}
      end)
      |> elem(1)

    {:reply, :ok, state}
  end

  def handle_call({:report, thread_id, arguments, commit}, _from, state) do
    case Enum.find(state.runs, &(&1["threadId"] == thread_id)) do
      nil ->
        {:reply, {:error, "This thread is not a maintenance run."}, state}

      run ->
        with :ok <- Runs.reportable(run),
             :ok <- unheld(state.runs, run),
             {:ok, report} <- Report.check(arguments, run),
             {:ok, reported} <-
               Runs.reported(
                 run,
                 report,
                 Report.applied(report),
                 Report.markdown(report, run),
                 state.settings["publishing"],
                 commit
               ) do
          {:reply, {:ok, reported}, put_runs(state, replaced(state.runs, reported))}
        else
          error -> {:reply, error, state}
        end
    end
  end

  def handle_call({:finished, thread_id, error, class}, _from, state) do
    case Enum.find(state.runs, &(&1["threadId"] == thread_id)) do
      nil ->
        {:reply, :theirs, state}

      run ->
        message =
          if is_binary(error) and error != "",
            do: "The agent stopped without reporting: #{error}",
            else:
              "The agent finished without reporting with #{@report_tool}. If it could not reach the tool, check that the project lets agents use HAL-C2's tools."

        {:ok, finished} = Runs.finished(run, message, class)

        state =
          if finished == run, do: state, else: put_runs(state, replaced(state.runs, finished))

        {:reply, if(Runs.working?(finished), do: :paused, else: :ours), state}
    end
  end

  def handle_call({:cancel, run_id}, _from, state), do: step(state, run_id, &Runs.cancel/1)
  def handle_call({:dismiss, run_id}, _from, state), do: step(state, run_id, &Runs.dismiss/1)
  def handle_call({:claim, run_id}, _from, state), do: step(state, run_id, &Runs.claim/1)

  def handle_call({:published, run_id, url}, _from, state),
    do: step(state, run_id, &Runs.published(&1, url))

  def handle_call({:publish_failed, run_id, message, uncommitted}, _from, state),
    do: step(state, run_id, &Runs.publish_failed(&1, message, uncommitted))

  # Whether `run` may start beside the runs there are: `{:busy, message}` when only
  # the runs at once keep it from starting.
  defp started(run, limit, state) do
    holding =
      Enum.find(state.runs, &(&1["repository"] == run["repository"] and Runs.holding?(&1)))

    working = Enum.count(state.runs, &Runs.working?/1)

    cond do
      holding && holding["status"] == "running" ->
        {:error, "#{run["repository"]} has a maintenance run going already."}

      holding ->
        {:error,
         "#{run["repository"]} has a maintenance run #{holding["status"]} for you; open its pull request or dismiss it first."}

      working >= (limit || 1) ->
        {:busy, "#{working} maintenance runs are going already; wait for one to finish."}

      true ->
        {:ok, run}
    end
  end

  # A run that failed and reports late: another run of its repository started since
  # keeps the repository.
  defp unheld(runs, run) do
    if run["status"] != "running" and
         Enum.any?(
           runs,
           &(&1["id"] != run["id"] and &1["repository"] == run["repository"] and
               Runs.holding?(&1))
         ),
       do:
         {:error,
          "Another maintenance run of #{run["repository"]} started after this one failed; your report is not kept. Stop here."},
       else: :ok
  end

  defp step(state, run_id, fun) do
    case change(state, run_id, fun) do
      {{:ok, run}, state} -> {:reply, {:ok, run}, state}
      {error, state} -> {:reply, error, state}
    end
  end

  # Applies `fun` to run `run_id`; a step that answers `{:ok, run}` is kept.
  defp change(state, run_id, fun) do
    case Enum.find(state.runs, &(&1["id"] == run_id)) do
      nil ->
        {{:error, "There is no maintenance run #{run_id}."}, state}

      run ->
        case fun.(run) do
          {:ok, changed} -> {{:ok, changed}, put_runs(state, replaced(state.runs, changed))}
          error -> {error, state}
        end
    end
  end

  @impl GenServer
  def handle_info(:sync_flow, state) do
    state = %{state | flow_sync_timer: nil}
    state = if state.flow_synced, do: state, else: sync_flow(state)

    state =
      if not state.flow_synced and state.flow_sync_timer == nil and
           (state.saved_schedule != nil or state.plan_deferred) do
        if state.plan_deferred, do: send(self(), :plan)
        %{state | saved_schedule: nil, saved_slots: nil, plan_deferred: false}
      else
        state
      end

    {:noreply, state}
  end

  # Plans due repositories on start (boot catch-up and initial slot seeding), after a
  # settings change, or when a finished run frees concurrency room.
  def handle_info(:plan, state) do
    state = if state.flow_synced, do: state, else: sync_flow(state)

    if not state.flow_synced and state.saved_schedule != nil and
         is_reference(state.flow_sync_timer) do
      {:noreply, %{state | plan_deferred: true}}
    else
      state =
        if state.flow_synced or state.flow_sync_timer == nil,
          do: %{state | saved_schedule: nil, saved_slots: nil, plan_deferred: false},
          else: %{state | plan_deferred: false}

      {starting, state} = plan_state(state, nil)
      {:noreply, spawn_scheduled(state, starting)}
    end
  end

  def handle_info({:hal_c2_stream, @flow_stream, {:changed, _seq}}, state),
    do: {:noreply, flow_changed(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{flow_watch: ref} = state),
    do: {:noreply, state |> watch_flow() |> flow_changed()}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, release_pending_monitor(state, ref)}

  def handle_info({:scheduled_failed, run}, state) do
    {previous, state} = pop_pending(state, run)
    if previous != :none, do: send(self(), :plan)

    state =
      state
      |> maybe_clear_custom_stamp()
      |> put_runs([run | state.runs])

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp plan_state(state, event) do
    settings = state.settings
    now = local_now()
    repositories = settings["repositories"] || []

    # A repository whose last run is still going, starting, or waiting for the user
    # lets its slot pass. Scheduled starts still on their way also count toward the
    # runs at once.
    room =
      (settings["concurrency"] || 1) - Enum.count(state.runs, &Runs.working?/1) -
        map_size(state.pending)

    {starting, slots, next, custom_stamp} =
      case effective_settings(state) do
        :custom ->
          stamp =
            cond do
              event != nil -> trigger_stamp(event, now)
              state.custom_stamp != nil -> state.custom_stamp
              true -> nil
            end

          next_custom = Schedule.next_node_run(state.last_node_config, now, DateTime.utc_now())

          if stamp != nil do
            {starting, slots} =
              Schedule.plan_custom(repositories, state.slots, stamp, &held?(state, &1), room)

            {starting, slots, next_custom, stamp}
          else
            {[], Map.take(state.slots, repositories), next_custom, nil}
          end

        effective ->
          {starting, slots} =
            Schedule.plan(effective, repositories, state.slots, now, &held?(state, &1), room)

          {starting, slots, Schedule.next_slot(effective, now), nil}
      end

    pending = Enum.reduce(starting, state.pending, &Map.put(&2, &1, state.slots[&1]))
    projects = projects()

    listed =
      for repository <- repositories do
        last = Enum.find(state.runs, &(&1["repository"] == repository))

        %{
          "repository" => repository,
          "project" =>
            case project_for(repository, projects) do
              {:ok, project} -> project["title"]
              _ -> nil
            end,
          "nextRunAt" => epoch_ms(next),
          "lastRunAt" => last && last["createdAt"]
        }
      end

    state =
      %{
        state
        | slots: slots,
          pending: pending,
          repositories: listed,
          custom_stamp: custom_stamp
      }
      |> maybe_clear_custom_stamp()

    write_state(state)
    broadcast(state)
    {starting, state}
  end

  defp maybe_clear_custom_stamp(%{custom_stamp: nil} = state), do: state

  defp maybe_clear_custom_stamp(%{custom_stamp: stamp} = state) do
    repositories = state.settings["repositories"] || []

    if effective_settings(state) == :custom and
         (map_size(state.pending) > 0 or
            Enum.any?(repositories, &(state.slots[&1] != stamp))) do
      state
    else
      %{state | custom_stamp: nil}
    end
  end

  defp trigger_stamp(%{"firedAt" => fired_at}, _now)
       when is_binary(fired_at) and fired_at != "",
       do: fired_at

  defp trigger_stamp(_event, now),
    do: NaiveDateTime.to_iso8601(%{now | second: 0, microsecond: {0, 0}})

  # --- shipped flow schedule bridge -----------------------------------------------------

  defp watch_flow(state) do
    case Host.watch_flow(@id, @flow_id) do
      {:ok, ref} -> %{state | flow_watch: ref}
      _ -> %{state | flow_watch: nil}
    end
  catch
    :exit, _ -> %{state | flow_watch: nil}
  end

  defp flow_schedule_node do
    case Host.flow_nodes(@id, @flow_id) do
      {:ok, %{@schedule_node => %{"type" => "trigger.schedule"} = node}} -> {:ok, node}
      {:ok, _nodes} -> :missing_node
      _ -> :not_found
    end
  catch
    :exit, _ -> :not_found
  end

  defp sync_flow(state) do
    next =
      if state.pending_push,
        do: push_settings_to_flow(state),
        else: init_flow_schedule(state)

    if next.flow_synced do
      finish_flow_sync(state, next)
    else
      schedule_flow_sync(next)
    end
  end

  defp finish_flow_sync(previous, next) do
    plan_deferred? = next.plan_deferred

    next =
      next
      |> cancel_flow_sync_timer()
      |> Map.merge(%{flow_sync_attempts: 0, plan_deferred: false})

    if next.saved_schedule != nil and effective_schedule_key(next) == next.saved_schedule do
      next = %{next | slots: next.saved_slots || %{}, saved_schedule: nil, saved_slots: nil}
      notify_restored_sync(previous, next, plan_deferred?)
      next
    else
      next = %{next | saved_schedule: nil, saved_slots: nil}
      changed? = effective_schedule_key(previous) != effective_schedule_key(next)
      next = maybe_reset_schedule(previous, next)
      if not changed?, do: notify_unchanged_sync(previous, next, plan_deferred?)
      next
    end
  end

  defp notify_restored_sync(previous, next, plan_deferred?) do
    cond do
      effective_schedule_key(previous) != effective_schedule_key(next) ->
        write_state(next)
        broadcast(next)
        send(self(), :plan)

      synced(next) != synced(previous) ->
        write_state(next)
        if plan_deferred?, do: send(self(), :plan)

      plan_deferred? ->
        send(self(), :plan)

      true ->
        :ok
    end
  end

  defp notify_unchanged_sync(previous, next, plan_deferred?) do
    if synced(next) != synced(previous), do: write_state(next)
    if plan_deferred?, do: send(self(), :plan)
  end

  defp schedule_flow_sync(%{flow_sync_timer: ref} = state) when is_reference(ref), do: state

  defp schedule_flow_sync(%{flow_sync_attempts: attempts} = state)
       when attempts >= @flow_sync_max_attempts,
       do: state

  defp schedule_flow_sync(%{flow_sync_attempts: attempts} = state) do
    attempt = attempts + 1
    delay = min(@flow_sync_retry_ms * attempt, 250)
    ref = Process.send_after(self(), :sync_flow, delay)
    %{state | flow_sync_timer: ref, flow_sync_attempts: attempt}
  end

  defp cancel_flow_sync_timer(%{flow_sync_timer: nil} = state), do: state

  defp cancel_flow_sync_timer(%{flow_sync_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | flow_sync_timer: nil}
  end

  defp init_flow_schedule(state) do
    case flow_schedule_node() do
      :not_found ->
        state

      :missing_node ->
        %{
          state
          | flow_synced: true,
            pending_push: false,
            schedule_override: nil,
            custom_stamp: nil,
            last_node_config: nil,
            last_node_revision: nil,
            synced_node_config: nil,
            synced_node_revision: nil
        }

      {:ok, node} ->
        cond do
          canvas_schedule?(node, synced(state)) -> adopt_node_schedule(state, node)
          # The node this sync read, not a second read: a canvas edit landing after this
          # one is then told apart by its change notice.
          Schedule.to_node_config(state.settings) == :manual -> manual_synced(state, node)
          true -> push_settings_to_flow(state, synced(state))
        end
    end
  end

  # Whether the user gave the node a schedule on the canvas since the plugin last
  # pushed its settings there: one the start-up sync adopts rather than overwrites.
  defp canvas_schedule?(node, {config, revision}) do
    schedule_overridden?(node) and
      (node_fingerprint(node["config"]) == nil or not seen_node?(node, config, revision))
  end

  # The node the plugin last left in step with its settings, as `seen_node?/3` takes it.
  defp synced(state), do: {state.synced_node_config, state.synced_node_revision}

  # Whether `node` is the one the plugin saw as `config` at `revision`. Every change
  # of the node's config gets a new `revision` (`HalC2.Flows.Live.bind/2`), so a
  # canvas edit undone before the plugin reads the node is still told apart. A nil
  # `revision` is a node the plugin wrote itself and did not read back; its config
  # alone is compared.
  defp seen_node?(node, config, revision),
    do: node_fingerprint(node["config"]) == config and revision in [nil, node_revision(node)]

  # "" for a node whose config never changed since it was made.
  defp node_revision(node), do: node["revision"] || ""

  # Writes the settings' schedule to the node. A saved settings change overwrites
  # what the canvas set; the start-up sync passes `synced`, and the push is refused
  # if a canvas edit landed after the sync read the node, so it adopts that instead.
  defp push_settings_to_flow(state, synced \\ :overwrite) do
    case Schedule.to_node_config(state.settings) do
      :manual ->
        case flow_schedule_node() do
          {:ok, node} ->
            manual_synced(state, node)

          :missing_node ->
            %{
              state
              | flow_synced: true,
                pending_push: false,
                schedule_override: nil,
                custom_stamp: nil,
                last_node_config: nil,
                last_node_revision: nil,
                synced_node_config: nil,
                synced_node_revision: nil
            }

          :not_found ->
            %{state | flow_synced: false, schedule_override: nil, custom_stamp: nil}
        end

      {:ok, %{"timeOfDay" => hhmm, "weekdays" => weekdays}} ->
        case edit_schedule_node(hhmm, weekdays, synced) do
          {:ok, _} ->
            # What this push left on the node, not a read of it after: a canvas edit
            # landing after the write is then told apart by its change notice.
            fp = node_fingerprint(%{"timeOfDay" => hhmm, "weekdays" => weekdays})

            %{
              state
              | flow_synced: true,
                pending_push: false,
                schedule_override: nil,
                custom_stamp: nil,
                last_node_config: fp,
                last_node_revision: nil,
                synced_node_config: fp,
                synced_node_revision: nil
            }

          {:error, _} ->
            %{state | flow_synced: false, schedule_override: nil, custom_stamp: nil}
        end
    end
  end

  # `manual` writes nothing: the node as read is the one the settings leave alone.
  defp manual_synced(state, node) do
    fp = node_fingerprint(node["config"])
    revision = node_revision(node)

    %{
      state
      | flow_synced: true,
        pending_push: false,
        schedule_override: nil,
        custom_stamp: nil,
        last_node_config: fp,
        last_node_revision: revision,
        synced_node_config: fp,
        synced_node_revision: revision
    }
  end

  defp edit_schedule_node(hhmm, weekdays, synced) do
    Host.edit_flow(@id, @flow_id, fn
      %{@schedule_node => %{"type" => "trigger.schedule"} = node} when synced != :overwrite ->
        if canvas_schedule?(node, synced),
          do: {:error, :canvas_schedule},
          else: schedule_edits(node["config"], hhmm, weekdays)

      %{@schedule_node => %{"type" => "trigger.schedule", "config" => current}} ->
        schedule_edits(current, hhmm, weekdays)

      _nodes ->
        []
    end)
  catch
    :exit, _ -> {:error, :no_flows}
  end

  defp schedule_edits(current, hhmm, weekdays) do
    cleared =
      for key <- @cleared_schedule_keys,
          not is_nil(current[key]),
          into: %{},
          do: {key, nil}

    same? =
      cleared == %{} and
        Schedule.normalize_time(current["timeOfDay"]) == {:ok, hhmm} and
        Schedule.normalize_weekdays(current["weekdays"]) == {:ok, weekdays}

    if same? do
      []
    else
      config = Map.merge(%{"timeOfDay" => hhmm, "weekdays" => weekdays}, cleared)
      [{:update, @schedule_node, %{"config" => config}}]
    end
  end

  defp flow_changed(state) do
    case flow_schedule_node() do
      :not_found ->
        state

      :missing_node ->
        plan_deferred? = state.plan_deferred

        next =
          %{
            state
            | flow_synced: true,
              pending_push: false,
              plan_deferred: false,
              schedule_override: nil,
              custom_stamp: nil,
              last_node_config: nil,
              last_node_revision: nil,
              synced_node_config: nil,
              synced_node_revision: nil,
              saved_schedule: nil,
              saved_slots: nil
          }
          |> cancel_flow_sync_timer()
          |> Map.put(:flow_sync_attempts, 0)

        changed? = effective_schedule_key(state) != effective_schedule_key(next)
        next = maybe_reset_schedule(state, next)
        if not changed?, do: notify_unchanged_sync(state, next, plan_deferred?)
        next

      {:ok, node} ->
        if not state.flow_synced do
          sync_flow(state)
        else
          if seen_node?(node, state.last_node_config, state.last_node_revision) do
            state
          else
            next = adopt_node_schedule(state, node)
            next = maybe_reset_schedule(state, next)

            if effective_schedule_key(state) == effective_schedule_key(next) and
                 synced(next) != synced(state) do
              write_state(next)
            end

            next
          end
        end
    end
  end

  defp adopt_node_schedule(state, node) do
    fp = node_fingerprint(node["config"])
    untouched? = not schedule_overridden?(node)

    override =
      case Schedule.from_node_config(node["config"]) do
        {:ok, parsed} ->
          cond do
            same_schedule?(parsed, state.settings) -> nil
            untouched? and state.settings["schedule"] == "manual" -> nil
            true -> parsed
          end

        :custom ->
          :custom
      end

    revision = node_revision(node)
    {synced, synced_revision} = if override == nil, do: {fp, revision}, else: {nil, nil}

    %{
      state
      | flow_synced: true,
        pending_push: false,
        schedule_override: override,
        last_node_config: fp,
        last_node_revision: revision,
        synced_node_config: synced,
        synced_node_revision: synced_revision
    }
  end

  defp schedule_overridden?(node) do
    Enum.any?(node["overrides"] || [], &(&1 in @schedule_override_keys))
  end

  defp maybe_reset_schedule(previous, next) do
    if effective_schedule_key(previous) != effective_schedule_key(next) do
      pending = Map.new(next.pending, &{elem(&1, 0), nil})
      next = %{next | slots: %{}, pending: pending, custom_stamp: nil}
      write_state(next)
      broadcast(next)
      send(self(), :plan)
      next
    else
      next
    end
  end

  defp node_fingerprint(config) when is_map(config) do
    time =
      case Schedule.normalize_time(config["timeOfDay"]) do
        {:ok, hhmm} -> hhmm
        :error -> config["timeOfDay"]
      end

    weekdays =
      case Schedule.normalize_weekdays(config["weekdays"]) do
        {:ok, days} -> days
        :error -> config["weekdays"]
      end

    fp = %{
      "timeOfDay" => time,
      "weekdays" => weekdays,
      "runAt" => blank_to_nil(config["runAt"]),
      "everyMinutes" => config["everyMinutes"],
      "everyMs" => config["everyMs"]
    }

    if is_map(config["webhook"]), do: Map.put(fp, "webhook", true), else: fp
  end

  defp node_fingerprint(_), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  defp same_schedule?(%{"schedule" => "daily", "time" => time}, %{"schedule" => "daily"} = s),
    do: Schedule.normalize_time(s["time"]) == {:ok, time}

  defp same_schedule?(
         %{"schedule" => "weekly", "weekday" => day, "time" => time},
         %{"schedule" => "weekly", "weekday" => day} = s
       ),
       do: Schedule.normalize_time(s["time"]) == {:ok, time}

  defp same_schedule?(_, _), do: false

  defp effective_settings(%{schedule_override: :custom}), do: :custom

  defp effective_settings(%{schedule_override: %{} = override, settings: settings}),
    do: Map.merge(settings, override)

  defp effective_settings(%{settings: settings}), do: settings

  defp effective_schedule_key(%{schedule_override: :custom, last_node_config: node}),
    do: %{"schedule" => "custom", "node" => node}

  defp effective_schedule_key(%{schedule_override: %{} = override, settings: settings}),
    do: schedule_key(Map.merge(settings, override))

  defp effective_schedule_key(%{settings: settings}), do: schedule_key(settings)

  defp load_slots(slots, %{"schedule" => "custom"}) when is_map(slots) do
    for {repo, stamp} <- slots,
        is_binary(repo) and is_binary(stamp) and stamp != "",
        into: %{},
        do: {repo, stamp}
  end

  defp load_slots(slots, _schedule) when is_map(slots) do
    for {repo, stamp} <- slots,
        is_binary(repo) and Schedule.local_slot?(stamp),
        into: %{},
        do: {repo, stamp}
  end

  defp load_slots(_slots, _schedule), do: %{}

  # A scheduled run that cannot start is kept as a failed run, so the page says why.
  defp scheduled(repository, settings) do
    case start(repository, "scheduled", settings) do
      {:ok, %{"status" => "running"}} ->
        :started

      {:ok, _run} ->
        :skipped

      # Refused for the runs at once: its slot is due again.
      {:error, :later} ->
        :later

      {:error, message} ->
        notify_scheduled_failed(repository, settings, message)
        :failed
    end
  rescue
    e ->
      notify_scheduled_failed(repository, settings, Exception.message(e))
      :failed
  catch
    :exit, reason ->
      notify_scheduled_failed(repository, settings, Exception.format_exit(reason))
      :failed
  end

  defp notify_scheduled_failed(repository, settings, message) do
    if pid = Process.whereis(__MODULE__) do
      send(pid, {:scheduled_failed, failed_start(repository, settings, message)})
    end
  end

  defp failed_start(repository, settings, message) do
    now = System.system_time(:millisecond)

    %{
      "id" => uuid(),
      "repository" => repository,
      "trigger" => "scheduled",
      "mode" => settings["mode"],
      "categories" => ordered(settings["categories"]),
      "securityOnly" => settings["securityOnly"] == true,
      "date" => Date.to_iso8601(local_date()),
      "threadId" => nil,
      "status" => "failed",
      "createdAt" => now,
      "finishedAt" => now,
      "error" => message
    }
  end

  defp spawn_scheduled(state, starting) do
    Enum.reduce(starting, state, fn repository, acc ->
      {_pid, ref} = Process.spawn(fn -> scheduled(repository, acc.settings) end, [:monitor])
      put_pending_monitor(acc, ref, [repository])
    end)
  end

  defp pop_pending(state, %{"trigger" => "scheduled", "repository" => repository}) do
    case Map.pop(state.pending, repository, :none) do
      {:none, _pending} ->
        {:none, state}

      {previous, pending} ->
        monitors = drop_pending_monitor(state.pending_monitors, repository)
        {previous, %{state | pending: pending, pending_monitors: monitors}}
    end
  end

  defp pop_pending(state, _run), do: {:none, state}

  defp monitor_pending(state, _pid, []), do: state

  defp monitor_pending(state, pid, repositories) when is_pid(pid) do
    ref = Process.monitor(pid)
    put_pending_monitor(state, ref, repositories)
  end

  defp put_pending_monitor(state, ref, repositories) do
    %{state | pending_monitors: Map.put(state.pending_monitors, ref, MapSet.new(repositories))}
  end

  defp drop_pending_monitor(monitors, repository) do
    Enum.reduce(monitors, %{}, fn {ref, repos}, acc ->
      remaining = MapSet.delete(repos, repository)

      if MapSet.size(remaining) == 0 do
        Process.demonitor(ref, [:flush])
        acc
      else
        Map.put(acc, ref, remaining)
      end
    end)
  end

  defp release_pending_monitor(state, ref) do
    case Map.pop(state.pending_monitors, ref) do
      {nil, _monitors} ->
        state

      {repositories, pending_monitors} ->
        {removed?, pending} =
          Enum.reduce(repositories, {false, state.pending}, fn repository, {removed?, acc} ->
            if Map.has_key?(acc, repository),
              do: {true, Map.delete(acc, repository)},
              else: {removed?, acc}
          end)

        state =
          %{state | pending: pending, pending_monitors: pending_monitors}
          |> maybe_clear_custom_stamp()

        if removed?, do: send(self(), :plan)
        state
    end
  end

  defp held?(state, repository) do
    Map.has_key?(state.pending, repository) or
      Enum.any?(state.runs, &(&1["repository"] == repository and Runs.holding?(&1)))
  end

  defp schedule_key(settings), do: Map.take(settings, ~w(schedule weekday time))

  defp replaced(runs, run), do: Enum.map(runs, &if(&1["id"] == run["id"], do: run, else: &1))

  # Finished runs beyond the latest few are dropped; ones still going or waiting stay.
  defp put_runs(state, runs) do
    # A run that stopped working makes room for a scheduled one kept waiting.
    if Enum.count(runs, &Runs.working?/1) < Enum.count(state.runs, &Runs.working?/1),
      do: send(self(), :plan)

    {open, finished} =
      Enum.split_with(
        runs,
        &(&1["status"] in ~w(running waiting publishing kept) and &1["dismissed"] != true)
      )

    state = %{state | runs: open ++ Enum.take(finished, @kept_finished)}
    write_state(state)
    broadcast(state)
    state
  end

  defp snapshot(state) do
    %{
      "repositories" => state.repositories,
      "runs" =>
        Enum.reject(state.runs, &(&1["dismissed"] == true)) |> Enum.map(&Map.delete(&1, "body")),
      "schedule" => effective_schedule_key(state),
      "publishing" => state.settings["publishing"]
    }
  end

  @thread_fields ~w(id repository status mode branch base prUrl error publishError date)

  defp broadcast(state) do
    Host.publish(@id, "maintenance", snapshot(state))

    threads =
      for %{"threadId" => thread_id} = run when is_binary(thread_id) <- state.runs,
          into: %{},
          do: {thread_id, Map.take(run, @thread_fields)}

    Host.publish(@id, "threads", threads)
  end

  defp state_path, do: Path.join(Host.data_dir(@id), "state.json")

  defp read_state do
    with {:ok, text} <- File.read(state_path()),
         {:ok, %{} = saved} <- JSON.decode(text),
         do: saved,
         else: (_ -> %{})
  end

  defp write_state(state) do
    path = state_path()
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{
        "runs" => state.runs,
        "slots" => state.slots,
        "schedule" => effective_schedule_key(state),
        "settingsSchedule" => schedule_key(state.settings),
        "syncedNodeConfig" => state.synced_node_config,
        "syncedNodeRevision" => state.synced_node_revision
      })
    )
  end
end
