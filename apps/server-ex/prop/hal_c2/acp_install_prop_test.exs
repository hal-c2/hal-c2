defmodule HalC2.AcpInstallPropTest do
  @moduledoc """
  Installs and uninstalls of one registry agent (`HalC2.Acp.Catalog`), against a model
  of what is on disk. Clients prepare the agent and uninstall it, a provider instance
  comes and goes, another process holds the agent's install without getting further and
  lets go or dies, and an uninstall waits on a held install while a client prepares the
  agent. Whatever the order:

  - the files are there exactly when the last thing that ran put them there;
  - a call made while another holds the install gives up, and changes nothing;
  - an uninstall never removes the files of an agent an instance uses, nor of one that
    was prepared after the uninstall was asked for;
  - a holder that let go or died leaves nothing in the way.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.{Catalog, InstallLock}

  @moduletag timeout: :infinity
  @agent "prop-install"
  @timed_out "Timed out waiting for ACP Registry install lock #{@agent}."

  defmodule Served do
    @moduledoc false
    @behaviour Plug

    def init(files), do: files
    def call(conn, files), do: Plug.Conn.send_resp(conn, 200, files.(conn.request_path))
  end

  property "an agent's files follow its installs and uninstalls",
    numtests: HalC2.Prop.numtests(60),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            end_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start_case do
    dir = HalC2.Prop.scratch_home("acp-install")
    forget_index()
    HalC2.Prop.put_env(:acp_install_limits, %{lock_ms: 0})

    archive = Path.join(dir, "agent.tar.gz")
    :ok = :erl_tar.create(to_charlist(archive), [{~c"bin/agent", "#!/bin/sh\n"}], [:compressed])
    bytes = File.read!(archive)

    # The index names the server it is served from.
    files = fn
      "/registry.json" -> index(Application.fetch_env!(:hal_c2, :acp_registry_url))
      "/agent.tar.gz" -> bytes
    end

    HalC2.Prop.start_services([
      HalC2.Settings,
      {Bandit, plug: {Served, files}, port: 0, ip: :loopback}
    ])

    children = Supervisor.which_children(Process.get({HalC2.Prop, :services}))
    {_, server, _, _} = Enum.find(children, fn {id, _, _, _} -> id != HalC2.Settings end)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    HalC2.Prop.put_env(:acp_registry_url, "http://127.0.0.1:#{port}/registry.json")
  end

  defp end_case do
    let_go(:kill)
    HalC2.Prop.stop_services()
    HalC2.Prop.restore_env()
    forget_index()
  end

  defp forget_index do
    :persistent_term.erase({Catalog, :index})
    :persistent_term.erase({Catalog, :fetch_failed_at})
  end

  defp index(url) do
    target = %{"archive" => URI.merge(url, "/agent.tar.gz") |> to_string(), "cmd" => "bin/agent"}

    JSON.encode!(%{
      "agents" => [
        %{
          "id" => @agent,
          "name" => "Prop",
          "version" => "1.0.0",
          "distribution" => %{"binary" => %{Catalog.platform() => target}}
        }
      ]
    })
  end

  # --- model ----------------------------------------------------------------------

  def initial_state, do: %{installed: false, used: false, held: false}

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :prepare, []}},
      {4, {:call, __MODULE__, :uninstall, []}},
      {2, {:call, __MODULE__, :use_agent, [not state.used]}},
      {2, {:call, __MODULE__, :hold, []}},
      {3, {:call, __MODULE__, :let_go, [oneof([:done, :kill])]}},
      {3, {:call, __MODULE__, :uninstall_behind, [oneof([:prepare, :use_agent, :nothing])]}}
    ])
  end

  def precondition(state, {:call, _, :hold, []}), do: not state.held
  def precondition(state, {:call, _, :let_go, [_]}), do: state.held
  # The waiting uninstall is held up by a hold of its own.
  def precondition(state, {:call, _, :uninstall_behind, [_]}), do: not state.held
  def precondition(_state, _call), do: true

  def next_state(%{held: true} = state, _, {:call, _, name, []})
      when name in [:prepare, :uninstall],
      do: state

  def next_state(state, _, {:call, _, :prepare, []}), do: %{state | installed: true}

  def next_state(state, _, {:call, _, :uninstall, []}),
    do: %{state | installed: state.installed and state.used}

  def next_state(state, _, {:call, _, :use_agent, [used]}), do: %{state | used: used}
  def next_state(state, _, {:call, _, :hold, []}), do: %{state | held: true}
  def next_state(state, _, {:call, _, :let_go, [_]}), do: %{state | held: false}

  def next_state(state, _, {:call, _, :uninstall_behind, [meanwhile]}) do
    case meanwhile do
      :prepare -> %{state | installed: true}
      :use_agent -> %{state | used: true}
      :nothing -> %{state | installed: state.installed and state.used}
    end
  end

  def postcondition(state, call, {answer, installed?}) do
    installed? == next_state(state, nil, call).installed and answer == expected(state, call)
  end

  def postcondition(_state, _call, _result), do: true

  # An agent in use is left alone without asking for the lock.
  defp expected(%{used: true}, {:call, _, :uninstall, []}), do: :kept
  defp expected(%{held: true}, _call), do: :timed_out
  defp expected(_state, {:call, _, :prepare, []}), do: :prepared
  defp expected(%{installed: true}, {:call, _, :uninstall, []}), do: :removed
  defp expected(_state, {:call, _, :uninstall, []}), do: :kept

  defp expected(%{used: false, installed: true}, {:call, _, :uninstall_behind, [:nothing]}),
    do: :removed

  defp expected(_state, {:call, _, :uninstall_behind, _}), do: :kept

  # --- commands -------------------------------------------------------------------

  def prepare, do: {answer(Catalog.prepare(%{"agentId" => @agent})), installed?()}
  def uninstall, do: {answer(Catalog.uninstall(%{"agentId" => @agent})), installed?()}

  def use_agent(used?) do
    instances =
      if used?,
        do: %{"prop" => %{"driver" => "acpRegistry", "config" => %{"agentId" => @agent}}},
        else: %{}

    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => instances}, version)
    :ok
  end

  def hold do
    test = self()

    holder =
      spawn(fn ->
        InstallLock.run(@agent, 0, fn ->
          send(test, :held)

          receive do
            :done -> :ok
          end
        end)
      end)

    receive do
      :held -> Process.put(:holder, holder)
    after
      10_000 -> raise "the install was not held"
    end

    :ok
  end

  def let_go(how) do
    with holder when is_pid(holder) <- Process.delete(:holder) do
      ref = Process.monitor(holder)
      if how == :done, do: send(holder, :done), else: Process.exit(holder, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        10_000 -> raise "the holder did not end"
      end

      # `:global` hears of a holder's death from a monitor of its own.
      _ = :sys.get_state(:global_name_server)
    end

    :ok
  end

  # An uninstall asked for while this process holds the install, and what happens before
  # it gets its turn.
  def uninstall_behind(meanwhile) do
    HalC2.Prop.put_env(:acp_install_limits, %{lock_ms: 60_000})
    lock = {{InstallLock, @agent}, self()}
    true = :global.set_lock(lock, [node()])

    Code.ensure_loaded!(InstallLock)
    session = :trace.session_create(__MODULE__, self(), [])
    1 = :trace.function(session, {InstallLock, :run, 3}, true, [])
    task = Task.async(fn -> receive(do: (:go -> Catalog.uninstall(%{"agentId" => @agent}))) end)
    :trace.process(session, task.pid, true, [:call])
    send(task.pid, :go)

    # An agent in use is never waited for: the uninstall answers at once.
    done =
      receive do
        {:trace, _, :call, _} -> nil
        {ref, reply} when ref == task.ref -> reply
      after
        10_000 -> raise "the uninstall did not start"
      end

    case meanwhile do
      :prepare -> {:ok, _} = Catalog.prepare(%{"agentId" => @agent})
      :use_agent -> use_agent(true)
      :nothing -> :ok
    end

    :global.del_lock(lock, [node()])
    reply = done || Task.await(task, :infinity)
    if done, do: Process.demonitor(task.ref, [:flush])
    :trace.session_destroy(session)
    HalC2.Prop.put_env(:acp_install_limits, %{lock_ms: 0})
    {answer(reply), installed?()}
  end

  defp answer({:ok, %{"prepared" => true}}), do: :prepared
  defp answer({:ok, %{"removed" => true}}), do: :removed
  defp answer({:ok, %{"removed" => false}}), do: :kept
  defp answer({:error, %{"message" => @timed_out}}), do: :timed_out
  defp answer(other), do: other

  defp installed? do
    Path.join([
      HalC2.Paths.cache_dir(),
      "tools",
      @agent,
      "1.0.0",
      Catalog.platform(),
      "bin/agent"
    ])
    |> File.regular?()
  end
end
