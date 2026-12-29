defmodule HalC2.TitleGenerationPropTest do
  @moduledoc """
  A state machine over threads whose titles are being generated: launched asking for
  a title, asked to regenerate it, renamed, and their title generations let finish
  (with a title, a blank answer or failing) one at a time, in the order they were asked
  for.

  The model is each thread's title, the request its in-flight mark names, the request
  whose title could not be made, and the requests still generating. A generation lands
  its title, or clears the mark and says it failed, only while its request is still the
  mark's: a rename (hal-c2#3132) or a newer request made meanwhile wins. A title kept
  because the writer chose it again did not fail, and the next title or request for one
  takes back what failed before it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @threads ~w(t1 t2)
  @renames ["Mine", "Parser work"]
  @answers ["Generated", " ", "fail"]
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a generated title lands only while its request is still in flight",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("title-generation")
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
            Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
            HalC2.Prop.put_env(:text_codex_command, text_model(home))
            # No login here, whatever this machine has: a run that cannot list its MCP
            # servers falls back to copying one, and must fail the property.
            HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
            HalC2.Prop.put_env(:effect_retry_ms, 0)
            HalC2.Prop.put_env(:effects_hook, {__MODULE__, :hold, [self()]})
            Process.put({__MODULE__, :answer}, Path.join(home, "answer"))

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

            # Titles are written in the project's folder from the first one on.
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

  # threads: tid => %{title: _, mark: request | nil, failed: request | nil,
  # generating: [request]};
  # asked: the regenerations asked for, so each command id is new.
  def initial_state, do: %{threads: %{}, asked: []}

  def command(%{threads: threads}) when threads == %{},
    do: {:call, __MODULE__, :launch, [oneof(@threads)]}

  def command(state) do
    # Threads with a generation to finish, and whether another waits behind it.
    finishing =
      for {tid, %{generating: [_ | rest]}} <- state.threads, do: {tid, rest != []}

    frequency(
      [
        {1, {:call, __MODULE__, :launch, [oneof(@threads)]}},
        {3, {:call, __MODULE__, :regenerate, [oneof(@threads), "regen-#{length(state.asked)}"]}},
        {3, {:call, __MODULE__, :rename, [oneof(@threads), oneof(@renames)]}}
      ] ++
        if(finishing == [],
          do: [],
          else: [
            {4,
             let [{tid, more} <- elements(finishing), answer <- elements(@answers)] do
               {:call, __MODULE__, :finish, [tid, more, answer]}
             end}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :launch, [tid]}), do: not Map.has_key?(state.threads, tid)

  def precondition(state, {:call, _, :regenerate, [tid, request]}),
    do: Map.has_key?(state.threads, tid) and request not in state.asked

  def precondition(state, {:call, _, :finish, [tid, more, _]}) do
    case state.threads[tid] do
      %{generating: [_ | rest]} -> more == (rest != [])
      _ -> false
    end
  end

  def precondition(state, {:call, _, _, [tid | _]}), do: Map.has_key?(state.threads, tid)

  def next_state(state, _result, {:call, _, :launch, [tid]}) do
    request = "launch-#{tid}"

    put_in(state, [:threads, tid], %{
      title: "Launched",
      mark: request,
      failed: nil,
      generating: [request]
    })
  end

  def next_state(state, _result, {:call, _, :regenerate, [tid, request]}) do
    state
    |> update_in(
      [:threads, tid],
      &%{&1 | mark: request, failed: nil, generating: &1.generating ++ [request]}
    )
    |> Map.update!(:asked, &[request | &1])
  end

  def next_state(state, _result, {:call, _, :rename, [tid, title]}),
    do: update_in(state, [:threads, tid], &%{&1 | title: title, mark: nil, failed: nil})

  def next_state(state, _result, {:call, _, :finish, [tid, _more, answer]}),
    do: update_in(state, [:threads, tid], &finished(&1, answer))

  # The oldest generation ends; it counts only while its request is the mark's.
  defp finished(%{generating: [request | rest], mark: request} = thread, answer) do
    thread = %{thread | mark: nil, generating: rest}
    if answer in ["fail", " "], do: %{thread | failed: request}, else: %{thread | title: answer}
  end

  defp finished(%{generating: [_ | rest]} = thread, _answer), do: %{thread | generating: rest}

  def postcondition(state, {:call, _, _, [tid | _]} = call, seen) do
    want = next_state(state, nil, call).threads[tid]
    want = Map.take(want, [:title, :mark, :failed])
    ok? = seen.reply == :ok and Map.delete(seen, :reply) == want

    unless ok?,
      do: IO.puts("#{inspect(call)}: want #{inspect(want)}, saw #{inspect(seen)}")

    ok?
  end

  # --- the real thing -------------------------------------------------------------

  def launch(tid) do
    reply =
      HalC2.Orchestration.launch_thread(%{
        "commandId" => "launch-#{tid}",
        "threadId" => tid,
        "projectId" => "demo",
        "title" => "Launched",
        "generateTitle" => true,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"},
        "initialMessage" => %{
          "messageId" => "msg-#{tid}",
          "text" => "fix it",
          "attachments" => []
        }
      })

    seen(tid, with({:ok, _} <- reply, do: await_held(tid)))
  end

  def regenerate(tid, request) do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => request,
        "threadId" => tid,
        "regenerateTitle" => true
      })

    # Generations on a thread run one at a time: this one starts once those before end.
    held? = Process.get({__MODULE__, :held, tid}) != nil
    seen(tid, with({:ok, _} when not held? <- reply, do: await_held(tid)))
  end

  def rename(tid, title) do
    reply =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "rename-#{System.unique_integer([:positive])}",
        "threadId" => tid,
        "title" => title
      })

    seen(tid, reply)
  end

  # Lets the thread's oldest generation answer `answer` and waits for it to end: until
  # the `more` one behind it starts, or the thread's effects drain.
  def finish(tid, more, answer) do
    File.write!(Process.get({__MODULE__, :answer}), answer)
    send(Process.delete({__MODULE__, :held, tid}), :release)

    seen(
      tid,
      if(more, do: await_held(tid), else: HalC2.Orchestration.Effects.drain(tid, 30_000))
    )
  end

  # Holds the first try of each title generation until the test releases it, or a minute
  # passes.
  def hold(test, :execute, %{"type" => "thread-title.generate", "attempts" => 1} = record) do
    send(test, {:title_held, record["threadId"], self()})

    receive do
      :release -> :ok
    after
      60_000 -> :ok
    end
  end

  def hold(_test, _stage, _record), do: :ok

  defp await_held(tid) do
    receive do
      {:title_held, ^tid, pid} ->
        Process.put({__MODULE__, :held, tid}, pid)
        :ok
    after
      30_000 -> {:error, :not_held}
    end
  end

  defp seen(tid, reply) do
    thread = StreamState.get(HalC2.Streams.state(tid), "thread")[tid] || %{}

    %{
      reply: if(reply == :ok or match?({:ok, _}, reply), do: :ok, else: reply),
      title: thread["title"],
      mark: (thread["titleRegeneration"] || %{})["requestId"],
      failed: (thread["titleFailed"] || %{})["requestId"]
    }
  end

  # A Codex CLI for text generation that answers the title in `<home>/answer`, or
  # fails when it reads "fail".
  defp text_model(home) do
    script = Path.join(home, "text-codex")
    answer = Path.join(home, "answer")

    File.write!(script, """
    #!/usr/bin/env python3
    import json, sys
    args = sys.argv[1:]
    # Config overrides may come first, as an untrusted project's do.
    if args[-3:] == ["mcp", "list", "--json"]:
        print("[]")
        sys.exit(0)
    sys.stdin.read()
    answer = open(#{inspect(answer)}).read()
    if answer == "fail":
        sys.exit(1)
    with open(args[args.index("--output-last-message") + 1], "w") as f:
        f.write(json.dumps({"title": answer, "needsRefinement": False}))
    """)

    File.chmod!(script, 0o755)
    script
  end
end
