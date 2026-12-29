defmodule HalC2.Test.AcpScript do
  @moduledoc """
  Turns of the registry agent "acme" that do what a test lists: the `script [...]` prompt of
  `test/support/fake_acme_agent.py`, whose steps this builds. `run/3` plays one as a turn of
  the thread "Acme" and gives what the MC answered each named step, `%{"result" => _, "error"
  => _, "at" => seconds}`. An answer keeps its name in later turns, and a step's `"$name"` is
  the terminal the step `name` made.
  """

  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc.World

  @title "Acme"

  @doc "The registry instance \"acme\" run as the fake agent, once; `mode` is its threads'."
  def acme(ctx, mode \\ nil) do
    ctx =
      cond do
        ctx[:scripted] -> ctx
        # A step of `acp_registry_steps.exs` set it up.
        ctx[:auth_instance] == "acme" -> scripted(ctx)
        true -> ctx |> Acp.publish() |> Acp.run_as("acme", "acme") |> instance() |> scripted()
      end

    if mode, do: Map.put(ctx, :mode, mode), else: ctx
  end

  @doc "The instance \"acme\" as the registry agent `agent`, run as the scripted fake."
  def registry_agent(ctx, agent, mode \\ "full-access") do
    ctx =
      if Map.has_key?(ctx.clients, "ops"),
        do: ctx,
        else: World.put_client(ctx, "ops", HalC2.Test.Mc.connect(ctx.mc))

    ctx = Acp.serve_registry(ctx)
    ctx = Acp.publish(ctx, [Acp.acme_agent(ctx), Acp.acme_agent(ctx, id: agent)])
    Acp.run_as(ctx, "acme", "acme")
    Acp.add_registry_instance("acme", agent)
    HalC2.Test.Mc.ensure(HalC2.Orchestration.CommandTail)
    Map.merge(ctx, %{scripted: true, mode: mode})
  end

  defp instance(ctx) do
    Acp.add_registry_instance("acme", "acme")
    ctx
  end

  defp scripted(ctx) do
    HalC2.Test.Mc.ensure(HalC2.Orchestration.CommandTail)
    ctx |> Map.put(:scripted, true) |> Map.put_new(:mode, "full-access")
  end

  @doc "The agent's threads only plan, so it may read and nothing more."
  def planning(ctx), do: ctx |> acme() |> Map.put(:interaction, "plan")

  # --- steps -------------------------------------------------------------------------

  @doc "A client request; `on: true` goes on without its answer."
  def ask(name, method, params, opts \\ []),
    do: Map.merge(%{"ask" => method, "as" => name, "params" => params}, flags(opts))

  @doc "Asks for a terminal that runs `script` in `sh`."
  def create(name, script, fields \\ %{}) do
    ask(
      name,
      "terminal/create",
      Map.merge(%{"command" => "sh", "args" => ["-c", script]}, fields)
    )
  end

  @doc "One of the calls on the terminal the step `terminal` made: output, kill, release, ..."
  def on(name, call, terminal, opts \\ []),
    do: ask(name, "terminal/#{call}", %{"terminalId" => "$#{terminal}"}, opts)

  def write(name, path, content \\ "written\n"),
    do: ask(name, "fs/write_text_file", %{"path" => path, "content" => content})

  @options [
    %{"optionId" => "once", "name" => "Allow", "kind" => "allow_once"},
    %{"optionId" => "always", "name" => "Always allow", "kind" => "allow_always"},
    %{"optionId" => "no", "name" => "Deny", "kind" => "reject_once"}
  ]

  @doc "Announces a tool call and asks permission for it; `bare: true` by its id alone."
  def permit(name, call, opts \\ []) do
    {options, opts} = Keyword.pop(opts, :options, @options)
    Map.merge(%{"permit" => call, "as" => name, "options" => options}, flags(opts))
  end

  def update(fields), do: %{"update" => fields}

  @doc "A tool call that shows the terminal the step `terminal` made."
  def show(call, terminal, fields \\ %{}) do
    update(
      Map.merge(
        %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => call,
          "title" => "Run it",
          "kind" => "execute",
          "status" => "in_progress",
          "rawInput" => %{"command" => call},
          "content" => [%{"type" => "terminal", "terminalId" => "$#{terminal}"}]
        },
        fields
      )
    )
  end

  def status(call, status),
    do: update(%{"sessionUpdate" => "tool_call_update", "toolCallId" => call, "status" => status})

  defp flags(opts), do: Map.new(opts, fn {key, value} -> {to_string(key), value} end)

  @doc "A pipe a command and the agent meet at: the steps `hear` and `tell`."
  def pipe(ctx, name) do
    path = Path.join(Acp.dir(ctx), name)
    {_, 0} = System.cmd("mkfifo", [path])
    path
  end

  # --- turns -------------------------------------------------------------------------

  def thread(ctx), do: ctx.threads[@title]

  @doc "Sends the script as the thread's next message, and does not wait for its turn."
  def start(ctx, steps) do
    text = "script " <> JSON.encode!(steps)

    ctx =
      if Map.has_key?(ctx.threads, @title),
        do: Acp.follow_up(ctx, @title, text),
        else:
          Acp.launch(ctx, @title, "acme", text, mode: ctx.mode, interaction: ctx[:interaction])

    Map.merge(ctx, %{turns: Map.get(ctx, :turns, 0) + 1, current_thread: @title})
  end

  @doc "As `run/3`, but the turn goes on once the script is done, until `interrupt/1`."
  def hold(ctx, steps) do
    before = length(held(items(ctx)))
    ctx = start(ctx, steps ++ [%{"hold" => true}])

    Acp.await_stream(thread(ctx), fn state ->
      length(held(StreamState.list(state, "turn-item"))) > before
    end)

    Map.put(ctx, :answers, told(ctx))
  end

  defp held(items), do: Enum.filter(items, &(&1["input"] == "held"))

  @doc "The user stops the turn `hold/2` left open; its last run."
  def interrupt(ctx) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx),
        "runId" => List.last(Acp.runs(thread(ctx)))["id"]
      })

    List.last(Acp.await_runs(thread(ctx), ctx.turns))
  end

  @doc """
  Plays the script as a turn. `answers` are the user's, in order, to the approvals the turn
  puts to them, which must be exactly those; `:accept`, alone or as the list's tail, accepts whatever
  else it asks. The context gets `:answers` by step, and `:approvals`, the turn's approvals as the thread had them.
  """
  def run(ctx, steps, answers \\ []) do
    before = Enum.map(approvals(ctx), & &1["id"])
    ctx = start(ctx, steps)
    answer(ctx, answers)
    assert List.last(Acp.runs(thread(ctx)))["status"] == "completed"
    asked = Enum.reject(approvals(ctx), &(&1["id"] in before))
    Map.merge(ctx, %{answers: told(ctx), approvals: asked})
  end

  @doc "Gives the user's answers to the turn that runs, until it is over."
  def answer(ctx, answers) do
    pending =
      Acp.await_stream(thread(ctx), fn state ->
        runs = StreamState.list(state, "run")

        cond do
          request = pending(state) -> request
          length(runs) == ctx.turns and Enum.all?(runs, & &1["completedAt"]) -> :over
          true -> nil
        end
      end)

    case {pending, answers} do
      {:over, answers} when answers in [[], :accept] ->
        ctx

      {:over, unasked} ->
        flunk("the user was not asked for #{inspect(unasked)}")

      {_request, []} ->
        flunk("the user was asked: #{inspect(List.last(approvals(ctx)))}")

      {request, :accept} ->
        respond(request, ctx, "accept")
        answer(ctx, :accept)

      {request, [decision | answers]} ->
        respond(request, ctx, decision)
        answer(ctx, answers)
    end
  end

  defp pending(state),
    do: Enum.find(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))

  @doc "What the client answered the scripts of the turns so far, by step."
  def told(ctx) do
    scripts =
      for %{"event" => "script", "answers" => answers} <- Acp.log(ctx, "acme"), do: answers

    List.last(scripts) || flunk("the script did not end")
  end

  @doc "Waits until the thread waits on the user; the turn's last approval."
  def await_approval(ctx) do
    Acp.await_stream(thread(ctx), &pending/1)
    List.last(approvals(ctx))
  end

  defp respond(request, ctx, decision) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => thread(ctx),
        "requestId" => request["id"],
        "decision" => decision
      })
  end

  defp approvals(ctx), do: Enum.filter(items(ctx), &(&1["type"] == "approval_request"))

  @doc "The turn items of the thread, none before its first turn."
  def items(ctx) do
    if thread(ctx),
      do: ctx |> thread() |> Acp.stream() |> StreamState.list("turn-item"),
      else: []
  end

  @doc "The thread's item for the command a tool call shows (`show/3`)."
  def command(ctx, call),
    do: Enum.find(items(ctx), &(&1["type"] == "command_execution" and &1["input"] == call))

  @doc "What a step was given, or fails with what it was refused with."
  def result(ctx, name) do
    assert %{"error" => nil, "result" => result} = ctx.answers[name]
    result
  end

  def error(ctx, name) do
    assert %{"result" => nil, "error" => error} = ctx.answers[name]
    error
  end

  @doc "The folder of the thread's project."
  def root(ctx), do: World.project(ctx).root
end
