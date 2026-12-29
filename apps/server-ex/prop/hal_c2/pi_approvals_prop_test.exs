defmodule HalC2.PiApprovalsPropTest do
  @moduledoc """
  A state machine over the approvals and file changes of one Pi thread
  (`HalC2.Pi.ThreadRuntime`), whose turn waits on the fake Pi in
  `test/support/fake_pi_rpc.py` while the dialogs and tool calls reach the runtime as Pi
  would send them.

  - A remembered answer covers only the call the user saw. A tool call is asked with
    the words of HAL-C2's real Pi extension (`HalC2.Test.PiExtension`), so two calls that
    differ anywhere, also past what the card shows, must each be asked, and one the user
    allowed for the session is not asked again. So for a dialog of another extension,
    whose title and message must not run into each other, and for the extension of an
    earlier HAL-C2, which cut a call to 4,000 characters: a cut call is always asked.
  - The first close of a dialog wins: the user's answer, Pi's time limit
    (`{:dialog_expired, _, _}`), and nothing after it changes the status, or is
    remembered. Migrating the state, as this MC wrote it or as one before time limits
    did, keeps what was allowed and what is open.
  - A file change, however many run at once and whether or not Pi told of its start, shows
    a diff and its counts only when it was made and Pi gave a whole patch of it, beside
    what it says or as that. Without one it shows what Pi said, and a refused one why. One
    still running when the user stops the turn ends interrupted with no diff, and those
    that ended keep what they show. Migrating the state changes none of that.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Pi.ThreadRuntime
  alias HalC2.Test.PiExtension

  @moduletag timeout: :infinity

  @tid "pi-approvals-thread"
  @fake_pi Path.expand("../../test/support/fake_pi_rpc.py", __DIR__)
  @wait_ms 15_000

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a remembered Pi approval covers only the call the user saw",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      run(cmds)
    end
  end

  # The same model, playing only file changes, migrations and the user's stop.
  property "a Pi file change shows a diff only when it was made and Pi gave a whole patch",
    numtests: HalC2.Prop.numtests(50),
    max_size: 16 do
    forall cmds <- commands(__MODULE__, Map.put(initial_state(), :focus, :files)) do
      run(cmds)
    end
  end

  defp run(cmds) do
    trap_exit do
      HalC2.Prop.explain(
        fn ->
          start()
          {history, state, result} = run_commands(__MODULE__, cmds)
          HalC2.Prop.stop_services()
          HalC2.Acp.forget("pi")

          (result == :ok)
          |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
          |> aggregate(command_names(cmds))
        end,
        fn -> %{cmds: cmds} end
      )
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("pi-approvals")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    pi = install_fake(home)

    registries =
      for registry <- [
            HalC2.Codex.Registry,
            HalC2.Claude.Registry,
            HalC2.Acp.Registry,
            HalC2.Pi.Registry
          ],
          do: Supervisor.child_spec({Registry, keys: :unique, name: registry}, id: registry)

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Settings
        ]
    )

    HalC2.Acp.forget("pi")

    {_, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"pi" => %{"enabled" => true, "binaryPath" => pi}}},
        version
      )

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Pi",
        "modelSelection" => %{"instanceId" => "pi", "model" => "default"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m1",
        "text" => "please work",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn ->
      Enum.any?(StreamState.list(current(), "turn-item"), &(&1["type"] == "assistant_message"))
    end)
  end

  # A Pi whose turn runs until it is stopped.
  defp install_fake(home) do
    turn = %{"match" => "work", "steps" => [%{"text" => "Working."}, %{"waitAbort" => true}]}
    File.write!(Path.join(home, "config.json"), JSON.encode!(%{"turns" => [turn]}))
    pi = Path.join([home, "bin", "pi"])
    File.mkdir_p!(Path.dirname(pi))
    File.write!(pi, "#!/bin/sh\nFAKE_DIR=#{sh(home)} exec python3 -u #{sh(@fake_pi)} \"$@\"\n")
    File.chmod!(pi, 0o755)
    pi
  end

  # --- model ----------------------------------------------------------------------

  # granted: what the user allowed for the session (`identity/1`). dialogs: each asked
  #   dialog's status, by number. open: those still pending, with what they ask and
  #   whether their time limit is known. n: the next dialog's number. last: the latest
  #   call asked, which the next is often close to. files: what each file change shows
  #   (`shown/2`), by number. stopped: whether the user stopped the turn.
  def initial_state,
    do: %{
      granted: [],
      dialogs: %{},
      open: %{},
      n: 1,
      last: nil,
      files: %{},
      stopped: false
    }

  # A call's text is `length` characters, all "a" but the one at `position`. With the 19
  # characters of JSON around it, 3,980 and 3,981 are either side of what is shown whole.
  defp text(nil, length), do: String.duplicate("a", length)

  defp text(position, length) do
    position = rem(position, length)
    String.duplicate("a", position) <> "b" <> String.duplicate("a", length - position - 1)
  end

  @positions [nil, 0, 3_700, 3_781, 3_979, 4_500, 4_999]
  @dialogs [{"ab", "c"}, {"a", "bc"}, {"abc", ""}, {"abc", nil}]

  defp call do
    long = {oneof(@positions), oneof([20, 3_980, 3_981, 5_000])}

    frequency([
      {4, {:tool, oneof(["bash", "write"]), long}},
      {2, {:earlier, "bash", long}},
      {2, {:dialog, oneof(@dialogs)}}
    ])
  end

  # The same call again, or one that differs from it in one place.
  defp close_to({:dialog, _}), do: {:dialog, oneof(@dialogs)}
  defp close_to({from, tool, {_, length}}), do: {from, tool, {oneof(@positions), length}}

  defp next_call(%{last: nil}), do: call()
  defp next_call(%{last: last}), do: frequency([{1, last}, {3, close_to(last)}, {2, call()}])

  # What tells one call from another: nil for a call the dialog does not tell apart.
  defp identity({:dialog, dialog}), do: dialog

  defp identity({:earlier, _tool, {_position, length}}) when length + 19 >= 4_000, do: nil
  defp identity({_from, tool, {position, length}}), do: {tool, text(position, length)}

  # How Pi ends a file change: with a patch beside what it says, with none, with one whose
  # hunk is short of a line or that has a changed line in no hunk, with a patch as all it
  # says, or refused, the patch it proposed beside the reason.
  @ends [:patched, :plain, :short, :stray, :said, :refused]

  @decisions ["accept", "acceptForSession", "acceptForSession", "acceptAlways", "decline"]

  def command(%{focus: :files, stopped: true}), do: {:call, __MODULE__, :upgrade, [:current]}

  def command(%{focus: :files, files: files}) do
    next = map_size(files) + 1
    running = for {n, %{status: "running"}} <- files, do: n

    frequency([
      {4, {:call, __MODULE__, :start_change, [next]}},
      {6, {:call, __MODULE__, :end_change, [oneof([next | running]), oneof(@ends)]}},
      {1, {:call, __MODULE__, :upgrade, [oneof([:current, :earlier])]}},
      {1, {:call, __MODULE__, :stop, []}}
    ])
  end

  def command(%{n: n} = state) do
    frequency([
      {6, {:call, __MODULE__, :ask, [n, next_call(state), oneof([nil, 600_000])]}},
      {6, {:call, __MODULE__, :answer, [dialog_number(n), oneof(@decisions)]}},
      {3, {:call, __MODULE__, :expire, [dialog_number(n)]}},
      {3, {:call, __MODULE__, :upgrade, [oneof([:current, :earlier])]}}
    ])
  end

  # Mostly the newest.
  defp dialog_number(n), do: frequency([{3, max(n - 1, 1)}, {1, range(1, max(n - 1, 1))}])

  def precondition(%{n: n}, {:call, _, :ask, [number, _, _]}), do: number == n

  def precondition(state, {:call, _, :start_change, [n]}),
    do: not state.stopped and not Map.has_key?(state.files, n)

  def precondition(state, {:call, _, :end_change, [n, _how]}),
    do: not state.stopped and match?(%{status: "running"}, state.files[n] || shown(n, :running))

  def precondition(state, {:call, _, :stop, []}), do: not state.stopped
  def precondition(%{n: n}, {:call, _, fun, [number | _]}) when fun != :upgrade, do: number < n
  def precondition(_state, _call), do: true

  def next_state(%{n: n} = state, _result, {:call, _, :ask, [n, call, limit]}) do
    id = identity(call)
    state = %{state | n: n + 1, last: call}

    if id != nil and id in state.granted do
      state
    else
      %{
        state
        | dialogs: Map.put(state.dialogs, n, "pending"),
          open: Map.put(state.open, n, %{asks: id, limited: limit != nil})
      }
    end
  end

  def next_state(state, _result, {:call, _, :answer, [n, decision]}) do
    case state.open do
      %{^n => %{asks: id}} ->
        granted =
          if id != nil and decision in ["acceptForSession", "acceptAlways"],
            do: [id | state.granted],
            else: state.granted

        close(%{state | granted: granted}, n, "resolved")

      _ ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :expire, [n]}) do
    if match?(%{^n => %{limited: true}}, state.open), do: close(state, n, "expired"), else: state
  end

  # An MC before time limits did not know them.
  def next_state(state, _result, {:call, _, :upgrade, [:earlier]}),
    do: %{state | open: Map.new(state.open, fn {n, open} -> {n, %{open | limited: false}} end)}

  def next_state(state, _result, {:call, _, :upgrade, [:current]}), do: state

  def next_state(state, _result, {:call, _, :start_change, [n]}),
    do: put_in(state.files[n], shown(n, :running))

  def next_state(state, _result, {:call, _, :end_change, [n, how]}),
    do: put_in(state.files[n], shown(n, how))

  def next_state(state, _result, {:call, _, :stop, []}) do
    files =
      Map.new(state.files, fn
        {n, %{status: "running"} = file} -> {n, %{file | status: "interrupted"}}
        ended -> ended
      end)

    %{state | files: files, stopped: true}
  end

  # What file change `n` shows once it ended `how`. The counts are of the hunk `patch/2`
  # writes, one line for another.
  defp shown(n, how) do
    {status, diff, output, failure} =
      case how do
        :running -> {"running", nil, nil, nil}
        :patched -> {"completed", patch(n, how), said(n), nil}
        :said -> {"completed", patch(n, how), nil, nil}
        :refused -> {"failed", nil, nil, said(n)}
        _ -> {"completed", nil, said(n), nil}
      end

    counts = if diff, do: {1, 1}, else: {nil, nil}
    header = "diff --git a/#{path(n)} b/#{path(n)}\n--- a/#{path(n)}\n+++ b/#{path(n)}\n"

    %{
      status: status,
      path: path(n),
      diff: diff && header <> diff,
      counts: counts,
      output: output,
      failure: failure
    }
  end

  defp path(n), do: "src/f#{n}.txt"
  defp said(n), do: "About change #{n}."

  defp patch(n, :short), do: "@@ -#{n},2 +#{n},2 @@\n-old #{n}\n+new #{n}\n"
  defp patch(n, :stray), do: patch(n, :patched) <> "+stray #{n}\n"
  defp patch(n, _how), do: "@@ -#{n} +#{n} @@\n-old #{n}\n+new #{n}\n"

  defp close(state, n, status),
    do: %{state | open: Map.delete(state.open, n), dialogs: Map.put(state.dialogs, n, status)}

  def postcondition(state, {:call, _, fun, args} = call, seen) do
    expected = next_state(state, seen, call)

    seen.dialogs == expected.dialogs and seen.files == expected.files and
      (fun != :answer or seen.answered == Map.has_key?(state.open, hd(args)))
  end

  # --- commands -------------------------------------------------------------------

  def ask(n, call, limit) do
    {title, message} = dialog(call)
    request = %{"id" => "ui-#{n}", "method" => "confirm", "title" => title, "message" => message}
    request = if limit, do: Map.put(request, "timeout", limit), else: request
    notify("extension_ui_request", request)
    snapshot()
  end

  def answer(n, decision) do
    answered = ThreadRuntime.respond(@tid, request_id(n), %{"decision" => decision})
    Map.put(snapshot(), :answered, answered == :ok)
  end

  # The dialog's time limit passes, if the runtime knows of one; and one it does not
  # have is not taken for it.
  def expire(n) do
    id = request_id(n)
    at = :sys.get_state(runtime()).expiries[id]
    send(runtime(), {:dialog_expired, id, (at || 0) + 1})
    if at, do: send(runtime(), {:dialog_expired, id, at})
    snapshot()
  end

  def upgrade(from) do
    if from == :earlier, do: :sys.replace_state(runtime(), &Map.delete(&1, :expiries))
    :ok = :sys.suspend(runtime())
    :ok = :sys.change_code(runtime(), ThreadRuntime, nil, nil)
    :ok = :sys.resume(runtime())
    snapshot()
  end

  # Pi starts file change `n`.
  def start_change(n) do
    notify("tool_execution_start", change(n))
    snapshot()
  end

  # Pi ends file change `n`, whose start it may not have told.
  def end_change(n, how) do
    text = if how == :said, do: patch(n, how), else: said(n)
    result = %{"content" => [%{"type" => "text", "text" => text}]}

    result =
      if how in [:plain, :said],
        do: result,
        else: Map.put(result, "details", %{"patch" => patch(n, how)})

    ended = Map.merge(change(n), %{"isError" => how == :refused, "result" => result})
    notify("tool_execution_end", ended)
    snapshot()
  end

  # The user stops the turn, which Pi then ends.
  def stop do
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    await(fn -> match?([%{"status" => "interrupted"}], StreamState.list(current(), "run")) end)
    snapshot()
  end

  # Pi's edit and its write, by turns.
  defp change(n) do
    %{
      "toolCallId" => "change-#{n}",
      "toolName" => if(rem(n, 2) == 0, do: "write", else: "edit"),
      "args" => %{"path" => path(n)}
    }
  end

  defp notify(type, event) do
    %{conn: conn} = :sys.get_state(runtime())
    send(runtime(), {:json_rpc, conn, {:notification, type, event}})
  end

  defp dialog({:dialog, dialog}), do: dialog

  defp dialog({:tool, tool, {position, length}}) do
    %{"title" => title, "message" => message} =
      PiExtension.asks(tool, %{"command" => text(position, length)})

    {title, message}
  end

  defp dialog({:earlier, tool, {position, length}}) do
    text = ~s({\n  "command": "#{text(position, length)}"\n})
    {"Allow #{tool}?", String.slice(text, 0, 4_000)}
  end

  # --- the runtime ------------------------------------------------------------------

  # Each dialog's status and what each file change shows, by number, once the runtime handled all it was sent.
  defp snapshot do
    :sys.get_state(runtime())

    dialogs =
      for request <- StreamState.list(current(), "runtime-request"), into: %{} do
        [_, n] = String.split(request["id"], ":ui:ui-")
        {String.to_integer(n), request["status"]}
      end

    files =
      for %{"type" => "file_change"} = item <- StreamState.list(current(), "turn-item"),
          into: %{} do
        [_, n] = String.split(item["nativeItemRef"]["nativeId"], ":tool:change-")

        {String.to_integer(n),
         %{
           status: item["status"],
           path: item["fileName"],
           diff: item["diffStr"],
           counts: {item["additions"], item["deletions"]},
           output: item["output"],
           failure: item["failure"]
         }}
      end

    %{dialogs: dialogs, files: files}
  end

  defp request_id(n) do
    [%{"id" => run}] = StreamState.list(current(), "run")
    "runtime-request:pi:#{run}:ui:ui-#{n}"
  end

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Pi.Registry, @tid)
    pid
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  # Until `fun` holds, rechecked on each change to the thread's stream.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if !fun.() do
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
    end
  end
end
