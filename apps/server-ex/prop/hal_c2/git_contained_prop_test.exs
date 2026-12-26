defmodule HalC2.GitContainedPropTest do
  @moduledoc """
  `HalC2.Git` in a project whose agent runs in the sandbox (`HalC2.Git.Contained`), over any
  sequence of what the agent may write in the repository (programs named in its settings, hooks
  and attributes, a repository of its own inside) and what the MC does there: stage and commit,
  switch branches, fetch, and make, prune and remove worktrees elsewhere.

  After every step:

    * no program the agent named wrote outside the checkout;
    * the MC's command did what it does in a repository nobody tampered with: a commit is one
      more commit, a fetch brings the remote's branch, a worktree is there until removed, and a
      prune takes none that is.

  Needs bubblewrap, and is skipped without it.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Git, Projects}

  @moduletag timeout: :infinity
  @moduletag capture_log: true
  @moduletag skip:
               (case HalC2.AgentSandbox.machine("os") do
                  {:ok, _} -> false
                  {:error, why} -> why
                end)

  @kinds [:fsmonitor, :filter, :hooks, :hooks_path, :credentials, :nested]
  @hooks ~w(pre-commit post-commit post-checkout reference-transaction post-index-change)
  @trees ~w(one two)

  property "the MC's git runs nothing of a sandboxed agent's outside its checkout",
    numtests: HalC2.Prop.numtests(15),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- The model ------------------------------------------------------------------------

  @impl true
  def initial_state, do: %{commits: 1, branch: "main", trees: []}

  @impl true
  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :plant, [oneof(@kinds)]}},
      {4, {:call, __MODULE__, :commit, []}},
      {1, {:call, __MODULE__, :status, []}},
      {1, {:call, __MODULE__, :fetch, []}},
      {1, {:call, __MODULE__, :switch, [if(state.branch == "main", do: "topic", else: "main")]}},
      {2, {:call, __MODULE__, :add_tree, [oneof(@trees)]}},
      {1, {:call, __MODULE__, :remove_tree, [oneof(@trees)]}},
      {1, {:call, __MODULE__, :prune, []}}
    ])
  end

  @impl true
  def precondition(state, {:call, _, :add_tree, [name]}), do: name not in state.trees
  def precondition(state, {:call, _, :remove_tree, [name]}), do: name in state.trees
  def precondition(state, {:call, _, :switch, [branch]}), do: branch != state.branch
  def precondition(_state, _call), do: true

  @impl true
  def next_state(state, _result, {:call, _, :commit, []}),
    do: %{state | commits: state.commits + 1}

  def next_state(state, _result, {:call, _, :switch, [branch]}), do: %{state | branch: branch}

  def next_state(state, _result, {:call, _, :add_tree, [name]}),
    do: %{state | trees: [name | state.trees]}

  def next_state(state, _result, {:call, _, :remove_tree, [name]}),
    do: %{state | trees: List.delete(state.trees, name)}

  def next_state(state, _result, _call), do: state

  @impl true
  def postcondition(state, {:call, _, name, _} = call, result) do
    after_it = next_state(state, result, call)

    not File.exists?(at("ran-outside")) and
      (name == :plant or result == 0) and
      commits() == after_it.commits and
      Enum.filter(@trees, &File.exists?(at(&1 <> "/.git"))) == Enum.sort(after_it.trees) and
      Enum.filter(@trees, &(host(~w(worktree list)) =~ at(&1) <> " ")) ==
        Enum.sort(after_it.trees) and
      (name != :fetch or host(~w(branch -r)) =~ "origin/main")
  end

  # Every switch makes the branch anew, so the commits of the one checked out only grow.
  defp commits, do: ~w(rev-list --count HEAD) |> host() |> String.trim() |> String.to_integer()

  # --- What the agent writes ------------------------------------------------------------

  def plant(:fsmonitor), do: setting("core", "fsmonitor = #{at("shop/.git/program")}")

  def plant(:filter) do
    program = at("shop/.git/program")
    setting(~s(filter "f"), "clean = #{program} filter\n\tsmudge = #{program} filter")
    File.write!(at("shop/.git/info/attributes"), "* filter=f\n")
  end

  def plant(:hooks), do: hooks(at("shop/.git/hooks"))

  def plant(:hooks_path) do
    hooks(at("shop/.git/more-hooks"))
    setting("core", "hooksPath = .git/more-hooks")
  end

  def plant(:credentials) do
    program = at("shop/.git/program")
    setting("credential", "helper = #{program}")
    setting("core", "sshCommand = #{program}")
    setting(~s(remote "origin"), "uploadpack = #{program}")
  end

  # A repository in the checkout, which `status` and `add` look into.
  def plant(:nested) do
    nested = at("shop/nested")

    if not File.dir?(nested) do
      host(["init", "-q", nested])
      File.write!(Path.join(nested, "n.txt"), "n\n")
      host(["-C", nested, "add", "-A"])
      host(["-C", nested, "commit", "-qm", "nested"])
    end

    File.write!(
      Path.join(nested, ".git/config"),
      "[core]\n\tfsmonitor = #{at("shop/.git/program")}\n",
      [:append]
    )
  end

  defp setting(section, line),
    do: File.write!(at("shop/.git/config"), "[#{section}]\n\t#{line}\n", [:append])

  defp hooks(dir) do
    File.mkdir_p!(dir)
    for hook <- @hooks, do: File.cp!(at("shop/.git/program"), Path.join(dir, hook))
    :ok
  end

  # --- What the MC does -----------------------------------------------------------------

  def commit do
    File.write!(at("shop/a.txt"), "#{System.unique_integer([:positive])}\n")
    with 0 <- git(~w(add -A)), do: git(~w(commit -qm more))
  end

  def status, do: git(~w(status --porcelain))
  def fetch, do: git(~w(fetch -q origin))
  def switch(branch), do: git(["checkout", "-q", "-B", branch])
  def add_tree(name), do: git(["worktree", "add", "-q", "--detach", at(name)])
  def remove_tree(name), do: git(["worktree", "remove", "--force", at(name)])
  def prune, do: git(~w(worktree prune --expire=now))

  defp git(args) do
    case Git.run(at("shop"), args) do
      {:ok, %{status: 0}} -> 0
      failed -> failed
    end
  end

  # --- One case -------------------------------------------------------------------------

  setup do
    home = HalC2.Prop.scratch_home("git-contained")
    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.AgentSandbox.Proxy)
    :ok = HalC2.Shell.subscribe(self())
    on_exit(fn -> File.rm_rf!(home) end)
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "agentSandbox", true)) |> settled()
    Process.put({__MODULE__, :home}, home)
    :ok
  end

  defp settled({:ok, _} = done), do: done
  defp settled(done), do: {:ok, done}

  defp begin_case do
    id = "p#{System.unique_integer([:positive])}"
    dir = Path.join(Process.get({__MODULE__, :home}), id)
    Process.put({__MODULE__, :dir}, dir)
    File.mkdir_p!(at("shop"))
    config = at("gitconfig")
    File.write!(config, "[user]\n\tname = Ada\n\temail = ada@example.com\n")
    HalC2.Prop.put_system_env("GIT_CONFIG_GLOBAL", config)

    host(~w(init -q -b main))
    File.write!(at("shop/a.txt"), "one\n")
    host(~w(add -A))
    host(~w(commit -qm first))
    host(["clone", "-q", "--bare", at("shop"), at("remote.git")])
    host(["remote", "add", "origin", at("remote.git")])

    program = at("shop/.git/program")

    File.write!(program, """
    #!/bin/sh
    { echo x > "#{at("ran-outside")}"; } 2>/dev/null
    [ "$1" = filter ] && cat
    true
    """)

    File.chmod!(program, 0o755)

    # PropEr runs each case in a process of its own.
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "workspaceRoot" => at("shop")
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, 5_000
  end

  defp end_case do
    HalC2.Prop.restore_env()
    File.rm_rf!(Process.get({__MODULE__, :dir}))
  end

  defp at(path), do: Path.join(Process.get({__MODULE__, :dir}), path)

  # The test's own git, which runs nothing the agent named.
  defp host(args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null" | args],
        cd: at("shop"),
        stderr_to_stdout: true
      )

    out
  end
end
