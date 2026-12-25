unless Code.ensure_loaded?(HalC2Plugins.CodeReview.Checkout),
  do: Code.require_file("../../../../plugins/code-review/mc/checkout.ex", __DIR__)

defmodule HalC2.CodeReviewWriteBudgetPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine model of what the code-review plugin's checkouts
  (`HalC2Plugins.CodeReview.Checkout`) may write on disk (#2076): each review run has
  one budget for its fetch and one for its worktree with every submodule level in
  it, and each is charged only what that review wrote, while the reviews of a
  repository share one bare clone and its store of submodule objects.

  A fake remote `acme/api`, served over a fake `GIT_SSH_COMMAND`, has four pull
  requests:

  - `:small`, with a small submodule `lib`;
  - `:history`, which added #{div(300_000, 1000)} KB of incompressible data and took
    it out again, so its fetch writes more than the checkout bound into the shared
    clone while its worktree holds next to nothing, and `lib`;
  - `:nested`, with a submodule `mid` that has its own `leaf`, each level writing
    less than the checkout bound and the two together more;
  - `:huge`, whose head holds more than the fetch bound.

  The commands start a review of one of them in a worktree of its own, running it to
  its end or parking it as its first submodule update starts; let a parked review go
  on; run one for a sandbox, whose checkout is of a repository of its own (`own` of
  `prepare/8`), named the head of another pull request or a commit no one has; ask for one
  at a head that is refused; and restart
  the table of the attempts being held (`start/0`), as the plugin's restart does, while no
  review is parked. After every step:

  - a review that ended has the outcome its own pull request decides, whatever other
    reviews fetched or checked out while it was parked: `:small` and `:history` get
    their checkout and `lib`; `:nested` fails its submodule update saying it wrote
    more than the checkout bound; `:huge` fails its fetch saying it wrote more than
    the fetch bound;
  - a sandboxed review's repository has the objects of its own head and base and of the
    head it was named, if the clone has that, and no other object, whichever pull requests
    were fetched before; its index marks each submodule as not checked out, so git run in
    the checkout stays out of its folder; and nothing of it is left once its checkout is removed, or could
    not be made;
  - the clone holds no fetch's repository, and the attempt refs of exactly the reviews
    still parked;
  - a refused head left the clone with the objects it had;
  - the clone was made anew when a review began with it past its bound and none parked,
    and never else.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @checkout HalC2Plugins.CodeReview.Checkout
  @fetch_bytes 500_000
  @checkout_bytes 200_000
  # Less than `:history` and the submodules of `:nested` come to.
  @clone_bytes 350_000
  @prs [:small, :history, :nested, :huge]
  @numbers %{small: 1, history: 2, nested: 3, huge: 4}
  # A file of each pull request's deepest submodule, there once its checkout is whole.
  @deepest %{small: "lib/lib.txt", history: "lib/lib.txt", nested: "mid/leaf/leaf.bin"}
  @remote %{"url" => "https://github.com/acme/api.git"}

  setup_all do
    fx = Path.expand("../../tmp/prop/code-review-budget-#{System.pid()}", __DIR__)
    File.rm_rf!(fx)
    File.mkdir_p!(Path.join(fx, "holds"))
    remotes!(fx)

    ssh = Path.join(fx, "fake-ssh")

    File.write!(ssh, """
    #!/bin/sh
    for last; do :; done
    cd #{sh(fx <> "/remotes")} && exec sh -c "$last"
    """)

    # Git as the checkout runs it, but a submodule update run in a worktree whose
    # name has a file in `holds/` says so (`<name>.held`) and waits until it goes.
    git = Path.join(fx, "git")

    File.write!(git, """
    #!/bin/sh
    case "$*" in
      *" submodule update "*)
        hold=#{sh(fx <> "/holds/")}"$(basename "$PWD")"
        if [ -e "$hold" ]; then
          touch "$hold.held"
          while [ -e "$hold" ]; do sleep 0.05; done
        fi ;;
    esac
    exec git "$@"
    """)

    File.chmod!(ssh, 0o755)
    File.chmod!(git, 0o755)
    on_exit(fn -> File.rm_rf(fx) end)
    %{fx: fx}
  end

  property "a review is charged only what it wrote, once across its submodule levels",
           [numtests: HalC2.Prop.numtests(50), max_size: 10],
           %{fx: fx} do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("code-review-budget")
            Process.put(:case, %{fx: fx, home: home, clone: Path.join(home, "api.git")})
            HalC2.Prop.put_system_env("GIT_SSH_COMMAND", Path.join(fx, "fake-ssh"))
            # The plugin fetches GitHub over HTTPS, which the fake remote answers over SSH.
            HalC2.Prop.put_system_env("GIT_CONFIG_COUNT", "1")
            HalC2.Prop.put_system_env("GIT_CONFIG_KEY_0", "url.git@github.com:.insteadOf")
            HalC2.Prop.put_system_env("GIT_CONFIG_VALUE_0", "https://github.com/")
            HalC2.Prop.put_system_env("GIT_CONFIG_PARAMETERS", nil)
            HalC2.Prop.put_env(:git_command, Path.join(fx, "git"))
            HalC2.Prop.put_env(:code_review_fetch_bytes, @fetch_bytes)
            HalC2.Prop.put_env(:code_review_checkout_bytes, @checkout_bytes)
            HalC2.Prop.put_env(:code_review_clone_bytes, @clone_bytes)
            own_table()

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                let_all_go(fx)
                disown_table()
                HalC2.Prop.restore_env()
                File.rm_rf(home)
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

  # The model: the reviews started so far, and those parked with their pull request.
  def initial_state, do: %{next: 0, parked: %{}}

  def command(m) do
    parked = Map.keys(m.parked)

    frequency(
      [
        {4, {:call, __MODULE__, :review, [m.next, elements(@prs), boolean()]}},
        {3, {:call, __MODULE__, :sandboxed, [elements(@prs), elements([:unknown | @prs])]}},
        {2, {:call, __MODULE__, :refused, [elements(@prs)]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++ if(parked == [], do: [], else: [{4, {:call, __MODULE__, :let_go, [elements(parked)]}}])
    )
  end

  def precondition(m, {:call, _, :review, [n, pr, park?]}),
    do: n == m.next and not (park? and pr == :huge)

  def precondition(_m, {:call, _, :sandboxed, _}), do: true
  def precondition(_m, {:call, _, :refused, _}), do: true
  def precondition(m, {:call, _, :let_go, [n]}), do: Map.has_key?(m.parked, n)
  def precondition(m, {:call, _, :restart, []}), do: m.parked == %{}

  def next_state(m, _result, {:call, _, :review, [n, pr, park?]}) do
    m = %{m | next: n + 1}
    if park?, do: %{m | parked: Map.put(m.parked, n, pr)}, else: m
  end

  def next_state(m, _result, {:call, _, :sandboxed, _}), do: m
  def next_state(m, _result, {:call, _, :refused, _}), do: m

  def next_state(m, _result, {:call, _, :let_go, [n]}),
    do: %{m | parked: Map.delete(m.parked, n)}

  def next_state(m, _result, {:call, _, :restart, []}), do: m

  def postcondition(m, {:call, _, :review, [n, pr, park?]}, {{over?, anew?}, {outcome, left}}) do
    parked = if park?, do: Map.put(m.parked, n, pr), else: m.parked
    expected = if park?, do: :parked, else: expected(pr)
    outcome == expected and left == clean(parked) and anew? == (over? and m.parked == %{})
  end

  def postcondition(m, {:call, _, :sandboxed, [pr, _]}, {{over?, anew?}, {outcome, left}}) do
    expected = if pr == :huge, do: {:over, :fetch}, else: :only_its_own
    outcome == expected and left == clean(m.parked) and anew? == (over? and m.parked == %{})
  end

  def postcondition(m, {:call, _, :refused, [pr]}, {{over?, anew?}, {outcome, left}}) do
    expected = if pr == :huge, do: {:over, :fetch}, else: :refused
    outcome == expected and left == clean(m.parked) and anew? == (over? and m.parked == %{})
  end

  def postcondition(m, {:call, _, :let_go, [n]}, {outcome, left}),
    do: outcome == expected(m.parked[n]) and left == clean(Map.delete(m.parked, n))

  def postcondition(m, {:call, _, :restart, []}, left), do: left == clean(m.parked)

  # What a review of `pr` ends with, whatever else shares its clone.
  defp expected(:small), do: :ok
  defp expected(:history), do: :ok
  defp expected(:nested), do: {:over, :checkout}
  defp expected(:huge), do: {:over, :fetch}

  # What the clone holds between steps: no fetch's repository, and the attempt refs
  # of the reviews parked.
  defp clean(parked), do: %{incoming: [], attempts: Enum.sort(Map.values(parked))}

  # Commands.

  @doc false
  def review(n, pr, park?), do: begun(fn -> do_review(n, pr, park?) end)

  @doc false
  def sandboxed(pr, reviewed), do: begun(fn -> do_sandboxed(pr, reviewed) end)

  @doc false
  def refused(pr), do: begun(fn -> do_refused(pr) end)

  # What `fun`, which begins a review, answers, with whether the clone was past its bound
  # before it and whether it was made anew.
  defp begun(fun) do
    clone = Process.get(:case).clone
    over? = HalC2.Git.tree_bytes(clone) > @clone_bytes
    mark = Path.join(clone, "mark")
    marked? = File.write(mark, "") == :ok
    answer = fun.()
    {{over?, marked? and not File.exists?(mark)}, answer}
  end

  defp do_review(n, pr, park?) do
    %{fx: fx, home: home, clone: clone} = Process.get(:case)
    name = "review-#{n}"
    path = Path.join([home, "checkouts", name])
    hold = Path.join([fx, "holds", name])
    if park?, do: File.write!(hold, "")
    task = Task.async(fn -> run_review(clone, path, pr) end)

    if park? do
      # A review that ends before its submodule update is not parked: its outcome says so.
      case System.cmd("timeout", [
             "120",
             "sh",
             "-c",
             "until [ -e #{sh(hold <> ".held")} ]; do sleep 0.05; done"
           ]) do
        {_, 0} ->
          Process.put({:parked, n}, {task, path, hold})
          {:parked, left()}

        _ ->
          File.rm(hold)
          {{:not_parked, finish(task, path)}, left()}
      end
    else
      {finish(task, path), left()}
    end
  end

  defp do_sandboxed(pr, reviewed) do
    %{home: home, clone: clone} = Process.get(:case)
    dir = Path.join([home, "checkouts", "sandboxed"])
    path = Path.join(dir, "review")

    # The head it was named, as the clone has it from a review of that pull request.
    known =
      case git(clone, ["rev-parse", "-q", "--verify", head_ref(reviewed)]) do
        {sha, 0} -> [String.trim(sha)]
        _ -> []
      end

    own = if known == [], do: [String.duplicate("1", 40), nil], else: known

    prepared =
      @checkout.prepare(clone, path, @remote, @numbers[pr], "main", :any, nil, own)

    result =
      with {:ok, %{"repository" => repository} = checkout} <- prepared do
        # A clone made anew has it no more.
        known = Enum.filter(known, &match?({_, 0}, git(clone, ["cat-file", "-e", &1])))
        wanted = known ++ [checkout["headSha"], checkout["baseSha"]]
        {objects, 0} = git(clone, ["rev-list", "--objects", "--no-object-names" | wanted])

        {had, 0} =
          git(repository, ~w[cat-file --batch-all-objects --batch-check=%(objectname)])

        {at, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: path)

        # `S`: git looks into no submodule's folder, which the agent can write.
        {index, 0} = System.cmd("git", ~w(ls-files --stage -t), cd: path)
        links = for line <- lines(index), line =~ " 160000 ", do: line

        cond do
          (pr in [:small, :history, :nested] and links == []) or
              not Enum.all?(links, &String.starts_with?(&1, "S ")) ->
            {:submodules, links}

          String.trim(at) != checkout["headSha"] ->
            {:at, at}

          Enum.sort(lines(objects)) != Enum.sort(lines(had)) ->
            {:objects, objects, had}

          true ->
            :only_its_own
        end
      end

    :ok = @checkout.release()
    if match?({:ok, _}, prepared), do: :ok = @checkout.remove(clone, path)

    case File.ls(dir) do
      {:ok, [_ | _] = files} -> {{:left, files, result}, left()}
      _ -> {outcome(result), left()}
    end
  end

  defp do_refused(pr) do
    %{home: home, clone: clone} = Process.get(:case)
    path = Path.join([home, "checkouts", "refused"])
    had = objects(clone)
    prepared = @checkout.prepare(clone, path, @remote, @numbers[pr], "main", nil)
    :ok = @checkout.release()

    # Fewer when the clone was made anew first, which `anew?` tells.
    case {prepared, objects(clone) -- had} do
      {{:error, {:head, sha, [sha | _]}}, []} -> {:refused, left()}
      {_, []} -> {outcome(prepared), left()}
      {_, new} -> {{:kept, new}, left()}
    end
  end

  defp objects(clone) do
    case git(clone, ~w[cat-file --batch-all-objects --batch-check=%(objectname)]) do
      {out, 0} -> lines(out)
      _ -> []
    end
  end

  defp head_ref(:unknown), do: "refs/hal-c2/code-review/0/head"
  defp head_ref(pr), do: "refs/hal-c2/code-review/#{@numbers[pr]}/head"

  defp git(repository, args),
    do: System.cmd("git", ["--git-dir", repository | args], stderr_to_stdout: true)

  defp lines(out), do: String.split(out, "\n", trim: true)

  @doc false
  def let_go(n) do
    {task, path, hold} = Process.delete({:parked, n})
    File.rm!(hold)
    File.rm(hold <> ".held")
    {finish(task, path), left()}
  end

  @doc false
  def restart do
    disown_table()
    own_table()
    left()
  end

  # A review's checkout as the plugin's run makes it: the pull request's head in a
  # worktree of its own, then its submodules, the attempt it held let go after.
  defp run_review(clone, path, pr) do
    result =
      with {:ok, _} <- @checkout.prepare(clone, path, @remote, @numbers[pr], "main", :any) do
        case @checkout.submodules(clone, path, @remote) do
          :ok -> if File.regular?(Path.join(path, @deepest[pr])), do: :ok, else: :missing
          other -> other
        end
      end

    :ok = @checkout.release()
    result
  end

  defp finish(task, path) do
    result = Task.await(task, :infinity)
    :ok = @checkout.remove(Process.get(:case).clone, path)
    outcome(result)
  end

  # A failure past a bound, named by the step and the bound it went past.
  defp outcome({:error, reason} = error) when is_binary(reason) do
    cond do
      reason =~ ~r/^git fetch to .+ wrote more than #{@fetch_bytes} bytes$/ ->
        {:over, :fetch}

      reason =~ ~r/^git submodule to .+ wrote more than #{@checkout_bytes} bytes$/ ->
        {:over, :checkout}

      true ->
        error
    end
  end

  defp outcome(other), do: other

  # The clone's fetch repositories, and the pull requests its attempt refs are for.
  defp left do
    clone = Process.get(:case).clone
    incoming = Path.join(clone, "hal-c2-incoming")

    attempts =
      if File.dir?(clone) do
        {out, 0} =
          System.cmd("git", [
            "--git-dir",
            clone,
            "for-each-ref",
            "--format=%(refname)",
            "refs/hal-c2/code-review/"
          ])

        out
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn ref ->
          case Regex.run(~r{^refs/hal-c2/code-review/(\d+)/attempt-\d+/head$}, ref) do
            [_, number] -> [Enum.find(@prs, &(@numbers[&1] == String.to_integer(number)))]
            _ -> []
          end
        end)
        |> Enum.sort()
      else
        []
      end

    %{incoming: if(File.dir?(incoming), do: File.ls!(incoming), else: []), attempts: attempts}
  end

  # The table of the attempts being held belongs to the plugin's process; here to one
  # of the case's, which a restart replaces.
  defp own_table do
    test = self()

    owner =
      spawn(fn ->
        :ok = @checkout.start()
        send(test, {:table, self()})
        receive do: (:stop -> :ok)
      end)

    receive do: ({:table, ^owner} -> Process.put(:table, owner))
  end

  defp disown_table do
    if owner = Process.delete(:table) do
      ref = Process.monitor(owner)
      send(owner, :stop)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  # Lets every review still parked go and waits for it, so none outlives its case.
  defp let_all_go(fx) do
    for {{:parked, _}, {task, _path, hold}} <- Process.get() do
      File.rm(hold)
      File.rm(hold <> ".held")
      Task.await(task, :infinity)
    end

    for {{:parked, _} = key, _} <- Process.get(), do: Process.delete(key)
    File.rm_rf!(Path.join(fx, "holds"))
    File.mkdir_p!(Path.join(fx, "holds"))
  end

  # Fixtures: `remotes/acme/{api,lib,mid,leaf}.git`, and the pull requests of api.

  defp remotes!(fx) do
    lib = repo!(fx, "lib", %{"lib.txt" => "lib\n"})
    leaf = repo!(fx, "leaf", %{"leaf.bin" => :crypto.strong_rand_bytes(50_000)})

    mid =
      repo!(fx, "mid", %{"mid.bin" => :crypto.strong_rand_bytes(50_000)}, [
        {"leaf", "https://github.com/acme/leaf.git", leaf}
      ])

    api = repo!(fx, "api", %{"README.md" => "api\n"})

    pull!(api, 1, [{"lib", "https://github.com/acme/lib.git", lib}])

    pull!(api, 2, [{"lib", "https://github.com/acme/lib.git", lib}], fn seed ->
      File.write!(Path.join(seed, "history.bin"), :crypto.strong_rand_bytes(300_000))
      git!(seed, ["add", "history.bin"])
      git!(seed, ["commit", "-q", "-m", "Large history"])
      git!(seed, ["rm", "-q", "history.bin"])
    end)

    pull!(api, 3, [{"mid", "https://github.com/acme/mid.git", mid}])

    pull!(api, 4, [], fn seed ->
      File.write!(Path.join(seed, "huge.bin"), :crypto.strong_rand_bytes(800_000))
      git!(seed, ["add", "huge.bin"])
    end)
  end

  # A bare `remotes/acme/<name>.git` with one commit of `files` on `main`, and `subs`
  # (`{path, url, repo}`) as its submodules at their repositories' heads.
  defp repo!(fx, name, files, subs \\ []) do
    bare = Path.join(fx, "remotes/acme/#{name}.git")
    seed = Path.join(fx, "seed-#{name}")
    git!(fx, ["init", "-q", "--bare", "-b", "main", bare])
    git!(fx, ["init", "-q", "-b", "main", seed])
    for {file, body} <- files, do: File.write!(Path.join(seed, file), body)
    git!(seed, ["add", "."])
    submodules!(seed, subs)
    git!(seed, ["commit", "-q", "-m", "Start"])
    git!(seed, ["push", "-q", bare, "main:main"])
    %{bare: bare, seed: seed}
  end

  # Pull request `number`: commits on `main` that `change` makes, then `subs` as the
  # submodules, pushed to `refs/pull/<number>/head`.
  defp pull!(repo, number, subs, change \\ fn _ -> :ok end) do
    git!(repo.seed, ["checkout", "-q", "--detach", "main"])
    change.(repo.seed)
    submodules!(repo.seed, subs)
    git!(repo.seed, ["commit", "-q", "--allow-empty", "-m", "Pull request #{number}"])
    git!(repo.seed, ["push", "-q", repo.bare, "HEAD:refs/pull/#{number}/head"])
  end

  defp submodules!(_seed, []), do: :ok

  defp submodules!(seed, subs) do
    File.write!(
      Path.join(seed, ".gitmodules"),
      Enum.map_join(subs, fn {path, url, _} ->
        "[submodule \"#{path}\"]\n\tpath = #{path}\n\turl = #{url}\n"
      end)
    )

    git!(seed, ["add", ".gitmodules"])

    for {path, _url, sub} <- subs do
      sha = git!(sub.seed, ["rev-parse", "HEAD"])
      git!(seed, ["update-index", "--add", "--cacheinfo", "160000,#{sha},#{path}"])
    end

    :ok
  end

  defp git!(dir, args) do
    config = ~w(-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)

    {out, 0} =
      System.cmd("git", config ++ args,
        cd: dir,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
      )

    String.trim(out)
  end
end
