defmodule HalC2.AgentSandbox.Refusals do
  @moduledoc """
  The hosts the agent sandbox's egress proxy turned a thread's agent away from, shown
  in the thread (#1997), and the way to let them through.

  A refusal by the allowlist (`HalC2.AgentSandbox.Proxy`, on the thread's own listener)
  becomes one `system_notice` in the thread's turn, with the host as the project's
  allowed hosts would hold it (`sandboxHost`) and the `allowHost` action. Its id names
  the turn and the host, so an agent that retries in a loop writes nothing more: each
  host shows once per turn. A host the proxy could not reach is the agent's own error
  and shows nothing here.

  `allow/2` (the `sandbox-host.allow` command) adds the notice's host to the project's
  `agentSandboxAllowedHosts` and marks the thread's notices of that host allowed. The
  running provider session keeps the sandbox it started in; the thread's next turn
  starts it again with the host allowed (`HalC2.Orchestration`'s reseat).
  """

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Entities
  alias HalC2.StreamState

  @active_statuses ~w(preparing starting running waiting)

  @doc """
  Shows in `thread_id` that its agent was refused `host` on `port`: one notice in the
  turn working (else the latest), none when that turn already shows the host. Always
  `:ok`: a thread that is gone or away has nothing to show it in.
  """
  @spec record(String.t(), String.t(), non_neg_integer) :: :ok
  def record(thread_id, host, port) do
    host = host |> String.downcase() |> String.trim_trailing(".")
    entry = if port == 443, do: host, else: "#{host}:#{port}"

    HalC2.Streams.transact(thread_id, :thread, fn stream ->
      runs = StreamState.list(stream, "run")

      run =
        Enum.find(runs, &(&1["status"] in @active_statuses)) ||
          HalC2.Projection.Shell.latest_run(runs)

      item_id = run && "turn-item:sandbox-refusal:#{run["id"]}:#{entry}"

      if run == nil or StreamState.get(stream, "turn-item")[item_id] do
        {[], :ok}
      else
        item = notice(thread_id, run, item_id, entry, Orchestration.next_ordinal(stream))
        {[Orchestration.create("turn-item", item_id, item)], :ok}
      end
    end)

    :ok
  catch
    _kind, _reason -> :ok
  end

  defp notice(thread_id, run, item_id, entry, ordinal) do
    ids = %{
      thread: thread_id,
      run: run["id"],
      root_node: run["rootNodeId"],
      provider_thread: run["providerThreadId"]
    }

    # A host the allowed hosts cannot hold (an IP literal, say) offers no action.
    actions = if match?({:ok, _}, HalC2.AgentSandbox.host_pattern(entry)), do: ["allowHost"]

    Entities.turn_item(
      ids,
      item_id,
      "system_notice",
      ordinal,
      "completed",
      Entities.now(),
      %{"message" => refused(entry), "sandboxHost" => entry}
      |> then(&if(actions, do: Map.put(&1, "actions", actions), else: &1))
    )
  end

  @doc "What a refusal notice of `entry` says."
  @spec refused(String.t()) :: String.t()
  def refused(entry), do: "The agent sandbox refused #{entry}"

  @doc "What a refusal notice of `entry` says once the user allowed it."
  @spec allowed(String.t()) :: String.t()
  def allowed(entry), do: "Allowed #{entry} for this project, from the thread's next turn"

  @doc """
  Lets the agents of `thread_id`'s project reach the host its refusal notice `item_id`
  names: adds it to the project's allowed hosts (beside those it inherits from the
  environment) and marks the thread's notices of that host allowed. `:ok`, or
  `{:error, message}`.
  """
  @spec allow(String.t(), String.t()) :: :ok | {:error, String.t()}
  def allow(thread_id, item_id) do
    stream = HalC2.Streams.state(thread_id)
    item = StreamState.get(stream, "turn-item")[item_id]
    thread = StreamState.get(stream, "thread")[thread_id]

    with %{"sandboxHost" => entry} <- item || {:error, "This thread has no such refused host."},
         {:ok, project_id} <- project(thread),
         {:ok, pattern} <- pattern(entry),
         {:ok, _version} <- HalC2.Settings.update(&add(&1, project_id, pattern)) do
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        changes =
          for {id, %{"type" => "system_notice", "sandboxHost" => ^entry}} <-
                StreamState.get(stream, "turn-item"),
              change =
                Orchestration.upsert(stream, "turn-item", id, fn notice ->
                  Map.merge(notice, %{
                    "allowed" => true,
                    "message" => allowed(entry),
                    "updatedAt" => Entities.now()
                  })
                end),
              do: change

        {changes, :ok}
      end)
    else
      {:error, message} -> {:error, message}
      _not_a_refusal -> {:error, "This thread has no such refused host."}
    end
  end

  defp project(%{"projectId" => project_id}) when is_binary(project_id), do: {:ok, project_id}
  defp project(_thread), do: {:error, "This thread belongs to no project."}

  defp pattern(entry) do
    case HalC2.AgentSandbox.host_pattern(entry) do
      {:ok, pattern} -> {:ok, pattern}
      {:error, message} -> {:error, message}
      :blank -> {:error, "This thread has no such refused host."}
    end
  end

  # The project's own list keeps what it inherited from the environment: a project
  # without one lets its agents reach the environment's hosts, and still does after.
  @doc false
  def add(settings, project_id, pattern) do
    own = get_in(settings, ["projectSettingsOverrides", project_id, "agentSandboxAllowedHosts"])
    hosts = List.wrap(own || settings["agentSandboxAllowedHosts"])

    if pattern in hosts do
      settings
    else
      overrides = Map.get(settings, "projectSettingsOverrides") || %{}
      project = Map.get(overrides, project_id) || %{}

      Map.put(
        settings,
        "projectSettingsOverrides",
        Map.put(
          overrides,
          project_id,
          Map.put(project, "agentSandboxAllowedHosts", hosts ++ [pattern])
        )
      )
    end
  end
end
