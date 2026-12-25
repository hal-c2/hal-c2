defmodule HalC2.Test.FakeAcp do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A scripted ACP agent (`test/support/fake_acp_scripted.py`) standing in for a
  provider CLI (Grok, OpenCode) in the provider features, and a scripted Pi RPC
  process (`test/support/fake_pi_rpc.py`, `install_pi/3`) for Pi, and a scripted Muse
  Session Protocol host (`test/support/fake_muse_msp.py`, `install_muse/3`) for Muse
  Code. Provider CLIs never
  run for real.

  `install/4` gives an instance its own fake: a directory with the script's
  `config.json` and `log.jsonl`, and an executable wrapper the instance's
  `binaryPath` points at, so the MC builds the command line itself. The fake is
  kept under `context.fakes[instance]`; `context.provider` names the instance the
  scenario is about.
  """

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @script Path.expand("fake_acp_scripted.py", __DIR__)
  @pi_script Path.expand("fake_pi_rpc.py", __DIR__)
  @muse_script Path.expand("fake_muse_msp.py", __DIR__)
  @instances ~w(grok opencode pi cursor antigravity muse)

  @run_test %{
    "permission" => %{
      "toolCallId" => "cmd-1",
      "title" => "npm test",
      "kind" => "execute",
      "rawInput" => %{"command" => "npm test"}
    }
  }

  # What the fake does with the prompts the steps send, unless a config says otherwise.
  @turns [
           %{
             "match" => "run a command",
             "steps" => [
               %{
                 "permission" => %{
                   "toolCallId" => "cmd-1",
                   "title" => "npm test",
                   "kind" => "execute",
                   "rawInput" => %{"command" => "npm test"}
                 }
               },
               %{"text" => "Ran it."}
             ]
           },
           %{
             "match" => "edit a file",
             "steps" => [
               %{
                 "permission" => %{
                   "toolCallId" => "edit-1",
                   "title" => "Edit src/app.ts",
                   "kind" => "edit",
                   "locations" => [%{"path" => "src/app.ts"}],
                   "rawInput" => %{"path" => "src/app.ts"}
                 }
               },
               %{"text" => "Edited it."}
             ]
           },
           %{
             "match" => "a long task",
             "steps" => [%{"text" => "Working on it."}, %{"waitCancel" => true}]
           },
           %{
             "match" => "run it twice",
             "steps" => [
               @run_test,
               put_in(@run_test, ["permission", "toolCallId"], "cmd-2"),
               %{"text" => "Ran both."}
             ]
           }
         ] ++
           for(
             {match, kind, path} <- [
               {"read a source file", "read", "src/app.ts"},
               {"read a file", "read", "src/app.ts"},
               {"read the .env file", "read", ".env"},
               {"read .env.example", "read", ".env.example"},
               {"work outside the project", "edit", "/etc/hosts"}
             ],
             do: %{
               "match" => match,
               "steps" => [
                 %{
                   "permission" => %{
                     "toolCallId" => "tool-1",
                     "title" => "#{kind} #{path}",
                     "kind" => kind,
                     "locations" => [%{"path" => path}],
                     "rawInput" => %{"path" => path}
                   }
                 },
                 %{"text" => "Done."}
               ]
             }
           )

  # What the fake Pi does with the prompts the steps send (see `fake_pi_rpc.py`).
  @pi_turns [
    %{
      "match" => "run a command",
      "steps" => [
        %{"tool" => "bash", "args" => %{"command" => "npm test"}, "output" => "ok"},
        %{"text" => "Ran it."}
      ]
    },
    %{
      "match" => "edit a file",
      "steps" => [
        %{"tool" => "edit", "args" => %{"path" => "src/app.ts"}, "output" => "edited"},
        %{"text" => "Edited it."}
      ]
    },
    %{
      "match" => "read a file",
      "steps" => [
        %{"tool" => "read", "args" => %{"path" => "src/app.ts"}, "output" => "export {}"},
        %{"text" => "Read it."}
      ]
    },
    %{
      "match" => "run it twice",
      "steps" => [
        %{"tool" => "bash", "args" => %{"command" => "npm test"}, "output" => "ok"},
        %{"tool" => "bash", "args" => %{"command" => "npm test"}, "output" => "ok"},
        %{"text" => "Ran both."}
      ]
    },
    %{
      "match" => "a long task",
      "steps" => [%{"text" => "Working on it."}, %{"waitAbort" => true}]
    }
  ]

  @doc "The fake's default turn scripts (see `@turns`), for configs that add their own."
  def turns, do: @turns

  @doc "The fake Pi's default turn scripts (see `@pi_turns`)."
  def pi_turns, do: @pi_turns

  @doc """
  Sets up a fake agent for `instance` with `config` (see the script). Options:
  `:enabled` (default false), `:binary` (the wrapper's file name, default the
  instance id), `:path` (the wrapper's full path instead), `:script` (the fake to
  run, default the ACP agent) and `:turns` (its default turn scripts). The
  instance's `binaryPath` is the wrapper.
  """
  def install(context, instance, config \\ %{}, opts \\ []) do
    services()
    for id <- @instances, do: HalC2.Acp.forget(id)
    # Dropped, not forgotten: `forget/1` keeps the workspace snapshots, which would be
    # the next scenario's, and a scan still running would write one back.
    ExUnit.Callbacks.on_exit(fn -> for id <- @instances, do: HalC2.Acp.drop(id) end)

    dir = Mc.tmp_dir(context.mc, "fake-#{instance}")
    # OpenCode reports a version HAL-C2 supports unless the scenario says otherwise.
    config =
      if instance == "opencode", do: Map.put_new(config, "version", "1.14.19"), else: config

    turns = Keyword.get(opts, :turns, @turns)
    File.write!(Path.join(dir, "config.json"), JSON.encode!(Map.put_new(config, "turns", turns)))
    bin = opts[:path] || Path.join([dir, "bin", opts[:binary] || instance])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)} FAKE_BIN="$0"
    exec python3 -u #{sh(Keyword.get(opts, :script, @script))} "$@"
    """)

    File.chmod!(bin, 0o755)
    fake = %{dir: dir, bin: bin, instance: instance, script: Keyword.get(opts, :script, @script)}

    settings(fn settings ->
      put_in(settings, [Access.key("providers", %{}), Access.key(instance, %{})], %{
        "enabled" => Keyword.get(opts, :enabled, false),
        "binaryPath" => bin
      })
    end)

    context
    |> Map.update(:fakes, %{instance => fake}, &Map.put(&1, instance, fake))
    |> Map.put(:provider, instance)
  end

  @doc """
  Adds `id` as another enabled instance of the provider under test, with its own fake
  and binary and the first's config. The scenario stays about the first instance.
  """
  def add_instance(context, id) do
    first = fake(context)
    config = JSON.decode!(File.read!(Path.join(first.dir, "config.json")))
    added = install(context, id, config, script: first.script)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.drop(id) end)

    settings(fn settings ->
      settings
      |> Map.update!("providers", &Map.delete(&1, id))
      |> put_in([Access.key("providerInstances", %{}), id], %{
        "driver" => context.provider,
        "enabled" => true,
        "config" => %{"binaryPath" => added.fakes[id].bin}
      })
    end)

    %{added | provider: context.provider}
  end

  @doc """
  Sets up the fake Pi (`fake_pi_rpc.py`) as the `pi` instance's binary, with
  `config` (see the script). Takes `install/4`'s options.
  """
  def install_pi(context, config \\ %{}, opts \\ []) do
    install(context, "pi", config, Keyword.merge([script: @pi_script, turns: @pi_turns], opts))
  end

  @doc """
  Sets up the fake Muse host (`fake_muse_msp.py`) as the `muse` instance's binary,
  with `config` (see the script). Takes `install/4`'s options.
  """
  def install_muse(context, config \\ %{}, opts \\ []) do
    install(context, "muse", config, Keyword.merge([script: @muse_script, turns: []], opts))
  end

  @doc "The services an ACP thread needs besides the MC's own."
  def services do
    Mc.ensure(HalC2.Settings)

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry}, id: :pi_registry)
    )

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Muse.Registry},
        id: :muse_registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec(
        {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
        id: :codex_supervisor
      )
    )

    Mc.ensure(HalC2.Acp.UrlAuth)
    Mc.ensure(HalC2.Orchestration.TurnWatch)
    Mc.ensure(HalC2.Orchestration.IdleSessions)
    :ok
  end

  @doc "Rewrites the settings document with `fun`."
  def settings(fun) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(fun.(settings), version)
    :ok
  end

  @doc "Replaces a fake's `config.json`; `fun` gets the current config."
  def configure(context, instance \\ nil, fun) do
    %{dir: dir} = fake(context, instance)
    path = Path.join(dir, "config.json")
    body = JSON.encode!(fun.(JSON.decode!(File.read!(path))))
    # A live fake re-reads its config on every command (the scripted turn of a
    # prompt it has not processed yet included), so replace it atomically: an
    # in-place rewrite can be read torn, which the fakes treat as no config.
    tmp = path <> ".tmp-#{System.unique_integer([:positive])}"
    File.write!(tmp, body)
    File.rename!(tmp, path)
    context
  end

  def fake(context, instance \\ nil),
    do: context.fakes[instance || context.provider] || flunk("no fake agent for #{instance}")

  @doc """
  Every line the fake logged: `%{"start" => ...}` and `%{"recv" => message}`. Steps
  poll it while the fake runs, so a line the fake is still writing is left out.
  """
  def log(context, instance \\ nil) do
    path = Path.join(fake(context, instance).dir, "log.jsonl")

    case File.read(path) do
      {:ok, body} -> HalC2.Test.Jsonl.decode(body)
      {:error, :enoent} -> []
    end
  end

  @doc """
  How the fake was started, each time: `%{"argv", "cwd", "env"}`. The `cwd` is spelled
  as the steps spell paths, as a symlinked TMPDIR resolves in the fake's own.
  """
  def starts(context, instance \\ nil) do
    for %{"start" => start} <- log(context, instance),
        do: Map.update(start, "cwd", nil, &HalC2.Test.Mc.World.logical/1)
  end

  @doc "The messages the fake received with `method` (or answers, for `nil`)."
  def received(context, method, instance \\ nil),
    do: for(%{"recv" => %{} = msg} <- log(context, instance), msg["method"] == method, do: msg)

  @doc "The commands the fake Pi received with `type`."
  def received_type(context, type, instance \\ nil),
    do: for(%{"recv" => %{} = msg} <- log(context, instance), msg["type"] == type, do: msg)

  @doc "The fake's answer to its own request `method` (by the request's order)."
  def answers(context, instance \\ nil),
    do:
      for(
        %{"recv" => %{"id" => "fake-" <> _} = msg} <- log(context, instance),
        not Map.has_key?(msg, "method"),
        do: msg
      )

  @doc """
  Creates the thread `title` on the provider under test in the scenario's project,
  with `mode` as its runtime mode.
  """
  def thread(context, title \\ "Work", mode \\ "full-access", fields \\ %{}) do
    instance = context.provider

    context =
      World.create_thread(
        context,
        title,
        nil,
        Map.merge(
          %{
            "modelSelection" => %{"instanceId" => instance, "model" => "fake/one"},
            "runtimeMode" => mode
          },
          fields
        )
      )

    Map.put(context, :thread, title)
  end

  @doc """
  Sends a message in the scenario's thread, with `fields` on the command; returns the
  context with the reply.
  """
  def send_message(context, text, title \\ nil, fields \\ %{}) do
    thread_id = World.thread_id(context, title || context.thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "message.dispatch",
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => thread_id,
            "messageId" => "msg-#{System.unique_integer([:positive])}",
            "text" => text,
            "attachments" => []
          },
          fields
        )
      )

    context
  end

  @doc "Waits until the thread's latest run has `status`; returns the stream state."
  def await_run(context, status, title \\ nil) do
    World.await_stream(World.thread_id(context, title || context.thread), fn state ->
      case HalC2.StreamState.list(state, "run")
           |> Enum.max_by(& &1["requestedAt"], fn -> nil end) do
        %{"status" => ^status} -> state
        _ -> nil
      end
    end)
  end

  @doc "Waits until the thread has `count` runs that are all finished; returns the state."
  def await_runs(context, count, title \\ nil) do
    World.await_stream(World.thread_id(context, title || context.thread), fn state ->
      runs = HalC2.StreamState.list(state, "run")

      if length(runs) >= count and
           Enum.all?(runs, &(&1["status"] in ~w(completed failed interrupted cancelled))),
         do: state
    end)
  end

  @doc "Waits for a pending runtime request in the thread and returns it."
  def await_request(context, title \\ nil) do
    World.await_stream(World.thread_id(context, title || context.thread), fn state ->
      state
      |> HalC2.StreamState.list("runtime-request")
      |> Enum.find(&(&1["status"] == "pending"))
    end)
  end

  @doc "Answers a runtime request in the scenario's thread."
  def respond(context, request_id, response) do
    thread_id = World.thread_id(context, context.thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "runtime-request.respond",
            "commandId" => "cmd-#{System.unique_integer([:positive])}",
            "threadId" => thread_id,
            "requestId" => request_id
          },
          response
        )
      )

    context
  end

  @doc "The provider entry of `instance` in the MC's provider list, or nil."
  def entry(instance),
    do: Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == instance))

  @doc "Reads the instance's agent again now (the probe `server.refreshProviders` runs)."
  def probe(instance) do
    HalC2.Acp.reload(instance)
    entry(instance)
  end

  @doc """
  Subscribes the scenario's socket to the MC's config and returns
  `{providers, context}` from its first snapshot.
  """
  def open_config(context) do
    id = System.unique_integer([:positive])

    client =
      World.client(context)
      |> Mc.sub(id, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == id))
    providers = frame["config"]["providers"]

    {providers,
     context |> World.put_client(client) |> Map.merge(%{config_sub: id, providers: providers})}
  end

  @doc """
  Waits for a `config.providers` push on the config subscription whose list
  satisfies `fun`; returns `{providers, context}`.
  """
  def await_providers(context, fun, timeout \\ HalC2.Test.Wait.ms()) do
    context = if context[:config_sub], do: context, else: elem(open_config(context), 1)
    id = context.config_sub

    if fun.(context.providers) do
      {context.providers, context}
    else
      {frame, client} =
        Mc.await(
          World.client(context),
          &(&1["t"] == "config.providers" and &1["id"] == id and fun.(&1["providers"])),
          timeout
        )

      {frame["providers"],
       context |> World.put_client(client) |> Map.put(:providers, frame["providers"])}
    end
  end

  @doc "Turns an instance on the way a client does: rewriting the settings over the socket."
  def enable(context, instance, enabled \\ true) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings =
      put_in(
        settings,
        [Access.key("providers", %{}), Access.key(instance, %{}), "enabled"],
        enabled
      )

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    context
  end

  @doc "An instance's entry in a provider list."
  def find(providers, instance), do: Enum.find(providers || [], &(&1["instanceId"] == instance))

  @doc """
  Asserts that text generation ran the scenario's fake with every tool refused:
  the fake asks to read a file first and gets a cancellation, and it ran in a
  directory of its own rather than the project.
  """
  def assert_tools_refused(context) do
    assert [%{"result" => %{"outcome" => %{"outcome" => "cancelled"}}}] = answers(context)
    assert [%{"cwd" => cwd}] = starts(context)
    refute cwd == World.project(context).root
    :ok
  end

  @doc """
  Asserts the scenario's agent ran its tool without the user being asked: an ACP
  agent was told yes (allow once or always); the fake Pi's permission gate (HAL-C2's
  extension, set to the thread's mode) let the tool through without a dialog.
  """
  def assert_allowed(context) do
    case fake(context) do
      %{instance: "pi"} ->
        log = log(context)
        assert [] = for(%{"ui" => ui} <- log, do: ui)
        assert [_ | _] = for(%{"tool" => tool} <- log, do: tool)

      _ ->
        assert %{"result" => %{"outcome" => %{"outcome" => "selected", "optionId" => option}}} =
                 List.last(answers(context))

        assert option in ~w(once always)
    end

    :ok
  end
end
