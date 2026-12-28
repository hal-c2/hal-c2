defmodule HalC2.Mcp.Tools.Threads do
  @moduledoc """
  MCP tools that create threads and change a thread's configuration, metadata and
  place in the sidebar (`HalC2.Mcp.Tools`): launching and batch-creating threads,
  forks and merges, attachments, what providers a new thread can use, and moving a
  thread to another machine of the cluster (`HalC2.ThreadMove`).
  """

  # Threads one create_threads call may hold.
  @max_batch_threads 20
  @capability_models 25
  @short_list 8
  # The metadata actions that change a thread's pull request.
  @links ~w(link_pull_request unlink_pull_request)
  @runtime_modes ~w(approval-required auto-accept-edits auto full-access)

  import HalC2.Mcp.Tools,
    only: [
      in_turn: 1,
      command_id: 0,
      live: 1,
      message_run: 2,
      mode: 3,
      named_thread: 3,
      no_escalation: 2,
      offered: 3,
      orchestration: 1,
      machines: 0,
      project_row: 1,
      stream: 1,
      own_mode: 2,
      text_page: 3,
      thread: 1,
      thread_link: 2,
      unrestricted: 2,
      writable: 2
    ]

  import HalC2.Mcp.Tools.PullRequests, only: [own_thread: 2]

  alias HalC2.{Orchestration, StreamState, ThreadMove}
  alias HalC2.Settings.ModelPreferences

  @tools ~w(hal_c2_thread_launch create_threads hal_c2_thread_fork hal_c2_thread_merge_back hal_c2_thread_update
            hal_c2_thread_configure hal_c2_thread_configuration hal_c2_thread_organize hal_c2_thread_transfers
            hal_c2_thread_send_attachments hal_c2_attachment_prepare_upload hal_c2_attachment_discard
            orchestrator_capabilities hal_c2_thread_move hal_c2_thread_move_destinations)

  def tools, do: @tools

  def run("hal_c2_thread_launch", args, %{row: me} = caller) do
    attachments = args["attachments"] || []
    project_id = args["projectId"] || me["projectId"]

    with :ok <- live(caller),
         # An agent outside any thread is held to its access ceiling instead.
         :ok <-
           if(me["id"] == nil,
             do: :ok,
             else:
               unrestricted(
                 caller,
                 "Project launches require a full-access/default calling thread."
               )
           ),
         :ok <-
           if(Enum.all?(attachments, &pending?/1),
             do: :ok,
             else:
               {:error, "invalid_request",
                "A new thread accepts only pending attachment uploads."}
           ),
         %{} = project <-
           project_row(project_id) || {:error, "invalid_request", "The project was not found."},
         {selection, runtime_mode, interaction_mode} = launch_modes(me, project, args),
         {:ok, runtime_mode} <- offered(runtime_mode, args["runtimeMode"], selection),
         # A request key names the thread, so a retry after a lost reply finds it, and is
         # answered with it without the checks only a new launch needs.
         id =
           if(key = args["clientRequestId"],
             do: "thread:mcp:#{me["id"] || "outside"}:launch:#{key}",
             else: command_id()
           ),
         retry? = args["clientRequestId"] != nil and thread(id) != nil,
         strategy = worktree_strategy(project, args["workspaceStrategy"]),
         :ok <- prepared_by_message(strategy, args["message"] != nil or attachments != []),
         :ok <- if(retry?, do: :ok, else: checkout(project, strategy)),
         :ok <- if(retry?, do: :ok, else: worktree(project, strategy)),
         :ok <- if(retry?, do: :ok, else: base_ref(project, strategy)),
         :ok <- if(retry?, do: :ok, else: model_offered(project_id, args["modelSelection"])),
         # Only a first message starts the setup, and its fetch.
         fetches? = not retry? and (args["message"] != nil or attachments != []),
         :ok <- if(fetches?, do: remote_base(project, strategy), else: :ok) do
      input = %{
        "commandId" => id,
        "threadId" => id,
        "projectId" => project_id,
        "title" => args["title"],
        "modelSelection" => selection,
        "runtimeMode" => runtime_mode,
        "interactionMode" => interaction_mode,
        "workspaceStrategy" => strategy,
        "createdBy" => "agent",
        "creationSource" => "mcp"
      }

      input =
        if args["message"] == nil and attachments == [],
          do: input,
          else:
            Map.put(input, "initialMessage", %{
              "messageId" => id,
              "text" => args["message"] || "",
              "attachments" => attachments
            })

      # A retry with the same key finds the thread and resumes the launch: the first message
      # is a command of its own, answered once, so a retry delivers it only if it was not.
      with {:ok, _} <- orchestration(Orchestration.launch_thread(input, base_checked: true)) do
        thread = thread(id)
        run = Enum.find(StreamState.list(stream(id), "run"), &(&1["userMessageId"] == id))

        {:ok,
         %{
           "threadId" => id,
           "threadLink" => thread_link(id, thread["title"]),
           "projectId" => thread["projectId"],
           "modelSelection" => thread["modelSelection"],
           "runId" => run && run["id"],
           "status" => run && run["status"]
         }}
      end
    end
  end

  # Ordinary top-level threads beside the caller's, in its workspace.
  def run("create_threads", args, %{row: me} = caller) do
    with :ok <- live(caller),
         :ok <- batch_size(args["threads"]) do
      parent = in_turn(thread(me["id"]))

      providers =
        HalC2.Environment.providers_for_targets(
          (parent || me)["projectId"],
          Enum.map(args["threads"], & &1["target"]),
          get_in(parent || me, ["modelSelection", "instanceId"])
        )

      key = args["clientRequestId"] || HalC2.Environment.uuid4()

      args["threads"]
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {request, index}, {:ok, created} ->
        case create_thread(parent, providers, key, request, index) do
          {:ok, thread} -> {:cont, {:ok, [thread | created]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, created} -> {:ok, %{"threads" => Enum.reverse(created)}}
        error -> error
      end
    end
  end

  def run("hal_c2_thread_fork", args, %{row: me} = caller) do
    with {:ok, _} <- writable(caller, nil) do
      id = command_id()
      target = id <> ":fork"

      command = %{
        "type" => "thread.fork",
        "commandId" => id,
        "sourceThreadId" => me["id"],
        "targetThreadId" => target,
        "sourcePoint" => args["sourcePoint"],
        "title" => args["title"],
        "createdBy" => "agent",
        "creationSource" => "mcp"
      }

      with {:ok, %{"sequence" => sequence}} <- orchestration(Orchestration.dispatch(command)),
           do: {:ok, %{"sequence" => sequence, "targetThreadId" => target}}
    end
  end

  def run("hal_c2_thread_merge_back", %{"targetThreadId" => target} = args, %{row: me} = caller) do
    with {:ok, _} <- writable(caller, target),
         {:ok, %{"sequence" => sequence}} <-
           orchestration(
             Orchestration.dispatch(%{
               "type" => "thread.merge_back",
               "commandId" => command_id(),
               "sourceThreadId" => me["id"],
               "targetThreadId" => target,
               "sourcePoint" => args["sourcePoint"],
               "createdBy" => "agent",
               "creationSource" => "mcp"
             })
           ),
         do: {:ok, %{"sequence" => sequence, "targetThreadId" => target}}
  end

  def run("hal_c2_thread_update", %{"action" => action} = args, caller) do
    with :ok <- if(action in @links, do: own_thread(caller.row, args["threadId"]), else: :ok),
         {:ok, row} <- writable(caller, args["threadId"]),
         {:ok, command} <- metadata_command(action, args, row) do
      id = "command:mcp:thread-update:#{action}:" <> (args["clientRequestId"] || command_id())

      with {:ok, %{"sequence" => sequence}} <-
             orchestration(
               Orchestration.dispatch(
                 Map.merge(command, %{
                   "type" => "thread.metadata.update",
                   "commandId" => id,
                   "threadId" => row["id"]
                 })
               )
             ) do
        thread = thread(row["id"])

        {:ok,
         %{
           "threadId" => row["id"],
           "action" => action,
           "commandId" => id,
           "sequence" => sequence,
           "title" => thread["title"],
           "titleRegeneration" => thread["titleRegeneration"],
           "linkedPullRequest" => thread["linkedPullRequest"],
           "updatedAt" => thread["updatedAt"]
         }}
      end
    end
  end

  def run("hal_c2_thread_configure", %{"modelSelection" => selection}, %{row: me} = caller) do
    with {:ok, _} <- writable(caller, nil) do
      type =
        if selection["instanceId"] in [nil, me["providerInstanceId"]],
          do: "thread.model-selection.set",
          else: "provider.switch"

      with {:ok, %{"sequence" => sequence}} <-
             orchestration(
               Orchestration.dispatch(%{
                 "type" => type,
                 "commandId" => command_id(),
                 "threadId" => me["id"],
                 "modelSelection" =>
                   Map.put_new(selection, "instanceId", me["providerInstanceId"])
               })
             ) do
        thread = thread(me["id"]) || %{}

        {:ok,
         %{
           "sequence" => sequence,
           "modelSelection" => thread["modelSelection"],
           "activeRun" => active_run(me["id"])
         }}
      end
    end
  end

  def run("hal_c2_thread_configuration", args, %{row: me}) do
    with {:ok, row} <- named_thread(me, args["threadId"], :read) do
      thread = thread(row["id"]) || row

      {:ok,
       %{
         "threadId" => row["id"],
         "modelSelection" => thread["modelSelection"],
         "activeRun" => active_run(row["id"]),
         "runtimeMode" => thread["runtimeMode"],
         "interactionMode" => thread["interactionMode"]
       }}
    end
  end

  # Any thread of this MC, like `hal_c2_thread_read`: the snoozed threads
  # `hal_c2_thread_list` finds with `allProjects` can be woken from one thread.
  def run("hal_c2_thread_organize", %{"action" => action} = args, %{row: me} = caller) do
    with {:ok, row} <- named_thread(me, args["threadId"], :look),
         :ok <- live(caller),
         :ok <- no_escalation(me, row),
         {:ok, command} <- organize_command(action, args),
         {:ok, %{"sequence" => sequence} = done} <-
           command
           |> Map.merge(%{"commandId" => command_id(), "threadId" => row["id"]})
           |> own_settle(row["id"] == me["id"])
           |> Orchestration.dispatch()
           |> orchestration() do
      if done["settlesWhenTurnEnds"],
        do:
          {:ok,
           %{
             "sequence" => sequence,
             "settlesWhenTurnEnds" => true,
             "message" =>
               "The thread settles when this turn ends, unless the turn fails or is " <>
                 "interrupted, the user sends another message first, or this thread " <>
                 "starts watching a pull request (link_pull_request, subscribe_pull_request)."
           }},
        else: {:ok, %{"sequence" => sequence}}
    end
  end

  def run("hal_c2_thread_transfers", args, %{row: me}) do
    with {:ok, row} <- named_thread(me, args["threadId"], :read) do
      transfers =
        for transfer <- StreamState.list(stream(row["id"]), "context-transfer"),
            do: Map.take(transfer, ~w(id sourceThreadId targetThreadId status))

      {:ok, %{"transfers" => transfers}}
    end
  end

  def run("hal_c2_thread_send_attachments", args, caller) do
    with {:ok, row} <- writable(caller, args["threadId"]),
         :ok <-
           if(thread(row["id"])["archivedAt"],
             do:
               {:error, "invalid_request",
                "Unarchive the target thread before sending attachments."},
             else: :ok
           ),
         {:ok, attachments} <- owned_attachments(row["id"], args["attachments"] || []) do
      id = command_id()

      command = %{
        "type" => "message.dispatch",
        "commandId" => id,
        "threadId" => row["id"],
        "messageId" => id,
        "senderThreadId" => caller.row["id"],
        "text" => args["message"] || "",
        "attachments" => attachments,
        "interactionMode" => own_mode(row["id"], caller.row),
        "createdBy" => "agent",
        "creationSource" => "mcp"
      }

      with {:ok, _} <- orchestration(Orchestration.dispatch(command)) do
        run = message_run(row["id"], id)

        {:ok,
         %{
           "threadId" => row["id"],
           "messageId" => id,
           "runId" => run && run["id"],
           "status" => (run && run["status"]) || "queued"
         }}
      end
    end
  end

  def run("hal_c2_attachment_prepare_upload", %{"upload" => upload}, caller) do
    with :ok <- live(caller) do
      case HalC2.Attachments.create_upload_url(upload) do
        # An MCP client that knows only this endpoint uploads to the absolute URL.
        {:ok, %{"relativeUrl" => path} = result} ->
          {:ok,
           Map.put(result, "uploadUrl", String.replace_suffix(HalC2.Mcp.endpoint(), "/mcp", path))}

        {:ok, result} ->
          {:ok, result}

        # The MC could not sign the URL: its fault, not the request's.
        {:error, %{"message" => message}} ->
          {:error, "operation_failed", message}

        {:error, message} ->
          {:error, "invalid_request", message}
      end
    end
  end

  def run("hal_c2_attachment_discard", %{"attachmentId" => id}, caller) do
    with :ok <- live(caller) do
      {:ok, _} = HalC2.Attachments.delete(%{"attachmentId" => id})
      {:ok, %{}}
    end
  end

  # An agent's own thread moves once its turn ends; moving another thread is an
  # environment-wide change, and that thread must be idle.
  def run("hal_c2_thread_move", %{"machine" => to} = args, %{row: me} = caller)
      when is_binary(to) do
    own? = args["threadId"] in [nil, me["id"]]
    opts = if args["projectId"], do: [project: args["projectId"]], else: []

    with {:ok, row} <- named_thread(me, args["threadId"], :move),
         :ok <-
           if(own?,
             do: :ok,
             else:
               unrestricted(
                 caller,
                 "Moving another thread requires a full-access/default calling thread."
               )
           ),
         :ok <- live(caller),
         :ok <- if(own?, do: :ok, else: no_escalation(me, row)) do
      if own?,
        do: move_result(ThreadMove.after_turn(row["id"], to, opts)),
        else: move_result(ThreadMove.move(row["id"], to, [confirmed: true] ++ opts))
    end
  end

  def run("hal_c2_thread_move", _args, _caller),
    do: {:error, "invalid_request", "machine names the machine to move to."}

  def run("hal_c2_thread_move_destinations", args, %{row: me}) do
    with {:ok, row} <- named_thread(me, args["threadId"], :move) do
      with {:ok, machines} <- ThreadMove.destinations(row["id"]),
           do: move_result({:ok, %{"threadId" => row["id"], "machines" => machines}}),
           else: (error -> move_result(error))
    end
  end

  # Compact by default: an agent cannot read the full option tree of hundreds of models.
  def run("orchestrator_capabilities", args, %{row: me} = caller) do
    parent = thread(me["id"]) || me
    only = if is_binary(args["providerInstanceId"]), do: args["providerInstanceId"]
    providers = HalC2.Settings.providers_for(parent["projectId"])
    settings = HalC2.Settings.settings()

    if only && not Enum.any?(providers, &(&1["instanceId"] == only)) do
      {:error, "invalid_request", "Unknown providerInstanceId #{only}."}
    else
      narrowed? = is_binary(args["model"]) or is_binary(args["query"])
      options? = args["includeOptions"] == true or is_binary(args["model"])

      listed =
        for provider <- providers,
            only in [nil, provider["instanceId"]],
            entry =
              capabilities_provider(
                provider,
                args,
                options?,
                only != nil,
                if(provider["instanceId"] == get_in(parent, ["modelSelection", "instanceId"]),
                  do: get_in(parent, ["modelSelection", "model"])
                ),
                ModelPreferences.of(settings, provider["instanceId"])
              ),
            not (narrowed? and entry["modelCount"] == 0),
            do: entry

      {:ok,
       %{
         "parentThreadId" => me["id"],
         "inheritedProviderInstanceId" => get_in(parent, ["modelSelection", "instanceId"]),
         "inheritedModel" => get_in(parent, ["modelSelection", "model"]),
         "inheritedOptions" =>
           HalC2.Orchestration.Delegation.model_options(providers, parent["modelSelection"]),
         "runtimeMode" => parent["runtimeMode"],
         "interactionMode" => parent["interactionMode"],
         "maxWaitMs" => HalC2.Mcp.max_wait_ms(caller.instance),
         "providers" => listed,
         "machines" => machines(),
         "features" => %{
           "appOwnedSubagents" => true,
           "completionNotifications" => true,
           "cancellation" => true,
           "batchThreadCreation" => true,
           "threadManagement" => true,
           "incrementalThreadRead" => true,
           "scheduledTasks" => true,
           "maxBatchThreads" => @max_batch_threads
         }
       }}
    end
  end

  # --- helpers ----------------------------------------------------------------------------

  # The run in progress and the model it runs on. A thread's `modelSelection` is what
  # its next turn runs on; a run already going finishes on its own (#1048).
  defp active_run(thread_id) do
    run =
      thread_id
      |> stream()
      |> StreamState.list("run")
      |> Enum.find(&(&1["status"] in ~w(preparing starting running waiting)))

    run &&
      %{
        "runId" => run["id"],
        "status" => run["status"],
        "modelSelection" => run["modelSelection"]
      }
  end

  defp move_result({:ok, result}), do: {:ok, result}
  defp move_result({:error, %{"code" => code, "message" => message}}), do: {:error, code, message}

  # A thread the batch's request key already made answers a repeat of the batch as it is,
  # whatever the project allows now (Upstream #18360); a new one is judged by today's
  # settings.
  defp create_thread(parent, providers, key, request, index) do
    thread_id = "thread:mcp:#{parent["id"]}:#{key}:#{index}"

    case thread(thread_id) do
      %{} = existing -> {:ok, created(thread_id, existing["modelSelection"] || %{})}
      nil -> new_thread(parent, providers, thread_id, key, request, index)
    end
  end

  defp new_thread(parent, providers, thread_id, key, request, index) do
    with {:ok, selection} <- target(parent, providers, request["target"]),
         {:ok, runtime_mode} <- mode(:runtime, parent, request["runtimeMode"]),
         {:ok, runtime_mode} <- offered(runtime_mode, request["runtimeMode"], selection),
         {:ok, interaction_mode} <- mode(:interaction, parent, request["interactionMode"]) do
      prompt = request["prompt"]

      # The thread and its first message are one launch, committed together, so it is
      # never seen without its run, and a refused message leaves no thread behind.
      input =
        %{
          "commandId" => "command:mcp:create-thread:#{key}:#{index}",
          "threadId" => thread_id,
          "projectId" => parent["projectId"],
          "title" => title(parent["title"], prompt, request["title"], index),
          "modelSelection" => selection,
          "runtimeMode" => runtime_mode,
          "interactionMode" => interaction_mode,
          "workspaceStrategy" =>
            if(parent["worktreePath"],
              do: %{
                "type" => "existing_worktree",
                "worktreePath" => parent["worktreePath"],
                "branch" => parent["branch"]
              },
              else: %{"type" => "root", "branch" => parent["branch"]}
            ),
          "createdBy" => "agent",
          "creationSource" => "mcp"
        }
        |> then(
          &if(prompt,
            do:
              Map.put(&1, "initialMessage", %{
                "messageId" => "message:mcp:#{parent["id"]}:#{key}:#{index}",
                "senderThreadId" => parent["id"],
                "text" => prompt,
                "attachments" => [],
                "dispatchMode" => %{"type" => "start_immediately"}
              }),
            else: &1
          )
        )

      started = Orchestration.launch_thread(input)

      case started do
        {:ok, _} ->
          {:ok, created(thread_id, selection)}

        {:error, message} ->
          {:error, "orchestration_error",
           "Unable to create thread #{index + 1}: #{refusal(message)}"}
      end
    end
  end

  defp created(thread_id, selection) do
    thread = thread(thread_id)
    run = stream(thread_id) |> StreamState.list("run") |> List.last()

    %{
      "threadId" => thread_id,
      "threadLink" => thread_link(thread_id, thread["title"]),
      "runId" => run && run["id"],
      "status" => (run && run["status"]) || "idle",
      "title" => thread["title"],
      "createdBy" => thread["createdBy"],
      "creationSource" => thread["creationSource"],
      "providerInstanceId" => selection["instanceId"],
      "model" => selection["model"]
    }
  end

  # Cut as clients count characters, never through an emoji (Upstream #29163).
  defp title(parent_title, prompt, title, index) do
    detail = [title, prompt] |> Enum.map(&String.trim(&1 || "")) |> Enum.find(&(&1 != ""))

    cond do
      detail == nil -> "#{parent_title} thread #{index + 1}"
      elem(text_page(detail, 0, 80), 1) -> elem(text_page(detail, 0, 77), 0) <> "..."
      true -> detail
    end
  end

  # A new worktree's base must be something the project's repository has: a launch onto
  # a name nothing resolves is refused before a thread is made (Upstream #22732). A
  # launch goes ahead whenever the MC cannot rule its base out: a remote has a branch of
  # that name, a fetch from a remote comes first, or there is no commit or no repository
  # to look in. A remote's HEAD left pointing at a branch the remote deleted is refused
  # even then (Upstream #36268): a fetch cannot bring that branch back.
  defp base_ref(project, %{"type" => "worktree", "baseRef" => base} = strategy)
       when is_binary(base) and base != "" do
    root = project["workspaceRoot"]
    found? = &match?({:ok, _}, HalC2.Git.ok(root, &1))

    cond do
      stale = stale_remote_head(root, base) ->
        {remote, gone} = stale

        {:error, "invalid_request",
         "The base ref \"#{base}\" names \"#{gone}\", a branch the remote \"#{remote}\" has deleted. " <>
           "Run `git remote set-head #{remote} --auto` in #{root} to point \"#{remote}/HEAD\" at its default branch now, " <>
           "or launch from that branch."}

      not found?.(~w(rev-parse --verify --quiet HEAD^{commit})) ->
        :ok

      strategy["startFromOrigin"] == true and HalC2.Git.remotes(root) != [] ->
        :ok

      found?.(["rev-parse", "--verify", "--quiet", "--end-of-options", base <> "^{commit}"]) ->
        :ok

      match?(
        {:ok, "refs/" <> _},
        HalC2.Git.ok(root, [
          "for-each-ref",
          "--count=1",
          "--format=%(refname)",
          "refs/remotes/*/" <> base
        ])
      ) ->
        :ok

      true ->
        {:error, "invalid_request",
         "The base ref \"#{base}\" does not exist in project \"#{project["title"]}\" (#{root})."}
    end
  end

  defp base_ref(_project, _strategy), do: :ok

  defp worktree(project, strategy) do
    with {:error, message} <- HalC2.WorktreeSetup.check_launch(project, strategy),
         do: {:error, "invalid_request", message}
  end

  defp remote_base(project, strategy) do
    with {:error, message} <-
           HalC2.WorktreeSetup.check_remote_base(project["workspaceRoot"], strategy),
         do: {:error, "invalid_request", message}
  end

  # `{remote, branch}` when `base` names a remote's HEAD (`origin/HEAD`, or the branch
  # that HEAD points at) and that branch is gone: the remote deleted it and a prune
  # dropped its copy. Only local refs are read; `remote_base/2` asks the remote, for the
  # launches its answer decides.
  defp stale_remote_head(root, base) do
    Enum.find_value(HalC2.Git.remotes(root), fn remote ->
      head = "refs/remotes/#{remote}/HEAD"

      with {:ok, target} <- HalC2.Git.ok(root, ["symbolic-ref", "--quiet", head]),
           target = String.trim(target),
           name = String.replace_prefix(target, "refs/remotes/", ""),
           true <- base in [head, "#{remote}/HEAD", target, name],
           false <-
             match?(
               {:ok, _},
               HalC2.Git.ok(root, ["rev-parse", "--verify", "--quiet", target <> "^{commit}"])
             ) do
        {remote, name}
      else
        _ -> nil
      end
    end)
  end

  # An existing worktree is held to delegation's check, as a client's launch is.
  defp checkout(project, %{"type" => "existing_worktree"} = strategy) do
    path = strategy["worktreePath"]

    case HalC2.Orchestration.Delegation.check_checkout(
           path,
           project["id"],
           project["workspaceRoot"]
         ) do
      :ok -> :ok
      {:error, message} -> {:error, "invalid_request", message}
    end
  end

  defp checkout(_project, _strategy), do: :ok

  # A new worktree is made and set up by the run its first message starts.
  defp prepared_by_message(%{"type" => "worktree"}, false),
    do:
      {:error, "invalid_request",
       "A new worktree is made for a thread's first message, so this launch needs `message` " <>
         "(or an attachment). Without one, use workspaceStrategy `root` or `existing_worktree`."}

  defp prepared_by_message(_strategy, _message?), do: :ok

  # A new worktree's strategy as the launch runs it: from the project's default branch
  # when it names no base (never the caller's branch, Upstream #31819), and fetched first
  # as the project's new-worktree setting says when it does not say (Upstream #30226).
  defp worktree_strategy(project, %{"type" => "worktree"} = strategy) do
    base =
      if strategy["baseRef"] in [nil, ""],
        do: default_branch(project["workspaceRoot"]),
        else: strategy["baseRef"]

    from_origin =
      cond do
        base == nil ->
          false

        is_boolean(strategy["startFromOrigin"]) ->
          strategy["startFromOrigin"]

        true ->
          Map.get(HalC2.Settings.for_project(project["id"]), "newWorktreesStartFromOrigin", true)
      end

    Map.merge(strategy, %{"baseRef" => base, "startFromOrigin" => from_origin})
  end

  # A launch in the project folder records the branch checked out there, unless it names one.
  defp worktree_strategy(project, strategy) when strategy in [nil, %{}],
    do: worktree_strategy(project, %{"type" => "root"})

  defp worktree_strategy(project, %{"type" => "root"} = strategy) do
    if strategy["branch"] in [nil, ""],
      do: Map.put(strategy, "branch", HalC2.Git.current_branch(project["workspaceRoot"])),
      else: strategy
  end

  defp worktree_strategy(_project, strategy), do: strategy

  # The branch the project's remote names as its default, else main or master, else
  # the branch its checkout is on.
  defp default_branch(root) do
    remote = HalC2.Git.primary_remote(root)

    remote_default =
      remote &&
        case HalC2.Git.ok(root, ["symbolic-ref", "--quiet", "refs/remotes/#{remote}/HEAD"]) do
          {:ok, ref} ->
            ref |> String.trim() |> String.replace_prefix("refs/remotes/#{remote}/", "")

          _ ->
            nil
        end

    known? = fn name ->
      Enum.any?(
        ["refs/heads/#{name}" | if(remote, do: ["refs/remotes/#{remote}/#{name}"], else: [])],
        &match?({:ok, _}, HalC2.Git.ok(root, ["rev-parse", "--verify", "--quiet", &1]))
      )
    end

    Enum.find([remote_default, "main", "master"], &(is_binary(&1) and &1 != "" and known?.(&1))) ||
      HalC2.Git.current_branch(root)
  end

  # A model the caller names must be one its provider offers, so no thread is made
  # that fails a moment later (Upstream #26625). What else the provider lacks is the
  # launch's to refuse, as it is for every client.
  defp model_offered(project_id, %{"instanceId" => instance, "model" => model})
       when is_binary(model) do
    target = %{"providerInstanceId" => instance, "model" => model}
    providers = HalC2.Environment.providers_for_targets(project_id, [target], nil)
    provider = Enum.find(providers, &(&1["instanceId"] == instance))

    HalC2.Orchestration.Delegation.model_advertised(
      (provider && provider["models"]) || [],
      instance,
      model
    )
  end

  defp model_offered(_project_id, _selection), do: :ok

  # The provider and model a new thread runs on: the caller's unless the target
  # names another, which must be one this MC can run.
  defp target(parent, providers, target) do
    target = target || %{}
    inherited = parent["modelSelection"] || %{}

    instance =
      target["providerInstanceId"] ||
        (target["driverKind"] &&
           Enum.find_value(
             Enum.sort_by(providers, &(&1["instanceId"] != inherited["instanceId"])),
             &(&1["driver"] == target["driverKind"] and constraints(&1) == [] and
                 &1["instanceId"])
           )) ||
        if(target["driverKind"], do: :none, else: inherited["instanceId"])

    provider = Enum.find(providers, &(&1["instanceId"] == instance))

    model =
      target["model"] ||
        if instance == inherited["instanceId"],
          do: inherited["model"],
          else: get_in(provider || %{}, ["models", Access.at(0), "slug"])

    cond do
      instance == :none ->
        {:error, "provider_unavailable",
         "No available provider instance for driver #{target["driverKind"]}."}

      provider == nil ->
        {:error, "provider_unavailable", "Provider instance #{instance} is not registered."}

      target["driverKind"] not in [nil, provider["driver"]] ->
        {:error, "invalid_request",
         "Provider instance #{instance} uses driver #{provider["driver"]}, not #{target["driverKind"]}."}

      # Turned off for the project or the MC: say which, and where to turn it on.
      off = HalC2.Settings.provider_off(parent["projectId"], instance) ->
        {:error, "provider_unavailable", off}

      constraints(provider) != [] ->
        {:error, "provider_unavailable",
         "Provider #{instance} cannot run a child task: #{Enum.join(constraints(provider), " ")}"}

      model == nil ->
        {:error, "model_unavailable", "Provider #{instance} has no model available."}

      refused = unadvertised(provider["models"] || [], instance, target["model"]) ->
        refused

      instance == inherited["instanceId"] and model == inherited["model"] and
          target["options"] == nil ->
        {:ok, inherited}

      target["options"] == nil ->
        {:ok, %{"instanceId" => instance, "model" => model}}

      true ->
        {:ok, %{"instanceId" => instance, "model" => model, "options" => target["options"]}}
    end
  end

  defp unadvertised(models, instance, model) do
    with :ok <- HalC2.Orchestration.Delegation.model_advertised(models, instance, model),
         do: nil
  end

  # One provider's entry in orchestrator_capabilities, narrowed by the call's arguments,
  # its models in the user's order (`preferences`, `ModelPreferences.of/2`). A catalog of
  # more than @capability_models shows its first @short_list current models and those the
  # user or the caller chose; a shorter one shows every current model. Legacy models stay
  # out of the default list, counted apart; a search, a model id or the provider's full
  # list still finds them. Models the user hid from the pickers are left out altogether,
  # favourites too, but for a custom one and the caller's own. A favourite is marked.
  defp capabilities_provider(provider, args, options?, all?, own, preferences) do
    constraints = constraints(provider)
    models = provider["models"] || []
    wanted = if is_binary(args["model"]), do: args["model"]

    # Hiding outlasts a favourite; a custom model and the caller's own are always there.
    kept? = &(&1["isCustom"] == true or &1["slug"] == own)
    chosen? = &(kept?.(&1) or &1["slug"] in preferences.favorites)

    legacy? = &(&1["isLegacy"] == true and not chosen?.(&1))
    place = preferences.order |> Enum.with_index() |> Map.new()

    candidates =
      models
      |> Enum.filter(
        &((wanted == nil or &1["slug"] == wanted) and
            (&1["slug"] not in preferences.hidden or kept?.(&1)))
      )
      |> Enum.sort_by(&Map.get(place, &1["slug"], map_size(place)))

    current? = &(all? or wanted != nil or not legacy?.(&1))
    matching = search(candidates, provider, args["query"], current?)

    # What the listing left out: legacy models the query matched that `matching` dropped.
    legacy =
      Enum.filter(
        search(candidates, provider, args["query"], fn _ -> true end) -- matching,
        legacy?
      )

    listed =
      cond do
        all? or wanted ->
          matching

        is_binary(args["query"]) or length(matching) <= @capability_models ->
          Enum.take(matching, @capability_models)

        true ->
          first = matching |> Enum.reject(&(&1["isLegacy"] == true)) |> Enum.take(@short_list)
          matching |> Enum.filter(&(chosen?.(&1) or &1 in first)) |> Enum.take(@capability_models)
      end

    %{
      "providerInstanceId" => provider["instanceId"],
      "driverKind" => provider["driver"],
      "displayName" => provider["displayName"],
      "defaultModel" => Enum.find_value(models, &(&1["isDefault"] && &1["slug"])),
      "modelCount" => length(matching),
      "legacyModelCount" => length(legacy),
      "modelsTruncated" => length(listed) < length(matching),
      "models" =>
        for model <- listed do
          options = get_in(model, ["capabilities", "optionDescriptors"])

          %{"id" => model["slug"], "label" => model["name"]}
          |> then(&if(model["isLegacy"] == true, do: Map.put(&1, "legacy", true), else: &1))
          |> then(
            &if(model["slug"] in preferences.favorites,
              do: Map.put(&1, "favorite", true),
              else: &1
            )
          )
          |> then(&if(options? and options, do: Map.put(&1, "options", options), else: &1))
        end,
      # As `Delegation` checks a requested mode: an empty list offers every mode.
      "runtimeModes" =>
        case provider["supportedRuntimeModes"] do
          [_ | _] = modes -> modes
          _ -> @runtime_modes
        end,
      "canRunChildTask" => constraints == [],
      "canRunCrossProviderChildTask" => constraints == [],
      "constraints" => constraints
    }
  end

  @doc """
  The models of `provider` a capabilities `query` finds, in order. Each word must be in
  a model's id or label, legacy models included; a word that names the provider (its
  instance id, driver, or name or a word of it) matches every model instead, and a
  query of only such words lists the provider's models that pass `current?`, as no
  query does.
  """
  def search(models, provider, query, current?) do
    words = if is_binary(query), do: String.split(String.downcase(query)), else: []
    names = provider_names(provider)

    case Enum.reject(words, &(&1 in names)) do
      [] ->
        Enum.filter(models, current?)

      rest ->
        Enum.filter(models, fn model ->
          text = String.downcase("#{model["slug"]} #{model["name"]}")
          Enum.all?(rest, &String.contains?(text, &1))
        end)
    end
  end

  defp provider_names(provider) do
    name = String.downcase(provider["displayName"] || "")

    [provider["instanceId"], provider["driver"], name | String.split(name)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.map(&String.downcase/1)
  end

  # Why a provider cannot run a thread now; empty when it can.
  @doc "Why `provider` cannot start a thread right now; empty when it can."
  def constraints(%{"enabled" => false} = provider),
    do: [HalC2.Settings.disabled_reason(provider)]

  def constraints(provider) do
    [
      provider["installed"] == false && "Provider executable is not installed.",
      provider["availability"] == "unavailable" &&
        (provider["unavailableReason"] || "Provider driver is unavailable."),
      provider["status"] in ["error", "disabled"] &&
        (provider["message"] || "Provider status is #{provider["status"]}."),
      get_in(provider, ["auth", "status"]) == "unauthenticated" &&
        "Provider is not authenticated."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp metadata_command("rename", %{"title" => title}, _row)
       when is_binary(title) and title != "",
       do: {:ok, %{"title" => title}}

  defp metadata_command("rename", _args, _row),
    do: {:error, "invalid_request", "rename requires title."}

  # The new title comes from the thread's first message, in the background.
  defp metadata_command("regenerate_title", _args, row) do
    if first_message(row["id"]),
      do: {:ok, %{"regenerateTitle" => true}},
      else: {:error, "invalid_request", "The thread has no message to take a title from."}
  end

  defp metadata_command("link_pull_request", %{"pullRequest" => %{} = pull_request}, row),
    do:
      {:ok,
       %{
         "linkedPullRequest" =>
           pull_request
           |> Map.take(~w(repository number url))
           |> Map.put("projectId", row["projectId"])
       }}

  defp metadata_command("link_pull_request", _args, _row),
    do: {:error, "invalid_request", "link_pull_request requires pullRequest."}

  defp metadata_command("unlink_pull_request", _args, _row),
    do: {:ok, %{"linkedPullRequest" => nil}}

  defp metadata_command(action, _args, _row),
    do: {:error, "invalid_request", "Unknown action #{action}."}

  defp organize_command("snooze", %{"snoozedUntil" => until}) when is_binary(until),
    do: {:ok, %{"type" => "thread.snooze", "snoozedUntil" => until}}

  defp organize_command("snooze", _args),
    do: {:error, "invalid_request", "snooze requires snoozedUntil."}

  defp organize_command("mark_unread", _args), do: {:ok, %{"type" => "thread.mark-unread"}}

  defp organize_command(action, _args)
       when action in ~w(pin unpin settle unsettle unsnooze archive unarchive),
       do: {:ok, %{"type" => "thread." <> action}}

  defp organize_command(action, _args),
    do: {:error, "invalid_request", "Unknown action #{action}."}

  # An agent settling its own thread asks from inside its running turn, so the settle
  # waits for that turn to end rather than being refused (Upstream #17145).
  defp own_settle(%{"type" => "thread.settle"} = command, true),
    do: Map.put(command, "whenTurnEnds", true)

  defp own_settle(command, _own), do: command

  defp first_message(thread_id) do
    HalC2.Streams.read(thread_id, fn state ->
      state
      |> HalC2.Projection.Timeline.shown_messages()
      |> Enum.find_value(&(&1["role"] == "user" and (&1["text"] || "") != "" and &1["text"]))
    end)
  end

  defp pending?(%{"id" => "pending-" <> _}), do: true
  defp pending?(_attachment), do: false

  # Pending uploads, or attachments the target thread already has (as it stored them).
  defp owned_attachments(thread_id, requested) do
    owned =
      for message <- StreamState.list(stream(thread_id), "message"),
          attachment <- message["attachments"] || [],
          into: %{},
          do: {attachment["id"], attachment}

    Enum.reduce_while(requested, {:ok, []}, fn attachment, {:ok, acc} ->
      case if(pending?(attachment), do: attachment, else: owned[attachment["id"]]) do
        nil ->
          {:halt,
           {:error, "invalid_request",
            "Attachments must be pending uploads or already belong to the target thread."}}

        canonical ->
          {:cont, {:ok, acc ++ [canonical]}}
      end
    end)
  end

  # The input schema's `minItems`/`maxItems` bounds, enforced here too.
  defp batch_size(threads)
       when is_list(threads) and threads != [] and length(threads) <= @max_batch_threads,
       do: :ok

  defp batch_size(_threads),
    do:
      {:error, "invalid_request",
       "threads must hold between 1 and #{@max_batch_threads} threads."}

  # The orchestrator's own reason, as a client would show it (upstream #36083).
  defp refusal(%{"message" => message}) when is_binary(message), do: message
  defp refusal(message) when is_binary(message), do: message
  defp refusal(other), do: inspect(other)

  # What a launch runs on: what it names, else the calling thread's. A caller outside any
  # thread has none, so the project's defaults stand in, never past its access ceiling
  # (its row's runtime mode, `HalC2.Mcp.Tools.outside_row/1`).
  defp launch_modes(%{"id" => nil} = me, project, args) do
    defaults = HalC2.Orchestration.NewThread.defaults(project)

    runtime =
      if args["runtimeMode"] in [nil, "inherit"],
        do: defaults["runtimeMode"],
        else: args["runtimeMode"]

    interaction =
      if args["interactionMode"] in [nil, "inherit"], do: "default", else: args["interactionMode"]

    {args["modelSelection"] || defaults["modelSelection"],
     HalC2.Mcp.Tools.clamp_mode(runtime, me["runtimeMode"]), interaction}
  end

  defp launch_modes(me, _project, args),
    do:
      {args["modelSelection"] || me["modelSelection"], args["runtimeMode"] || me["runtimeMode"],
       args["interactionMode"] || me["interactionMode"]}
end
