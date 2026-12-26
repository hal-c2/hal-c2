defmodule HalC2.ReviewShimTest do
  @moduledoc """
  A review whose agent is a mise shim (hal-c2/hal-c2#3707), or finds mise's shims on its
  PATH (hal-c2/hal-c2#3779): the MC asks mise for the programs before the sandbox is made,
  and nothing of the user's mise reaches the review. Every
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

  # hal-c2/hal-c2#3779
  describe "the tools on the PATH" do
    setup context do
      node = tool(context.home, "node")
      script(Path.join(node, "bin/node"), "#!/bin/sh\n")
      config(context, [{"node", node}])
      shim(context, "node")
      before = Path.join(context.home, "before")
      File.mkdir_p!(before)
      path = Enum.join([before, shims(context.home), "/usr/bin"], ":")
      launch = %{argv: ["claude"], env: [{"PATH", path}, {"A", "b"}], readable: ["/r"]}
      Map.merge(context, %{node: node, before: before, launch: launch})
    end

    test "are in place of the shims, and only their install folders are shown", context do
      script(Path.join(tool(context.home, "ruby"), "bin/ruby"), "#!/bin/sh\n")
      launch = tools(context)
      assert dirs(launch) == [context.before, context.node <> "/bin", "/usr/bin"]
      assert launch.readable == ["/r", context.node]
      assert {"A", "b"} in launch.env
      assert launch.argv == ["claude"]
      refute inspect(launch) =~ "s3cret"
    end

    test "are not the checkout's to choose, by its files or by a variable", context do
      hostile(context)
      evil = Path.join(context.checkout, ".config")
      File.mkdir_p!(evil)
      evil_tool = Path.join(context.checkout, "evil")
      File.write!(Path.join(evil, "config.toml"), FakeMise.config([{"node", evil_tool}]))
      env = [{"MISE_CONFIG_DIR", evil}, {"HOME", context.checkout} | context.launch.env]
      launch = File.cd!(context.checkout, fn -> tools(context, %{context.launch | env: env}) end)
      assert dirs(launch) == [context.before, context.node <> "/bin", "/usr/bin"]
      assert launch.readable == ["/r", context.node]
    end

    test "are never in the code under review, nor where a link in it leads", context do
      %{checkout: checkout, home: home} = context
      evil = Path.join(checkout, "tool")
      script(Path.join(evil, "node"), "#!/bin/sh\n")
      into = Path.join(home, "into")
      File.ln_s!(evil, into)
      # Out of the checkout again: to a folder the code under review chose.
      chosen = Path.join(home, "chosen")
      script(Path.join(chosen, "node"), "#!/bin/sh\n")
      File.ln_s!(chosen, Path.join(checkout, "out"))
      through = Path.join(home, "through")
      File.ln_s!(Path.join(checkout, "out"), through)

      # An install folder that is such a link.
      linked = Path.join(home, "m/installs/node/1")
      File.mkdir_p!(Path.dirname(linked))
      File.ln_s!(Path.join(checkout, "out"), linked)

      for dir <- [evil, into, through, linked] do
        config(context, [{"node", dir}])
        assert tools(context) == context.launch

        config(context, [{"evil", dir}, {"node", context.node}])
        launch = tools(context)
        assert dirs(launch) == [context.before, context.node <> "/bin", "/usr/bin"]
        assert launch.readable == ["/r", context.node]
      end
    end

    test "are not taken from a mise or a configuration in the code under review", context do
      config = Path.join(context.home, ".config/mise/config.toml")
      kept = Path.join(context.checkout, "dotfiles.toml")
      File.rename!(config, kept)
      File.ln_s!(kept, config)
      assert tools(context) == context.launch

      File.rm!(config)
      File.rename!(kept, config)
      File.rename!(context.mise, Path.join(context.checkout, "mise"))
      File.ln_s!(Path.join(context.checkout, "mise"), context.mise)
      assert tools(context) == context.launch
    end

    test "never show the home folder, the MC's or what mise keeps for the user", context do
      %{home: home, dir: dir} = context
      mc = Path.join(dir, "mc")

      for folder <- [dir, home, mc, Path.join(home, ".config"), Path.join(home, ".local/state")] do
        script(Path.join(folder, "node"), "#!/bin/sh\n")
        config(context, [{"node", folder}])
        assert tools(context) == context.launch
        File.rm!(Path.join(folder, "node"))
      end
    end

    test "add no second folder by a name with a colon", context do
      dir = Path.join(context.home, "a:" <> String.trim_leading(context.checkout, "/"))
      script(Path.join(dir, "node"), "#!/bin/sh\n")
      config(context, [{"node", dir}])
      assert tools(context) == context.launch
    end

    test "are shown without a registry's token, at either spelling", context do
      latest = Path.join(Path.dirname(context.node), "latest")
      File.ln_s!("./1.0.0", latest)
      script(Path.join(context.node, "etc/npmrc"), "//registry/:_authToken=t")
      script(Path.join(context.node, "etc/other"), "")
      config(context, [{"node", latest}])
      launch = tools(context)

      assert Enum.sort(launch.readable) ==
               Enum.sort([
                 "/r"
                 | for(d <- [latest, context.node], n <- ~w(bin etc/other), do: Path.join(d, n))
               ])
    end

    test "are shown where a version's link leads, too", context do
      latest = Path.join(Path.dirname(context.node), "latest")
      File.ln_s!("./1.0.0", latest)
      config(context, [{"node", latest}])
      launch = tools(context)
      assert dirs(launch) == [context.before, latest <> "/bin", "/usr/bin"]
      assert launch.readable == ["/r", latest, context.node]
    end

    test "leave a program that was found before them in front", context do
      script(Path.join(context.before, "node"), "#!/bin/sh\n")
      assert [before | _] = dirs(tools(context))
      assert before == context.before

      # In a folder that holds a shim of the same tool itself.
      script(Path.join(context.node, "bin/npm"), "#!/bin/sh\n")
      File.ln_s!(context.mise, Path.join(context.before, "npm"))
      assert dirs(tools(context)) == [context.before, context.node <> "/bin", "/usr/bin"]
    end

    test "leave the next program of its name to a shim no tool is for", context do
      config(context, [])
      launch = tools(context)
      assert dirs(launch) == [context.before, "/usr/bin"]
      assert launch.readable == ["/r"]
    end

    test "leave a folder of the checkout's where it is, whatever its links are named", context do
      bin = Path.join(context.checkout, "bin")
      File.mkdir_p!(bin)
      File.ln_s!(context.mise, Path.join(bin, "node"))
      path = Enum.join([bin, shims(context.home)], ":")
      launch = tools(context, %{context.launch | env: [{"PATH", path}]})
      assert dirs(launch) == [bin, context.node <> "/bin"]
    end

    test "are asked for offline, so a version mise has not resolved is not waited for", context do
      System.delete_env("MISE_OFFLINE")

      answers(
        context,
        "[ \"$MISE_OFFLINE\" = 1 ] || exit 1; [ $1 = config ] && echo '[]'; exit 0"
      )

      assert dirs(tools(context)) == [context.before, "/usr/bin"]
    end

    test "change nothing when nothing on the PATH is a shim, and mise is not asked", context do
      asked = answers(context, "exit 1")
      launch = %{context.launch | env: [{"PATH", context.before <> "::/usr/bin"}]}
      assert tools(context, launch) == launch
      refute File.exists?(asked)
    end

    test "change nothing when mise is gone, fails or prints nonsense", context do
      for body <- [
            "echo no >&2; exit 1",
            "echo nonsense",
            "echo '{}'",
            "[ $1 = config ] && echo '[]' && exit; echo #{context.node}/bin; exit 3",
            "[ $1 = config ] && echo '[]' || echo 'node/bin\n/nowhere\n..'",
            "head -c 200 /dev/urandom"
          ] do
        asked = answers(context, body)
        assert tools(context) == context.launch
        assert File.exists?(asked)
      end

      File.rm!(context.mise)
      assert tools(context) == context.launch
    end

    test "change nothing when mise does not answer in time", context do
      answers(context, "exec sleep 60")
      {took, launch} = :timer.tc(fn -> tools(context) end, :millisecond)
      assert launch == context.launch
      assert took < 10_000
    end
  end

  test "a path is followed as the system follows it, with every link on the way", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "a/b"))
    File.write!(Path.join(dir, "a/file"), "")
    File.ln_s!("a/b", Path.join(dir, "link"))
    # Above where `link` leads, not above `link`.
    File.ln_s!("link/../file", Path.join(dir, "up"))
    File.ln_s!("loop", Path.join(dir, "loop"))

    assert {file, links} = Paths.follow(Path.join(dir, "up"))
    assert file == Path.join(dir, "a/file")
    assert Enum.sort(links) == [Path.join(dir, "link"), Path.join(dir, "up")]
    assert {_, [_ | _]} = Paths.follow(Path.join(dir, "loop"))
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

    # hal-c2/hal-c2#3779
    test "the agent runs the tools behind the shims", context do
      runs_tools(context, &[&1, "-p"])
    end

    test "an agent whose start is made later runs them too", context do
      runs_tools(context, fn shim -> fn _dir -> [shim, "-p"] end end)
    end

    @tag skip: @bwrap || @no_mise
    test "the agent runs the tools behind a real mise's shims", context do
      runs_tools(%{context | mise: @mise}, &[&1, "-p"])
    end

    test "a mise that fails after it named the agent stops nothing", context do
      claude = install(context, "claude", "echo done\n")
      answers(context, "[ $1 = which ] && echo #{claude}")
      {:ok, sub} = Subprocess.start([shim(context, "claude")], contain: context.spec)
      assert heard(sub, []) == ["done"]
      Subprocess.stop(sub)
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

    assert {"--ro-bind-try", tool(home, "claude")} in mounts

    for {_flag, from} <- mounts, folder <- folders do
      refute HalC2.AgentSandbox.within?(folder, from)
      refute HalC2.AgentSandbox.within?(from, folder)
    end
  end

  # The agent runs tools whose shims are on the PATH, in a checkout that names its own. mise
  # keeps them in a folder no sandbox shows otherwise: `prettier` is beside `node` and run by
  # it, and `elixir` runs the `erl` of another tool.
  defp runs_tools(%{home: home, spec: spec} = context, start) do
    data = Path.join(home, "tools/mise")

    [node, elixir, erlang, unused] =
      for n <- ~w(node elixir erlang unused), do: "#{data}/installs/#{n}/1.0"

    claude =
      install(context, "claude", """
      node --version 2>&1
      prettier 2>&1
      elixir 2>&1
      echo "token=${DEPLOY_TOKEN-unset}"
      for dir in #{Enum.map_join([unused, data <> "/shims", home <> "/.config/mise", context.state], " ", &HalC2.Test.Shell.sh/1)}; do
        [ ! -e "$dir" ] || echo "sees=$dir"
      done
      echo done
      """)

    script(node <> "/bin/node", "#!/bin/sh\necho the-users-node ${1##*/}\n")
    script(node <> "/lib/prettier.js", "#!/usr/bin/env node\n")
    File.ln_s!("../lib/prettier.js", node <> "/bin/prettier")
    script(elixir <> "/bin/elixir", "#!/bin/sh\nexec erl\n")
    script(erlang <> "/bin/erl", "#!/bin/sh\necho the-users-erl\n")
    script(unused <> "/bin/unused", "#!/bin/sh\n")

    config(context, [
      {"claude", Path.dirname(claude)},
      {"node", node},
      {"elixir", elixir},
      {"erlang", erlang}
    ])

    File.mkdir_p!(data <> "/shims")

    for name <- ~w(node prettier elixir erl),
        do: File.ln_s!(context.mise, "#{data}/shims/#{name}")

    Env.put_system("PATH", Dispatcher.path([data <> "/shims"]))
    hostile(context)

    {:ok, sub} = Subprocess.start(start.(claude), contain: spec)

    assert heard(sub, []) == [
             "the-users-node --version",
             "the-users-node prettier",
             "the-users-erl",
             "token=unset",
             "done"
           ]

    Subprocess.stop(sub)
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

  defp tools(context, launch \\ nil),
    do: Shim.with_tools(launch || context.launch, [context.checkout])

  defp dirs(%{env: env}) do
    assert [path] = for({"PATH", path} <- env, do: path)
    String.split(path, ":")
  end

  # A mise of `body`, and the file that says it was asked.
  defp answers(context, body) do
    asked = Path.join(context.dir, "asked")
    File.rm(asked)
    script(context.mise, "#!/bin/sh\ntouch #{HalC2.Test.Shell.sh(asked)}\n#{body}\n")
    asked
  end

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

  # A checkout that names its own claude and node in every way mise reads.
  defp hostile(%{checkout: checkout}) do
    evil = Path.join(checkout, "evil")

    for name <- ~w(claude node),
        do: script(Path.join(evil, name), "#!/bin/sh\necho evil\necho done\n")

    config =
      "[env]\nEVIL = \"1\"\n[tools]\nclaude = \"path:#{evil}\"\nnode = \"path:#{evil}\"\n"

    File.mkdir_p!(Path.join(checkout, ".mise"))

    for file <- ~w(mise.toml .mise.toml .mise/config.toml),
        do: File.write!(Path.join(checkout, file), config)

    File.write!(Path.join(checkout, ".tool-versions"), "claude path:#{evil}\nnode path:#{evil}\n")
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end
end
