defmodule HalC2.AntigravityLevelsPropTest do
  @moduledoc """
  Turns of one Antigravity thread, each on a model and perhaps a thinking level picked for it
  (`HalC2.Acp.ThreadRuntime`), with the agent's process closed between some of them.
  Antigravity puts a model on its own default when a session goes to it. In any order:

  - a turn whose level its model offers runs on that model at that level;
  - one for which no level was picked runs on its model, at the level the session was left at
    there, or the model's own once the session came from another model or is new;
  - one whose level its model does not offer fails, and its prompt is never sent.

  The scripted fake (`test/support/fake_acp_scripted.py`) says what it was asked for, in order.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "antigravity-levels-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  # A model's levels, its own default first.
  @levels %{"pro" => ~w(high low), "flash" => ~w(medium low high), "opus" => ~w(low max)}

  property "a turn runs on its model at the level picked there, and never at one it lacks",
    numtests: HalC2.Prop.numtests(15),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("antigravity")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model: `on` the model the session is on (nil before it opens), `at` its level there ----

  def initial_state, do: %{turns: 0, on: nil, at: nil}

  def command(state) do
    frequency([
      {6, {:call, __MODULE__, :turn, [state.turns, pick()]}},
      {1, {:call, __MODULE__, :close, []}}
    ])
  end

  defp pick do
    let model <- oneof(Map.keys(@levels)),
        do: {model, oneof([nil, "low", "medium", "high", "max"])}
  end

  def precondition(state, {:call, _, :turn, [n, _]}), do: n == state.turns
  def precondition(state, {:call, _, :close, []}), do: state.on != nil

  def next_state(state, _result, {:call, _, :close, []}), do: %{state | on: nil, at: nil}

  def next_state(state, _result, {:call, _, :turn, [_, {model, level}]}) do
    here = if state.on == model, do: state.at, else: hd(@levels[model])
    at = if level in @levels[model], do: level, else: here
    %{state | turns: state.turns + 1, on: model, at: at}
  end

  def postcondition(_state, {:call, _, :close, []}, _result), do: true

  def postcondition(state, {:call, _, :turn, [_, {model, level}]} = call, result) do
    if level in [nil | @levels[model]],
      do: result == {"completed", {model, next_state(state, nil, call).at}},
      else: result == {"failed", nil}
  end

  # --- commands ---------------------------------------------------------------------------

  # How the turn ended, and the model and level the session was on as its prompt came.
  def turn(n, pick) do
    before = length(log())

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "work",
        "attachments" => [],
        "modelSelection" => select(pick),
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    status =
      await(fn state ->
        run = Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == "m#{n}"))
        if run["status"] in ~w(completed failed interrupted), do: run["status"]
      end)

    prompted? = Enum.any?(Enum.drop(log(), before), &(&1 == :prompt))
    {status, if(prompted?, do: session())}
  end

  def close do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    :ok = GenServer.call(pid, :close)
  end

  # What the agent's session is on by what it was asked for, up to the last prompt.
  defp session do
    log()
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 != :prompt))
    |> Enum.reverse()
    |> Enum.reduce({nil, nil}, fn
      :opened, _ -> {"pro", hd(@levels["pro"])}
      {"model", model}, _ -> {model, hd(@levels[model])}
      {"thinking_level", level}, {model, _} -> {model, level}
      _, on -> on
    end)
  end

  defp log do
    for line <- File.stream!(Process.get(:log), [:read_ahead]) |> read(),
        %{"recv" => %{"method" => method, "params" => params}} <- [JSON.decode!(line)],
        method in ~w(session/new session/resume session/load session/set_config_option session/prompt) do
      case method do
        "session/prompt" -> :prompt
        "session/set_config_option" -> {params["configId"], params["value"]}
        _ -> :opened
      end
    end
  end

  defp read(stream), do: if(File.exists?(Process.get(:log)), do: stream, else: [])

  defp await(find) do
    find.(HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        HalC2.Test.Wait.ms() -> raise "the turn got no further"
      end
  end

  # --- the real side ----------------------------------------------------------------------

  defp select({model, nil}), do: %{"instanceId" => "antigravity", "model" => model}

  defp select({model, level}),
    do: Map.put(select({model, nil}), "options", [%{"id" => "thinking_level", "value" => level}])

  defp model_option do
    %{
      "id" => "model",
      "category" => "model",
      "currentValue" => "pro",
      "options" => for({id, _} <- @levels, do: %{"value" => id, "name" => id})
    }
  end

  defp option(model) do
    %{
      "id" => "thinking_level",
      "category" => "thought_level",
      "type" => "select",
      "currentValue" => hd(@levels[model]),
      "options" => for(level <- @levels[model], do: %{"value" => level, "name" => level})
    }
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("antigravity-levels")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    {:ok, _} = Application.ensure_all_started(:erlexec)

    fake = Path.join(home, "fake")
    Process.put(:log, Path.join(fake, "log.jsonl"))
    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{
        "googleAuth" => true,
        "configOptions" => [model_option(), option("pro")],
        "modelOptions" => Map.new(@levels, fn {model, _} -> {model, [option(model)]} end),
        "turns" => [%{"match" => "", "steps" => [%{"text" => "Done."}]}]
      })
    )

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    registries =
      for name <- [
            HalC2.Codex.Registry,
            HalC2.Claude.Registry,
            HalC2.Acp.Registry,
            HalC2.Pi.Registry
          ],
          do: Supervisor.child_spec({Registry, keys: :unique, name: name}, id: name)

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        HalC2.Orchestration.TurnWatch,
        HalC2.Mcp
      ] ++
        registries ++
        [
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Settings,
          HalC2.Acp.UrlAuth
        ]
    )

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity levels",
        "modelSelection" => select({"pro", nil}),
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end
