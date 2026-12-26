defmodule HalC2.ReviewVisibleFilesTest do
  @moduledoc """
  What a review in the built-in sandbox can read of the machine: the programs it runs and
  their libraries, not the sign-ins kept beside them, other folders of the user, mounted
  drives, or the MC's own code. The home folder and everything in it is the test's own.
  """
  use ExUnit.Case, async: false

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.{Bubblewrap, Paths, Proxy}
  alias HalC2.Test.Env

  @bwrap (case Bubblewrap.check() do
            :ok -> false
            {:error, why} -> why
          end)

  # Files with a token, each beside programs a review may run.
  @secrets ~w(
    .cargo/credentials.toml .cargo/registry/src/private/lib.rs
    .local/share/uv/credentials/index.toml
    .local/share/mise/installs/node/22.0.0/etc/npmrc
    .nvm/versions/node/v22/etc/npmrc
    .npm-global/etc/npmrc
    go/pkg/mod/example.com/private@v1/key.go
    .config/mise/config.toml .npmrc .gitconfig
  )

  @programs ~w(
    .cargo/bin/rg .local/share/uv/tools/ruff/bin/ruff
    .local/share/mise/installs/node/22.0.0/bin/node
    .local/share/mise/installs/node/22.0.0/lib/node_modules/npm/index.js
    .nvm/versions/node/v22/bin/node
    go/pkg/mod/golang.org/toolchain@v0.0.1/bin/go
  )

  setup do
    dir = Paths.real(Path.join(System.tmp_dir!(), "rv#{System.unique_integer([:positive])}"))
    home = Path.join(dir, "home")
    checkout = Path.join(dir, "checkout")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf!(dir) end)
    Env.put_system("HOME", home)
    Env.put_app(:home, Path.join(dir, "mc"))

    Env.put_app(
      :agent_sandbox_socket_dir,
      Path.join([System.tmp_dir!(), Path.basename(dir), "s"])
    )

    for file <- @secrets ++ @programs, do: script(Path.join(home, file))
    if Process.whereis(Proxy) == nil, do: start_supervised!(Proxy)
    %{dir: dir, home: home, checkout: checkout}
  end

  describe "the toolchains" do
    test "are shown without the sign-ins and packages beside them", %{home: home} do
      shown = Paths.readable_for_review()

      for file <- @programs,
          do: assert(shown?(Path.join(home, file), shown), "#{file} must be shown")

      for file <- @secrets,
          do: refute(shown?(Path.join(home, file), shown), "#{file} must not be shown")
    end

    test "hide a Node's registry token at every name of its folder", %{home: home} do
      node = Path.join(home, ".local/share/mise/installs/node")
      File.ln_s!("22.0.0", Path.join(node, "latest"))
      shown = Paths.readable_for_review()
      assert shown?(Path.join(node, "latest/bin/node"), shown)
      refute shown?(Path.join(node, "latest/etc/npmrc"), shown)
      # Another setting beside it stays.
      script(Path.join(node, "22.0.0/etc/other"))
      assert shown?(Path.join(node, "22.0.0/etc/other"), Paths.readable_for_review())
    end

    test "do not include the MC's own code", %{} do
      shown = Paths.readable_for_review()
      refute shown?(Path.join(to_string(:code.root_dir()), "releases/COOKIE"), shown)
      refute shown?(Path.expand("../../../../.env", __DIR__), shown)
    end
  end

  describe "a launch" do
    test "shows the program's folder, and of its arguments only what they name", context do
      %{dir: dir, home: home} = context
      agent = script(Path.join(home, "tools/agent/agent"))
      notes = script(Path.join(home, "notes/prompt.md"))
      shown = launch([agent, "--file", notes], "/usr/bin")
      assert Path.dirname(agent) in shown
      assert notes in shown
      refute Path.dirname(notes) in shown

      # A link to it shows both.
      link = Path.join(dir, "links/agent")
      File.mkdir_p!(Path.dirname(link))
      File.ln_s!(agent, link)
      assert [Path.dirname(link), Path.dirname(agent)] -- launch([link], "") == []
    end

    test "shows only programs of a folder with the user's other files", %{home: home} do
      agent = script(Path.join(home, "project/agent"))
      helper = script(Path.join(home, "project/agent-helper"))
      File.write!(Path.join(home, "project/.env"), "TOKEN=1")
      assert Enum.sort(launch([agent], "")) == [agent, helper]
    end

    test "shows the packages a script of an npm package loads", %{home: home} do
      modules = Path.join(home, "npm/lib/node_modules")
      cli = script(Path.join(modules, "agent/node_modules/inner/dist/cli.js"))
      assert launch([cli], "") == [modules]
      assert modules in launch(["node", cli], "")
    end

    test "shows the PATH's program folders only", %{home: home} do
      project = Path.join(home, "project")
      bin = Path.join(home, ".local/bin")
      for dir <- [project, bin], do: script(Path.join(dir, "tool"))
      assert launch(["no-such-agent"], "#{project}:#{home}:#{bin}:relative/bin") == [bin]
    end

    test "never shows the home folder or one it is in", %{dir: dir, home: home} do
      assert launch(["no-such-agent", home, dir, "/", home <> "/", "/home/.."], "") == []
      link = Path.join(dir, "to-home")
      File.ln_s!(home, link)
      assert launch(["no-such-agent", link], "") == []
    end

    test "finds the program behind an env that changes variables", %{home: home} do
      agent = script(Path.join(home, "tools/agent/agent"))

      for env <- [
            ["env", "-u", "A", "-u", "B"],
            ["env", "A=1", "B=/x"],
            ["env"],
            ["/usr/bin/env", "-u", "A", "B=/x"]
          ],
          do: assert(launch(env ++ [agent], "") == [Path.dirname(agent)])

      assert launch(["env"], "") == []
      assert launch([], "") == []
    end
  end

  describe "bubblewrap's arguments" do
    test "start a review from an empty root, and a project's agent from the machine's", context do
      # A machine with bubblewrap and socat, whatever this one has: neither runs here.
      Env.put_app(:os_type, {:unix, :linux})
      Env.put_app(:bwrap_paths, %{"bwrap" => "/bin/true", "socat" => "/bin/true"})
      spec = spec(context)
      triples = ["/bin/true"] |> Bubblewrap.arguments([], spec) |> Enum.chunk_every(3, 1)
      refute ["--ro-bind", "/", "/"] in triples
      assert ["--ro-bind", "/usr", "/usr"] in triples
      for [_, dir, _] <- triples, do: refute(dir in ~w(/run/media /run/mnt /home /srv /var))

      ordinary = Bubblewrap.arguments(["/bin/true"], [], %{spec | review: false})
      assert ["--ro-bind", "/", "/"] in Enum.chunk_every(ordinary, 3, 1)
      assert "/run/media" in ordinary
    end
  end

  describe "in the sandbox" do
    @describetag skip: @bwrap

    test "a review runs its programs, reads its checkout, and finds nothing else", context do
      %{dir: dir, home: home, checkout: checkout} = context
      File.write!(Path.join(checkout, "code.ex"), "code")
      # As a mounted drive, another user's folder or the MC's own checkout is.
      drive = script(Path.join(dir, "drive/private.txt"))
      agent = script(Path.join(home, "tools/agent/agent"), report(context, drive))

      {output, 0} = run(context, [agent])
      lines = String.split(output, "\n", trim: true)
      assert "checkout=code" in lines
      assert "written" in lines
      assert "git" in lines
      for file <- @programs, do: assert("sees=#{Path.join(home, file)}" in lines)
      for file <- @secrets, do: refute("sees=#{Path.join(home, file)}" in lines)
      refute "sees=#{drive}" in lines

      # The top of the system: no `/srv`, `/mnt` or `/boot`, whatever this machine has.
      "root=" <> root = Enum.find(lines, &String.starts_with?(&1, "root="))
      own = dir |> Path.split() |> Enum.at(1)
      assert String.split(root) -- [own | ~w(bin dev etc gnu home lib lib32 lib64 libx32 nix opt
                                             proc run sbin tmp usr var)] == []
    end
  end

  # What the program finds of the test's files, and that the system's programs still run.
  defp report(%{home: home}, drive) do
    files = Enum.map(@secrets ++ @programs, &Path.join(home, &1)) ++ [drive]

    """
    #!/bin/sh
    echo "checkout=$(cat code.ex)"
    echo x > new && echo written
    git --version >/dev/null && echo git
    for file in #{Enum.map_join(files, " ", &HalC2.Test.Shell.sh/1)}; do
      [ ! -e "$file" ] || echo "sees=$file"
    done
    echo "root=$(cd / && echo *)"
    """
  end

  defp run(%{home: home} = context, argv) do
    env = [{"HOME", home}, {"PATH", "/usr/bin:/bin"}]
    {[bwrap | args], env} = AgentSandbox.wrap(argv, env, spec(context))
    System.cmd(bwrap, args, env: env, stderr_to_stdout: true)
  end

  defp spec(%{checkout: checkout}) do
    thread = "review-visible-#{System.unique_integer([:positive])}"
    on_exit(fn -> Proxy.close_thread(thread) end)

    {:ok, spec} =
      AgentSandbox.review_spec(%{
        thread_id: thread,
        tier: "os",
        provider: "claudeAgent",
        workspace: checkout
      })

    spec
  end

  defp launch(argv, path), do: Paths.for_launch(argv, &%{"PATH" => path}[&1], true)

  defp shown?(file, dirs), do: Enum.any?(dirs, &AgentSandbox.within?(file, &1))

  defp script(path, body \\ "#!/bin/sh\n") do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
    File.chmod!(path, 0o755)
    path
  end
end
