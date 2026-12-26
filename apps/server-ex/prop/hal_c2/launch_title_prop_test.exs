defmodule HalC2.LaunchTitlePropTest do
  @moduledoc """
  A state machine over the titles of threads launched empty
  (`HalC2.Orchestration.launch_thread/1` with no first message), as an agent's
  `hal_c2_thread_launch` does, then sent messages (some of them again) and renamed,
  sometimes while the message's title is being generated.

  The model is each thread's creator, title and whether it has a user message. The
  first user message on a thread an agent launched with a title of its own keeps that
  title and has it refined by the title model, which is given it as the previous
  title; no other message, and no thread a user launched or an agent left as "New
  thread", asks the title model anything. A rename made while that title is generated
  wins over it (hal-c2#3132). Once the thread's effects drain, no title is
  left marked in flight.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @threads ~w(t1 t2)
  @titles ["Retry webhook deliveries", "New thread", "Fix the parser"]
  @refined "Refined title"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "an agent's launch title is kept and refined by the first message only",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("launch-title")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
            HalC2.Prop.put_env(:text_codex_command, text_model(home))
            # No login here, whatever this machine has: a run that cannot list its MCP
            # servers falls back to copying one, and must fail the property.
            HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
            Process.put({__MODULE__, :log}, Path.join(home, "text-calls.jsonl"))

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch,
              HalC2.Orchestration.Effects,
              {Registry, keys: :unique, name: HalC2.Codex.Registry},
              {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
            ])

            {:ok, _} =
              HalC2.Projects.mutate(%{
                "type" => "project.create",
                "projectId" => "demo",
                "title" => "demo",
                "workspaceRoot" => work
              })

            HalC2.Streams.flush_shell("demo")
            :sys.get_state(HalC2.Shell)

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # threads: tid => %{by: "agent" | "user", title: _, messaged: boolean};
  # calls: how many times the title model has been asked.
  def initial_state, do: %{threads: %{}, calls: 0}

  def command(%{threads: threads}) when threads == %{},
    do: {:call, __MODULE__, :launch, [oneof(@threads), oneof(~w(agent user)), title()]}

  def command(_state) do
    frequency([
      {2, {:call, __MODULE__, :launch, [oneof(@threads), oneof(~w(agent user)), title()]}},
      {5, {:call, __MODULE__, :send, [oneof(@threads), oneof(~w(m1 m2))]}},
      {2, {:call, __MODULE__, :rename, [oneof(@threads), title()]}},
      {2, {:call, __MODULE__, :send_renaming, [oneof(@threads), oneof(~w(m1 m2)), title()]}}
    ])
  end

  defp title, do: oneof(@titles)

  def precondition(state, {:call, _, :launch, [tid, _, _]}),
    do: not Map.has_key?(state.threads, tid)

  def precondition(state, {:call, _, _, [tid | _]}), do: Map.has_key?(state.threads, tid)

  def next_state(state, _result, {:call, _, :launch, [tid, by, title]}),
    do: put_in(state, [:threads, tid], %{by: by, title: title, messaged: false})

  def next_state(state, _result, {:call, _, :send, [tid, _mid]}) do
    thread = state.threads[tid]

    if titles?(thread) do
      thread = %{thread | title: @refined, messaged: true}
      %{state | threads: Map.put(state.threads, tid, thread), calls: state.calls + 1}
    else
      put_in(state, [:threads, tid, :messaged], true)
    end
  end

  def next_state(state, _result, {:call, _, :rename, [tid, title]}),
    do: put_in(state, [:threads, tid, :title], title)

  # The title model is still asked; the rename made meanwhile is the title.
  def next_state(state, result, {:call, m, :send_renaming, [tid, mid, title]}) do
    state
    |> next_state(result, {:call, m, :send, [tid, mid]})
    |> put_in([:threads, tid, :title], title)
  end

  # Whether the next user message on `thread` asks the title model.
  defp titles?(thread),
    do: thread.by == "agent" and thread.title != "New thread" and not thread.messaged

  def postcondition(state, {:call, _, :send, [tid, _]} = call, seen) do
    thread = state.threads[tid]

    if titles?(thread) do
      asked = "The previous title was #{JSON.encode!(thread.title)}."
      ok? = match?({:ok, _}, seen.reply) and String.contains?(seen.prompt || "", asked)
      check(call, ok?, seen, @refined, state.calls + 1)
    else
      check(call, match?({:ok, _}, seen.reply), seen, thread.title, state.calls)
    end
  end

  def postcondition(state, {:call, _, :launch, [_, _, title]} = call, seen),
    do: check(call, match?({:ok, _}, seen.reply), seen, title, state.calls)

  def postcondition(state, {:call, _, :rename, [_, title]} = call, seen),
    do: check(call, match?({:ok, _}, seen.reply), seen, title, state.calls)

  def postcondition(state, {:call, _, :send_renaming, [tid, _, title]} = call, seen) do
    calls = if titles?(state.threads[tid]), do: state.calls + 1, else: state.calls
    check(call, match?({:ok, _}, seen.reply), seen, title, calls)
  end

  # The thread holds `title`, none is in flight, and the title model has been asked
  # `calls` times.
  defp check(call, ok?, seen, title, calls) do
    ok? = ok? and seen.title == title and seen.regenerating == nil and seen.calls == calls

    unless ok?,
      do: IO.puts("#{inspect(call)}: want #{inspect({title, calls})}, saw #{inspect(seen)}")

    ok?
  end

  # --- the real thing -------------------------------------------------------------

  def launch(tid, by, title) do
    reply =
      HalC2.Orchestration.launch_thread(%{
        "commandId" => "launch-#{tid}",
        "threadId" => tid,
        "projectId" => "demo",
        "title" => title,
        "createdBy" => by,
        "creationSource" => if(by == "agent", do: "mcp", else: "web"),
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"}
      })

    seen(tid, reply)
  end

  # Sends message `mid` to `tid`; a second send of it is a retry of the same command.
  def send(tid, mid), do: seen(tid, send_message(tid, mid))

  defp send_message(tid, mid) do
    HalC2.Orchestration.dispatch(%{
      "type" => "message.dispatch",
      "commandId" => "cmd-#{tid}-#{mid}",
      "threadId" => tid,
      "messageId" => "msg-#{tid}-#{mid}",
      "text" => "work on #{mid}",
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => "start_immediately"},
      "createdBy" => "user",
      "creationSource" => "web"
    })
  end

  def rename(tid, title), do: seen(tid, renamed(tid, title))

  # Sends message `mid` to `tid` and renames it to `title` while the title the message
  # asked for, if any, is being generated.
  def send_renaming(tid, mid, title) do
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold, [self()]})

    try do
      sent = send_message(tid, mid)

      # A title the message marked in flight is held before it is generated.
      thread = StreamState.get(HalC2.Streams.state(tid), "thread")[tid] || %{}

      held =
        if thread["titleRegeneration"] do
          receive do
            {:title_held, pid} -> pid
          after
            30_000 -> nil
          end
        end

      renamed = renamed(tid, title)
      if held, do: Kernel.send(held, :release)

      reply = if match?({:ok, _}, sent), do: renamed, else: sent
      seen(tid, reply)
    after
      Application.delete_env(:hal_c2, :effects_hook)
    end
  end

  # Holds a title effect before it runs until it is sent `:release`, or a minute passes.
  def hold(test, :execute, %{"type" => "thread-title.generate"}) do
    Kernel.send(test, {:title_held, self()})

    receive do
      :release -> :ok
    after
      60_000 -> :ok
    end
  end

  def hold(_test, _stage, _record), do: :ok

  defp renamed(tid, title) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.metadata.update",
      "commandId" => "rename-#{System.unique_integer([:positive])}",
      "threadId" => tid,
      "title" => title
    })
  end

  # Once `tid`'s effects have run: the reply, the thread's title and title in flight,
  # how many times the title model was asked, and the last thing it was asked.
  defp seen(tid, reply) do
    drained = HalC2.Orchestration.Effects.drain(tid, 30_000)
    thread = StreamState.get(HalC2.Streams.state(tid), "thread")[tid] || %{}
    calls = text_calls()

    %{
      reply: if(drained == :ok, do: reply, else: {:error, {:not_drained, drained}}),
      title: thread["title"],
      regenerating: thread["titleRegeneration"],
      calls: length(calls),
      prompt: List.last(calls)
    }
  end

  defp text_calls do
    case File.read(Process.get({__MODULE__, :log})) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!(&1)["prompt"])

      {:error, :enoent} ->
        []
    end
  end

  # A Codex CLI for text generation that logs each prompt and answers `@refined`.
  defp text_model(home) do
    script = Path.join(home, "text-codex")
    log = Path.join(home, "text-calls.jsonl")

    File.write!(script, """
    #!/usr/bin/env python3
    import json, sys
    args = sys.argv[1:]
    # Config overrides may come first, as an untrusted project's do.
    if args[-3:] == ["mcp", "list", "--json"]:
        print("[]")
        sys.exit(0)
    prompt = sys.stdin.read()
    with open(#{inspect(log)}, "a") as f:
        f.write(json.dumps({"prompt": prompt}) + "\\n")
    with open(args[args.index("--output-last-message") + 1], "w") as f:
        f.write(json.dumps({"title": #{inspect(@refined)}, "needsRefinement": False}))
    """)

    File.chmod!(script, 0o755)
    script
  end
end
