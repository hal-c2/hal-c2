defmodule HalC2.McpAccessPropTest do
  @moduledoc """
  `HalC2.Mcp.agent_access/1` and `for_agent/2` against a model of the settings: what a
  thread's agent may reach (the browser, which gates the whole server, and devices) is
  its project's override where it has one, else the environment's, read as the
  settings stand when the session is prepared, whatever was prepared before.

  No sidebar runs, so no thread has a row: that is how a new thread's first turn finds
  it, before the shell projects it. A thread its stream does not know yet follows the
  environment.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @projects %{"t-a" => "p-a", "t-b" => "p-b", "t-r" => "p-a", "t-o" => "p-b"}
  # Kept to the code-review plugin's tools: "t-r" by the `"tools"` mark, "t-o" by the
  # mark of a review launched before launches carried it.
  @kept ~w(t-r t-o)
  @keys %{"preview" => "enableAgentBrowserAccess", "device" => "enableAgentDeviceAccess"}

  property "a thread's agent reaches what its project allows",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("mcp-access")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Settings,
              HalC2.Mcp
            ])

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

  # --- the real thing --------------------------------------------------------------

  def launch(thread) do
    row = %{"id" => thread, "projectId" => @projects[thread]}

    row =
      case thread do
        "t-r" ->
          Map.put(row, "plugin", %{"id" => "code-review", "kind" => "review", "tools" => "plugin"})

        "t-o" ->
          Map.put(row, "plugin", %{"id" => "code-review", "kind" => "review"})

        _ ->
          row
      end

    {:ok, _} = HalC2.Streams.commit(thread, :thread, [{"thread", thread, %{"s" => row}}])

    :ok
  end

  # `value` nil drops the key, so the default applies.
  def set(scope, capability, value) do
    {settings, version} = HalC2.Settings.get()
    path = if scope == :env, do: [@keys[capability]], else: [scope, @keys[capability]]
    overrides = settings["projectSettingsOverrides"] || %{}

    settings =
      case {scope, value} do
        {:env, nil} ->
          Map.delete(settings, @keys[capability])

        {:env, value} ->
          Map.put(settings, @keys[capability], value)

        {_, nil} ->
          put_in(settings["projectSettingsOverrides"], drop(overrides, path))

        {_, value} ->
          put_in(settings["projectSettingsOverrides"], deep_put(overrides, path, value))
      end

    {:ok, _} = HalC2.Settings.put(settings, version)
    :ok
  end

  defp drop(overrides, [project, key]),
    do: Map.update(overrides, project, %{}, &Map.delete(&1, key))

  defp deep_put(overrides, [project, key], value),
    do: Map.update(overrides, project, %{key => value}, &Map.put(&1, key, value))

  def access(thread), do: HalC2.Mcp.agent_access(thread)

  # Which server the agent gets, and whether its credential is refused one of HAL-C2's
  # own tools.
  def prepare(thread, instance) do
    case HalC2.Mcp.for_agent(thread, instance) do
      nil -> :none
      %{report: true} = server -> {:plugin, refused?(server)}
      server -> {:hal_c2, refused?(server)}
    end
  end

  # A program an earlier MC started reattaches here with the credential that MC gave it:
  # every capability, and no plugin named. Whether it is refused one of HAL-C2's tools.
  def reattach(thread) do
    token = "old-#{System.unique_integer([:positive])}"

    caller = %{
      thread_id: thread,
      instance: "reattached",
      capabilities: MapSet.new(~w(preview device))
    }

    :ok = HalC2.Mcp.restore([{token, caller, 0}])
    refused?(%{authorization: "Bearer " <> token})
  end

  # The same while the thread's stream cannot be read: whether the credential was
  # refused outright then, and whether it is refused one of HAL-C2's tools once it can.
  def reattach_unread(thread) do
    token = "old-#{System.unique_integer([:positive])}"

    caller = %{
      thread_id: thread,
      instance: "reattached",
      capabilities: MapSet.new(~w(preview device))
    }

    HalC2.Prop.restart_service(HalC2.Streams, fn ->
      :ok = HalC2.Mcp.restore([{token, caller, 0}])
      send(self(), {:while_down, HalC2.Mcp.handle("Bearer " <> token, JSON.encode!(call()))})
    end)

    unavailable = receive do: ({:while_down, {status, _}} -> status == 503)
    {unavailable, refused?(%{authorization: "Bearer " <> token})}
  end

  # Preparing a session while the thread's stream cannot be read (the streams are down,
  # or only their supervisor, so no stream can start): whether it got a server, whether
  # a credential was minted for it, whether the session is kept meanwhile, and whether
  # it still is once the thread can be read. The session's instance is its own, so no
  # earlier command's credential answers for it.
  def prepare_unread(thread, instance, outage) do
    instance = "#{instance}-#{System.unique_integer([:positive])}"

    outage(outage, fn ->
      before = HalC2.Mcp.credentials(thread)
      server = HalC2.Mcp.for_agent(thread, instance)
      unminted = HalC2.Mcp.credentials(thread) == before
      send(self(), {:while_down, {server, unminted, HalC2.Mcp.prepared?(thread, instance)}})
    end)

    {server, unminted, kept} = receive do: ({:while_down, result} -> result)
    {server, unminted, kept, HalC2.Mcp.prepared?(thread, instance)}
  end

  defp outage(:streams, between), do: HalC2.Prop.restart_service(HalC2.Streams, between)

  defp outage(:stream_supervisor, between) do
    :ok = Supervisor.terminate_child(HalC2.Streams, HalC2.Streams.Supervisor)
    between.()
    {:ok, _} = Supervisor.restart_child(HalC2.Streams, HalC2.Streams.Supervisor)
    :ok
  end

  defp refused?(%{authorization: auth}) do
    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, JSON.encode!(call()))
    JSON.encode!(result) =~ "capability_denied"
  end

  defp call do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => "hal_c2_project_list", "arguments" => %{}}
    }
  end

  # --- the model -------------------------------------------------------------------

  def initial_state, do: %{launched: MapSet.new(), env: %{}, projects: %{}}

  defp thread, do: oneof(Map.keys(@projects))
  defp scope, do: oneof([:env | Map.values(@projects)])
  defp value, do: oneof([nil, true, false])

  def command(_state) do
    frequency([
      {2, {:call, __MODULE__, :launch, [thread()]}},
      {4, {:call, __MODULE__, :set, [scope(), oneof(Map.keys(@keys)), value()]}},
      {3, {:call, __MODULE__, :access, [thread()]}},
      {3, {:call, __MODULE__, :prepare, [thread(), oneof(["codex", "claudeAgent"])]}},
      {1, {:call, __MODULE__, :reattach, [thread()]}},
      {1, {:call, __MODULE__, :reattach_unread, [thread()]}},
      {1,
       {:call, __MODULE__, :prepare_unread,
        [thread(), oneof(["codex", "claudeAgent"]), oneof([:streams, :stream_supervisor])]}}
    ])
  end

  def precondition(state, {:call, _, :launch, [thread]}),
    do: not MapSet.member?(state.launched, thread)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :launch, [thread]}),
    do: %{state | launched: MapSet.put(state.launched, thread)}

  def next_state(state, _result, {:call, _, :set, [:env, capability, value]}),
    do: %{state | env: Map.put(state.env, capability, value)}

  def next_state(state, _result, {:call, _, :set, [project, capability, value]}),
    do: put_in(state.projects[{project, capability}], value)

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :access, [thread]}, result),
    do: result == expected(state, thread)

  def postcondition(state, {:call, _, :reattach, [thread]}, result),
    do: result == kept?(state, thread)

  def postcondition(state, {:call, _, :reattach_unread, [thread]}, result),
    do: result == {true, kept?(state, thread)}

  # A session kept to a plugin's tools needs its server, so once the thread can be read
  # one that got none is not prepared and relaunches for it.
  def postcondition(state, {:call, _, :prepare_unread, [thread, _, _]}, result),
    do: result == {nil, true, true, not kept?(state, thread)}

  def postcondition(state, {:call, _, :prepare, [thread, _]}, result) do
    cond do
      kept?(state, thread) -> result == {:plugin, true}
      MapSet.member?(expected(state, thread), "preview") -> result == {:hal_c2, false}
      true -> result == :none
    end
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp kept?(state, thread), do: thread in @kept and MapSet.member?(state.launched, thread)

  defp expected(state, thread) do
    project = if MapSet.member?(state.launched, thread), do: @projects[thread]

    for capability <- Map.keys(@keys),
        allowed?(capability, setting(state, project, capability)),
        into: MapSet.new(),
        do: capability
  end

  defp setting(state, project, capability) do
    case state.projects[{project, capability}] do
      nil -> state.env[capability]
      value -> value
    end
  end

  # The browser is on unless turned off; devices are off unless turned on.
  defp allowed?("preview", value), do: value != false
  defp allowed?("device", value), do: value == true
end
