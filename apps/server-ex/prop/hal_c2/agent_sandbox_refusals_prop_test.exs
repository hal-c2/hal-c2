defmodule HalC2.AgentSandboxRefusalsPropTest do
  @moduledoc """
  The hosts the agent sandbox refuses a thread's agent (`HalC2.AgentSandbox.Refusals`,
  #1997) as a state machine: the thread's turns start, the proxy refuses hosts in them
  (again and again, as a looping agent makes it), and the user allows hosts from their
  notices.

  After every step:

  - the thread shows one notice per turn and host refused in it, however often it was
    refused, and none before its first turn;
  - an IP literal's notice has no Allow: the allowed hosts cannot hold it;
  - a host allowed is in the project's allowed hosts once, after the environment's, and
    every notice of it in the thread is marked allowed (a later turn refused it in a
    session started before is a new notice, not yet allowed).
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.Refusals
  alias HalC2.{Orchestration, Settings, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "thread-refusals"
  # The host as the proxy sees it, and as the notice and the allowed hosts hold it.
  @hosts %{
    a: {"a.test", 443, "a.test"},
    loud: {"A.Test.", 443, "a.test"},
    port: {"b.test", 8443, "b.test:8443"},
    ip: {"::1", 8080, "::1:8080"}
  }

  property "a refused host shows once per turn, and Allow lets it through from then on",
    numtests: HalC2.Prop.numtests(30) do
    forall cmds <- commands(__MODULE__) do
      {history, state, result} =
        try do
          begin_case()
          run_commands(__MODULE__, cmds)
        after
          HalC2.Prop.stop_services()
        end

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `turn`: how many turns the thread has started; `notices`: {turn, entry} shown =>
  # whether marked allowed; `allowed`: the entries in the project's allowed hosts.

  def initial_state, do: %{turn: 0, notices: %{}, allowed: []}

  def command(state) do
    frequency(
      [
        {1, {:call, __MODULE__, :start_turn, [state.turn + 1]}},
        {4, {:call, __MODULE__, :refuse, [oneof(Map.keys(@hosts))]}}
      ] ++
        if(state.notices == %{},
          do: [],
          else: [{2, {:call, __MODULE__, :allow, [oneof(entries(state))]}}]
        )
    )
  end

  def precondition(state, {:call, _, :allow, [entry]}), do: entry in entries(state)
  def precondition(state, {:call, _, :start_turn, [turn]}), do: turn == state.turn + 1
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :start_turn, [turn]}), do: %{state | turn: turn}

  def next_state(%{turn: 0} = state, _result, {:call, _, :refuse, _}), do: state

  def next_state(state, _result, {:call, _, :refuse, [key]}) do
    {_, _, entry} = @hosts[key]
    %{state | notices: Map.put_new(state.notices, {state.turn, entry}, false)}
  end

  def next_state(state, _result, {:call, _, :allow, [entry]}) do
    if allowable?(entry) do
      notices = Map.new(state.notices, fn {{_, e} = k, v} -> {k, v or e == entry} end)
      allowed = if entry in state.allowed, do: state.allowed, else: state.allowed ++ [entry]
      %{state | notices: notices, allowed: allowed}
    else
      state
    end
  end

  def postcondition(state, {:call, _, :allow, [entry]}, result) do
    after_state = next_state(state, result, {:call, __MODULE__, :allow, [entry]})

    if allowable?(entry),
      do: match?({:ok, _}, result) and shows?(after_state),
      else: match?({:error, _}, result) and shows?(after_state)
  end

  def postcondition(state, call, :ok),
    do: shows?(next_state(state, :ok, call))

  def postcondition(_state, _call, _result), do: false

  # What the thread and the settings show is what the model holds.
  defp shows?(state) do
    notices = notices()

    shown =
      Map.new(notices, fn n ->
        {{turn_of(n["runId"]), n["sandboxHost"]}, n["allowed"] == true}
      end)

    Settings.for_project("shop")["agentSandboxAllowedHosts"] ==
      ["env.test" | state.allowed] and
      length(notices) == map_size(shown) and shown == state.notices and
      Enum.all?(notices, &(Map.has_key?(&1, "actions") == allowable?(&1["sandboxHost"])))
  end

  defp entries(state), do: state.notices |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
  defp allowable?(entry), do: entry != "::1:8080"
  defp turn_of("run-" <> n), do: String.to_integer(n)

  # -- The commands -----------------------------------------------------------------

  def start_turn(turn) do
    HalC2.Streams.transact(@thread, :thread, fn stream ->
      done =
        for %{"id" => id, "status" => "running"} <- StreamState.list(stream, "run"),
            change = Orchestration.upsert(stream, "run", id, &Map.put(&1, "status", "completed")),
            do: change

      run = %{
        "id" => "run-#{turn}",
        "threadId" => @thread,
        "status" => "running",
        "ordinal" => Orchestration.next_ordinal(stream)
      }

      {[Orchestration.create("run", run["id"], run) | done], :ok}
    end)
  end

  # The proxy refuses the host three times, as an agent retrying in a loop makes it.
  def refuse(key) do
    {host, port, _} = @hosts[key]
    for _ <- 1..3, do: :ok = Refusals.record(@thread, host, port)
    :ok
  end

  def allow(entry) do
    %{"id" => item_id} = Enum.find(notices(), &(&1["sandboxHost"] == entry))

    Orchestration.dispatch(%{
      "type" => "sandbox-host.allow",
      "threadId" => @thread,
      "itemId" => item_id
    })
  end

  defp notices do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))
    |> StreamState.list("turn-item")
    |> Enum.filter(&Map.has_key?(&1, "sandboxHost"))
  end

  # -- One case ---------------------------------------------------------------------

  defp begin_case do
    home = HalC2.Prop.scratch_home("agent-sandbox-refusals")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      Settings
    ])

    {:ok, _} = Settings.update(&Map.put(&1, "agentSandboxAllowedHosts", ["env.test"]))

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "shop",
        "title" => "Sandboxed",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => home
      })
  end
end
