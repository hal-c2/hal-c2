defmodule HalC2.Mcp.Tools.Projects do
  @moduledoc """
  MCP tools that register, change and clone projects, and move the calling thread
  into a git worktree (`HalC2.Mcp.Tools`). Project changes reach the whole
  environment, so they need a live full-access/default caller.
  """

  import HalC2.Mcp.Tools,
    only: [
      command_id: 0,
      live: 1,
      project_row: 1,
      project_threads: 1,
      thread: 1,
      unrestricted: 2
    ]

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Wake

  # When an agent's clone gives up. A clone that hangs ends some time, and before the
  # hour a Claude or Codex tool call may last, so its agent still gets the answer.
  @clone_timeout :timer.minutes(50)

  @tools ~w(hal_c2_project_create hal_c2_project_update hal_c2_project_delete hal_c2_project_clone
            hal_c2_worktree_list hal_c2_worktree_status hal_c2_worktree_handoff)

  def tools, do: @tools

  def run("hal_c2_project_create", args, caller) do
    root = HalC2.Projects.typed_folder(args["workspaceRoot"] || "")

    with :ok <- mutation(caller) do
      case Enum.find(projects(), &(&1["workspaceRoot"] == root)) do
        nil ->
          args
          |> Map.take(~w(title createWorkspaceRootIfMissing defaultModelSelection scripts))
          |> Map.merge(%{
            "type" => "project.create",
            "projectId" => command_id(),
            "workspaceRoot" => root
          })
          |> HalC2.Projects.mutate()
          |> project_result()

        # An archived project comes back as the user left it.
        %{"archivedAt" => _, "id" => id} ->
          %{"type" => "project.update", "projectId" => id, "archived" => false}
          |> HalC2.Projects.mutate()
          |> project_result()

        _ ->
          {:error, "invalid_request", "The workspace is already registered to a project."}
      end
    end
  end

  def run("hal_c2_project_update", %{"projectId" => id} = args, caller) do
    with :ok <- mutation(caller),
         %{} <- project_row(id) || not_found() do
      args
      |> Map.take(~w(title workspaceRoot defaultModelSelection autoPull projectIcon faviconPath
           defaultThreadEnvMode scripts pinned archived))
      |> Map.reject(fn {key, value} ->
        value == nil and key in ~w(title workspaceRoot scripts)
      end)
      |> Map.merge(%{"type" => "project.update", "projectId" => id})
      |> HalC2.Projects.mutate()
      |> project_result()
    end
  end

  # A project with threads goes only when forced, and takes its threads with it.
  def run("hal_c2_project_delete", %{"projectId" => id} = args, caller) do
    with :ok <- mutation(caller),
         %{} <- project_row(id) || not_found() do
      threads = project_threads(id)

      if threads != [] and args["force"] != true do
        {:error, "invalid_request",
         "The project is not empty; force=true is required to delete it."}
      else
        # `HalC2.Projects` deletes the threads of a forced delete first.
        %{"type" => "project.delete", "projectId" => id, "force" => true}
        |> HalC2.Projects.mutate()
        |> project_result()
      end
    end
  end

  def run("hal_c2_worktree_list", args, %{row: me}) do
    with %{} = project <- project_row(me["projectId"]) || not_found(),
         {:ok, cwd} <- checkout(me["worktreePath"], project["workspaceRoot"]) do
      HalC2.Vcs.list_refs(Map.put(args, "cwd", cwd))
    end
  end

  def run("hal_c2_worktree_status", _args, %{row: me}) do
    thread = thread(me["id"]) || me

    with %{} = project <- project_row(me["projectId"]) || project_not_found(me) do
      {:ok,
       %{
         "attached" => thread["worktreePath"] != nil,
         "worktreePath" => thread["worktreePath"],
         "branch" => thread["branch"],
         "projectWorkspaceRoot" => project["workspaceRoot"],
         "defaultStartFromOrigin" => start_from_origin_default(me["projectId"])
       }}
    end
  end

  def run("hal_c2_worktree_handoff", %{"branch" => branch} = args, %{row: me} = caller) do
    thread = thread(me["id"]) || me

    with :ok <- mutation(caller),
         :ok <- unbound(thread),
         %{} = project <- project_row(me["projectId"]) || project_not_found(me),
         root = project["workspaceRoot"],
         :ok <-
           if(args["path"] && Path.type(args["path"]) != :absolute,
             do:
               {:error, "invalid_request",
                "path must be an absolute filesystem path, got '#{args["path"]}'."},
             else: :ok
           ),
         {:ok, status} <- repository(root),
         :ok <- new_branch(root, branch),
         {:ok, base_ref} <- base_ref(args["baseRef"] || status["refName"]),
         from_origin =
           if(is_boolean(args["startFromOrigin"]),
             do: args["startFromOrigin"],
             else: start_from_origin_default(me["projectId"])
           ),
         {:ok, start} <- start_point(root, base_ref, from_origin),
         {:ok, %{"worktree" => worktree}} <-
           HalC2.Vcs.create_worktree(%{
             "cwd" => root,
             "refName" => start,
             "newRefName" => branch,
             "path" => args["path"]
           })
           |> operation("Unable to create the worktree"),
         :ok <- bind(me["id"], root, worktree) do
      {:ok,
       %{
         "worktreePath" => worktree["path"],
         "branch" => worktree["refName"],
         "baseRef" => base_ref,
         "startedFromOrigin" => from_origin,
         "setupScript" =>
           if(args["runSetupScript"] == false,
             do: %{"status" => "skipped"},
             else: setup_script(me["id"], project, root, worktree["path"])
           ),
         "continuation" => continuation(me, args["continuationPrompt"]),
         "note" =>
           if(args["continuationPrompt"],
             do:
               "Handoff recorded. The queued continuation prompt starts the next turn inside the worktree with the conversation preserved. The worktree is not removed automatically when the thread is deleted.",
             else:
               "Handoff recorded. The conversation continues inside the worktree when the thread receives its next message. Pass continuationPrompt to resume automatically. The worktree is not removed automatically when the thread is deleted."
           )
       }}
    end
  end

  @doc """
  Starts `hal_c2_project_clone`, whose wait runs on `HalC2.Pump` (`step_clone/2`). An
  agent whose provider drops the tool call sooner is told the clone goes on, and woken
  with how it ended.
  """
  def begin_clone(args, caller) do
    with :ok <- mutation(caller) do
      timeout = Application.get_env(:hal_c2, :agent_clone_timeout, @clone_timeout)
      dest = args["destinationPath"] |> HalC2.Projects.typed_folder() |> Path.expand()
      run_id = (thread(caller.row["id"]) || caller.row)["activeRunId"]
      from = %{thread_id: caller.row["id"], instance: caller.instance, run_id: run_id}

      {:receive, tags, wait, work} =
        Wake.begin_work(
          {HalC2.SourceControl, :clone, [args, timeout]},
          {__MODULE__, :clone_ended, [from, dest]},
          HalC2.Mcp.max_wait_ms(caller.instance)
        )

      {:receive, tags, wait, %{work: work, dest: dest}}
    else
      refused -> {:done, refused}
    end
  end

  @doc false
  def step_clone(%{work: work, dest: dest} = clone, event) do
    case Wake.step_work(work, event) do
      {:receive, tags, wait, work} ->
        {:receive, tags, wait, %{clone | work: work}}

      {:done, :late} ->
        {:done,
         {:ok,
          %{
            "status" => "running",
            "cwd" => dest,
            "note" =>
              "The clone is still running and goes on after this call. A message in this thread says when it has finished or failed: do not use or register the folder before then, and do not clone again. If HAL-C2 restarts first, the clone stops and no message comes."
          }}}

      {:done, ended} ->
        {:done, clone_result(ended)}
    end
  end

  @doc "Wakes the thread whose clone outlasted the call that started it."
  def clone_ended(from, dest, ended) do
    {text, outcome, summary, detail} =
      case clone_result(ended) do
        {:ok, %{"remoteUrl" => url}} ->
          {"The clone of #{url} you started has finished. It is in #{dest}; register it with hal_c2_project_create if it should be a project.",
           "completed", "Repository cloned", dest}

        {:error, _code, reason} ->
          {"The clone into #{dest} you started has failed: #{reason}", "failed",
           "Repository clone failed", reason}
      end

    Wake.deliver(
      from.thread_id,
      %{
        "text" => text,
        "createdBy" => "system",
        "creationSource" => "server",
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => outcome,
          "summary" => summary,
          "detail" => detail
        }
      },
      instance: from.instance,
      origin_run_id: from.run_id
    )
  end

  # --- helpers ----------------------------------------------------------------------------

  defp clone_result({:ok, {:ok, result}}), do: {:ok, result}

  defp clone_result({:ok, {:error, %{"detail" => detail}}}),
    do: {:error, "orchestration_error", detail}

  defp clone_result({_, other}), do: {:error, "orchestration_error", inspect(other)}

  defp mutation(caller) do
    with :ok <- live(caller),
         do:
           unrestricted(
             caller,
             "Project changes require a live full-access/default calling thread."
           )
  end

  defp projects do
    for {{_mc, _}, {"project", row}} <- HalC2.Shell.query(mc: :local, kind: "project"),
        row["deletedAt"] == nil,
        do: row
  end

  defp project_result({:ok, project}), do: {:ok, project}
  defp project_result({:error, message}), do: {:error, "invalid_request", message}

  defp not_found, do: {:error, "invalid_request", "The project was not found."}

  defp project_not_found(me),
    do:
      {:error, "project_not_found",
       "Project '#{me["projectId"]}' was not found for thread '#{me["id"]}'."}

  # The project's own "new worktrees start from origin", else the environment's.
  defp start_from_origin_default(project_id),
    do: Map.get(HalC2.Settings.for_project(project_id), "newWorktreesStartFromOrigin", true)

  defp unbound(thread) do
    cond do
      thread["worktreePath"] ->
        {:error, "already_in_worktree",
         "Thread '#{thread["id"]}' is already attached to worktree '#{thread["worktreePath"]}'."}

      thread["archivedAt"] ->
        {:error, "invalid_request",
         "Thread '#{thread["id"]}' is archived and cannot be handed off to a worktree."}

      true ->
        :ok
    end
  end

  defp repository(root) do
    case HalC2.Vcs.read_status(root) do
      {:ok, %{"isRepo" => true} = status} ->
        {:ok, status}

      {:error, message} ->
        {:error, "invalid_request", message}

      {:ok, _} ->
        {:error, "invalid_request", "Project workspace '#{root}' is not a git repository."}
    end
  end

  defp new_branch(root, branch) do
    case HalC2.Git.ok(root, ["show-ref", "--verify", "--quiet", "refs/heads/" <> branch]) do
      {:ok, _} ->
        {:error, "invalid_request",
         "Branch '#{branch}' already exists. Choose a different branch name, or delete the existing branch first."}

      _ ->
        :ok
    end
  end

  defp base_ref(nil),
    do:
      {:error, "invalid_request",
       "Could not determine the current branch of the project workspace (detached HEAD?). Pass baseRef explicitly."}

  defp base_ref(ref), do: {:ok, ref}

  # The commit to branch from: origin's copy of the base when asked for.
  defp start_point(_root, base_ref, false), do: {:ok, base_ref}

  defp start_point(root, base_ref, true) do
    with {:ok, _} <-
           HalC2.Git.ok(root, ["fetch", "origin"]) |> operation("Unable to fetch origin"),
         {:ok, sha} <-
           HalC2.Git.ok(root, ["rev-parse", "--verify", "origin/#{base_ref}^{commit}"])
           |> operation("Unable to resolve the remote-tracking commit of '#{base_ref}'"),
         do: {:ok, String.trim(sha)}
  end

  # Points the thread at the new worktree, unless it was bound or archived meanwhile;
  # then the worktree goes again.
  defp bind(thread_id, root, worktree) do
    result =
      with :ok <- unbound(thread(thread_id)),
           {:ok, _} <-
             Orchestration.dispatch(%{
               "type" => "thread.metadata.update",
               "commandId" => command_id(),
               "threadId" => thread_id,
               "branch" => worktree["refName"],
               "worktreePath" => worktree["path"],
               "expectedWorktreePath" => nil
             })
             |> operation("Unable to re-point the thread at the worktree"),
           do: :ok

    if result != :ok do
      HalC2.Vcs.remove_worktree(%{"cwd" => root, "path" => worktree["path"], "force" => true})
      HalC2.Git.run(root, ["branch", "-D", "--", worktree["refName"]])
    end

    result
  end

  # The worktree's setup script (`HalC2.WorktreeSetup.setup_script/3`) in the thread's
  # "setup" terminal, which knows where the project and the worktree are.
  defp setup_script(thread_id, project, root, path) do
    case HalC2.WorktreeSetup.setup_script(project, root, path) do
      :none ->
        %{"status" => "no-script"}

      {:skip, reason} ->
        %{"status" => "skipped", "detail" => reason}

      {:run, script} ->
        terminal = %{
          "threadId" => thread_id,
          "terminalId" => "setup",
          "cwd" => path,
          "env" => HalC2.WorktreeSetup.script_env(root, path)
        }

        with {:ok, _} <- HalC2.Terminal.open(terminal),
             {:ok, _} <-
               HalC2.Terminal.write(Map.put(terminal, "data", script["command"] <> "\r")) do
          %{"status" => "started", "scriptName" => script["name"], "terminalId" => "setup"}
        else
          error -> %{"status" => "failed", "detail" => inspect(error)}
        end
    end
  rescue
    error -> %{"status" => "failed", "detail" => Exception.message(error)}
  end

  # The prompt that resumes the thread once its current turn ends, now in the worktree.
  defp continuation(_me, nil), do: %{"status" => "skipped"}

  defp continuation(me, prompt) do
    id = command_id()

    case Orchestration.dispatch(%{
           "type" => "message.dispatch",
           "commandId" => id,
           "threadId" => me["id"],
           "messageId" => id,
           "text" => prompt,
           "attachments" => [],
           "dispatchMode" => %{"type" => "queue_after_active"},
           "createdBy" => "agent",
           "creationSource" => "mcp"
         }) do
      {:ok, _} -> %{"status" => "scheduled", "delivery" => "queue_after_active"}
      {:error, reason} -> %{"status" => "failed", "detail" => inspect(reason)}
    end
  end

  # Where a thread's branches are read: its worktree, or the project's folder once storage
  # cleanup removed that (upstream #29645). A folder that cannot be looked at may still
  # hold the worktree, so it is an error.
  defp checkout(nil, root), do: {:ok, root}

  defp checkout(worktree, root) do
    case File.ls(worktree) do
      {:ok, _} ->
        {:ok, worktree}

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:ok, root}

      {:error, reason} ->
        {:error, "operation_failed",
         "Could not look at the thread's worktree folder: #{:file.format_error(reason)}."}
    end
  end

  defp operation({:ok, _} = ok, _prefix), do: ok

  defp operation({:error, error}, prefix) do
    detail =
      case error do
        %{"detail" => detail} -> detail
        {_status, detail} when is_binary(detail) -> detail
        detail when is_binary(detail) -> detail
        other -> inspect(other)
      end

    {:error, "operation_failed", "#{prefix}: #{detail}"}
  end
end
