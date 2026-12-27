defmodule HalC2Plugins.Planner do
  @moduledoc """
  The planner. Keeps a plan of tasks and milestones (`HalC2Plugins.Planner.Plan`),
  the views users save of it and the status updates that say how it goes; runs the
  user's actions as agent threads whose reports come back as proposals, starts work on
  a task in a worktree of its own, follows GitHub issues, boards and pull requests
  (`HalC2Plugins.Planner.Sync`) and talks to a Slack channel
  (`HalC2Plugins.Planner.Slack`).

  A run is `queued`, `running`, `failed`, `proposed` (its changes wait for the user),
  `applied` or `done` (it had nothing to apply). Of the action runs that are applied
  or done, only the latest are kept. The plan and its runs are kept in `plan.json` in
  the plugin's data directory and published for the UI parts: the plan on the `plan`
  topic, the runs on `runs`, and each run thread's run on `threads`.

  The server only decides. GitHub and Slack are asked outside it: in the caller of a
  call or tool once the server has answered, and in a process of its own for the timer.
  """
  @behaviour HalC2.Plugins.Extension
  use GenServer
  require Logger

  alias HalC2.Plugins.Host
  alias HalC2Plugins.Planner.{Plan, Slack, Sync}

  @id "planner"
  # The stream of the `actions` flow, as its watch names it (`Host.watch_flow/2`).
  @actions_stream "flow:plugin:planner:actions"
  @actions_flow Path.join(__DIR__, "../flows/actions.json")
  @external_resource @actions_flow
  # The built-in actions as the plugin's `actions` flow ships them, one
  # `planner.action` node each: what the settings page resets a prompt to, and what
  # runs before the MC has made the flow. The flow is where the actions live
  # (`actions/1`); its settings page and the Flows page both edit it.
  @default_actions @actions_flow
                   |> File.read!()
                   |> JSON.decode!()
                   |> Map.fetch!("nodes")
                   |> Map.new(fn node ->
                     {node["id"],
                      Map.merge(node["config"], %{"label" => node["label"], "builtin" => true})}
                   end)
  @builtin ~w(validate reschedule feedback breakdown status work)
  @modes ~w(approval-required auto-accept-edits auto full-access)
  @choices %{
    "runtimeMode" => @modes,
    "workRuntimeMode" => @modes,
    "display" => ~w(page threads both),
    "sync" => ~w(off import twoWay)
  }
  @healths ~w(on-track at-risk off-track)
  @not_connected "Slack is not connected on this MC."
  @push_stopped "The push to GitHub stopped before GitHub answered."
  @read_tool "planner_read"
  @report_tool "planner_report"
  @progress_tool "planner_progress"

  @report """
  When you are done, report with the `planner_report` tool of the hal-c2 MCP server. \
  Nothing in the plan changes until you do, and only the report counts, not your \
  messages. Read the plan with `planner_read` when you need more than this message \
  gives. Report once, with:

  - summary: what you found, for the people who follow the plan
  - health: on-track, at-risk or off-track, when you judge how the plan is going
  - changes: each with an op and a reason. update gives itemId and fields; add gives \
  fields and a ref that later changes may name in parent and after; remove gives \
  itemId; link gives itemId and fields {"pullRequest": {repository, number, url}} or \
  {"issue": {repository, number, url}}, the url being its web address, whenever you \
  know it. fields are title, notes, kind (task or milestone), \
  status (todo, doing, blocked, done, dropped), start and due (YYYY-MM-DD), progress \
  (0 to 100), parent, after (the ids it waits for), labels and owner
  - feedback: notes on one task ({itemId, text}) or on the whole plan ({text})\
  """

  # --- extension ------------------------------------------------------------------------

  @impl HalC2.Plugins.Extension
  def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

  @impl HalC2.Plugins.Extension
  def validate_settings(settings) do
    repos = settings["repositories"] || []

    cond do
      String.trim(settings["provider"] || "") == "" ->
        {:error, "provider: name the agent that runs actions."}

      key = Enum.find(Map.keys(@choices), &(settings[&1] not in @choices[&1])) ->
        {:error,
         "#{key}: #{inspect(settings[key])} is not one of #{Enum.join(@choices[key], ", ")}."}

      not is_list(repos) ->
        {:error, "repositories: give them as a list of owner/name."}

      bad = Enum.find(repos, &(not repository?(&1))) ->
        {:error, "repositories: #{inspect(bad)} is not owner/name."}

      not board?(settings["board"] || "") ->
        {:error, "board: #{inspect(settings["board"])} is not owner/number of a GitHub Project."}

      not (is_number(settings["concurrency"]) and settings["concurrency"] >= 1) ->
        {:error, "concurrency: at least one action must be able to run."}

      not (is_number(settings["pollMinutes"]) and settings["pollMinutes"] >= 1) ->
        {:error, "pollMinutes: look at least once a minute apart."}

      not String.starts_with?(settings["slackCommand"] || "/", "/") ->
        {:error, "slackCommand: a slash command starts with /."}

      true ->
        :ok
    end
  end

  defp check_action(id, action) when is_map(action) do
    label = String.trim(action["label"] || "")

    cond do
      label == "" ->
        {:error, "actions: #{id} needs a label."}

      action["scope"] not in ~w(item plan) ->
        {:error, "actions: #{label} acts on a task (item) or on the whole plan (plan)."}

      action["kind"] not in ~w(action work) ->
        {:error, "actions: #{label} is an action or work on a task."}

      action["apply"] not in ~w(propose apply) ->
        {:error, "actions: #{label} proposes its changes (propose) or applies them (apply)."}

      not is_binary(action["prompt"]) or String.trim(action["prompt"]) == "" ->
        {:error, "actions: the prompt of #{label} cannot be empty."}

      action["kind"] == "work" and action["scope"] != "item" ->
        {:error, "actions: #{label} works on one task, so it acts on a task."}

      true ->
        :ok
    end
  end

  defp check_action(id, _action), do: {:error, "actions: #{id} is not an action."}

  # The `planner.action` node the `actions` flow is made of.
  @impl HalC2.Plugins.Extension
  def node_types, do: [HalC2Plugins.Planner.ActionNode]

  @impl HalC2.Plugins.Extension
  def call("plan", _input, _context), do: {:ok, server(:plan)}

  # The settings page's actions, saved to the `actions` flow as the user's changes to
  # it: `actions` gives each changed action's changed fields, or null to remove one of
  # the user's, and `reset` the actions put back as the plugin ships them, first.
  def call("saveActions", input, _context) when is_map(input) do
    changes = if is_map(input["actions"]), do: input["actions"], else: %{}
    reset = if is_list(input["reset"]), do: input["reset"], else: []
    server({:save_actions, changes, reset})
  end

  def call("runs", _input, _context), do: {:ok, server(:runs)}

  # What the settings page offers: the agents and models, this MC's projects and their
  # repositories, the built-in actions to reset a prompt to, and the Slack channels.
  def call("settings", _input, context) do
    {:ok, providers} = Host.providers(@id)

    projects =
      case Host.projects(@id) do
        {:ok, projects} -> projects
        _ -> []
      end

    {connected, channels} =
      case slack("channels", %{}) do
        {:ok, %{"channels" => channels}} -> {true, Enum.map(channels, &Map.take(&1, ~w(id name)))}
        _ -> {false, []}
      end

    {:ok,
     %{
       "settings" => Map.delete(context.settings, "actions"),
       "actions" => server(:actions),
       "defaultActions" => @default_actions,
       "providers" => providers,
       "projects" => Enum.map(projects, &Map.take(&1, ~w(id title repository))),
       "repositories" =>
         for(
           %{"kind" => "github", "repository" => repository} <- projects,
           is_binary(repository),
           uniq: true,
           do: repository
         ),
       "slackChannels" => channels,
       "slackConnected" => connected
     }}
  end

  def call("boards", _input, _context), do: Sync.boards()

  def call("boardFields", %{"board" => board}, _context), do: Sync.board_fields(board)

  def call("addItem", %{"fields" => fields}, context),
    do: change({:add, fields}, context.settings)

  def call("updateItem", %{"id" => id, "fields" => fields}, context),
    do: change({:update, id, fields}, context.settings)

  def call("removeItem", %{"id" => id}, context), do: change({:remove, id}, context.settings)

  def call("moveItem", %{"id" => id} = input, context),
    do: change({:move, id, input["parent"], input["before"]}, context.settings)

  def call("moveToMilestone", %{"id" => id} = input, context),
    do: change({:to_milestone, id, input["from"], input["to"]}, context.settings)

  def call("saveView", %{"view" => view}, context),
    do: change({:save_view, view}, context.settings)

  def call("removeView", %{"id" => id}, context), do: change({:remove_view, id}, context.settings)
  def call("setBaseline", _input, context), do: change({:baseline, true}, context.settings)
  def call("clearBaseline", _input, context), do: change({:baseline, false}, context.settings)

  def call("postUpdate", input, context) do
    text = String.trim(input["text"] || "")

    cond do
      input["health"] not in @healths ->
        {:error, "health is one of #{Enum.join(@healths, ", ")}."}

      text == "" ->
        {:error, "An update needs its text."}

      true ->
        change({:post_update, input["health"], text}, context.settings)
    end
  end

  def call("run", %{"action" => action} = input, context),
    do: change({:run, action, input["itemIds"] || [], input["projectId"]}, context.settings)

  def call("retry", %{"runId" => id}, context), do: change({:retry, id}, context.settings)

  def call("dismissChange", %{"runId" => run, "changeId" => change} = input, context),
    do: change({:dismiss_change, run, change, input["dismissed"] != false}, context.settings)

  def call("apply", %{"runId" => id}, context), do: change({:apply, id}, context.settings)
  def call("discard", %{"runId" => id}, context), do: change({:discard, id}, context.settings)

  def call("dismissFeedback", %{"feedbackId" => feedback} = input, context),
    do: change({:dismiss_feedback, input["itemId"], feedback}, context.settings)

  def call("sync", _input, context) do
    {items, details} = server(:looking)
    :ok = server({:looked, look(context.settings, items, details)})
    {:ok, server(:plan)}
  end

  # Works in every sync mode: the user asks for this issue, whatever the plan follows.
  def call("createIssue", %{"itemId" => id, "repository" => repository}, context) do
    with {:ok, item} <- server({:item, id}),
         {:ok, issue} <- Sync.create_issue(item, repository),
         do: change({:created, id, issue, item}, context.settings)
  end

  def call("link", %{"itemId" => id} = input, context) do
    kinds = ~w(pullRequest issue threadId)

    fields =
      case Plan.link_target(Map.take(input, kinds), kinds) do
        {:ok, %{"threadId" => thread_id}} ->
          thread(thread_id)

        {:ok, ref} ->
          {:ok, ref}

        :error ->
          {:error,
           "link gives just one of: a pullRequest or an issue as {repository, number, url}, or a threadId."}
      end

    with {:ok, fields} <- fields, do: change({:link, id, fields}, context.settings)
  end

  def call("unlink", %{"itemId" => id, "kind" => kind} = input, context) do
    named = %{"pullRequest" => "pull request", "issue" => "issue"}[kind]

    if named && Plan.ref(input["ref"]) == :error,
      do: {:error, "unlink gives the #{named} as {repository, number}."},
      else: change({:unlink, id, kind, input["ref"] || input["threadId"]}, context.settings)
  end

  def call(method, _input, _context), do: {:error, "planner has no method #{method}."}

  # Work whose thread could not be set up, which the MC tells after the launch succeeded.
  @impl HalC2.Plugins.Extension
  def handle_event(
        %{"type" => "turn.finished", "threadId" => thread_id, "started" => false} = event,
        _context
      ) do
    why = event["error"] || "its setup was #{event["status"]}."
    GenServer.cast(__MODULE__, {:not_started, thread_id, "The thread could not start: " <> why})
  end

  def handle_event(
        %{"type" => "turn.finished", "threadId" => thread_id, "status" => status},
        _context
      ),
      do: GenServer.cast(__MODULE__, {:turn_finished, thread_id, status})

  def handle_event(%{"type" => "slack.reply", "parentTs" => parent} = event, _context)
      when is_binary(parent),
      do: server({:slack_reply, parent, event["userName"] || event["user"], event["text"] || ""})

  def handle_event(%{"type" => "slack.command"} = event, %{settings: settings}) do
    if String.trim(event["command"] || "") == String.trim(settings["slackCommand"] || ""),
      do: command(event, settings)
  end

  def handle_event(%{"type" => "slack.status", "connected" => connected}, %{settings: settings}) do
    if String.trim(settings["slackChannel"] || "") != "" do
      result = if connected, do: {:ok, nil}, else: {:error, @not_connected}
      server({:slack, nil, result, System.monotonic_time()})
    end
  end

  def handle_event(_event, _context), do: :ok

  # Every thread linked to the plan may read it, and every thread at all when the user
  # offers it; only an action's own thread reports, and only work on a task progresses.
  @impl HalC2.Plugins.Extension
  def agent_tools(%{thread_id: thread_id, settings: settings}) when is_binary(thread_id) do
    offered = server({:tools, thread_id})

    [
      (offered.read or settings["offerToAllThreads"] == true) && read_tool(),
      offered.report && report_tool(),
      offered.progress && progress_tool()
    ]
    |> Enum.filter(& &1)
  end

  def agent_tools(_context), do: []

  defp read_tool do
    %{
      "name" => @read_tool,
      "description" =>
        "Read the plan: every task and milestone with its dates, state, progress, owner, what it waits for, its subtasks and its links to issues and pull requests, and today's date.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "itemIds" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Only these tasks."
          }
        }
      }
    }
  end

  defp report_tool do
    fields = %{
      "type" => "object",
      "description" =>
        "title, notes, kind (task|milestone), status (todo|doing|blocked|done|dropped), start, due (YYYY-MM-DD), progress (0-100), parent, after (ids), labels, owner; for link {pullRequest|issue: {repository, number, url (its web address, whenever you know it)}}"
    }

    %{
      "name" => @report_tool,
      "description" =>
        "Report what this planner action found: a summary, the plan's health, the changes to make to the plan and feedback on tasks. Nothing changes until you report; the user accepts the changes unless the action applies them.",
      "inputSchema" => %{
        "type" => "object",
        "required" => ["summary"],
        "properties" => %{
          "summary" => %{"type" => "string"},
          "health" => %{"type" => "string", "enum" => @healths},
          "changes" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["op"],
              "properties" => %{
                "op" => %{"type" => "string", "enum" => ~w(update add remove link)},
                "itemId" => %{"type" => "string"},
                "ref" => %{"type" => "string"},
                "fields" => fields,
                "reason" => %{"type" => "string"}
              }
            }
          },
          "feedback" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "required" => ["text"],
              "properties" => %{
                "itemId" => %{"type" => "string"},
                "text" => %{"type" => "string"}
              }
            }
          }
        }
      }
    }
  end

  defp progress_tool do
    ref = %{
      "type" => "object",
      "required" => ["repository", "number"],
      "properties" => %{
        "repository" => %{"type" => "string"},
        "number" => %{"type" => "integer"},
        "url" => %{
          "type" => "string",
          "description" => "Its web address, whenever you know it."
        }
      }
    }

    %{
      "name" => @progress_tool,
      "description" =>
        "Tell the plan how the work on your task goes: its progress, its status, a short note, and the pull request you opened.",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{
          "itemId" => %{
            "type" => "string",
            "description" => "The task; the one this thread works on when left out."
          },
          "progress" => %{"type" => "integer", "minimum" => 0, "maximum" => 100},
          "status" => %{"type" => "string", "enum" => ~w(doing blocked done)},
          "note" => %{"type" => "string"},
          "pullRequest" => ref
        }
      }
    }
  end

  @impl HalC2.Plugins.Extension
  def call_agent_tool(@read_tool, arguments, %{thread_id: thread_id, settings: settings}) do
    if server({:tools, thread_id}).read or settings["offerToAllThreads"] == true,
      do: {:ok, server({:read, arguments["itemIds"]})},
      else: {:error, "This thread may not read the plan."}
  end

  def call_agent_tool(@report_tool, arguments, %{thread_id: thread_id, settings: settings}) do
    with {:ok, report} <- report(arguments),
         projects = projects(settings),
         {:ok, run, effects} <- decide({:report, thread_id, report}, projects) do
      effects(effects, settings, projects)

      {:ok,
       %{
         "reported" => true,
         "status" => run["status"],
         "next" =>
           case run["status"] do
             "applied" ->
               "The changes are applied to the plan."

             "proposed" ->
               "The proposal waits for the user to apply it. Do not change the plan another way."

             _ ->
               "The plan has what you reported."
           end
       }}
    end
  end

  def call_agent_tool(@progress_tool, arguments, %{thread_id: thread_id, settings: settings}) do
    with {:ok, progress} <- progress(arguments),
         projects = projects(settings),
         {:ok, item, effects} <- decide({:progress, thread_id, progress}, projects) do
      effects(effects, settings, projects)

      {:ok,
       %{
         "itemId" => item["id"],
         "status" => item["status"],
         "progress" => item["progress"],
         "next" => "The plan has it."
       }}
    end
  end

  def call_agent_tool(name, _arguments, _context), do: {:error, "planner has no tool #{name}."}

  # The agent's report, checked for its shape; the server checks it against the plan.
  defp report(arguments) do
    summary = arguments["summary"]
    changes = arguments["changes"] || []
    feedback = arguments["feedback"] || []

    cond do
      not is_binary(summary) or String.trim(summary) == "" ->
        {:error, "summary must say what you found."}

      arguments["health"] not in [nil | @healths] ->
        {:error, "health is one of #{Enum.join(@healths, ", ")}."}

      not is_list(changes) ->
        {:error, "changes is a list."}

      not is_list(feedback) or not Enum.all?(feedback, &feedback?/1) ->
        {:error, "each feedback has a text, and an itemId when it is about one task."}

      true ->
        {:ok,
         %{
           summary: String.trim(summary),
           health: arguments["health"],
           changes: changes,
           feedback:
             Enum.map(feedback, &%{"itemId" => &1["itemId"], "text" => String.trim(&1["text"])})
         }}
    end
  end

  defp feedback?(%{"text" => text} = feedback),
    do:
      is_binary(text) and String.trim(text) != "" and
        (is_nil(feedback["itemId"]) or is_binary(feedback["itemId"]))

  defp feedback?(_), do: false

  defp progress(arguments) do
    progress = arguments["progress"]

    pr =
      if is_nil(arguments["pullRequest"]),
        do: {:ok, nil},
        else: Plan.ref(arguments["pullRequest"], "pullRequest")

    taken =
      arguments
      |> Map.take(~w(itemId progress status note))
      |> Map.put("pullRequest", with({:ok, ref} <- pr, do: ref, else: (_ -> nil)))
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    cond do
      not (is_nil(progress) or (is_number(progress) and progress >= 0 and progress <= 100)) ->
        {:error, "progress is a number from 0 to 100."}

      arguments["status"] not in [nil, "doing", "blocked", "done"] ->
        {:error, "status is doing, blocked or done."}

      not (is_nil(arguments["note"]) or is_binary(arguments["note"])) ->
        {:error, "note is text."}

      pr == :error ->
        {:error, "pullRequest is {repository, number, url}."}

      Map.drop(taken, ["itemId"]) == %{} ->
        {:error, "Report a progress, a status, a note or a pull request."}

      true ->
        {:ok, taken}
    end
  end

  # --- what calls send on ----------------------------------------------------------------

  # A change to the plan, then what it sends on: its pushes to GitHub, each told back to
  # the server, and its posts to Slack. An item in the reply is read again after them.
  defp change(message, settings) do
    projects = projects(settings)

    with {:ok, reply, effects} <- decide(message, projects) do
      effects(effects, settings, projects)

      case reply do
        %{"item" => %{"id" => id}} when effects != %{} ->
          with {:ok, item} <- server({:item, id}), do: {:ok, %{reply | "item" => item}}

        _ ->
          {:ok, reply}
      end
    end
  end

  # The MC's projects, for a plan that syncs both ways: its pushes name the project each
  # asks GitHub through. Reading them runs git for each project, which the server is not
  # held up by, so they are read once for a change and go with every link of its pushes.
  defp projects(%{"sync" => "twoWay"}) do
    case Host.projects(@id) do
      {:ok, projects} -> projects
      _ -> nil
    end
  end

  defp projects(_settings), do: nil

  # Asks the server for a change, with the projects `projects/1` read when it has them.
  defp decide(message, nil), do: server(message)
  defp decide(message, projects), do: server({:projects, projects, message})

  defp effects(effects, settings, projects) do
    for {id, token, leg, ops, synced} <- Map.get(effects, :pushes, []),
        do: push(id, token, leg, ops, synced, projects)

    for post <- Map.get(effects, :posts, []), do: post(post, settings)
    :ok
  end

  # Asks GitHub for a push of the task `id`, tells the server how it went and runs the
  # push it answers with, the task's change made while GitHub had this one, until none
  # is left. A push that raised is one GitHub did not take, so the task is not left
  # waiting on it. The server hears with the MC's projects as the change read them, so a
  # chained push does not depend on a look having read them since the server started.
  # The chained push is decided by the server under its current settings.
  defp push(id, token, leg, ops, synced, projects) do
    {error, extra} =
      try do
        Sync.run(ops, synced)
      catch
        kind, reason ->
          {"The push to GitHub failed: #{Exception.format_banner(kind, reason)}",
           %{"synced" => synced}}
      end

    case report(id, token, leg, error, extra, projects) do
      {:push, leg, ops, synced} -> push(id, token, leg, ops, synced, projects)
      :ok -> :ok
    end
  end

  # The plugin may be down, or die mid-call, when GitHub answers: it restores this
  # flight on load (`load/1`), so report again when it is back rather than leaving
  # the task waiting on a dead report. The flight keeps the last answered leg, so a
  # report that did land before its reply was lost is answered again with the same
  # next push instead of being taken as a new one. Bounded by 30 seconds of the
  # clock between tries (a call already made can run past it by its own
  # timeout), not by attempts: only an exit that says the server was not there (no
  # process, or it ended normally or in shutdown) is retried, and a plugin stopped
  # for longer than that window loses the report as before, which the restored
  # monitor hears as a stopped push. A call that timed out or crashed the server
  # ends the runner at once — retrying it would send the report again into a
  # server that may have taken it, or replay a crashing call.
  defp report(id, token, leg, error, extra, projects) do
    deadline = System.monotonic_time(:millisecond) + 30_000
    report(id, token, leg, error, extra, projects, deadline, 100)
  end

  # The wait between tries doubles up to a second, with up to 50ms of jitter:
  # doubling alone would keep every runner whose report lands in the same stop
  # knocking on the restarted server in lockstep. The deadline is checked
  # again after the wait, so no new call starts past it.
  defp report(id, token, leg, error, extra, projects, deadline, delay) do
    decide({:pushed, id, token, leg, error, extra}, projects)
  catch
    :exit, reason ->
      if retryable?(reason) and System.monotonic_time(:millisecond) < deadline do
        Process.sleep(delay + :rand.uniform(50))

        if System.monotonic_time(:millisecond) < deadline,
          do: report(id, token, leg, error, extra, projects, deadline, min(delay * 2, 1_000)),
          else: :ok
      else
        :ok
      end
  end

  # An exit that says the server was not there or stopped cleanly rather than
  # crashing mid-call, so the report can be sent again; if the old server did
  # take it before its reply was lost, the flight's answered leg answers the
  # resend instead of taking it twice (`handle_call({:pushed, ...})`).
  defp retryable?({why, {GenServer, :call, _}}) when why in [:noproc, :normal, :shutdown],
    do: true

  defp retryable?({{:shutdown, _}, {GenServer, :call, _}}), do: true
  defp retryable?(_reason), do: false

  # Posts to the plan's channel, if it has one; the server hears how it went.
  defp post(post, settings) do
    channel = String.trim(settings["slackChannel"] || "")

    if channel != "" do
      {update, text} =
        case post do
          {:update, id, text} -> {id, text}
          {:announce, text} -> {nil, text}
        end

      result =
        case slack("post", %{"channel" => channel, "text" => text}) do
          {:ok, posted} -> {:ok, Map.take(posted, ~w(channel ts))}
          {:error, error} -> {:error, message(error)}
        end

      server({:slack, update, result, System.monotonic_time()})
    end
  end

  # Answers a slash command, seen only by who ran it.
  defp command(event, settings) do
    actions = action_list(server(:actions))

    text =
      case Slack.command(event["text"], actions) do
        :status ->
          %{"items" => items, "updates" => updates} = server(:plan)
          Slack.status(items, updates)

        {:run, action, title} ->
          case server({:run_titled, action["id"], title}) do
            {:ok, text} -> text
            {:several, items} -> Slack.tasks(title, action, items, settings["slackCommand"])
            {:error, error} -> error
          end

        {:ambiguous, word, several} ->
          Slack.ambiguous(word, several, settings["slackCommand"])

        {:unknown, word} ->
          Slack.actions(word, actions, settings["slackCommand"])
      end

    slack("respond", %{"responseUrl" => event["responseUrl"], "text" => text})
  end

  defp thread(thread_id) do
    case Host.thread(@id, thread_id) do
      {:ok, %{} = row} -> {:ok, %{"thread" => thread_id, "projectId" => row["projectId"]}}
      {:ok, nil} -> {:error, "There is no thread #{thread_id}."}
      {:error, error} -> {:error, message(error)}
    end
  end

  # The MC's Slack connection, which is not there at all when the MC has none.
  defp slack(method, input) do
    Host.slack(@id, method, input)
  catch
    :exit, _ -> {:error, @not_connected}
  end

  # --- server -----------------------------------------------------------------------------

  @impl GenServer
  def init(settings) do
    # Thread starts and looks are linked to the server, so stopping the plugin stops
    # them; the server itself only hears that one ended.
    Process.flag(:trap_exit, true)
    send(self(), :poll)

    {:ok,
     Map.merge(load(settings), %{
       settings: settings,
       problem: nil,
       unwatched: [],
       checked_at: nil,
       looked: nil,
       details: nil,
       full_at: nil,
       projects: [],
       slack: nil,
       slack_at: nil,
       polling: nil,
       published: %{},
       launching: %{},
       actions: nil,
       actions_watch: nil
     }), {:continue, :announce}}
  end

  @impl GenServer
  def handle_continue(:announce, state),
    do: {:noreply, state |> watch_actions() |> read_actions() |> pump() |> changed()}

  @impl GenServer
  def handle_call(:plan, _from, state), do: {:reply, plan(state), state}

  def handle_call(:actions, _from, state), do: {:reply, actions(state), state}

  # The flow's change comes to the watch too; it is read here as well, so the page
  # is answered with what it saved.
  def handle_call({:save_actions, changes, reset}, _from, state) do
    case save_actions(changes, reset) do
      :ok ->
        state = read_actions(state)
        {:reply, {:ok, %{"actions" => actions(state)}}, changed(state)}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(:runs, _from, state), do: {:reply, runs(state), state}
  def handle_call(:looking, _from, state), do: {:reply, {state.items, reusable(state)}, state}

  def handle_call({:item, id}, _from, state) do
    case state.items[id] do
      nil -> {:reply, {:error, "There is no task #{id}."}, state}
      item -> {:reply, {:ok, Map.delete(item, "synced")}, state}
    end
  end

  def handle_call({:looked, found}, _from, state),
    do: {:reply, :ok, state |> apply_look(found) |> changed()}

  # A change with the MC's projects as its caller read them; they stay for the changes
  # whose callers do not read them, until a look or such a change reads them again.
  # A push report does not install the projects its change read: it may arrive long
  # after a look refreshed the server's list.
  def handle_call({:projects, projects, {:pushed, _, _, _, _, _} = message}, from, state) do
    # The change's snapshot decides only while the server has none of its own
    # (it restarted and has not looked yet); a list a look refreshed since is
    # fresher routing than the one the original change read.
    decided_state =
      if state.projects == [],
        do: Map.put(%{state | projects: projects}, :defer_announce, true),
        else: Map.put(state, :defer_announce, true)

    {:reply, reply, decided} = handle_call(message, from, decided_state)

    {:reply, reply,
     announce(Map.put(%{decided | projects: state.projects}, :defer_announce, false))}
  end

  def handle_call({:projects, projects, message}, from, state),
    do: handle_call(message, from, %{state | projects: projects})

  def handle_call({:add, fields}, _from, state) do
    case Plan.add(state.items, id("t"), fields, now()) do
      {:ok, items, item} ->
        {:reply, {:ok, %{"item" => item}, %{}}, changed(%{state | items: items})}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:update, id, fields}, caller, state) do
    case Plan.update(state.items, id, fields, now()) do
      {:ok, items, _old, item} -> edit(state, items, %{"item" => item}, caller)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:remove, id}, caller, state) do
    if state.items[id],
      do: edit(state, Plan.remove(state.items, id), %{}, caller),
      else: {:reply, {:error, "There is no task #{id}."}, state}
  end

  def handle_call({:move, id, parent, before}, caller, state) do
    case Plan.move(state.items, id, parent, before, now()) do
      {:ok, items} -> edit(state, items, %{}, caller)
      error -> {:reply, error, state}
    end
  end

  # A task stops holding up the milestone `from` and holds up `to` instead, both or
  # neither; either may be nil for no milestone.
  def handle_call({:to_milestone, id, from, to}, caller, state) do
    with %{} <- state.items[id] || {:error, "There is no task #{id}."},
         {:ok, items} <- hold_up(state.items, from, &List.delete(&1, id)),
         {:ok, items} <- hold_up(items, to, &Enum.uniq(&1 ++ [id])) do
      edit(state, items, %{}, caller)
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:save_view, view}, _from, state) do
    case Plan.check_view(view) do
      {:ok, view} ->
        view =
          if is_binary(view["id"]) and view["id"] != "",
            do: view,
            else: Map.put(view, "id", id("v"))

        views =
          if Enum.any?(state.views, &(&1["id"] == view["id"])),
            do: Enum.map(state.views, &if(&1["id"] == view["id"], do: view, else: &1)),
            else: state.views ++ [view]

        {:reply, {:ok, %{"view" => view}, %{}}, changed(%{state | views: views})}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:remove_view, id}, _from, state) do
    case Enum.split_with(state.views, &(&1["id"] == id)) do
      {[], _} -> {:reply, {:error, "There is no view #{id}."}, state}
      {_, views} -> {:reply, {:ok, %{}, %{}}, changed(%{state | views: views})}
    end
  end

  # The dates each task has now become the ones its slip is counted from.
  def handle_call({:baseline, on}, _from, state) do
    items =
      Map.new(state.items, fn {id, item} ->
        {id,
         Map.put(item, "baseline", if(on, do: %{"start" => item["start"], "due" => item["due"]}))}
      end)

    {:reply, {:ok, %{}, %{}}, changed(%{state | items: items})}
  end

  def handle_call({:post_update, health, text}, _from, state) do
    update = new_update(health, text, "user")
    effects = %{posts: [{:update, update["id"], Slack.update(update)}]}

    {:reply, {:ok, %{"update" => update}, effects},
     changed(%{state | updates: [update | state.updates]})}
  end

  # How a post to Slack, or the connection, went. An update keeps its post whenever it
  # is heard; older news of the connection than the last is dropped.
  def handle_call({:slack, update_id, result, at}, _from, state) do
    {problem, posted} =
      case result do
        {:ok, posted} -> {nil, posted}
        {:error, error} -> {error, nil}
      end

    updates =
      Enum.map(
        state.updates,
        &if(posted && &1["id"] == update_id, do: Map.put(&1, "slack", posted), else: &1)
      )

    new =
      if state.slack_at != nil and at < state.slack_at,
        do: %{state | updates: updates},
        else: %{state | updates: updates, slack: problem, slack_at: at}

    {:reply, :ok, if(new == state, do: state, else: changed(new))}
  end

  def handle_call({:slack_reply, parent, user, text}, _from, state) do
    if Enum.any?(state.updates, &(get_in(&1, ["slack", "ts"]) == parent)) do
      feedback = %{"id" => id("f"), "at" => now(), "text" => text, "by" => "slack:#{user}"}
      {:reply, :ok, changed(%{state | plan_feedback: state.plan_feedback ++ [feedback]})}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:run, action, item_ids, project}, _from, state),
    do: start_run(state, action, item_ids, project)

  # A slash command names its task by title, or by id when tasks share the title; the
  # answer is what its runner is told, or `{:several, tasks}` to ask which.
  def handle_call({:run_titled, action_id, title}, _from, state) do
    action = actions(state)[action_id]
    wanted = String.downcase(title)
    titled = for {_, item} <- state.items, String.downcase(item["title"]) == wanted, do: item
    named = state.items[wanted]
    item = named || List.first(titled)

    cond do
      title != "" and item == nil ->
        {:reply, {:error, ~s(No task is called "#{title}".)}, state}

      title == "" and action["scope"] == "item" ->
        {:reply, {:error, "Name the task #{action["label"]} acts on."}, state}

      named == nil and length(titled) > 1 ->
        {:reply, {:several, Enum.sort_by(titled, &{&1["start"], &1["id"]})}, state}

      true ->
        case start_run(state, action_id, if(item, do: [item["id"]], else: []), nil) do
          {:reply, {:ok, _, _}, state} ->
            on = if item, do: item["title"], else: "the plan"
            {:reply, {:ok, "Started #{action["label"]} on #{on}."}, state}

          other ->
            other
        end
    end
  end

  def handle_call({:retry, id}, _from, state) do
    case state.runs[id] do
      %{"status" => "failed"} = run ->
        state = state |> put_run(queue(run)) |> pump() |> changed()
        {:reply, {:ok, %{"run" => state.runs[id]}, %{}}, state}

      nil ->
        {:reply, {:error, "There is no run #{id}."}, state}

      run ->
        {:reply,
         {:error,
          "The run of #{run["label"]} is #{run["status"]}; only a failed run is tried again."},
         state}
    end
  end

  def handle_call({:dismiss_change, id, change_id, dismissed}, _from, state) do
    case state.runs[id] do
      %{"status" => "proposed", "changes" => changes} = run ->
        if Enum.any?(changes, &(&1["id"] == change_id)) do
          changes =
            Enum.map(
              changes,
              &if(&1["id"] == change_id, do: Map.put(&1, "dismissed", dismissed), else: &1)
            )

          {:reply, {:ok, %{}, %{}}, state |> put_run(%{run | "changes" => changes}) |> changed()}
        else
          {:reply, {:error, "There is no change #{change_id} in the run of #{run["label"]}."},
           state}
        end

      nil ->
        {:reply, {:error, "There is no run #{id}."}, state}

      run ->
        {:reply, {:error, "The run of #{run["label"]} is #{run["status"]}; it proposes nothing."},
         state}
    end
  end

  def handle_call({:apply, id}, caller, state) do
    case state.runs[id] do
      %{"status" => "proposed"} = run ->
        before = state.items
        {state, posts} = apply_run(state, run)
        {pushes, state} = pushes(state, before, state.items, caller)
        state = changed(state)
        {:reply, {:ok, %{"run" => state.runs[id]}, %{pushes: pushes, posts: posts}}, state}

      nil ->
        {:reply, {:error, "There is no run #{id}."}, state}

      run ->
        {:reply, {:error, "The run of #{run["label"]} is #{run["status"]}; it proposes nothing."},
         state}
    end
  end

  # A running run has a thread on the way; it is discarded once that is over.
  def handle_call({:discard, id}, _from, state) do
    case Map.pop(state.runs, id) do
      {nil, _} ->
        {:reply, {:error, "There is no run #{id}."}, state}

      {%{"status" => "running"} = run, _} ->
        {:reply, {:error, "The run of #{run["label"]} is running."}, state}

      {_run, runs} ->
        {:reply, {:ok, %{}, %{}}, %{state | runs: runs} |> pump() |> changed()}
    end
  end

  # Feedback on the plan itself has no task.
  def handle_call({:dismiss_feedback, nil, feedback_id}, _from, state) do
    case Enum.split_with(state.plan_feedback, &(&1["id"] == feedback_id)) do
      {[], _} -> {:reply, {:error, "There is no feedback #{feedback_id} on the plan."}, state}
      {_, kept} -> {:reply, {:ok, %{}, %{}}, changed(%{state | plan_feedback: kept})}
    end
  end

  def handle_call({:dismiss_feedback, item_id, feedback_id}, _from, state) do
    with %{} = item <- state.items[item_id],
         {[_ | _], kept} <- Enum.split_with(item["feedback"] || [], &(&1["id"] == feedback_id)) do
      {:reply, {:ok, %{}, %{}}, changed(put_in(state.items[item_id]["feedback"], kept))}
    else
      _ -> {:reply, {:error, "There is no feedback #{feedback_id} on #{item_id}."}, state}
    end
  end

  # How the push `token` of a task went, from its runner: whether it synced, what GitHub
  # has of the task and what the task learnt, such as its board item. The task keeps
  # what GitHub has, and the runner gets the task's next push, `{:push, leg, ops, synced}`,
  # when the task changed while GitHub had this one; a refusal of a task that did not
  # change stands until its next change, unless the push moved an issue to a milestone
  # the plan has moved it on from, which the next push sets right (`Sync.reasserts/4`)
  # with what was refused. The tasks of the issues it moved keep where GitHub took them
  # (`Sync.landed/2`), and its issue the state GitHub took, so the next look moves the
  # task only for a change made on GitHub since. A push for an issue the task was
  # unlinked or relinked from since, or for a task removed since, says nothing; the next
  # look reads the board again. A push the planner took on from before a restart under
  # another board (`load/1`) added the task to that board, which the task forgets.
  def handle_call({:pushed, id, token, leg, error, extra}, _from, state) do
    case state.pushing[id] do
      %{token: ^token} = flight ->
        # This report already landed and its reply was lost: answer it again with
        # the next push it was answered with, without taking it a second time. A
        # report is a resend only of the leg it answers: the next leg's own
        # report, however alike, is a new one and is taken. Across a restart the
        # answered reply was not saved, so a resend is decided again instead.
        cond do
          flight[:answered] == {error, extra} and flight[:answered_leg] == leg and
              not is_nil(flight[:answered_reply]) ->
            {:reply, flight.answered_reply, state}

          flight[:answered] == {error, extra} and flight[:answered_leg] == leg ->
            pushed(state, flight, id, leg, error, extra)

          flight[:leg] == leg ->
            pushed(state, flight, id, leg, error, extra)

          true ->
            {:reply, :ok, state}
        end

      _ ->
        {:reply, :ok, state}
    end
  end

  # Takes a push report for the flight of task `id`: see `handle_call({:pushed, ...})`.
  # A report resent after a restart, whose answered reply was not saved with the
  # flight, is known by what it reports and the chained push it was answered with
  # is decided again from what the first taking saved.
  defp pushed(state, flight, id, leg, error, extra) do
    # The report as it arrived, before anything is taken out of it below: what a
    # resend presents, and so what the flight keeps for it, is this same shape.
    reported = {error, extra}
    changed? = flight.changed

    replay? =
      flight[:answered] == reported and flight[:answered_leg] == leg and
        flight[:chained] == true

    # The board item the report learnt is of the board its leg was pushed under: a
    # replay's leg is the answered one, whose board the chained leg may have left.
    board = state.settings["board"] || ""
    leg_board = if replay?, do: flight[:answered_board], else: flight.board
    extra = if leg_board == board, do: extra, else: Map.delete(extra, "boardItemId")
    {moved, extra} = Map.pop(extra, "moved", [])
    {stated, extra} = Map.pop(extra, "stated")
    {moved, latest} = Sync.newest(moved, state.latest_moves)
    state = %{state | items: Sync.landed(state.items, moved), latest_moves: latest}
    item = state.items[id] |> Map.merge(extra) |> Map.put("syncError", error)
    item = if stated, do: %{item | "issue" => Map.merge(item["issue"], stated)}, else: item
    # What the task's change meanwhile left behind: the report's `synced` was made without,
    # a resent one as well as the first.
    left = if(replay?, do: flight[:answered_left] || [], else: []) ++ (flight[:left] || [])
    item = Map.update!(item, "synced", &Sync.left_behind(&1, left))
    stale? = Sync.reasserts(moved, [], state.items, state.projects) != []

    {next, state} =
      cond do
        changed? or stale? or replay? -> next_push(state, id, item, item["synced"])
        error -> {nil, put_in(state.items[id], item)}
        true -> {nil, put_in(state.items[id], Map.put(item, "synced", nil))}
      end

    {next, state} = reassert(state, id, moved, next)

    case next do
      {ops, synced} ->
        next_leg = make_ref()
        reply = {:push, next_leg, ops, synced}

        flight =
          Map.merge(flight, %{
            changed: false,
            board: board,
            leg: next_leg,
            moving: Sync.moving(ops),
            left: [],
            answered_left: left,
            answered: reported,
            answered_leg: leg,
            answered_board: leg_board,
            answered_reply: reply,
            chained: true
          })

        {:reply, reply, changed(put_in(state.pushing[id], flight))}

      nil ->
        {:reply, :ok, changed(%{state | pushing: forget(state.pushing, [id])})}
    end
  end

  def handle_call({:link, id, fields}, caller, state), do: link(state, id, fields, caller)

  # A task linked to the issue just made of `sent`, of which GitHub has only what making
  # it wrote (`Sync.created/3`), so the push sends the rest.
  def handle_call({:created, id, issue, sent}, caller, state),
    do: link(state, id, %{"issue" => issue}, caller, %{id => sent})

  def handle_call({:unlink, id, kind, ref}, caller, state) do
    item = state.items[id]

    unlinked =
      case kind do
        _ when item == nil ->
          {:error, "There is no task #{id}."}

        "pullRequest" ->
          {:ok,
           Map.update!(
             item,
             "pullRequests",
             &Enum.reject(&1, fn pr -> Plan.same_ref?(pr, ref) end)
           )}

        # A client that saw another issue than the task has now unlinks nothing.
        "issue" ->
          if Plan.same_ref?(item["issue"], ref),
            do:
              {:ok,
               Map.merge(item, %{
                 "issue" => nil,
                 "boardItemId" => nil,
                 "syncError" => nil,
                 "synced" => nil
               })},
            else: {:ok, item}

        "thread" ->
          {:ok, Map.update(item, "threads", [], &List.delete(&1, ref))}

        _ ->
          {:error, "unlink takes the kind pullRequest, issue or thread."}
      end

    case unlinked do
      {:ok, item} -> edit(state, Map.put(state.items, id, item), %{"item" => item}, caller)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:tools, thread_id}, _from, state) do
    run = by_thread(state, thread_id)
    linked = Enum.any?(state.items, fn {_, item} -> thread_id in (item["threads"] || []) end)

    {:reply,
     %{
       read: run != nil or linked,
       report:
         run != nil and run["kind"] == "action" and run["status"] in ~w(running failed proposed),
       progress: (run != nil and run["kind"] == "work") or linked
     }, state}
  end

  def handle_call({:read, ids}, _from, state) do
    derived = Plan.derive(state.items, today())

    items =
      if is_list(ids) and ids != [], do: Enum.filter(derived, &(&1["id"] in ids)), else: derived

    {:reply, %{"today" => today(), "items" => items, "latestUpdate" => List.first(state.updates)},
     state}
  end

  # A report that does not fit the plan goes back to the agent to fix.
  def handle_call({:report, thread_id, report}, caller, state) do
    with %{} = run <-
           by_thread(state, thread_id) || {:error, "This thread is not a planner action."},
         true <-
           run["kind"] == "action" ||
             {:error, "This thread works on a task; tell the plan with #{@progress_tool}."},
         true <-
           run["status"] in ~w(running failed proposed) ||
             {:error, "The run of #{run["label"]} is #{run["status"]}; it takes no more reports."},
         {:ok, changes} <- Plan.check_changes(state.items, report.changes),
         :ok <- check_feedback(state.items, report.feedback) do
      {state, run, effects} = take_report(state, run, changes, report, caller)
      {:reply, {:ok, run, effects}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:progress, thread_id, progress}, caller, state) do
    run = by_thread(state, thread_id)
    linked = for {id, item} <- state.items, thread_id in (item["threads"] || []), do: id
    ids = Enum.uniq(linked ++ if(run, do: run["itemIds"], else: []))
    id = progress["itemId"] || List.first(ids)

    cond do
      ids == [] ->
        {:reply, {:error, "This thread works on no task of the plan."}, state}

      id not in ids or state.items[id] == nil ->
        {:reply,
         {:error, "This thread does not work on #{id}; it works on #{Enum.join(ids, ", ")}."},
         state}

      true ->
        case Plan.update(state.items, id, Map.take(progress, ~w(progress status)), now()) do
          {:ok, items, _old, item} ->
            item = if progress["note"], do: Map.put(item, "note", progress["note"]), else: item

            item =
              if progress["pullRequest"],
                do: Plan.link(item, %{"pullRequest" => progress["pullRequest"]}, now()),
                else: item

            items = Map.put(items, id, item)
            {pushes, state} = pushes(state, state.items, items, caller)
            {:reply, {:ok, item, %{pushes: pushes}}, changed(state)}

          error ->
            {:reply, error, state}
        end
    end
  end

  @impl GenServer
  def handle_cast({:turn_finished, thread_id, status}, state) do
    case by_thread(state, thread_id) do
      # Work goes on in the thread as the user directs it; the run's part is over.
      %{"status" => "running", "kind" => "work"} = run ->
        run = Map.merge(run, %{"status" => "done", "finishedAt" => now()})
        {:noreply, state |> put_run(run) |> pump() |> changed()}

      # The user had the thread's failed setup tried again, and it worked after all.
      %{"notStarted" => true, "kind" => "work"} = run ->
        done = %{"status" => "done", "error" => nil, "finishedAt" => now()}
        run = run |> Map.delete("notStarted") |> Map.merge(done)
        {:noreply, state |> working(run) |> changed()}

      %{"status" => "running"} = run ->
        error =
          if status == "completed",
            do:
              "The agent finished without reporting with #{@report_tool}. If it could not reach the tool, check that the project lets agents use HAL-C2's tools.",
            else: "The agent's turn ended (#{status}) before it reported."

        run = Map.merge(run, %{"status" => "failed", "error" => error, "finishedAt" => now()})
        {:noreply, state |> put_run(run) |> pump() |> changed()}

      _ ->
        {:noreply, state}
    end
  end

  # The run's turn ended before its agent started. The launch answers before its worktree
  # is set up, so this comes before or after `:started`, and leaves the task as it was
  # either way. A run a restart of the plugin failed meanwhile says so instead.
  def handle_cast({:not_started, thread_id, message}, state) do
    case by_thread(state, thread_id) do
      %{"status" => status} = run when status in ~w(running failed) ->
        failed = %{"status" => "failed", "error" => message, "finishedAt" => now()}
        state = unlinked(state, run)
        run = run |> Map.merge(failed) |> Map.put("notStarted", true)
        {:noreply, state |> put_run(run) |> pump() |> changed()}

      _ ->
        {:noreply, state}
    end
  end

  # Only work whose thread started marks its task; work that could not start leaves it.
  def handle_cast({:started, id, thread_id}, state) do
    state = launched(state, id, thread_id)

    case state.runs[id] do
      %{"threadId" => ^thread_id, "notStarted" => true} ->
        {:noreply, state}

      %{"threadId" => ^thread_id, "kind" => "work"} = run ->
        {:noreply, state |> working(run) |> changed()}

      _ ->
        {:noreply, state}
    end
  end

  def handle_cast({:start_failed, id, thread_id, message}, state) do
    state = launched(state, id, thread_id)

    case state.runs[id] do
      %{"threadId" => ^thread_id, "status" => "running"} = run ->
        run = Map.merge(run, %{"status" => "failed", "error" => message, "finishedAt" => now()})
        {:noreply, state |> put_run(run) |> pump() |> changed()}

      _ ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(:poll, %{polling: nil} = state) do
    server = self()
    %{settings: settings, items: items} = state
    details = reusable(state)
    # Linked, so turning the planner off calls off a look still waiting on GitHub.
    looking = fn -> send(server, {:polled, look(settings, items, details)}) end
    {_pid, ref} = Process.spawn(looking, [:link, :monitor])

    {:noreply, %{state | polling: ref}}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  # The `actions` flow changed, on its canvas, its settings page or as the MC made it.
  def handle_info({:hal_c2_stream, @actions_stream, {:changed, _seq}}, state),
    do: {:noreply, actions_changed(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{actions_watch: ref} = state),
    do: {:noreply, state |> watch_actions() |> actions_changed()}

  # Changed even when GitHub had nothing new, so a new day reaches clients.
  def handle_info({:polled, found}, state),
    do: {:noreply, state |> apply_look(found) |> changed()}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{polling: ref} = state) do
    Process.send_after(self(), :poll, trunc(state.settings["pollMinutes"] * 60_000))

    state =
      if reason == :normal,
        do: %{state | polling: nil},
        else:
          %{state | polling: nil, problem: "Looking at GitHub failed: #{inspect(reason)}"}
          |> changed()

    {:noreply, state}
  end

  # A push whose runner stopped before telling how it went, which GitHub may or may not
  # have: the task is marked, and its next change sends what GitHub lacks again.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Enum.find(state.pushing, &match?({_, %{monitor: ^ref}}, &1)) do
      {id, _} ->
        state = %{state | pushing: Map.delete(state.pushing, id)}
        {:noreply, changed(put_in(state.items[id]["syncError"], @push_stopped))}

      nil ->
        {:noreply, state}
    end
  end

  # A thread start that ended without saying how it went, killed from outside: its run
  # fails rather than holding its place for good.
  def handle_info({:EXIT, pid, reason}, %{launching: launching} = state)
      when is_map_key(launching, pid) do
    {id, thread_id} = launching[pid]
    message = "The thread could not start: " <> Exception.format_exit(reason)
    handle_cast({:start_failed, id, thread_id, message}, state)
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- looking at GitHub and Slack ----------------------------------------------------------

  # The look keeps the plan it read, so applying it can tell the tasks changed since.
  # `details` are what the look applied last had of linked issues missing from the list,
  # which this one need not read again (see `Sync.look/3`).
  defp look(settings, items, details) do
    found = settings |> Sync.look(items, details) |> Map.put(:items, items)

    if String.trim(settings["slackChannel"] || "") != "",
      do: Map.put(found, :slack, connected?()),
      else: found
  end

  # What the next look may reuse of the one applied last, nothing once a day has passed
  # since a full look; one its read failed for is read alone again at the next look.
  # GitHub does not count every change to an issue as an update to it (a milestone
  # renamed, a pull request now closing it), so a closed task's last
  # copy would otherwise stand until the MC restarts or the issue changes. The day
  # is a wall-clock day (`full_at` and now are wall times, as a look's `started`
  # and `since` already are), so a clock stepped backwards holds the copies that
  # much longer; that bound is accepted, not corrected for.
  defp reusable(%{details: details, full_at: full_at}) do
    if full_at != nil and DateTime.diff(DateTime.utc_now(), full_at) < full_read_seconds(),
      do: details
  end

  defp full_read_seconds, do: Application.get_env(:hal_c2, :planner_full_read_seconds, 86_400)

  defp connected? do
    case slack("status", %{}) do
      {:ok, %{"connected" => true}} -> {:ok, nil}
      {:ok, _} -> {:error, @not_connected}
      {:error, error} -> {:error, message(error)}
    end
  end

  # A look that started before the one applied last is older news and is dropped.
  defp apply_look(%{looked: looked} = state, %{at: at}) when looked != nil and at < looked,
    do: state

  # A task changed since the look read the plan, by the user or a push GitHub answered,
  # keeps its change, as does one with a push on the way, which GitHub may not have
  # taken when the look read it: the look is older news about it, and the next one
  # catches it up. The sync is told which, so what it gives other tasks fits them, and
  # which issues the pushes on the way move between milestones, whose tasks stay in the
  # milestones the plan has them in: a milestone's push moves issues of tasks other
  # milestones hold, or none does, and the look may list them where it put them.
  defp apply_look(state, found) do
    kept =
      Map.filter(state.items, fn {id, item} ->
        found.items[id] != item or is_map_key(state.pushing, id)
      end)

    moving = Enum.flat_map(state.pushing, fn {_, flight} -> flight[:moving] || [] end)
    found = Map.merge(found, %{kept: kept, moving: moving})

    items =
      state.items
      |> Sync.apply(found, state.settings, now(), fn -> id("t") end)
      |> Map.merge(kept)

    state = %{
      state
      | items: items,
        problem: found.problem,
        unwatched: found.unwatched,
        checked_at: now(),
        looked: found.at,
        details: {found.started, found.details},
        full_at: if(found.full, do: found.started, else: state.full_at),
        projects: found.projects || state.projects
    }

    case found[:slack] do
      nil -> %{state | slack: nil}
      _ when state.slack_at != nil and found.at < state.slack_at -> state
      result -> %{state | slack: elem(result, 1), slack_at: found.at}
    end
  end

  # --- runs -------------------------------------------------------------------------------

  defp start_run(state, action_id, item_ids, project) do
    action = actions(state)[action_id]
    item_ids = if is_list(item_ids), do: item_ids, else: [item_ids]
    items = Enum.map(item_ids, &state.items[&1])
    missing = Enum.find(Enum.zip(item_ids, items), &(elem(&1, 1) == nil))

    cond do
      action == nil ->
        {:reply, {:error, "There is no action #{action_id}."}, state}

      problem = unready(action) ->
        {:reply, {:error, problem}, state}

      missing ->
        {:reply, {:error, "There is no task #{elem(missing, 0)}."}, state}

      action["scope"] == "item" and length(items) != 1 ->
        {:reply, {:error, "#{action["label"]} acts on one task; pick it."}, state}

      project = project(state, action, items, project) ->
        run =
          queue(%{
            "id" => id("r"),
            "action" => action_id,
            "label" => action["label"],
            "kind" => action["kind"],
            "apply" => action["apply"],
            "itemIds" => item_ids,
            "projectId" => project
          })

        state = state |> put_run(run) |> pump() |> changed()
        {:reply, {:ok, %{"run" => state.runs[run["id"]]}, %{}}, state}

      items != [] ->
        titles = Enum.map_join(items, ", ", & &1["title"])

        {:reply, {:error, "Give #{titles} a project or set a default project for the planner."},
         state}

      true ->
        {:reply, {:error, "Set a default project for the planner, or give its tasks a project."},
         state}
    end
  end

  # Where a run works: the project asked for, its tasks' project, the default project,
  # and for the whole plan the project most of its tasks are in.
  defp project(state, action, items, asked) do
    present = fn value -> if is_binary(value) and value != "", do: value end

    present.(asked) || Enum.find_value(items, &present.(&1["projectId"])) ||
      present.(state.settings["defaultProject"]) ||
      if action["scope"] == "plan" and items == [] do
        state.items
        |> Map.values()
        |> Enum.map(& &1["projectId"])
        |> Enum.filter(present)
        |> Enum.frequencies()
        |> Enum.max_by(&elem(&1, 1), fn -> {nil, 0} end)
        |> elem(0)
      end
  end

  defp queue(run) do
    run
    |> Map.drop(~w(notStarted itemStatus))
    |> Map.merge(%{
      "status" => "queued",
      "queuedAt" => now(),
      "threadId" => nil,
      "startedAt" => nil,
      "finishedAt" => nil,
      "error" => nil,
      "summary" => nil,
      "health" => nil,
      "changes" => [],
      "feedback" => []
    })
  end

  # Starts queued runs, oldest first, while fewer than `concurrency` run. A run whose
  # task was removed while it waited fails instead.
  defp pump(state) do
    {gone, queued} =
      state.runs
      |> Map.values()
      |> Enum.filter(&(&1["status"] == "queued"))
      |> Enum.split_with(fn run -> Enum.any?(run["itemIds"], &(state.items[&1] == nil)) end)

    state =
      Enum.reduce(gone, state, fn run, state ->
        error = "Its task was removed before it started."

        put_run(
          state,
          Map.merge(run, %{"status" => "failed", "error" => error, "finishedAt" => now()})
        )
      end)

    running = Enum.count(state.runs, fn {_, run} -> run["status"] == "running" end)

    queued
    |> Enum.sort_by(& &1["queuedAt"])
    |> Enum.take(max(trunc(state.settings["concurrency"] || 2) - running, 0))
    |> Enum.reduce(state, fn run, state ->
      run = Map.merge(run, %{"status" => "running", "threadId" => uuid(), "startedAt" => now()})
      derived = Plan.derive(state.items, today())
      on = for id <- run["itemIds"], item = Enum.find(derived, &(&1["id"] == id)), do: item
      values = Plan.values(derived, on, today(), nil)
      action = actions(state)[run["action"]]
      settings = state.settings
      launcher = spawn_link(fn -> start(run, action, values, settings) end)
      state = put_in(state.launching[launcher], {run["id"], run["threadId"]})
      put_run(state, run)
    end)
  end

  # The run `id`'s launcher told how its thread's start went, so its exit tells nothing.
  defp launched(state, id, thread_id) do
    launching = Map.reject(state.launching, fn {_, run} -> run == {id, thread_id} end)
    %{state | launching: launching}
  end

  # The task work started on is in progress, and linked to the work's thread. The run
  # keeps the status it had, for `unlinked/2`.
  defp working(state, run) do
    with [id | _] <- run["itemIds"], %{} = item <- state.items[id] do
      state = put_run(state, Map.put(run, "itemStatus", item["status"]))

      item =
        item
        |> Map.update!("status", &if(&1 in ~w(todo blocked), do: "doing", else: &1))
        |> Map.update("threads", [run["threadId"]], &Enum.uniq(&1 ++ [run["threadId"]]))
        |> Map.put("updatedAt", now())

      put_in(state.items[id], item)
    else
      _ -> put_run(state, run)
    end
  end

  # Takes back what `working/2` did, for a run whose agent never started; a status the
  # user gave the task since stays.
  defp unlinked(state, %{"threadId" => thread_id} = run) do
    with [id | _] <- run["itemIds"],
         %{"threads" => threads} = item when is_list(threads) <- state.items[id],
         true <- thread_id in threads do
      item =
        item
        |> Map.update!("status", &if(&1 == "doing", do: run["itemStatus"] || &1, else: &1))
        |> Map.merge(%{"threads" => threads -- [thread_id], "updatedAt" => now()})

      put_in(state.items[id], item)
    else
      _ -> state
    end
  end

  # Why `action` cannot run as it is, or nil. The canvas may leave an action without
  # a prompt; it stays, but a run of it would start an agent told nothing.
  defp unready(action) do
    if not is_binary(action["prompt"]) or String.trim(action["prompt"]) == "",
      do:
        "#{action["label"]} has no prompt; give it one in the planner's settings or on its Actions flow."
  end

  # Starts the run's thread, with the action as it is when the run starts, and tells
  # the server whether it could.
  defp start(run, action, values, settings) do
    result =
      with %{} <-
             action ||
               {:error, "The action #{run["label"]} is no longer in the planner's settings."},
           nil <- if(problem = unready(action), do: {:error, problem}),
           {:ok, model} <- model(settings) do
        project =
          case Host.projects(@id) do
            {:ok, projects} -> Enum.find(projects, &(&1["id"] == run["projectId"]))
            _ -> nil
          end

        values = Map.put(values, "project", (project || %{})["title"] || run["projectId"])
        work? = run["kind"] == "work"

        Host.launch_thread(
          @id,
          run["kind"],
          %{
            "threadId" => run["threadId"],
            "projectId" => run["projectId"],
            "title" => title(run, values),
            "modelSelection" => model,
            "runtimeMode" =>
              if(work?, do: settings["workRuntimeMode"], else: settings["runtimeMode"]),
            "interactionMode" => "default",
            "workspaceStrategy" =>
              if(work?,
                do: %{
                  "type" => "worktree",
                  "baseRef" => "HEAD",
                  "branch" => branch(values["item.title"]),
                  "startFromOrigin" => false
                },
                else: %{"type" => "root"}
              ),
            "initialMessage" => %{"text" => prompt(action, run, values), "attachments" => []}
          },
          listed: settings["display"] != "page"
        )
      end

    case result do
      {:ok, _} ->
        GenServer.cast(__MODULE__, {:started, run["id"], run["threadId"]})

      {:error, error} ->
        GenServer.cast(__MODULE__, {:start_failed, run["id"], run["threadId"], message(error)})
    end
  rescue
    e ->
      GenServer.cast(
        __MODULE__,
        {:start_failed, run["id"], run["threadId"], Exception.message(e)}
      )
  catch
    # A call inside the launch can exit; the run fails rather than holding its slot for good.
    :exit, reason ->
      GenServer.cast(
        __MODULE__,
        {:start_failed, run["id"], run["threadId"],
         "The thread could not start: " <> Exception.format_exit(reason)}
      )
  end

  defp model(settings) do
    instance = settings["provider"]
    model = String.trim(settings["model"] || "")

    if model != "" do
      {:ok, %{"instanceId" => instance, "model" => model}}
    else
      {:ok, providers} = Host.providers(@id)

      with %{"models" => models} <-
             Enum.find(providers, &(&1["instanceId"] == instance)) ||
               {:error, "There is no agent #{instance} on this MC."},
           %{"slug" => slug} <-
             Enum.find(models, & &1["isDefault"]) || List.first(models) ||
               {:error, "#{instance} has no models; pick one in the settings."} do
        {:ok, %{"instanceId" => instance, "model" => slug}}
      end
    end
  end

  defp title(%{"kind" => "work"}, values), do: values["item.title"]
  defp title(run, %{"item.title" => ""}), do: run["label"]
  defp title(run, values), do: "#{run["label"]}: #{values["item.title"]}"

  defp branch(title),
    do:
      "planner/#{Plan.branch_slug(title)}-#{Base.encode16(:crypto.strong_rand_bytes(2), case: :lower)}"

  @doc false
  # The first message of a run: the action's prompt filled in for its tasks, then how
  # to report, or for work how to tell the plan about it.
  def prompt(action, run, values) do
    how =
      if run["kind"] == "work",
        do:
          "Tell the plan how the work goes with the `planner_progress` tool of the hal-c2 MCP server: its progress (0 to 100), its status (doing, blocked or done), a short note, and the pull request you open as {repository, number, url}. The task is #{values["item.id"]}.",
        else: @report

    String.trim(Plan.fill(action["prompt"], values)) <> "\n\n" <> how
  end

  defp check_feedback(items, feedback) do
    case Enum.find(feedback, &(&1["itemId"] != nil and items[&1["itemId"]] == nil)) do
      nil -> :ok
      %{"itemId" => id} -> {:error, "feedback: there is no task #{id}."}
    end
  end

  # The report taken: feedback on a task lands at once, as a note rather than a change;
  # feedback on the plan goes into the summary. Changes wait for the user unless the
  # action applies them.
  defp take_report(state, run, changes, report, caller) do
    at = now()
    on_plan = for %{"itemId" => nil, "text" => text} <- report.feedback, do: text

    run =
      Map.merge(run, %{
        "summary" => Enum.join([report.summary | on_plan], "\n\n"),
        "health" => report.health,
        "changes" => changes,
        "feedback" => report.feedback,
        "finishedAt" => at,
        "error" => nil
      })

    items =
      Enum.reduce(report.feedback, state.items, fn
        %{"itemId" => id, "text" => text}, items when is_binary(id) ->
          note = %{"id" => id("f"), "at" => at, "text" => text, "by" => run["id"]}
          update_in(items[id]["feedback"], &((&1 || []) ++ [note]))

        _, items ->
          items
      end)

    state = %{state | items: items}

    cond do
      changes == [] and report.health == nil ->
        run = Map.put(run, "status", "done")
        {state |> put_run(run) |> pump() |> changed(), run, %{}}

      run["apply"] == "apply" ->
        before = state.items
        {state, posts} = apply_run(state, run)
        {pushes, state} = pushes(state, before, state.items, caller)
        state = state |> pump() |> changed()
        {state, state.runs[run["id"]], %{pushes: pushes, posts: posts}}

      true ->
        run = Map.put(run, "status", "proposed")
        state = state |> put_run(run) |> pump() |> changed()

        posts =
          if state.settings["slackAnnounce"] != false and changes != [],
            do: [{:announce, Slack.announce(run, touched(state.items, changes))}],
            else: []

        {state, run, %{posts: posts}}
    end
  end

  defp touched(items, changes) do
    changes
    |> Enum.map(&(get_in(items, [&1["itemId"], "title"]) || &1["fields"]["title"]))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # The run's kept changes applied in order; a status update it carries joins the plan's.
  defp apply_run(state, run) do
    {items, changes} =
      Plan.apply_changes(state.items, run["changes"], now(), run["projectId"], fn _ -> id("t") end)

    run = Map.merge(run, %{"status" => "applied", "changes" => changes, "appliedAt" => now()})

    if run["health"] do
      update = new_update(run["health"], run["summary"], run["id"])

      {%{state | items: items, updates: [update | state.updates]} |> put_run(run),
       [{:update, update["id"], Slack.update(update)}]}
    else
      {%{state | items: items} |> put_run(run), []}
    end
  end

  defp new_update(health, text, by),
    do: %{
      "id" => id("u"),
      "at" => now(),
      "health" => health,
      "text" => text,
      "by" => by,
      "slack" => nil
    }

  # --- state ----------------------------------------------------------------------------

  # The task `id` linked to `fields` by the caller `from`, as `edit/5`.
  defp link(state, id, fields, from, created \\ %{}) do
    with %{} = item <- state.items[id] || {:error, "There is no task #{id}."},
         :ok <- Plan.check_link(state.items, id, fields) do
      item =
        case fields do
          %{"thread" => thread} ->
            item
            |> Map.update("threads", [thread], &Enum.uniq(&1 ++ [thread]))
            |> Map.update!("projectId", &(&1 || fields["projectId"]))

          _ ->
            Plan.link(item, fields, now())
        end

      edit(state, Map.put(state.items, id, item), %{"item" => item}, from, created)
    else
      error -> {:reply, error, state}
    end
  end

  # A change to items by the caller `from`, answered with what it pushes to GitHub for
  # the tasks it changed; `created` maps a task given an issue just made to what it was
  # made of.
  defp edit(state, items, reply, from, created \\ %{}) do
    {pushes, state} = pushes(state, state.items, items, from, created)
    {:reply, {:ok, reply, %{pushes: pushes}}, changed(state)}
  end

  # The state with `items`, and what the caller `from` pushes for the tasks they changed
  # from `before`: each push with the token the state keeps for it in `pushing`, and what
  # GitHub has of the task, which the task keeps (`synced`) until a push takes whole.
  # GitHub has at most one push of a task at a time, so they reach it in order: a task
  # with one on the way pushes nothing, and its runner pushes the change once GitHub
  # answers (`{:pushed, ...}`). A task unlinked from its issue, linked to another or
  # removed no longer hears from the push on the way to the one before. The tasks tied
  # to a task given an issue, linked to another or unlinked push too, moving their
  # relations to the issue it has now. A task of `created` pushes what its new issue was
  # not made with (`Sync.created/3`). A milestone an issue stays in with no task left to
  # ask it out (`Sync.left/2`) pushes too, for that issue to go.
  defp pushes(state, before, items, from, created \\ %{}) do
    gone =
      for {id, old} <- before,
          items[id] == nil or
            (old["issue"] != nil and not Plan.same_ref?(old["issue"], items[id]["issue"])),
          do: id

    relinked =
      for {id, old} <- before,
          new = items[id],
          (old["issue"] || new["issue"]) && not Plan.same_ref?(old["issue"], new["issue"]),
          do: id

    tied? =
      &(relinked != [] and Enum.any?([&1["parent"] | &1["after"]], fn id -> id in relinked end))

    items = Sync.linked_at(items, relinked)
    left = Sync.left(before, items)

    state = %{state | items: items, pushing: forget(state.pushing, gone)}

    Enum.reduce(items, {[], state}, fn {id, new}, {pushes, state} ->
      old = before[id]

      cond do
        old == nil or (old == new and not tied?.(new) and not is_map_key(left, id)) ->
          {pushes, state}

        state.pushing[id] ->
          flight = state.pushing[id]
          flight = %{flight | changed: true}
          marks = Map.get(left, id, [])
          flight = Map.put(flight, :left, (flight[:left] || []) ++ marks)
          state = put_in(state.pushing[id], flight)

          # On the task too, for a flight that ends without a report; a report's `synced`
          # has none of them, so the flight keeps them to put back.
          state =
            if marks == [],
              do: state,
              else:
                put_in(
                  state.items[id]["synced"],
                  Sync.synced(old, new, before) |> Sync.left_behind(marks)
                )

          {pushes, state}

        true ->
          synced = Sync.synced(old, new, before) |> Sync.left_behind(Map.get(left, id, []))

          synced =
            if sent = created[id], do: Sync.created(synced, sent, new["issue"]), else: synced

          case next_push(state, id, new, synced) do
            {nil, state} ->
              {pushes, state}

            {{ops, synced}, state} ->
              {runner, _} = from
              token = Process.monitor(runner)
              board = state.settings["board"] || ""
              # The token names the push to its runner, and the monitor is this server's
              # watch on it: they part when a restart takes the flight on (`load/1`).
              leg = make_ref()

              flight = %{
                token: token,
                monitor: token,
                runner: runner,
                changed: false,
                board: board,
                leg: leg,
                moving: Sync.moving(ops),
                answered: nil,
                answered_leg: nil,
                answered_board: nil,
                answered_reply: nil,
                chained: false
              }

              state = put_in(state.pushing[id], flight)
              {[{id, token, leg, ops, synced} | pushes], state}
          end
      end
    end)
  end

  # What GitHub is asked for the task `id`, now `item`, of which it has `synced`:
  # `{{ops, synced}, state}` with the task keeping `synced` until GitHub answers, or
  # `{nil, state}` when the plan does not push it, or GitHub has all of it, which clears
  # its marks.
  defp next_push(state, id, item, synced) do
    synced = Sync.settled(synced, item, state.items)
    marked? = item["synced"] != nil or item["syncError"] != nil

    case Sync.pushes(state.settings, synced, item, state.items, state.projects) do
      [_ | _] = ops ->
        {{ops, synced}, put_in(state.items[id], Map.put(item, "synced", synced))}

      [] when marked? ->
        {nil, put_in(state.items[id], Map.merge(item, %{"synced" => nil, "syncError" => nil}))}

      # Not pushed, but the marks `settled/3` dropped stay dropped.
      nil ->
        {nil,
         put_in(
           state.items[id],
           if(item["synced"], do: Map.put(item, "synced", synced), else: item)
         )}

      _ ->
        {nil, put_in(state.items[id], item)}
    end
  end

  # `next`, the next push of the task `id`, with what sets right the issues its last
  # push moved where the plan no longer has them, first, so a refusal of the rest does
  # not hold it back.
  defp reassert(state, id, moved, next) do
    {ops, synced} = next || {[], nil}

    case Sync.reasserts(moved, ops, state.items, state.projects) do
      [] ->
        {next, state}

      again ->
        item = state.items[id]
        synced = Sync.misplaced(synced || Sync.synced(item, item, state.items), again)
        again = for {_id, op} <- again, do: op
        {{again ++ ops, synced}, put_in(state.items[id]["synced"], synced)}
    end
  end

  # `pushing` without the pushes of the tasks `ids`, whose runners it no longer watches.
  defp forget(pushing, ids) do
    {gone, pushing} = Map.split(pushing, ids)
    for {_, flight} <- gone, do: Process.demonitor(flight.monitor, [:flush])
    pushing
  end

  defp put_run(state, run), do: %{state | runs: prune(Map.put(state.runs, run["id"], run))}

  # Every run is published and saved on each change, so only the latest `kept_runs()`
  # action runs that are over, applied or with nothing to apply, are kept. Work marks its
  # thread for as long as the work goes on, and a run the user can still apply, retry or
  # hear a report from stays until it is discarded.
  defp prune(runs) do
    over =
      for {id, %{"status" => status} = run} <- runs,
          status in ~w(applied done) and run["kind"] != "work",
          do: {run["appliedAt"] || run["finishedAt"], id}

    dropped = over |> Enum.sort(:desc) |> Enum.drop(kept_runs()) |> Enum.map(&elem(&1, 1))
    Map.drop(runs, dropped)
  end

  # Changes what the milestone `id` waits for with `fun`, nothing for no milestone.
  defp hold_up(items, nil, _fun), do: {:ok, items}

  defp hold_up(items, id, fun) do
    case items[id] do
      %{"kind" => "milestone", "after" => after_ids} ->
        with {:ok, items, _old, _new} <-
               Plan.update(items, id, %{"after" => fun.(after_ids)}, now()),
             do: {:ok, items}

      _ ->
        {:error, "There is no milestone #{id}."}
    end
  end

  defp by_thread(state, thread_id),
    do: Enum.find_value(state.runs, fn {_, run} -> if run["threadId"] == thread_id, do: run end)

  # The actions are the `actions` flow's `planner.action` nodes as the user left them,
  # on its canvas or the settings page, as the planner last read them: it reads them
  # again whenever the flow changes (`watch_actions/1`). Before the MC has made the flow
  # they are the plugin's own, or the ones an older planner kept in its `actions` setting.
  defp actions(%{actions: nil, settings: settings}),
    do: if(is_map(settings["actions"]), do: settings["actions"], else: @default_actions)

  defp actions(%{actions: actions}), do: actions

  # Watches the `actions` flow (`Host.watch_flow/2`), made or not: flows start after
  # the plugins, and its first write tells the planner it is there.
  defp watch_actions(state) do
    case Host.watch_flow(@id, "actions") do
      {:ok, ref} -> %{state | actions_watch: ref}
      _ -> %{state | actions_watch: nil}
    end
  catch
    # No streams: the MC is stopping.
    :exit, _ -> %{state | actions_watch: nil}
  end

  # Reads the actions from the flow, and moves the old setting into it once it is there.
  # A flow with no actions may be one the MC has made but not yet written the nodes of
  # (`HalC2.Flows.Shipped`); that write is a change of the flow, which reads it again.
  defp read_actions(state) do
    case flow_actions() do
      {:ok, actions} when actions == %{} -> %{state | actions: actions}
      {:ok, actions} -> move_actions(%{state | actions: actions})
      :error -> state
    end
  end

  # Announces actions that changed, for the Planner page's menus.
  defp actions_changed(state) do
    read = read_actions(state)
    if read.actions == state.actions, do: read, else: changed(read)
  end

  defp flow_actions do
    case Host.flow_nodes(@id, "actions") do
      {:ok, nodes} -> {:ok, node_actions(nodes)}
      _ -> :error
    end
  catch
    # No flows on this MC yet (they start after the plugins).
    :exit, _ -> :error
  end

  # The `actions` flow's nodes, by id, as the planner's actions.
  defp node_actions(nodes) do
    for {id, %{"type" => "planner.action"} = node} <- nodes, into: %{} do
      label = node["label"]

      action =
        Map.merge(node["config"] || %{}, %{
          "label" => if(is_binary(label) and String.trim(label) != "", do: label, else: id),
          "builtin" => node["origin"] == "plugin",
          "overrides" => node["overrides"] || []
        })

      {id, action}
    end
  end

  @action_fields ~w(scope kind apply prompt)

  # The settings page's changes as edits of the flow, refused as a whole when an
  # action they change or reset is not one after them (`check_action/2`). The others are
  # as the canvas left them, which checks none of this, so one the user left half done
  # there never keeps the page from saving the rest.
  defp save_actions(changes, reset) do
    with {:ok, now} <- flow_or_refuse() do
      reset = Enum.filter(reset, &is_map_key(@default_actions, &1))
      base = Map.merge(now, Map.take(@default_actions, reset))

      after_save =
        Enum.reduce(changes, base, fn
          {id, nil}, acc -> Map.delete(acc, id)
          {id, %{} = patch}, acc -> Map.put(acc, id, Map.merge(acc[id] || %{}, patch))
          {id, _}, acc -> Map.put(acc, id, nil)
        end)

      removed = for {id, nil} <- changes, now[id] && not now[id]["builtin"], do: id

      edits =
        [{:reset, reset}] ++
          for {id, %{} = patch} <- Enum.sort(changes) do
            fields = %{"label" => patch["label"], "config" => Map.take(patch, @action_fields)}
            fields = Map.reject(fields, fn {_, v} -> v == nil end)

            if Map.has_key?(base, id),
              do: {:update, id, fields},
              else: {:add, Map.merge(fields, %{"id" => id, "type" => "#{@id}.action"})}
          end ++ [{:remove, removed}]

      cond do
        after_save == %{} ->
          {:error, "actions: keep at least one."}

        Enum.any?(changes, fn {id, v} -> v == nil and now[id]["builtin"] end) ->
          {:error, "actions: the plugin's own actions can be reset, not removed."}

        error =
            after_save
            |> Map.take(reset ++ Map.keys(changes))
            |> Enum.sort()
            |> Enum.find_value(&refused/1) ->
          error

        true ->
          with {:ok, _} <- Host.edit_flow(@id, "actions", edits), do: :ok
      end
    end
  end

  defp refused({id, action}) do
    case check_action(id, action) do
      :ok -> nil
      error -> error
    end
  end

  defp flow_or_refuse do
    case flow_actions() do
      {:ok, actions} -> {:ok, actions}
      :error -> {:error, "The planner's actions flow is not there yet; try again in a moment."}
    end
  end

  # Prompts an older planner kept in its `actions` setting become the user's changes to
  # the `actions` flow, once: the plugin's actions changed where they differ from the
  # flow's, and the user's own added with their ids. `read_actions/1` calls it once
  # the flow is there; one that would not take is tried again on the flow's next change.
  defp move_actions(%{actions_moved: true} = state), do: state

  defp move_actions(%{actions: %{}, settings: %{"actions" => %{} = old}} = state)
       when old != %{} do
    # Decided from the nodes as the write finds them: a canvas edit made since the
    # planner read them is the user's, and stays.
    case Host.edit_flow(@id, "actions", &moved(old, node_actions(&1))) do
      {:ok, _} ->
        state = %{state | actions_moved: true}
        save(state)
        read_actions(state)

      {:error, error} ->
        Logger.warning("planner: its old actions did not move to its flow: #{message(error)}")
        state
    end
  end

  defp move_actions(%{actions: %{}} = state), do: %{state | actions_moved: true}
  defp move_actions(state), do: state

  defp moved(old, now) do
    for {id, %{} = action} <- Enum.sort(old) do
      case now[id] do
        %{"builtin" => true} = node ->
          overridden = node["overrides"]

          config =
            for key <- @action_fields,
                Map.has_key?(action, key),
                action[key] != node[key],
                "config.#{key}" not in overridden,
                into: %{},
                do: {key, action[key]}

          label =
            if is_binary(action["label"]) and action["label"] != node["label"] and
                 "label" not in overridden,
               do: %{"label" => action["label"]},
               else: %{}

          {:update, id, Map.put(label, "config", config)}

        nil ->
          {:add,
           %{
             "id" => id,
             "type" => "#{@id}.action",
             "label" => action["label"],
             "config" => Map.take(action, @action_fields)
           }}

        _theirs ->
          {:update, id, %{}}
      end
    end
  end

  # The actions in the order the plugin gives its own, then the user's by label.
  defp action_list(actions) do
    actions
    |> Enum.map(fn {id, action} -> Map.put(action, "id", id) end)
    |> Enum.sort_by(
      &{Enum.find_index(@builtin, fn id -> id == &1["id"] end) || length(@builtin), &1["label"]}
    )
  end

  defp changed(state) do
    save(state)
    # A push report decided with its change's projects announces once, with the
    # server's own projects restored (see the `{:projects, ...}` call above).
    if state[:defer_announce], do: state, else: announce(state)
  end

  # What clients follow: `plan` for the Planner page, `runs` for its runs, and
  # `threads` for each run thread's mark and header. Each is sent only when it changes.
  defp announce(state) do
    published =
      for {topic, value} <- [
            {"plan", plan(state)},
            {"runs", runs(state)},
            {"threads", threads(state)}
          ],
          into: %{} do
        if value != state.published[topic], do: Host.publish(@id, topic, value)
        {topic, value}
      end

    %{state | published: published}
  end

  defp plan(state) do
    settings = state.settings
    channel = String.trim(settings["slackChannel"] || "")

    %{
      "items" => Plan.derive(state.items, today()),
      "views" => state.views,
      "updates" => Enum.take(state.updates, 50),
      "planFeedback" => state.plan_feedback,
      "today" => today(),
      # One that cannot run says why, and the page offers it disabled.
      "actions" =>
        Enum.map(action_list(actions(state)), fn action ->
          shown = Map.take(action, ~w(id label scope kind apply))
          if problem = unready(action), do: Map.put(shown, "problem", problem), else: shown
        end),
      "projects" => Enum.map(state.projects, &Map.take(&1, ~w(id title repository))),
      "sync" => %{
        "repositories" => settings["repositories"] || [],
        "board" => settings["board"] || "",
        "mode" => settings["sync"],
        "problem" => state.problem,
        "unwatched" => state.unwatched,
        "checkedAt" => state.checked_at,
        "slack" => %{"channel" => if(channel != "", do: channel), "problem" => state.slack}
      }
    }
  end

  defp runs(state),
    do: %{
      "runs" => state.runs |> Map.values() |> Enum.sort_by(&{&1["queuedAt"], &1["id"]}, :desc)
    }

  defp threads(state) do
    for {_, %{"threadId" => thread} = run} <- state.runs, is_binary(thread), into: %{} do
      {thread,
       %{
         "runId" => run["id"],
         "kind" => run["kind"],
         "label" => run["label"],
         "status" => run["status"],
         "items" => for(id <- run["itemIds"], item = state.items[id], do: item["title"]),
         "changes" => Enum.count(run["changes"], &(not &1["dismissed"])),
         "health" => run["health"],
         "itemId" => if(run["kind"] == "work", do: List.first(run["itemIds"]))
       }}
    end
  end

  defp file, do: Path.join(Host.data_dir(@id), "plan.json")

  defp load(settings) do
    data =
      with {:ok, text} <- File.read(file()),
           {:ok, %{} = data} <- JSON.decode(text),
           do: data,
           else: (_ -> %{})

    # A run the plugin stopped during may still hear from its agent, whose turn may
    # also have ended while the plugin was not there to hear it.
    runs =
      Map.new(data["runs"] || %{}, fn
        {id, %{"status" => "running"} = run} ->
          {id,
           Map.merge(run, %{
             "status" => "failed",
             "error" =>
               "planner restarted while this ran; its agent can still report, or retry it.",
             "finishedAt" => now()
           })}

        entry ->
          entry
      end)

    # Board items belong to the board the plan was saved with. Under another board they
    # are forgotten, so a task's next date is pushed by adding it to the new board.
    items =
      if (data["board"] || "") == (settings["board"] || ""),
        do: data["items"] || %{},
        else:
          Map.new(data["items"] || %{}, fn {id, item} ->
            {id, Map.replace(item, "boardItemId", nil)}
          end)

    # The pushes GitHub had when the plugin stopped. Their runners outlive a restart of
    # the plugin and tell this server how they went, so a task's next push still waits
    # for its runner and cannot overtake it on GitHub. A runner of an earlier MC run is
    # gone, as if it stopped before GitHub answered, and so is a flight whose current
    # leg cannot be named: no report could ever be answered for it, where a stopped
    # push lets the next change ask again.
    {pushing, items} =
      Enum.reduce(data["pushing"] || %{}, {%{}, items}, fn
        {id, saved}, {pushing, items} when is_map_key(items, id) ->
          saved = if is_map(saved), do: saved, else: %{}

          case {runner(saved["runner"]), loaded_ref(saved["leg"])} do
            {{runner, token}, leg} when is_reference(leg) ->
              {answered, answered_leg} =
                case loaded_term(saved["answered"]) do
                  {{error, %{}} = reported, answered_leg}
                  when (is_nil(error) or is_binary(error)) and is_reference(answered_leg) ->
                    {reported, answered_leg}

                  _ ->
                    {nil, nil}
                end

              flight = %{
                token: token,
                monitor: Process.monitor(runner),
                runner: runner,
                changed: saved["changed"] == true,
                board: saved["board"] || "",
                leg: leg,
                moving: loaded_moving(saved["moving"]),
                left: saved["left"] || [],
                answered_left: saved["answeredLeft"] || [],
                answered: answered,
                answered_leg: answered_leg,
                answered_board: saved["answeredBoard"],
                answered_reply: nil,
                chained: saved["chained"] == true
              }

              {Map.put(pushing, id, flight), items}

            _ ->
              {pushing, put_in(items[id]["syncError"], @push_stopped)}
          end

        _, acc ->
          acc
      end)

    %{
      pushing: pushing,
      items: items,
      views: data["views"] || Plan.default_views(),
      updates: data["updates"] || [],
      plan_feedback: data["planFeedback"] || [],
      runs: prune(runs),
      latest_moves: loaded_latest(data["latestMoves"]),
      actions_moved: data["actionsMoved"] == true
    }
  end

  # When GitHub last took a move for each issue (`Sync.newest/2`), as `save/1` wrote it.
  # The runners of this MC run outlive a restart of the plugin and report moves stamped
  # by the same clock, so the stamps stand; another MC run's mean nothing, and its
  # runners are gone.
  defp loaded_latest(saved) do
    run_id = run_id()

    case loaded_term(saved) do
      {^run_id, latest} when is_map(latest) -> latest
      _ -> %{}
    end
  end

  # Names this MC run: an OS pid alone can come back after a restart (in a container the
  # MC may be pid 1 every time), and the node's creation is 0 unless it is distributed.
  defp run_id do
    case :persistent_term.get({__MODULE__, :run}, nil) do
      nil ->
        id = {System.pid(), Base.encode16(:crypto.strong_rand_bytes(8))}
        :persistent_term.put({__MODULE__, :run}, id)
        id

      id ->
        id
    end
  end

  # The runner and token of a push `save/1` wrote, if this MC run wrote it: a pid an
  # earlier run wrote may name another process now.
  defp runner(saved) do
    run_id = run_id()

    with true <- is_binary(saved),
         {:ok, binary} <- Base.decode64(saved),
         {^run_id, runner, token} when is_pid(runner) and is_reference(token) <-
           :erlang.binary_to_term(binary, [:safe]) do
      {runner, token}
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # A flight's last answered report, saved as `runner/1` saves its runner: the
  # report itself (its error and what GitHub took) holds no code, so it reads back
  # with the safe decoder. The push it was answered with is decided again on load.
  defp saved_term(nil), do: nil
  defp saved_term(term), do: term |> :erlang.term_to_binary() |> Base.encode64()

  defp loaded_term(saved) when is_binary(saved) do
    with {:ok, binary} <- Base.decode64(saved),
         term when is_tuple(term) <- :erlang.binary_to_term(binary, [:safe]) do
      term
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp loaded_term(_saved), do: nil

  # A flight's leg, saved as `saved_term/1` saves a term: it is a reference,
  # which the tuple-checked `loaded_term/1` above would refuse.
  defp loaded_ref(saved) when is_binary(saved) do
    with {:ok, binary} <- Base.decode64(saved),
         ref when is_reference(ref) <- :erlang.binary_to_term(binary, [:safe]) do
      ref
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp loaded_ref(_saved), do: nil

  # The issues a flight's push moves between milestones, as `save/1` wrote them; a save
  # from before flights kept them, or a mangled one, names none.
  defp loaded_moving(saved) when is_list(saved),
    do: for(%{"repository" => r, "number" => n} = i <- saved, is_binary(r), is_integer(n), do: i)

  defp loaded_moving(_saved), do: []

  defp save(state) do
    data = %{
      "items" => state.items,
      "views" => state.views,
      "updates" => state.updates,
      "planFeedback" => state.plan_feedback,
      "runs" => state.runs,
      "board" => state.settings["board"] || "",
      "pushing" =>
        Map.new(state.pushing, fn {id, flight} ->
          runner = {run_id(), flight.runner, flight.token}
          runner = runner |> :erlang.term_to_binary() |> Base.encode64()

          answered =
            if flight[:answered],
              do: {flight.answered, flight[:answered_leg]},
              else: nil

          saved = %{
            "runner" => runner,
            "changed" => flight.changed,
            "board" => flight.board,
            "chained" => flight[:chained] == true,
            "leg" => saved_term(flight[:leg]),
            "moving" => flight[:moving] || [],
            "left" => flight[:left] || [],
            "answeredLeft" => flight[:answered_left] || [],
            "answered" => saved_term(answered),
            "answeredBoard" => flight[:answered_board]
          }

          {id, saved}
        end),
      "latestMoves" => saved_term({run_id(), state.latest_moves}),
      "actionsMoved" => state.actions_moved
    }

    tmp = file() <> ".tmp"
    File.write!(tmp, JSON.encode!(data))
    File.rename!(tmp, file())
  end

  # --- helpers -------------------------------------------------------------------------

  defp server(message), do: GenServer.call(__MODULE__, message, 30_000)

  # The plan's today. A test holds it on a day of its own with this application env.
  defp today,
    do: Application.get_env(:hal_c2, :planner_today) || Date.to_iso8601(Date.utc_today())

  # How many finished action runs are kept. A test keeps fewer with this application env.
  defp kept_runs, do: Application.get_env(:hal_c2, :planner_kept_runs, 50)

  defp repository?(value), do: is_binary(value) and value =~ ~r{^[\w.-]+/[\w.-]+$}
  defp board?(value), do: value == "" or (is_binary(value) and value =~ ~r{^[\w.-]+/\d+$})

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(message) when is_binary(message), do: message
  defp message(other), do: inspect(other)

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  defp uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::62>> = :crypto.strong_rand_bytes(16)

    <<a::32, b::16, 4::4, c::12, 2::2, d::62>>
    |> Base.encode16(case: :lower)
    |> then(fn hex ->
      Enum.join(
        [
          binary_part(hex, 0, 8),
          binary_part(hex, 8, 4),
          binary_part(hex, 12, 4),
          binary_part(hex, 16, 4),
          binary_part(hex, 20, 12)
        ],
        "-"
      )
    end)
  end
end
