defmodule HalC2.AcpProgressPropTest do
  @moduledoc """
  The output of a registry agent's running tools (`HalC2.Acp.Progress` in
  `HalC2.Acp.ThreadRuntime`): tools, HAL-C2's own tools, commands and the agent's own
  terminals that report their output so far, a new title or a new status, in any order and
  as often as the agent likes, and end with an output of their own, without one, or not at
  all before the turn completes, is stopped by the user or fails with its agent; and calls
  first heard of as they end.

  The model has every report, as if none was held back. Whatever the order:

  - a tool that ended, and every tool of a turn that is over, has the last output, title
    and status it reported, so the thread ends as it would have with every report shown;
    one of HAL-C2's own keeps its name and has its result whole;
  - while it runs, the thread shows the last output reported, or nothing changed at all
    and it is less than 256 characters and ten reports behind.

  The turn runs on the fake in `test/support/fake_acme_agent.py`, which holds it; the case
  hands the runtime what the agent's connection would. A crash of the runtime itself loses
  what it held, as it loses the text it had not yet written, and is not modelled.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "progress-thread"
  @instance "acpRegistry_progress"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  # A turn's end waits for git to capture its checkpoint (`HalC2.Vcs.worktree_timeout/0`).
  @wait_ms 120_000

  # Every reported output is the start of this: characters of one to three bytes that do
  # not repeat, so a lost or stale part shows.
  @stream Enum.map_join(1..2_000, "", &"#{&1}é€")
  @most 9_500
  @kept 8_000
  @own "mcp__hal-c2__preview_open"

  property "a tool ends with the last it reported, and shows it in few steps until then",
    numtests: HalC2.Prop.numtests(25),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------

  # tools: those of the turn by number, each with the characters last reported (`size`),
  # those last shown (`shown`) and the reports since. turns: how many were sent. ends: how
  # the open one will, nil when none is.
  def initial_state, do: %{turns: 0, ends: nil, next: 1, tools: %{}}

  def command(%{ends: nil} = state),
    do: {:call, __MODULE__, :turn, [state.turns + 1, oneof([:complete, :stop, :fail])]}

  def command(state) do
    running = for {n, %{status: "running"}} <- state.tools, do: n

    frequency(
      [
        {if(running == [], do: 20, else: 3), {:call, __MODULE__, :start, [state.next, kind()]}},
        {1, {:call, __MODULE__, :ended, [state.next, call_kind(), finished(), size(0)]}},
        {4, {:call, __MODULE__, :end_turn, [state.turns, state.ends]}}
      ] ++
        for(
          n <- running,
          call <- [
            {12, {:call, __MODULE__, :report, [n, about(), size(state.tools[n].size)]}},
            {2, {:call, __MODULE__, :finish, [n, finished(), size(state.tools[n].size)]}}
          ],
          do: call
        )
    )
  end

  # `:late` is one of HAL-C2's own that the agent names only in an update.
  defp kind, do: oneof([:tool, :own, :late, :command, :terminal])
  defp call_kind, do: oneof([:tool, :own, :command])
  defp finished, do: oneof(["completed", "failed"])

  # What a report says besides its output: mostly nothing.
  defp about do
    frequency([
      {8, %{}},
      {1, let(title <- oneof(["Index", "Index lib"]), do: %{title: title})},
      {1, let(status <- oneof(["pending", "in_progress"]), do: %{status: status})}
    ])
  end

  # The characters of the output so far, from the last: mostly a few more; nil for none.
  defp size(last) do
    let by <-
          frequency([
            {10, integer(1, 40)},
            {2, integer(200, 300)},
            {1, integer(3_000, 9_000)},
            {1, integer(-400, -1)},
            {1, 0},
            {2, nil}
          ]) do
      by && (last + by) |> max(1) |> min(@most)
    end
  end

  def precondition(state, {:call, _, :turn, [n, _]}),
    do: state.ends == nil and n == state.turns + 1

  def precondition(state, {:call, _, command, [n | _]}) when command in [:start, :ended],
    do: state.ends != nil and n == state.next

  def precondition(state, {:call, _, :end_turn, [n, how]}),
    do: state.ends == how and n == state.turns

  def precondition(state, {:call, _, _, [n | _]}),
    do: state.ends != nil and match?(%{status: "running"}, state.tools[n])

  def next_state(state, _result, {:call, _, :turn, [n, how]}),
    do: %{state | turns: n, ends: how, tools: %{}}

  def next_state(state, _result, {:call, _, :start, [n, kind]}),
    do: %{state | next: n + 1, tools: Map.put(state.tools, n, new(n, kind))}

  def next_state(state, _result, {:call, _, :ended, [n, kind, status, size]}) do
    tool = %{new(n, kind) | status: status, size: size || 0}
    %{state | next: n + 1, tools: Map.put(state.tools, n, tool)}
  end

  def next_state(state, _result, {:call, _, :report, [n, about, size]}) do
    update_in(state.tools[n], fn tool ->
      {_, tool} = reported(tool, about, size)
      tool
    end)
  end

  def next_state(state, _result, {:call, _, :finish, [n, status, size]}),
    do: update_in(state.tools[n], &%{&1 | status: status, size: size || &1.size})

  def next_state(state, _result, {:call, _, :end_turn, _}),
    do: %{state | ends: nil, tools: %{}}

  defp new(n, kind) do
    about = %{title: "Tool #{n}", status: "in_progress"}
    %{kind: kind, about: about, status: "running", size: 0, shown: 0, behind: 0}
  end

  # A tool after a report, and whether the thread shows its output now.
  defp reported(tool, about, size) do
    # A terminal has neither, and HAL-C2's own tools keep their name.
    about =
      case tool.kind do
        :terminal -> %{}
        kind when kind in [:own, :late] -> Map.delete(about, :title)
        _ -> about
      end

    size = size || tool.size
    retold? = Map.merge(tool.about, about) != tool.about
    changed? = size != tool.size
    behind = if changed?, do: tool.behind + 1, else: tool.behind
    tool = %{tool | about: Map.merge(tool.about, about), size: size, behind: behind}

    due? =
      behind > 0 and
        (retold? or (changed? and (tool.shown == 0 or behind == 10 or far?(tool.shown, size))))

    {due?, if(due?, do: %{tool | shown: size, behind: 0}, else: tool)}
  end

  # 256 characters more, or as many bytes fewer.
  defp far?(shown, size) when size > shown, do: size - shown >= 256
  defp far?(shown, size), do: byte_size(text(shown)) - byte_size(text(size)) >= 256

  def postcondition(_state, {:call, _, :turn, _}, result), do: result == :ok

  def postcondition(_state, {:call, _, :start, [n, kind]}, item),
    do: item["status"] == "running" and output(item) == "" and titled?(item, kind, "Tool #{n}")

  def postcondition(_state, {:call, _, :ended, [n, kind, status, size]}, item),
    do: as_reported?(item, %{new(n, kind) | status: status, size: size || 0})

  def postcondition(state, {:call, _, :report, [n, about, size]}, {before, item}) do
    {due?, tool} = reported(state.tools[n], about, size)

    titled?(item, tool.kind, tool.about.title) and item["status"] == "running" and
      if due?,
        do: output(item) == kept(tool),
        else: Map.delete(item, "toolName") == Map.delete(before, "toolName")
  end

  def postcondition(state, {:call, _, :finish, [n, status, size]}, item) do
    tool = state.tools[n]
    as_reported?(item, %{tool | status: status, size: size || tool.size})
  end

  def postcondition(state, {:call, _, :end_turn, [_, how]}, {status, items}) do
    status == %{complete: "completed", stop: "interrupted", fail: "failed"}[how] and
      map_size(items) == map_size(state.tools) and
      Enum.all?(state.tools, fn
        {n, %{status: "running"} = tool} ->
          items[n]["status"] != "running" and as_reported?(items[n], %{tool | status: nil})

        {n, tool} ->
          as_reported?(items[n], tool)
      end)
  end

  defp as_reported?(item, tool) do
    output(item) == kept(tool) and titled?(item, tool.kind, tool.about.title) and
      tool.status in [nil, item["status"]]
  end

  defp titled?(item, :tool, title), do: item["toolName"] == title

  defp titled?(item, kind, _title) when kind in [:own, :late],
    do: item["toolName"] == "hal-c2.preview_open"

  defp titled?(item, kind, _title), do: String.starts_with?(item["input"], "#{kind} ")

  defp output(item), do: item["output"] || ""
  defp text(size), do: String.slice(@stream, 0, size)

  defp kept(%{kind: :tool, size: size}) when size > @kept,
    do: "[Earlier output truncated]\n\n" <> String.slice(text(size), -@kept, @kept)

  defp kept(%{size: size}), do: text(size)

  # --- commands ------------------------------------------------------------------

  # The agent has the prompt once the thread shows the command "held"; it then waits for
  # the user to stop it, or for `end_turn/2` to write to its pipe.
  def turn(n, how) do
    ready = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "held-#{n}",
      "kind" => "execute",
      "status" => "completed",
      "rawInput" => %{"command" => "held"}
    }

    steps =
      case how do
        :stop -> [%{"hold" => true}]
        :complete -> [%{"update" => ready}, %{"hear" => pipe()}]
        :fail -> [%{"update" => ready}, %{"hear" => pipe()}, %{"exit" => 3}]
      end

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "script #{JSON.encode!(steps)}",
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"}
      })

    await(fn state ->
      run = run(state, n)

      Enum.any?(
        StreamState.list(state, "turn-item"),
        &((run && &1["runId"] == run["id"]) and &1["input"] == "held")
      )
    end)

    :ok
  end

  def start(n, :terminal) do
    terminal(n, %{})
    item(n)
  end

  def start(n, :late) do
    call(n, :late, %{"status" => "in_progress", "title" => ""})
    change(n, item(n), %{"title" => @own}, nil)
    item(n)
  end

  def start(n, kind) do
    call(n, kind, %{"status" => "in_progress"})
    item(n)
  end

  def ended(n, kind, status, size) do
    output = if size, do: %{"content" => content(size)}, else: %{}
    call(n, kind, Map.put(output, "status", status))
    item(n)
  end

  def report(n, about, size) do
    before = item(n)
    change(n, before, Map.new(about, fn {key, value} -> {to_string(key), value} end), size)
    {before, item(n)}
  end

  def finish(n, status, size) do
    change(n, item(n), %{"status" => status}, size)
    item(n)
  end

  def end_turn(n, how) do
    items = numbered()

    if how == :stop do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "commandId" => "stop-#{n}",
          "threadId" => @tid,
          "runId" => run(stream(), n)["id"]
        })
    else
      {_, 0} = System.cmd("sh", ["-c", ~S(echo > "$1"), "sh", pipe()])
    end

    ended = await(&(run(&1, n)["completedAt"] && run(&1, n)))
    shown = StreamState.get(stream(), "turn-item")
    {ended["status"], Map.new(items, fn {n, id} -> {n, shown[id]} end)}
  end

  # --- the real side ---------------------------------------------------------------

  # An agent's terminal says how it ended by its exit code.
  defp change(n, %{"input" => "terminal " <> _}, fields, size) do
    output = if size, do: %{"output" => %{"data" => Base.encode64(text(size))}}, else: %{}

    exit =
      case fields["status"] do
        "completed" -> %{"exitStatus" => %{"exitCode" => 0}}
        "failed" -> %{"exitStatus" => %{"exitCode" => 1}}
        _ -> %{}
      end

    terminal(n, Map.merge(output, exit))
  end

  defp change(n, _item, fields, size) do
    %{"sessionUpdate" => "tool_call_update", "toolCallId" => "tool-#{n}"}
    |> Map.merge(fields)
    |> then(&if(size, do: Map.put(&1, "content", content(size)), else: &1))
    |> update()
  end

  defp call(n, kind, fields) do
    %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "tool-#{n}",
      "title" => if(kind == :own, do: @own, else: "Tool #{n}"),
      "kind" => if(kind == :command, do: "execute", else: "other"),
      "rawInput" => %{"command" => "command #{n}"}
    }
    |> Map.merge(fields)
    |> update()
  end

  defp content(size),
    do: [%{"type" => "content", "content" => %{"type" => "text", "text" => text(size)}}]

  defp terminal(n, fields) do
    update(
      Map.merge(fields, %{
        "sessionUpdate" => "terminal_update",
        "terminalId" => "tool-#{n}",
        "command" => "terminal #{n}"
      })
    )
  end

  defp update(update) do
    {pid, state} = runtime()
    params = %{"sessionId" => state.session_id, "update" => update}
    send(pid, {:json_rpc, state.conn, {:notification, "session/update", params}})
    _ = :sys.get_state(pid)
  end

  # The turn's tools by number, as the runtime keeps them.
  defp numbered do
    {_, state} = runtime()

    for {native, %{id: id}} <- state.items,
        [_, n] <- [Regex.run(~r/tool-(\d+)\z/, native)],
        do: {String.to_integer(n), id}
  end

  defp item(n) do
    {_, id} = List.keyfind(numbered(), n, 0)
    StreamState.fetch(stream(), "turn-item", id)
  end

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    {pid, :sys.get_state(pid)}
  end

  defp run(state, n),
    do: state |> StreamState.list("run") |> Enum.find(&(&1["userMessageId"] == "m#{n}"))

  defp pipe, do: Path.join(Application.fetch_env!(:hal_c2, :home), "go-on")

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp await(find) do
    find.(stream()) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        @wait_ms -> raise "the turn got no further"
      end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("acp-progress")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    # An agent has HAL-C2's tools once it says how it reaches them.
    control = %{"acme" => %{"mcpOverAcp" => true}}
    File.write!(Path.join(home, "control.json"), JSON.encode!(control))
    {_, 0} = System.cmd("mkfifo", [pipe()])

    HalC2.Prop.put_env(:acp_commands, %{
      @instance => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Mcp,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    put_registry_agent()
    HalC2.Acp.drop(@instance)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Progress",
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end

  # The catalog is in memory, so nothing reaches the network.
  defp put_registry_agent do
    binary = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}

    agent = %{
      "id" => "acme",
      "name" => "acme",
      "version" => "1.0.0",
      "distribution" => %{"binary" => binary}
    }

    HalC2.PersistentTerm.put(
      {HalC2.Acp.Catalog, :index},
      {System.system_time(:millisecond), [agent]}
    )

    {_, version} = HalC2.Settings.get()

    instance = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => "acme"}
    }

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@instance => instance}}, version)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(@instance)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end
end
