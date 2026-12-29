defmodule HalC2.Test.Machines do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Several machines in one scenario, by label. The scenario's MC (`context.mc`, this
  VM) is the first; each other one is a `:peer` running the whole MC in its own
  directory under the scenario's, with `HAL_C2_LABEL` naming it.

  A member of the cluster is a distributed peer connected to this VM. A machine that
  is not in a cluster is a peer driven over stdio: it never joins this VM's cluster.
  `on/5` runs a function on a machine either way. `context.machines` maps each label
  to `:local` or `%{mc, peer, home, mode, environment}`.
  """

  import ExUnit.Assertions

  alias HalC2.Test.Mc

  @support Path.expand(".", __DIR__)

  @doc """
  Makes this VM the machine `local` in a cluster and starts each of `others` as a
  member. Returns the context with `:machines`.
  """
  def cluster(context, local, others) do
    Mc.World.put_env("HAL_C2_LABEL", local)
    for {key, value} <- sessions(context.mc.home), do: Mc.World.put_env(key, value)
    Mc.World.put_app_env(:agent_sessions_home, user_home(context.mc.home))
    for {key, value} <- fakes(context.mc.home), do: Mc.World.put_app_env(key, value)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(user_home(context.mc.home)) end)
    distribute()
    context = %{context | mc: Mc.restart(context.mc)}

    Enum.reduce(others, Map.put(context, :machines, %{local => :local}), fn label, context ->
      put_in(context, [:machines, label], start(context, label, :cluster))
    end)
  end

  @doc "Starts `label` as a member (`:cluster`) or a machine on its own (`:alone`)."
  def start(context, label, mode, home \\ nil) do
    home = home || Mc.tmp_dir(context.mc, label)

    env =
      for {key, value} <- [{"HAL_C2_LABEL", label} | sessions(home)],
          do: {String.to_charlist(key), String.to_charlist(value)}

    args = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    opts =
      case mode do
        :cluster ->
          # A machine that comes back is the MC it was (`HalC2.Cluster.mc_name/1`).
          name =
            case context[:machines][label] do
              %{mc: mc} when is_atom(mc) and mc != nil ->
                mc |> Atom.to_string() |> String.split("@") |> hd()

              _ ->
                "hal_c2_#{label}#{System.unique_integer([:positive])}"
            end

          %{
            name: String.to_atom(name),
            host: ~c"127.0.0.1",
            longnames: true,
            args: [~c"-setcookie", ~c"#{Node.get_cookie()}" | args],
            env: env,
            exec: String.to_charlist(erlang("erl"))
          }

        :alone ->
          %{
            connection: :standard_io,
            args: args,
            env: env,
            exec: String.to_charlist(erlang("erl"))
          }
      end

    {:ok, peer, mc} =
      case :peer.start(opts) do
        {:ok, peer} -> {:ok, peer, nil}
        {:ok, peer, mc} -> {:ok, peer, mc}
      end

    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(peer), do: :peer.stop(peer) end)
    machine = %{mc: mc, peer: peer, home: home, mode: mode, label: label}

    app_env =
      HalC2.Test.PeerEnv.app_env(
        [start_mc: true, home: home, port: 0, agent_sessions_home: user_home(home)] ++
          fakes(home)
      )

    for {key, value} <- app_env,
        do: :ok = call(machine, Application, :put_env, [:hal_c2, key, value])

    {:ok, _} = call(machine, Application, :ensure_all_started, [:hal_c2], 30_000)

    if mode == :cluster do
      assert_receive {:hal_c2_shell, {:environment, ^mc, %{"environmentId" => environment}}},
                     10_000

      Map.put(machine, :environment, environment)
    else
      machine
    end
  end

  @doc """
  Starts this MC's `HalC2.Cluster`, which scenarios run without, with a member table of
  the scenario's members as an MC that admitted them keeps (`HalC2.Test.ClusterTable`),
  so it can remove one or switch it off. Once a scenario: later calls do nothing.
  """
  def member_table(context) do
    if Process.whereis(HalC2.Cluster) == nil do
      Mc.World.put_app_env(:cluster_transport, HalC2.Test.ClusterTable)
      Mc.ensure(HalC2.Cluster)

      for {label, %{mode: :cluster, environment: environment}} <- context.machines do
        fingerprint = :crypto.hash(:sha256, environment) |> Base.encode16(case: :lower)
        entry = %{"id" => environment, "fingerprint" => fingerprint, "label" => label}
        {:ok, _} = HalC2.Cluster.admit(Map.put(entry, "addresses", []))
      end
    end

    context
  end

  @doc """
  Returns once `HalC2.ThreadMove` here settles nothing and has nothing queued: what it
  was told before this call (a removal, a member back) is settled.
  """
  def moves_settled do
    case :sys.get_state(HalC2.ThreadMove) do
      %{task: %Task{pid: pid}} ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, _, _} -> moves_settled()
        end

      _idle ->
        :ok
    end
  end

  @doc "Takes `label` out of the cluster: it keeps its files and runs on its own."
  def leave(context, label) do
    machine = machine(context, label)
    stop(machine)
    put_in(context, [:machines, label], start(context, label, :alone, machine.home))
  end

  @doc "Stops a peer machine, as a machine that goes offline."
  def stop(%{peer: peer, mc: mc, mode: mode}) do
    :peer.stop(peer)
    if mode == :cluster, do: assert_receive({:hal_c2_shell, {:mc, ^mc, :down}}, 5_000)
    :ok
  end

  def machine(context, label) do
    case context[:machines][label] do
      nil -> flunk("no machine #{inspect(label)} in this scenario")
      machine -> machine
    end
  end

  @doc "Runs `mod.fun(args)` on the machine `label` (or a machine map)."
  def on(context, label, mod, fun, args, timeout \\ 60_000)

  def on(context, label, mod, fun, args, timeout) when is_binary(label),
    do: call(machine(context, label), mod, fun, args, timeout)

  defp call(machine, mod, fun, args, timeout \\ 60_000)
  defp call(:local, mod, fun, args, _timeout), do: apply(mod, fun, args)

  defp call(%{mode: :cluster, mc: mc}, mod, fun, args, timeout),
    do: :erpc.call(mc, mod, fun, args, timeout)

  defp call(%{mode: :alone, peer: peer}, mod, fun, args, timeout),
    do: :peer.call(peer, mod, fun, args, timeout)

  @doc "The Erlang MC of a machine."
  def mc_of(context, label) do
    case machine(context, label) do
      :local -> node()
      %{mc: mc} -> mc
    end
  end

  @doc "A machine's data directories' root: its home."
  def home(context, label) do
    case machine(context, label) do
      :local -> context.mc.home
      %{home: home} -> home
    end
  end

  @doc """
  A machine's user home, where its agents keep their sessions: "~" in a feature.
  Each machine's Claude, Codex and Pi homes are the defaults under it. It sits beside
  the machine's HAL-C2 home, not inside it, as a real user's does.
  """
  def user_home(context, label) when is_binary(label), do: user_home(home(context, label))
  def user_home(home) when is_binary(home), do: home <> "-user"

  # The fake agents keep sessions the way the real ones do, in the machine's own homes.
  # gh's config is the machine's too: a peer boots as an MC, and one that found the
  # developer's gh sign-in would send the fake GitHub's remotes to the real one.
  defp sessions(home) do
    user = user_home(home)

    [
      {"FAKE_SESSIONS", "1"},
      {"CLAUDE_CONFIG_DIR", Path.join(user, ".claude")},
      {"CODEX_HOME", Path.join(user, ".codex")},
      {"PI_CODING_AGENT_DIR", Path.join(user, ".pi/agent")},
      {"GH_CONFIG_DIR", Path.join(user, ".config/gh")}
    ]
  end

  # --- run on a machine ----------------------------------------------------------------

  @doc "This MC's own sidebar rows, as `{kind, row}`, once pending ones are written."
  def rows do
    for %{id: id} <- HalC2.Store.list_streams(HalC2.Store.path()),
        do: HalC2.Streams.flush_shell(id)

    for {_id, kind, row} <- HalC2.Store.list_shell(HalC2.Store.path()), do: {kind, row}
  end

  @doc "A stream's entities of `kind` on this MC."
  def entities(stream_id, kind) do
    HalC2.Streams.read(stream_id, &(&1 |> HalC2.StreamState.all(kind) |> Enum.to_list()))
  end

  @doc "The ids of this MC's streams."
  def streams, do: for(%{id: id} <- HalC2.Store.list_streams(HalC2.Store.path()), do: id)

  @doc "Threads this MC is receiving in a move (`HalC2.ThreadMove.accept/2`)."
  def incoming_moves do
    dir = Path.join(HalC2.Paths.data_dir(), "incoming-moves")
    if File.dir?(dir), do: File.ls!(dir), else: []
  end

  @doc "The sha256 of each file this MC holds for moves that have not finished arriving."
  def incoming_move_files do
    for path <- Path.wildcard(Path.join([HalC2.Paths.data_dir(), "incoming-moves", "*", "*"])),
        do: :crypto.hash(:sha256, File.read!(path))
  end

  @doc "The git bundles this MC holds for moves that have not finished arriving."
  def incoming_move_bundles do
    for path <- Path.wildcard(Path.join([HalC2.Paths.data_dir(), "incoming-moves", "*", "*"])),
        data = File.read!(path),
        String.starts_with?(data, "# v"),
        do: data
  end

  @doc "The bundles this MC holds that it made for a thread's archive."
  def archive_bundles do
    dir = Path.join(HalC2.Paths.cache_dir(), "thread-bundles")
    if File.dir?(dir), do: File.ls!(dir), else: []
  end

  @doc """
  A `:thread_move_hook` that holds a move at `stage`: it tells `test` with
  `{:move_held, pid, stage, thread_id}` and waits for `:release` sent to `pid`, or
  `{:fail, fun}` to run `fun` there.
  """
  def hold_move(test, stage, stage, id) do
    send(test, {:move_held, self(), stage, id})

    receive do
      :release -> :ok
      {:fail, fun} -> fun.()
    end
  end

  def hold_move(_test, _held, _stage, _id), do: :ok

  @doc """
  Makes this MC's store refuse every change to the stream `id`, as a full disk would
  (`:store_hook`); `nil` takes that back.
  """
  def refuse_changes(nil), do: Application.delete_env(:hal_c2, :store_hook)

  def refuse_changes(id),
    do: Application.put_env(:hal_c2, :store_hook, {__MODULE__, :refuse_change, [id]})

  # Only this MC's own store: a scratch store an import folds into is not its disk.
  @doc false
  def refuse_change(id, :append_change, id) do
    if self() == Process.whereis(HalC2.Store), do: raise("the disk is full"), else: :ok
  end

  def refuse_change(_id, _stage, _stream_id), do: :ok

  @doc "The diff of a thread's runs `from` to `to` on this MC (`HalC2.Checkpoint.turn_diff/5`)."
  def turn_diff(id, from, to) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    HalC2.Checkpoint.turn_diff(state, id, from, to, false)
  end

  @doc """
  A checkout of one repository at `root`: a thread move picks the destination project by
  the origin, and git must not find an origin above the scratch folders (the suite sets a
  git ceiling).
  """
  def shop_checkout(root) do
    File.mkdir_p!(root)
    HalC2.Test.Mc.World.git!(root, ~w(init -q -b main))
    HalC2.Test.Mc.World.git!(root, ~w(remote add origin https://github.com/acme/shop.git))
  end

  @doc "Creates a project on this MC and waits until its row is stored."
  def create_project(id, title, root) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "title" => title,
        "workspaceRoot" => root
      })

    HalC2.Streams.flush_shell(id)
  end

  @doc """
  Sends `text` to the thread `id` on this MC and waits for its run to finish;
  returns the run.
  """
  def send_message(id, text, selection \\ %{"instanceId" => "codex", "model" => "gpt-5.4"}) do
    # This runs on the machine, and a moved thread keeps the ids other machines sent it.
    # `System.unique_integer/1` only differs within one VM, and a thread takes a message
    # id it already has as sent, so a repeated one would start no run.
    :ok = HalC2.Streams.subscribe(id, self(), nil)
    ordinal = length(entities(id, "run")) + 1

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => HalC2.Orchestration.Entities.new_id("cmd"),
        "threadId" => id,
        "messageId" => HalC2.Orchestration.Entities.new_id("msg"),
        "text" => text,
        "attachments" => [],
        "modelSelection" => selection,
        "dispatchMode" => %{"type" => "start_immediately"},
        "createdBy" => "user",
        "creationSource" => "web"
      })

    await_run(id, ordinal)
  end

  defp await_run(id, ordinal) do
    run =
      Enum.find(
        entities(id, "run"),
        &(&1["ordinal"] == ordinal and &1["status"] in ~w(completed failed interrupted))
      )

    if run do
      run
    else
      receive do
        {:hal_c2_stream, ^id, _} -> await_run(id, ordinal)
      after
        15_000 -> raise "run #{ordinal} of #{id} never finished"
      end
    end
  end

  @doc "Deletes a project on this MC."
  def delete_project(id) do
    {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id})
    HalC2.Streams.flush_shell(id)
  end

  @doc """
  Makes the scripted fake Pi (`fake_pi_rpc.py`) this MC's `pi`, keeping its
  `config.json` and `log.jsonl` in `dir`.
  """
  def install_pi(dir) do
    bin = Path.join([dir, "bin", "pi"])
    File.mkdir_p!(Path.dirname(bin))
    turns = %{"turns" => HalC2.Test.FakeAcp.pi_turns()}
    File.write!(Path.join(dir, "config.json"), JSON.encode!(turns))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)} FAKE_BIN="$0"
    exec python3 -u #{sh(Path.join(@support, "fake_pi_rpc.py"))} "$@"
    """)

    File.chmod!(bin, 0o755)
    HalC2.Acp.forget("pi")

    put_settings(fn settings ->
      put_in(settings, [Access.key("providers", %{}), Access.key("pi", %{})], %{
        "enabled" => true,
        "binaryPath" => bin
      })
    end)
  end

  @doc """
  Makes the fake ACP agent (`fake_acp.py`) this MC's `instance`, enabled, with each
  prompt it is sent logged to `acp-inputs.jsonl` and every message to
  `acp-trace.jsonl` in `dir`. With `agent_id` the
  instance is an ACP registry agent's. `script` is another fake of `test/support`
  to run in its place, with `env` (`NAME=value`) set for it: `fake_gemini.py` keeps
  its chats under `FAKE_GEMINI_HOME`.
  """
  def install_acp(dir, instance, agent_id \\ nil, script \\ "fake_acp.py", env \\ []) do
    File.mkdir_p!(dir)

    command =
      ["env"] ++
        env ++
        [
          "FAKE_ACP_INPUT_LOG=" <> Path.join(dir, "acp-inputs.jsonl"),
          "FAKE_ACP_TRACE=" <> Path.join(dir, "acp-trace.jsonl"),
          "python3",
          "-u",
          Path.join(@support, script)
        ]

    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    Application.put_env(:hal_c2, :acp_commands, Map.put(commands, instance, command))
    HalC2.Acp.forget(instance)

    # The registry lists the agent, as if it had been fetched just now, with a build for
    # this machine so the instance is ready (`HalC2.Acp.Catalog.readiness/1`); the
    # override above is what runs.
    if agent_id do
      build = %{HalC2.Acp.Catalog.platform() => %{"archive" => "unused", "cmd" => "./agent"}}

      agent = %{
        "id" => agent_id,
        "name" => agent_id,
        "version" => "1.0.0",
        "distribution" => %{"binary" => build}
      }

      now = System.system_time(:millisecond)
      :persistent_term.put({HalC2.Acp.Catalog, :index}, {now, [agent]})
    end

    put_settings(fn settings ->
      if agent_id do
        entry = %{
          "driver" => "acpRegistry",
          "enabled" => true,
          "config" => %{"agentId" => agent_id}
        }

        instances = Map.put(settings["providerInstances"] || %{}, instance, entry)
        Map.put(settings, "providerInstances", instances)
      else
        put_in(settings, [Access.key("providers", %{}), Access.key(instance, %{})], %{
          "enabled" => true
        })
      end
    end)
  end

  @doc "Sets the variable `name` on the provider instance `instance` (a built-in one) here."
  def put_instance_env(instance, name, value) do
    put_settings(fn settings ->
      instances = settings["providerInstances"] || %{}
      entry = Map.get(instances, instance, %{"driver" => instance, "enabled" => true})
      entry = Map.put(entry, "environment", [%{"name" => name, "value" => value}])
      Map.put(settings, "providerInstances", Map.put(instances, instance, entry))
    end)
  end

  defp put_settings(fun) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(fun.(settings), version)
    :ok
  end

  # Each machine's providers are the test fakes, logging under its own home.
  defp fakes(home) do
    fake = &Path.join(@support, &1)

    [
      codex_command: [
        "env",
        "FAKE_CODEX_INPUT_LOG=" <> Path.join(home, "codex-inputs.jsonl"),
        "FAKE_CODEX_REQUEST_LOG=" <> Path.join(home, "codex-methods.log"),
        "FAKE_CODEX_SESSION_LOG=" <> Path.join(home, "codex-sessions.jsonl"),
        "FAKE_CODEX_LOG=" <> Path.join(home, "codex-requests.log"),
        "python3",
        "-u",
        fake.("fake_codex.py")
      ],
      claude_command: [
        "env",
        "FAKE_CLAUDE_ARGV_LOG=" <> Path.join(home, "claude-argv.jsonl"),
        "FAKE_CLAUDE_INPUT_LOG=" <> Path.join(home, "claude-inputs.jsonl"),
        "FAKE_CLAUDE_MCP_LOG=" <> Path.join(home, "claude-mcp.jsonl"),
        "python3",
        "-u",
        fake.("fake_claude.py")
      ]
    ]
  end

  # A program of the Erlang this VM runs. A scenario's `PATH` may leave out the folder it
  # is in, as one with only the system's own does (`HalC2.Test.Dispatcher.path/1`).
  defp erlang(program), do: Path.join([:code.root_dir(), "bin", program])

  # Makes this VM a named MC, as a clustered MC boots.
  defp distribute do
    unless :erlang.is_alive() do
      {_, 0} = System.cmd(erlang("epmd"), ["-daemon"])

      {:ok, _} =
        :net_kernel.start(:"hal_c2_machines#{System.unique_integer([:positive])}@127.0.0.1", %{
          name_domain: :longnames
        })

      # A cookie of the run's own: a member started under another `HOME` would read or make
      # another than this VM did.
      Node.set_cookie(:"machines#{Base.encode16(:crypto.strong_rand_bytes(16))}")
      ExUnit.Callbacks.on_exit(fn -> :net_kernel.stop() end)
    end

    :ok
  end
end
