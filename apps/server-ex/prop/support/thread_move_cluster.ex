defmodule HalC2.Prop.ThreadMoveCluster do
  @moduledoc """
  A cluster of MCs for the thread move properties: each machine is a `:peer` running the
  whole MC in a scratch home, connected to this VM and, through it, to the others. This
  VM only drives them; it is not an MC. Peers take a few seconds to start, so a property
  starts its cluster once and its cases share it, each with threads of its own.

  Distribution runs on 127.0.0.1 with ports `epmd` hands out, never a cluster port.

  The functions under "on a machine" run on a peer (`on/4`).
  """

  @support Path.expand("../../test/support", __DIR__)
  # The plugin each machine has installed, off until a case turns it on (`plugin/1`).
  @plugin "prop-mover"
  # A package that declares its threads stay (`"threadsStay"`), installed and never run,
  # but granted to start threads (`create_kept_thread/3`).
  @keeper "prop-keeper"

  @doc """
  Starts a machine for each label; returns `%{label => %{mc, peer, home}}`. A peer stops
  with the process that started it, and ExUnit's `setup_all` process ends before the
  tests run, so the peers belong to a process of their own until `stop/1`.
  """
  def start(labels) do
    distribute()
    root = HalC2.Prop.scratch_home("thread_move")
    driver = self()

    owner =
      spawn(fn ->
        machines = Map.new(labels, fn label -> {label, start_machine(root, label)} end)
        send(driver, {:machines, self(), machines})

        receive do
          :stop -> for {_, %{peer: peer}} <- machines, do: :peer.stop(peer)
        end
      end)

    machines =
      receive do
        {:machines, ^owner, machines} -> machines
      after
        120_000 -> raise "the machines never started"
      end

    # Every machine knows every other one's sidebar, so a move finds its destination.
    for {_, %{mc: mc}} <- machines, do: :ok = :erpc.call(mc, HalC2.Shell, :subscribe, [self()])
    await_cluster(machines)
    Map.new(machines, fn {label, machine} -> {label, Map.put(machine, :owner, owner)} end)
  end

  def stop(machines) do
    %{owner: owner} = machines |> Map.values() |> hd()
    ref = Process.monitor(owner)
    send(owner, :stop)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    end
  end

  defp distribute do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_prop_tm#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
    end

    :ok
  end

  defp start_machine(root, label) do
    home = Path.join(root, label)
    user = home <> "-user"

    env =
      for {key, value} <- [
            {"HAL_C2_LABEL", label},
            {"FAKE_SESSIONS", "1"},
            {"GH_CONFIG_DIR", Path.join(user, ".config/gh")},
            {"CLAUDE_CONFIG_DIR", Path.join(user, ".claude")},
            {"CODEX_HOME", Path.join(user, ".codex")},
            {"PI_CODING_AGENT_DIR", Path.join(user, ".pi/agent")}
          ],
          do: {String.to_charlist(key), String.to_charlist(value)}

    {:ok, peer, mc} =
      :peer.start(%{
        name: :"hal_c2_tm_#{label}#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1]),
        env: env
      })

    # The tests' settings, not a user's: a peer reads no Mix config.
    app_env =
      HalC2.Test.PeerEnv.app_env(
        start_mc: true,
        home: home,
        # A result a case leaves untold stays so until the case has it told (`tell_tasks/1`).
        auto_actions: false,
        port: 0,
        agent_sessions_home: user,
        codex_command: [
          "env",
          "FAKE_CODEX_LOG=" <> Path.join(home, "codex-requests.log"),
          "python3",
          "-u",
          Path.join(@support, "fake_codex.py")
        ]
      )

    # Loaded first, so its own defaults do not replace these.
    :ok = :erpc.call(mc, __MODULE__, :load_mc, [])

    for {key, value} <- app_env,
        do: :ok = :erpc.call(mc, Application, :put_env, [:hal_c2, key, value])

    :ok = :erpc.call(mc, __MODULE__, :start_mc, [], 60_000)
    :ok = :erpc.call(mc, __MODULE__, :create_project, ["proj-#{label}", Path.join(home, "shop")])
    :ok = :erpc.call(mc, __MODULE__, :install_plugin, [], 60_000)
    %{mc: mc, peer: peer, home: home, label: label}
  end

  defp await_cluster(machines) do
    all = machines |> Map.values() |> Enum.map(& &1.mc) |> Enum.sort()

    known? =
      Enum.all?(machines, fn {_, %{mc: mc}} ->
        known = for {n, _} <- :erpc.call(mc, HalC2.Shell, :environments, []), do: n
        Enum.sort(known) == all
      end)

    unless known? do
      receive do
        {:hal_c2_shell, _} -> await_cluster(machines)
      after
        30_000 -> raise "the machines never formed a cluster"
      end
    end
  end

  @doc "Runs `fun(args)` of this module on the machine `mc`."
  def on(mc, fun, args, timeout \\ 60_000), do: :erpc.call(mc, __MODULE__, fun, args, timeout)

  # --- on a machine ----------------------------------------------------------------

  @doc """
  Loads the MC without PropCheck, one of its applications under `MIX_ENV=prop` that
  starts only under Mix, which a peer does not run.
  """
  def load_mc do
    {:ok, [{:application, :hal_c2, spec}]} = :file.consult(:code.where_is_file(~c"hal_c2.app"))
    spec = Keyword.update!(spec, :applications, &(&1 -- [:propcheck]))
    :ok = :application.load({:application, :hal_c2, spec})
  end

  def start_mc do
    {:ok, _} = Application.ensure_all_started(:hal_c2)
    :ok
  end

  def create_project(id, root) do
    File.mkdir_p!(root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "title" => id,
        "workspaceRoot" => root
      })

    HalC2.Streams.flush_shell(id)
  end

  @doc """
  A thread in `project` with a little history: messages, one with an attachment larger
  than a move sends at once, so a move copies it in pieces.
  """
  def create_thread(id, project, title) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => project,
        "title" => title,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
      })

    history(id, title)
  end

  @doc """
  A thread the plugin started (`HalC2.Plugins.Host.launch_thread/4`, unlisted, as a
  review plugin starts its threads), with the history of `create_thread/3`.
  """
  def create_plugin_thread(id, project, title) do
    {:ok, _} =
      HalC2.Plugins.Host.launch_thread(
        @plugin,
        "review",
        %{
          "threadId" => id,
          "projectId" => project,
          "title" => title,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        },
        listed: false
      )

    history(id, title)
  end

  @doc """
  A thread carrying the plugin mark `mark`, as one an earlier MC or a plugin since
  removed left: `create_thread/3` with the mark put on it.
  """
  def create_marked_thread(id, project, title, mark) do
    :ok = create_thread(id, project, title)

    :ok =
      HalC2.Streams.transact(id, :thread, fn state ->
        {[HalC2.Orchestration.upsert(state, "thread", id, &Map.put(&1, "plugin", mark))], :ok}
      end)

    HalC2.Streams.flush_shell(id)
    :ok
  end

  defp history(id, title) do
    attachment = "att-#{id}"
    path = Path.join(HalC2.Attachments.dir(), attachment <> ".bin")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :binary.copy(:crypto.hash(:sha256, id), div(1_200_000, 32)))

    messages =
      for n <- 1..3 do
        %{
          "id" => "#{id}-m#{n}",
          "threadId" => id,
          "role" => "user",
          "text" => "message #{n} of #{title}",
          "attachments" => if(n == 1, do: [%{"id" => attachment, "type" => "file"}], else: [])
        }
      end

    # A tool call's MCP app document, named by a turn item as the Codex adapter does.
    app = HalC2.Attachments.thread_segment(id) <> "-mcp-app-prop"
    File.write!(Path.join(HalC2.Attachments.dir(), app <> ".html"), "<p>app of #{id}</p>")

    item = %{
      "id" => "#{id}-app",
      "threadId" => id,
      "ordinal" => 1,
      "mcpApp" => %{"attachmentId" => app, "server" => "weather", "tool" => "forecast"}
    }

    :ok =
      HalC2.Streams.transact(id, :thread, fn state ->
        {for(
           m <- messages,
           do: HalC2.Orchestration.upsert(state, "message", m["id"], fn _ -> m end)
         ) ++ [HalC2.Orchestration.upsert(state, "turn-item", item["id"], fn _ -> item end)], :ok}
      end)

    HalC2.Streams.flush_shell(id)
    :ok
  end

  @doc """
  Installs a plugin file that may start threads, as a user would, and leaves it off.
  Whether it runs is the plugin manager's own answer (`HalC2.Plugins.running?/1`), the
  one a move asks.
  """
  def install_plugin do
    dir = Path.join(HalC2.Paths.data_dir(), "plugins")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "prop_mover.ex"), """
    defmodule HalC2.Prop.MoverPlugin do
      @behaviour HalC2.Plugins.Extension

      @impl true
      def manifest,
        do: %{
          id: #{inspect(@plugin)},
          name: "Mover",
          version: "1.0.0",
          api_version: 1,
          permissions: [%{id: "threads:create", label: "Start threads"}]
        }

      @impl true
      def call(_method, _input, _context), do: {:error, "nothing to call"}
    end
    """)

    {settings, version} = HalC2.Settings.get()
    granted = %{@keeper => %{"granted" => ["threads:create"]}}
    settings = Map.update(settings, "plugins", granted, &Map.merge(&1, granted))
    {:ok, _} = HalC2.Settings.put(settings, version, :host)
    keeper(:installed)
  end

  @doc """
  Puts the keeper package in a state: `:installed`; `:broken`, a new version whose
  manifest is not valid JSON, which fails to load and leaves the one before it loaded;
  or `:replacing`, moved aside as `mix hal_c2.plugins.install` leaves it between its
  two renames (`HalC2.Plugins.Package.aside_dir/2`), which a scan then finds gone;
  `:cut_off`, that install cut off between its renames and the next one
  (`HalC2.Plugins.Package.replace/3`) cut off while it copies; or `:removed`,
  uninstalled, as on an MC from before plugins kept their threads.
  """
  def keeper(how) do
    plugins = Path.join(HalC2.Paths.data_dir(), "plugins")
    installed = Path.join(plugins, @keeper)
    aside = HalC2.Plugins.Package.aside_dir(plugins, @keeper)

    case how do
      :installed ->
        File.rm_rf!(aside)
        File.rm_rf!(HalC2.Plugins.Package.staged_dir(plugins, @keeper))
        File.mkdir_p!(installed)
        File.write!(Path.join(installed, "plugin.json"), JSON.encode!(keeper_manifest()))

      :broken ->
        File.write!(Path.join(installed, "plugin.json"), "{ \"id\": ")

      :replacing ->
        File.rename!(installed, aside)

      :cut_off ->
        File.rename!(installed, aside)

        try do
          HalC2.Plugins.Package.replace(plugins, @keeper, fn staged ->
            File.mkdir_p!(staged)
            raise File.CopyError, source: "plugin.json", destination: staged, reason: :enospc
          end)
        rescue
          File.CopyError -> :ok
        end

      :removed ->
        File.rm_rf!(installed)
    end

    {:ok, _} = HalC2.Plugins.handle("rescan", %{})
    :ok
  end

  defp keeper_manifest do
    %{
      "id" => @keeper,
      "name" => "Keeper",
      "version" => "1.0.0",
      "apiVersion" => 1,
      "description" => "Keeps its threads on the machine.",
      "permissions" => [%{"id" => "threads:create", "reason" => "It starts threads."}],
      "threadsStay" => true
    }
  end

  @doc """
  A thread the keeper starts (`HalC2.Plugins.Host.launch_thread/4`), with the history of
  `create_thread/3`, whatever state `keeper/1` left it in.
  """
  def create_kept_thread(id, project, title) do
    {:ok, _} =
      HalC2.Plugins.Host.launch_thread(
        @keeper,
        "review",
        %{
          "threadId" => id,
          "projectId" => project,
          "title" => title,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        },
        listed: false
      )

    history(id, title)
  end

  @doc """
  Imports into `project` a version 1 thread file of `id`, as an earlier install wrote
  one: the thread as events, the first carrying the plugin mark `mark`.
  """
  def import_v1(id, project, title, mark) do
    at = "2026-09-01T00:00:00.000Z"

    events =
      [{"thread.created", %{"id" => id, "title" => title, "plugin" => mark}}] ++
        for n <- 1..3 do
          {"message.updated",
           %{"id" => "#{id}-m#{n}", "threadId" => id, "role" => "user", "text" => "message #{n}"}}
        end

    HalC2.ThreadArchive.import_archive(
      %{
        "format" => "hal-c2-thread-export",
        "version" => 1,
        "exportedAt" => at,
        "thread" => %{
          "id" => id,
          "title" => title,
          "sourceProjectId" => "proj-elsewhere",
          "sourceWorkspaceRoot" => "/elsewhere/proj"
        },
        "events" =>
          for {type, payload} <- events do
            %{
              "aggregateKind" => "thread",
              "streamId" => id,
              "eventType" => type,
              "payloadJson" => JSON.encode!(Map.put_new(payload, "createdAt", at)),
              "occurredAt" => at,
              "applicationEventVersion" => 2
            }
          end,
        "attachments" => [],
        "terminalLogs" => []
      },
      project: project
    )
  end

  @doc "Turns the plugin on or off, as a client does; returns whether it now runs."
  def plugin(running) do
    {:ok, _} =
      HalC2.Plugins.handle(if(running, do: "enable", else: "disable"), %{"id" => @plugin})

    HalC2.Plugins.running?(@plugin)
  end

  def rename(id, title) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.metadata.update",
      "threadId" => id,
      "title" => title
    })
  end

  def resume_queue(id),
    do: HalC2.Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => id})

  @doc """
  The agent of the thread `id` delegates the task `n`: the task is in the thread's stream
  and its child a thread in `project`, as `HalC2.Orchestration.Delegation` records and
  launches them. A thread that moves, or has moved, is refused, as there.
  """
  def start_task(id, n, project) do
    child = child(id, n)
    at = HalC2.Orchestration.Entities.now()

    recorded =
      HalC2.Streams.transact(id, :thread, fn state ->
        thread = HalC2.StreamState.get(state, "thread")[id] || %{}

        if thread["moving"] || thread["movedTo"] do
          {[], {:error, "the thread is moving, or has moved"}}
        else
          task = %{
            "id" => task(id, n),
            "threadId" => id,
            "origin" => "app_owned",
            "childThreadId" => child,
            # The fake Codex answers this at once when it hears the result; the "ask" in
            # "task" alone has it ask the user a question and wait.
            "title" => "where are we with task #{n}",
            "status" => "running",
            "runId" => "#{id}-asked-#{n}",
            "completionWake" => "always",
            "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
            "startedAt" => at
          }

          node = %{"id" => task(id, n), "kind" => "subagent", "status" => "running"}

          {[
             HalC2.Orchestration.upsert(state, "subagent", task["id"], fn _ -> task end),
             HalC2.Orchestration.upsert(state, "node", node["id"], fn _ -> node end)
           ], :ok}
        end
      end)

    with :ok <- recorded do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => child,
          "projectId" => project,
          "title" => "task #{n}",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        })

      lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => id}
      {:ok, _} = commit(child, "thread", child, %{"lineage" => lineage})
      HalC2.Streams.flush_shell(child)
      :ok
    end
  end

  @doc """
  The task `n` of the thread `id` ends: its child's turn does, and the thread is told
  (`:told`), or the MC stopped before it told it (`:untold`), as `tell_tasks/1` then does.
  Returns once the turn that hears the result, if any, is over.
  """
  def end_task(id, n, :told) do
    child = child(id, n)
    at = HalC2.Orchestration.Entities.now()

    run = %{
      "id" => "run:" <> child,
      "threadId" => child,
      "ordinal" => 1,
      "status" => "completed",
      "startedAt" => at,
      "completedAt" => at
    }

    {:ok, _} = commit(child, "run", run["id"], run)
    HalC2.Orchestration.Delegation.finished(child, run["id"], "completed")
    idle(id)
    # The turn that heard it tells the thread the other results it has not heard as it
    # ends, maybe a moment later.
    tell_tasks(id)
  end

  def end_task(id, n, :untold) do
    ended = %{"status" => "completed", "result" => "Done"}
    {:ok, _} = commit(id, "subagent", task(id, n), ended)
    :ok
  end

  @doc "Tells the thread `id` the results it has not heard, as the MC does by itself."
  def tell_tasks(id) do
    HalC2.Orchestration.Delegation.flush_pending(id)
    idle(id)
  end

  defp task(id, n), do: "#{id}-task-#{n}"

  @doc "The thread that works on the task `n` of the thread `id` (`start_task/3`)."
  def child(id, n), do: "#{id}-child-#{n}"

  defp commit(id, kind, eid, fields),
    do: HalC2.Streams.commit(id, :thread, [{kind, eid, %{"s" => fields}}])

  # Returns once no turn of the thread `id` waits or works.
  defp idle(id) do
    :ok = HalC2.Streams.watch(id, self())
    await_idle(id)
  end

  defp await_idle(id) do
    runs = HalC2.StreamState.list(state(id), "run")

    if Enum.any?(runs, &(&1["status"] in ~w(queued starting running waiting))) do
      receive do
        {:hal_c2_stream, ^id, _} -> await_idle(id)
      after
        30_000 -> raise "the turn that hears a result never ended: #{inspect(runs)}"
      end
    else
      :ok
    end
  end

  defp state(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))

  # Each task of the thread by its number: `:going`, `:untold`, `:told` once a message of
  # the thread has its result, or `:lost` when it counts as told and none has.
  defp tasks(id, state) do
    told =
      state
      |> HalC2.StreamState.list("message")
      |> Enum.flat_map(&(get_in(&1, ["delegatedCompletion", "taskIds"]) || []))

    for task <- HalC2.StreamState.list(state, "subagent"), into: %{} do
      n = task["id"] |> String.replace_prefix("#{id}-task-", "") |> String.to_integer()

      how =
        cond do
          task["status"] == "running" -> :going
          task["id"] in told -> :told
          task["completionDelivery"]["state"] == "pending" -> :untold
          true -> :lost
        end

      {n, how}
    end
  end

  @doc """
  What this machine has of the thread `id`: `:none`, `:forward` (a forwarding record),
  `{:moving, title}` or `{:live, title, messages, attachment, plugin, tasks}`, where
  `messages` are those it was made with, `tasks` how each task it delegated stands,
  `attachment` is `{sha256 of the first message's attachment, the thread's MCP app
  document}` as stored here and
  `plugin` the mark of the plugin that started it, or nil.
  """
  def copy(id) do
    case HalC2.ThreadArchive.local_thread(id) do
      nil ->
        :none

      %{"movedTo" => %{}} ->
        :forward

      %{"moving" => %{}} = thread ->
        {:moving, thread["title"]}

      thread ->
        state = state(id)

        messages =
          for m <- HalC2.StreamState.list(state, "message"),
              String.starts_with?(m["id"], "#{id}-m"),
              do: m

        app = HalC2.Attachments.thread_segment(id) <> "-mcp-app-prop"

        attachment =
          {case HalC2.Attachments.path(%{"id" => "att-#{id}"}) do
             nil -> nil
             path -> :crypto.hash(:sha256, File.read!(path))
           end,
           case HalC2.Attachments.path(%{"id" => app}) do
             nil -> nil
             path -> File.read!(path)
           end}

        {:live, thread["title"], messages |> Enum.map(& &1["text"]) |> Enum.sort(), attachment,
         thread["plugin"], tasks(id, state)}
    end
  end

  @doc "The copies this machine is receiving (`incoming-moves`) and its archive scratch."
  def leftovers do
    incoming = Path.join(HalC2.Paths.data_dir(), "incoming-moves")
    if File.dir?(incoming), do: File.ls!(incoming), else: []
  end

  @doc "The files this machine offers its moves' destinations (`HalC2.ThreadMove.read/3`)."
  def offered do
    if Process.whereis(HalC2.ThreadMove.Offers) == nil do
      []
    else
      HalC2.ThreadMove.Offers
      |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])
      |> Enum.filter(fn {_path, mover, _move} -> Process.alive?(mover) end)
    end
  end

  @doc """
  Moves the thread in a process of its own, which sends `{:move_result, ref, result}` to
  `driver`; returns the process.
  """
  def start_move(id, to, project, driver, ref) do
    spawn(fn ->
      send(
        driver,
        {:move_result, ref, HalC2.ThreadMove.move(id, to, project: project, confirmed: true)}
      )
    end)
  end

  @doc "Holds the move of `id` at `stage` on this machine, once (`hook/3`)."
  def hold(id, stage, driver) do
    Application.put_env(:hal_c2, :thread_move_hook, {__MODULE__, :hook, [driver]})
    holds = Application.get_env(:hal_c2, :thread_move_prop_holds, %{})
    Application.put_env(:hal_c2, :thread_move_prop_holds, Map.put(holds, id, stage))
  end

  def unhold(id) do
    holds = Application.get_env(:hal_c2, :thread_move_prop_holds, %{})
    Application.put_env(:hal_c2, :thread_move_prop_holds, Map.delete(holds, id))
  end

  @doc """
  The `:thread_move_hook`: at the held stage it tells `driver` with `{:move_held, pid,
  stage, id}` and waits for `:go`, or `:crash` to end the process there.
  """
  def hook(driver, stage, id) do
    holds = Application.get_env(:hal_c2, :thread_move_prop_holds, %{})

    if holds[id] == stage do
      unhold(id)
      send(driver, {:move_held, self(), stage, id})

      receive do
        :go -> :ok
        :crash -> exit(:cut_off)
      end
    else
      :ok
    end
  end

  @doc "Stops `child` of the MC's supervisor and starts it again, as a crash would."
  def restart(child) do
    :ok = Supervisor.terminate_child(HalC2.Supervisor, child)
    {:ok, _} = Supervisor.restart_child(HalC2.Supervisor, child)
    # `HalC2.ThreadMove` settles what it finds as its first message.
    if child == HalC2.ThreadMove, do: settled()
    :ok
  end

  @doc """
  Returns once `HalC2.ThreadMove` is settling nothing and has nothing queued to settle:
  what it was told before this call (a mover that died, a restart) has been settled.
  Threads it will settle again after a pause are not waited for.
  """
  def settled do
    case :sys.get_state(HalC2.ThreadMove) do
      %{task: %Task{pid: pid}} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, _, _} -> settled()
        end

      _idle ->
        :ok
    end
  end

  @doc "Makes this machine's store refuse every change to the thread `id`, or none (nil)."
  def refuse(nil), do: Application.delete_env(:hal_c2, :store_hook)
  def refuse(id), do: Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse, [id]})

  @doc false
  def refuse(id, :append_change, id), do: raise("the disk is full")
  def refuse(_id, _stage, _stream_id), do: :ok

  @doc "Tells `pid` whenever the thread `id` changes here."
  def watch(id, pid), do: HalC2.Streams.watch(id, pid)
end
