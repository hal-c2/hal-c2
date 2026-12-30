defmodule HalC2.Test.CodeChangeSweep do
  @moduledoc """
  Runs every process of a whole MC through its own `code_change/3` the way a release
  upgrade does: all of them suspended, then one after the other. It is called on the
  `:peer` VM the MC runs on, which it leaves with a few processes nobody uses.

  A server that calls another one from `code_change/3` waits on a suspended process, so
  it does not answer in time. `run/0` says which did not, and which modules with a
  `code_change/3` of their own no running process reached.
  """

  # sasl's, which only a release runs.
  @compile {:no_warn_undefined, :release_handler_1}

  # Under the 5 seconds a `GenServer.call` waits: one to a suspended server fails here
  # before it can give up and be caught.
  @timeout 4_000
  # A server may still be at work it booted with.
  @ready 60_000

  @doc "Returns `%{failed: [{module, reason}], unreached: [module], swept: [module]}`."
  def run do
    sweep()
  after
    # Not waited for: one that is stuck answers nobody, and the others still resume.
    for pid <- Process.delete(:held) || [],
        do: :erlang.send(pid, {:system, {self(), make_ref()}, :resume})
  end

  defp sweep do
    # A server started here that crashes is one that failed, not the end of the sweep.
    Process.flag(:trap_exit, true)
    modules = MapSet.new(Application.spec(:hal_c2, :modules))
    linked = start_on_demand()

    # What the release handler would suspend, asked before anything is: it walks the
    # supervisors, which answer nothing afterwards.
    supervised =
      for {_sup, _name, pid, mods} <- :release_handler_1.get_supervised_procs(),
          is_list(mods),
          module = Enum.find(mods, &(&1 in modules)),
          changes_code?(module),
          do: {pid, module}

    servers =
      for {pid, _} = server <- Enum.uniq_by(linked ++ supervised, &elem(&1, 0)),
          suspend(pid),
          do: server

    failed =
      for {pid, module} <- servers, reason = change_code(pid, module), do: {module, reason}

    swept = MapSet.new(servers, &elem(&1, 1))
    unreached = for module <- modules, own_code_change?(module), module not in swept, do: module

    %{failed: failed, unreached: Enum.sort(unreached), swept: Enum.sort(swept)}
  end

  # False for one that ended since it was listed, which has no code to take. If nothing
  # else ran its module's `code_change/3`, `unreached` names it. Kept for `run/0` to
  # resume before it is asked: one that answers too late is suspended all the same.
  defp suspend(pid) do
    Process.put(:held, [pid | Process.get(:held, [])])
    :sys.suspend(pid, @ready) == :ok
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> false
  end

  defp change_code(pid, module) do
    case :sys.change_code(pid, module, nil, [], @timeout) do
      :ok -> nil
      error -> error
    end
  catch
    :exit, {reason, _call} -> reason
  end

  # The servers an MC only starts for a thread, a terminal, a folder or a sign-in. An
  # agent's own supervisor is its plugin's; any will do to run its thread's server. Each
  # is suspended as it starts: some stop on the next message that finds them idle.
  defp start_on_demand do
    for {supervisor, child} <- [
          {HalC2.Codex.Supervisor, {HalC2.Codex.ThreadRuntime, "sweep-codex"}},
          {HalC2.Codex.Supervisor, {HalC2.Claude.ThreadRuntime, "sweep-claude"}},
          {HalC2.Codex.Supervisor, {HalC2.Acp.ThreadRuntime, "sweep-acp"}},
          {HalC2.Codex.Supervisor, {HalC2.Muse.ThreadRuntime, "sweep-muse"}},
          {HalC2.Codex.Supervisor, {HalC2.Pi.ThreadRuntime, "sweep-pi"}},
          {HalC2.Terminal.Supervisor, {HalC2.Terminal, {"sweep", "terminal"}}},
          {HalC2.Vcs.Supervisor, {HalC2.Vcs.Watch, HalC2.Paths.data_dir()}},
          {HalC2.ProviderAuth.Supervisor, {HalC2.ProviderAuth, "codex"}},
          {HalC2.Flows.Lives, {HalC2.Flows.Live, "sweep"}}
        ] do
      {:ok, pid} = DynamicSupervisor.start_child(supervisor, child)
      true = suspend(pid)
    end

    # Linked to the thread's server that opened them rather than supervised.
    {:ok, connection} = HalC2.JsonRpc.Connection.start_link(cmd: ["cat"], handler: self())
    # `sh -c` leaves out the flags the session gives the CLI.
    cat = ["sh", "-c", "cat"]
    {:ok, session} = HalC2.Claude.Session.start_link(command: cat, handler: self())
    # A plugin's sandbox, unbooted: no bundled plugin here ships pure code to run one.
    {:ok, sandbox} = HalC2.Plugins.Sandbox.start_link({"sweep", HalC2.Paths.data_dir()})

    [
      {connection, HalC2.JsonRpc.Connection},
      {session, HalC2.Claude.Session},
      {sandbox, HalC2.Plugins.Sandbox}
    ]
  end

  # A supervisor's `init/1` runs again in place of a `code_change/3`.
  defp changes_code?(module) do
    Code.ensure_loaded!(module)
    function_exported?(module, :code_change, 3) or supervisor?(module)
  end

  defp supervisor?(module),
    do:
      Supervisor in List.flatten(Keyword.get_values(module.module_info(:attributes), :behaviour))

  # Whether the module writes `code_change/3` itself: `use GenServer` gives every server
  # one that keeps the state, marked with the module it came from.
  defp own_code_change?(module) do
    {:ok, {_, [debug_info: {:debug_info_v1, _, {:elixir_v1, %{definitions: definitions}, _}}]}} =
      :beam_lib.chunks(:code.which(module), [:debug_info])

    case List.keyfind(definitions, {:code_change, 3}, 0) do
      {_, _, meta, _} -> meta[:context] == nil
      nil -> false
    end
  end
end
