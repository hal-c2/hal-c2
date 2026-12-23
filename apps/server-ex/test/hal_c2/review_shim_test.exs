defmodule HalC2.ReviewShimTest do
  @moduledoc """
  A review whose agent is a mise shim (hal-c2/hal-c2#3707): the MC resolves the shim
  before the sandbox is made, and nothing of the user's mise reaches the review. Every
  folder mise reads or writes here is the test's own.
  """
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox.{Bubblewrap, Paths, Proxy, Shim}
  alias HalC2.ReviewSandbox
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.{Dispatcher, Env, FakeMise, FakeSystemd}

  @moduletag capture_log: true

  @bwrap (case Bubblewrap.check() do
            :ok -> false
            {:error, why} -> why
          end)

  @mise System.find_executable("mise")
  @no_mise if(@mise == nil, do: "needs mise", else: false)

  setup do
    # Where it leads, as the sandbox's mounts name it.
    dir = Paths.real(Path.join(System.tmp_dir!(), "rs#{System.unique_integer([:positive])}"))
    home = Path.join(dir, "home")
    checkout = Path.join(home, "work/checkout")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {name, _} <- System.get_env(),
        String.starts_with?(name, ["MISE_", "__MISE_", "XDG_"]) do
      Env.put_system(name, "")
      System.delete_env(name)
    end

    Env.put_system("HOME", home)
    Env.put_system("PATH", Dispatcher.path([shims(home)]))
    Env.put_system("MISE_OFFLINE", "1")
    # A temp folder may be inside the real home, whose config mise would find above this one.
    Env.put_system("MISE_CEILING_PATHS", dir)
    Env.put_app(:home, Path.join(dir, "mc"))

    mise = FakeMise.write!(Path.join(home, ".local/bin/mise"))
    context = %{dir: dir, home: home, checkout: checkout, mise: mise}
    config(context, [{"claude", tool(home, "claude")}])
    context
  end

  describe "the program" do
    for name <- ~w(claude codex grok opencode pi muse) do
      test "of a #{name} shim is what mise runs in the user's home folder", context do
        name = unquote(name)
        dir = tool(context.home, name)
        program = script(Path.join(dir, name), "#!/bin/sh\n")
        config(context, [{name, dir}])
        shim = shim(context, name)

        for exe <- [name, shim],
            do:
              assert(
                {:ok, %{argv: [^program, "serve"], env: [{"A", "b"}], readable: [^dir]}} =
                  resolve(context, [exe, "serve"], [{"A", "b"}])
              )

        unset = ["env", "-u", "CLAUDECODE", "-u", "META_API_KEY"]
        assert {:ok, %{argv: argv}} = resolve(context, unset ++ [name, "serve"])
        assert argv == unset ++ [program, "serve"]
      end
    end

    test "is not the checkout's to choose", context do
      claude = install(context, "claude")
      shim = shim(context, "claude")
      hostile(context)

      assert {:ok, %{argv: [^claude]}} =
               File.cd!(context.checkout, fn -> resolve(context, [shim]) end)
    end

    test "is refused when it is in the code under review, at either spelling", context do
      evil = Path.join(context.checkout, "tool")
      script(Path.join(evil, "claude"), "#!/bin/sh\n")
      shim = shim(context, "claude")
      config(context, [{"claude", evil}])
      assert refused(context, [shim]) =~ "in the code under review"

      link = Path.join(context.home, "link")
      File.ln_s!(evil, link)
      config(context, [{"claude", link}])
      assert refused(context, [shim]) =~ "in the code under review"
    end

    test "that is no shim is started as it was given", context do
      claude = install(context, "claude")
      # What a version manager's `latest` and an installer's launcher look like.
      link = Path.join(context.home, ".local/bin/claude")
      File.ln_s!(claude, link)
      bare = ["env", "claude-is-not-installed"]

      for argv <- [[claude, "-p"], [link, "-p"], ["sh", "-c", "exit"], ["not-installed"], bare],
          do:
            assert(
              resolve(context, argv, [{"A", "b"}]) ==
                {:ok, %{argv: argv, env: [{"A", "b"}], readable: []}}
            )
    end

    test "is found without mise when nothing is a shim", context do
      claude = install(context, "claude")
      File.rm!(context.mise)
      assert {:ok, %{argv: [^claude], env: [], readable: []}} = resolve(context, [claude])
    end

    test "behind Omarchy's dispatcher is put ahead on its PATH", context do
      claude = install(context, "claude")
      shim(context, "claude")
      dispatcher = Dispatcher.write(context.dir, "claude")
      path = Dispatcher.path([Path.dirname(dispatcher), shims(context.home)])

      assert {:ok, %{argv: [^dispatcher, "-p"], env: [{"PATH", path}]}} =
               resolve(context, [dispatcher, "-p"], [{"PATH", path}])

      assert {^claude, 0} = System.cmd(dispatcher, [], env: [{"PATH", path}])
    end
  end

  describe "a script's interpreter" do
    setup context do
      node = Path.join(context.home, ".local/share/mise/installs/node/22.0.0")
      script(Path.join(node, "bin/node"), "#!/bin/sh\necho the-users-node\n")
      launcher = script(Path.join(node, "bin/codex"), "#!/usr/bin/env node\n")
      shim(context, "node")
      %{node: node, launcher: launcher}
    end

    test "that is a shim is resolved, whether or not the script is one", context do
      %{node: node, launcher: launcher} = context
      config(context, [{"node", node}])

      for exe <- [launcher, shim(context, "codex")] do
        assert {:ok, %{argv: [^launcher], env: [{"PATH", path}]} = launch} =
                 resolve(context, [exe])

        assert launch.readable |> Enum.uniq() == [node]
        assert {"the-users-node\n", 0} = System.cmd(launcher, [], env: [{"PATH", path}])
      end
    end

    test "that mise cannot find stops the review", context do
      config(context, [])
      assert refused(context, [context.launcher]) =~ "mise finds no node for it"
    end

    # Cursor's agent, and the npm agents of the ACP registry.
    test "that is the program itself is resolved", context do
      config(context, [{"node", context.node}])
      node = Path.join(context.node, "bin/node")
      assert {:ok, %{argv: [^node, "/agent.mjs"]}} = resolve(context, ["node", "/agent.mjs"])
    end
  end

  describe "a shim that leads nowhere" do
    test "says what mise said and what to do", context do
      shim = shim(context, "claude")
      config(context, [])
      said = refused(context, [shim])
      assert said =~ "claude is run by mise, and mise finds no claude for it"
      assert said =~ "(mise ERROR claude is not a mise bin. Perhaps you need to install it first)"
      assert said =~ "mise install"
      assert said =~ "Binary path under Settings › Providers"
    end

    test "names a mise that is gone, for a path and for a name", context do
      shim = shim(context, "claude")
      File.rm!(context.mise)

      for exe <- [shim, "claude"],
          do: assert(refused(context, [exe]) =~ "the mise it runs through is not at")
    end

    test "is not taken for the program mise names", context do
      dir = tool(context.home, "claude")
      File.mkdir_p!(dir)
      File.ln_s!(context.mise, Path.join(dir, "claude"))
      config(context, [{"claude", dir}])
      assert refused(context, [shim(context, "claude")]) =~ "cannot be run"
    end
  end

  describe "in the sandbox" do
    @describetag skip: @bwrap

    setup context do
      # At its short spelling: a socket's path has a limit.
      sockets = Path.join([System.tmp_dir!(), Path.basename(context.dir), "s"])
      Env.put_app(:agent_sandbox_socket_dir, sockets)
      if Process.whereis(Proxy) == nil, do: start_supervised!(Proxy)
      if Process.whereis(ReviewSandbox) == nil, do: start_supervised!(ReviewSandbox)
      if Process.whereis(Orphans) == nil, do: start_supervised!(Orphans)
      Env.put_app(:review_sandbox_proxy, %{base: "http://127.0.0.1:8317", key: "test-key"})
      Env.put_app(:durable_programs, false)
      FakeSystemd.install!()

      on_exit(fn ->
        FakeSystemd.uninstall!()
        Scopes.reset()
      end)

      # What mise keeps for the user, at its usual folders and where the MC's own
      # variables would send it.
      state = Path.join(context.home, ".local/state/mise")
      File.mkdir_p!(Path.join(state, "trusted-configs"))
      File.mkdir_p!(shims(context.home))
      File.write!(Path.join(context.home, ".config/mise/age.txt"), "AGE-SECRET-KEY-1")
      Env.put_system("MISE_CONFIG_DIR", Path.join(context.home, ".config/mise"))
      Env.put_system("MISE_STATE_DIR", state)
      Env.put_system("DEPLOY_TOKEN", "s3cret")
      Map.merge(context, %{state: state, spec: spec(context)})
    end

    test "a shim starts with nothing of the user's mise", context do
      starts_clean(context)
    end

    @tag skip: @bwrap || @no_mise
    test "a real mise's shim starts with nothing of the user's mise", context do
      starts_clean(%{context | mise: @mise})
    end

    test "a shim that leads nowhere starts nothing", context do
      config(context, [])
      shim = shim(context, "claude")
      assert {:error, said} = Subprocess.start([shim], contain: context.spec)
      assert said =~ "The review did not start: "
      assert FakeSystemd.events() |> Enum.filter(&(&1["event"] == "wrap")) == []
    end
  end

  defp starts_clean(%{home: home, spec: spec} = context) do
    folders = [Path.join(home, ".config/mise"), context.state]

    claude =
      install(context, "claude", """
      echo "ran=$0"
      echo "token=${DEPLOY_TOKEN-unset} config=${MISE_CONFIG_DIR-unset} state=${MISE_STATE_DIR-unset}"
      for dir in #{Enum.map_join(folders, " ", &HalC2.Test.Shell.sh/1)}; do
        [ ! -e "$dir" ] || echo "sees=$dir"
      done
      echo done
      """)

    hostile(context)
    {:ok, sub} = Subprocess.start([shim(context, "claude"), "-p"], contain: spec)

    assert heard(sub, []) == [
             "ran=#{claude}",
             "token=unset config=unset state=unset",
             "done"
           ]

    Subprocess.stop(sub)

    # The mounts themselves: none is in, or above, what mise keeps for the user.
    {:ok, launch} = resolve(context, [shim(context, "claude")])
    env = HalC2.AgentSandbox.env(launch.env, spec)
    spec = %{spec | readable: spec.readable ++ launch.readable}
    refute env |> Enum.any?(fn {_, value} -> value =~ "s3cret" end)

    mounts =
      for [flag, from, _to] <-
            launch.argv |> Bubblewrap.arguments(env, spec) |> Enum.chunk_every(3, 1),
          flag in ~w(--bind --bind-try --ro-bind --ro-bind-try),
          HalC2.AgentSandbox.within?(from, home),
          do: {flag, from}

    assert {"--ro-bind-try", Path.join(home, ".local/share/mise")} in mounts

    for {_flag, from} <- mounts, folder <- folders do
      refute HalC2.AgentSandbox.within?(folder, from)
      refute HalC2.AgentSandbox.within?(from, folder)
    end
  end

  # What the program wrote, to its last line or its end.
  defp heard(sub, lines) do
    if List.last(lines) == "done" do
      lines
    else
      receive do
        {:subprocess_lines, _, more} ->
          Subprocess.ack(sub)
          heard(sub, lines ++ more)

        {:subprocess_eof, _} ->
          lines ++ [Subprocess.stderr_tail(sub)]
      after
        10_000 -> lines
      end
    end
  end

  defp spec(%{checkout: checkout}) do
    thread = "review-shim-#{System.unique_integer([:positive])}"
    on_exit(fn -> ReviewSandbox.close(thread, nil, "code-review") end)

    {:ok, _} =
      ReviewSandbox.open(%{
        thread_id: thread,
        owner: "code-review",
        tier: "os",
        instance: "claudeAgent",
        checkout: checkout,
        minutes: 10,
        tokens: 1_000
      })

    ids = %{thread: thread, driver: "claudeAgent", instance: "claudeAgent"}
    {:ok, spec} = ReviewSandbox.for_turn(%{ids: ids})
    spec
  end

  defp resolve(context, argv, env \\ []), do: Shim.resolve(argv, env, [context.checkout])

  defp refused(context, argv) do
    assert {:error, said} = resolve(context, argv)
    said
  end

  # --- the user's mise -------------------------------------------------------------------

  defp shims(home), do: Path.join(home, ".local/share/mise/shims")
  defp tool(home, name), do: Path.join(home, ".local/share/mise/installs/#{name}/1.0.0")

  defp shim(context, name) do
    path = Path.join(shims(context.home), name)
    File.mkdir_p!(Path.dirname(path))
    File.rm(path)
    File.ln_s!(context.mise, path)
    path
  end

  defp install(context, name, body \\ "echo \"$0\" | tr -d '\\n'\n"),
    do: script(Path.join(tool(context.home, name), name), "#!/bin/sh\n" <> body)

  defp config(context, tools) do
    path = Path.join(context.home, ".config/mise/config.toml")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, FakeMise.config(tools))
  end

  # A checkout that names its own claude in every way mise reads.
  defp hostile(%{checkout: checkout}) do
    evil = Path.join(checkout, "evil")
    script(Path.join(evil, "claude"), "#!/bin/sh\necho evil\necho done\n")
    config = "[env]\nEVIL = \"1\"\n[tools]\nclaude = \"path:#{evil}\"\n"
    File.mkdir_p!(Path.join(checkout, ".mise"))

    for file <- ~w(mise.toml .mise.toml .mise/config.toml),
        do: File.write!(Path.join(checkout, file), config)

    File.write!(Path.join(checkout, ".tool-versions"), "claude path:#{evil}\n")
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end
end
