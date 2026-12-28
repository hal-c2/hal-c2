defmodule HalC2.Steps.SourceControl.Errors do
  @moduledoc "Steps for `features/source-control/errors.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  step "the thread's folder is not a git repository", context do
    File.rm_rf!(Path.join(context.cwd, ".git"))
    context
  end

  step "the repository has no remote", context do
    World.git!(context.cwd, ~w(remote remove origin))
    context
  end

  step "the branch's only changes are uncommitted", context do
    File.write!(Path.join(context.cwd, "notes.txt"), "draft\n")
    context
  end

  step "no pull request is opened", context do
    assert World.cli_calls(context, "pr create") == []
    context
  end

  step "GitHub refuses to open the pull request", context do
    World.cli_rules(context, [
      %{
        "args" => ["pr create"],
        "stderr" =>
          "pull request create failed: GraphQL: Base branch is protected (createPullRequest)\n",
        "exit" => 1
      }
    ])
  end

  step "the action fails saying the pull request could not be created, with GitHub's reason",
       context do
    message = World.failure(context)
    assert message =~ "pr create failed"
    assert message =~ "Base branch is protected"
    context
  end

  # --- a remote that wants a password -------------------------------------------------

  # A server that answers 401, and fakes for every way git could ask: each notes in
  # `asked` that it was run. The machine's own git settings and helpers are left out.
  step "the remote of {string} needs a password that git has not stored", context do
    {url, requests} =
      HalC2.Test.FakeHttp.start(%{
        "/shop.git/info/refs" => fn conn ->
          conn
          |> Plug.Conn.put_resp_header("www-authenticate", ~s(Basic realm="git"))
          |> Plug.Conn.send_resp(401, "")
        end
      })

    bin = HalC2.Test.Mc.tmp_dir(context.mc, "askpass")
    asked = Path.join(bin, "asked")
    askpass = Path.join(bin, "askpass")
    File.write!(askpass, "#!/bin/sh\necho askpass >> #{sh(asked)}\necho secret\n")

    # A helper with a window of its own, which it opens when it may and can.
    helper = Path.join(bin, "helper")

    File.write!(helper, """
    #!/bin/sh
    if [ "$GCM_INTERACTIVE" != never ] || [ -n "$DISPLAY$WAYLAND_DISPLAY" ]; then
      echo window >> #{sh(asked)}
    fi
    """)

    Enum.each([askpass, helper], &File.chmod!(&1, 0o755))

    put_env(%{
      "GIT_CONFIG_GLOBAL" => "/dev/null",
      "GIT_ASKPASS" => askpass,
      "SSH_ASKPASS" => askpass,
      "DISPLAY" => ":99"
    })

    World.git!(context.cwd, ["config", "core.askPass", askpass])
    World.git!(context.cwd, ["config", "credential.helper", helper])
    World.git!(context.cwd, ["remote", "remove", "origin"])
    World.git!(context.cwd, ["remote", "add", "origin", url <> "/shop.git"])
    Map.merge(context, %{asked: asked, requests: requests})
  end

  step "the MC fetches the remote in the background", context do
    Map.put(context, :fetched, HalC2.Vcs.Fetches.fetch(context.cwd, "origin", :infinity))
  end

  step "the fetch fails at once with the authentication failure", context do
    assert {:error, message} = context.fetched
    assert message =~ "Git could not authenticate with the remote."
    assert HalC2.Test.FakeHttp.requests(context.requests) != []
    context
  end

  step "no password prompt is shown on the machine", context do
    refute File.exists?(context.asked), "something asked: #{File.read(context.asked) |> inspect}"
    context
  end

  defp put_env(values) do
    previous = Map.new(values, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(values)

    ExUnit.Callbacks.on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  # --- a fetch that fails, or finds its branch gone ----------------------------------

  # A git that fails every fetch with `output`, and is the real one otherwise.
  step "git answers a fetch with {string}", %{args: [output]} = context do
    git = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "git-fetch"), "git")

    File.write!(git, """
    #!/bin/sh
    case " $* " in *" fetch "*) echo #{sh(output)} >&2; exit 128 ;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(git, 0o755)
    World.put_app_env(:git_command, git)
    context
  end

  step "the MC fetches the remote of {string}", %{args: [title]} = context do
    root = World.project(context, title).root
    assert {:error, message} = HalC2.Vcs.Fetches.fetch(root, "origin", :infinity)
    Map.put(context, :reply, {:error, message, nil})
  end

  # Deleted in the remote itself, so the checkout keeps its branch and its copy of the
  # remote's; the remote has gained "feature/new" since.
  step "{string} was deleted on the remote", %{args: [branch]} = context do
    bare = context.bare
    World.git!(context.cwd, ["branch", branch])
    World.git!(context.cwd, ["push", "-q", "-u", "origin", branch])
    World.git!(bare, ["branch", "-q", "-D", branch])
    World.git!(bare, ~w(branch feature/new main))
    context
  end

  # A new worktree started from the remote's newest is what fetches one branch.
  step "the MC fetches {string} from the remote", %{args: [branch]} = context do
    World.launch_in_worktree(context, nil, "list the files", %{
      "baseRef" => branch,
      "startFromOrigin" => true
    })
  end

  step "the rest of the remote is fetched and the fetch succeeds", context do
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert %{"phase" => "done", "error" => nil} = snapshot
    assert World.setup_stage(snapshot, "fetch") == "done"

    assert World.git!(context.cwd, ~w(rev-parse origin/feature/new)) ==
             World.git!(context.cwd, ~w(rev-parse origin/main))

    context
  end

  # --- a branch that is gone ---------------------------------------------------------

  step "the branch {string} was deleted", %{args: [branch]} = context do
    World.git!(context.cwd, ["branch", branch])
    World.git!(context.cwd, ["branch", "-q", "-D", branch])
    context
  end

  step "the user starts a thread in a new worktree from {string}",
       %{args: [branch]} = context do
    context = World.launch_in_worktree(context, nil, "list the files", %{"baseRef" => branch})
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    assert %{"phase" => "failed", "error" => error} = snapshot
    Map.put(context, :said, [error])
  end

  step "the user switches the checkout to {string}", %{args: [branch]} = context do
    {reply, context} =
      World.call(context, "vcs.switchRef", %{"cwd" => context.cwd, "refName" => branch})

    assert {:error, message, %{"reason" => "ref_not_found", "detail" => detail}} = reply
    Map.put(context, :said, [message, detail])
  end

  step "the failure says the ref could not be found", context do
    for said <- context.said do
      assert said =~ ~r/base branch "feature\/old" was not found|The ref could not be found/
      refute said =~ ~r/fatal|invalid reference|git checkout/
    end

    assert World.git!(context.cwd, ~w(branch --show-current)) != "feature/old"
    context
  end

  # --- a refusal that is not GitHub's ------------------------------------------------

  # `gh api` has only the status to print of an answer that is not GitHub's JSON.
  step "a proxy in front of GitHub answers with a 403 and a Retry-After header", context do
    HalC2.PullRequests.invalidate(%{})

    context
    |> Shared.open_pull_request(42)
    |> World.cli_rules([
      %{"args" => ["api graphql"], "stderr" => "gh: HTTP 403\n", "exit" => 1},
      %{
        "args" => ["api graphql"],
        "head" => %{"status" => "HTTP/2.0 403 Forbidden", "headers" => %{"Retry-After" => "120"}}
      }
    ])
  end

  step("the MC reads a pull request", context, do: read_refused(context))

  step "the read fails saying GitHub returned HTTP 403", context do
    assert {:error, message, detail} = context.reply
    assert "#{message} #{inspect(detail)}" =~ "GitHub returned HTTP 403."
    refute message =~ "paused"
    context
  end

  step "the MC's later GitHub reads are still sent", context do
    before = length(World.cli_calls(context, "api graphql"))
    context = read_refused(context)
    assert length(World.cli_calls(context, "api graphql")) > before
    context
  end

  defp read_refused(context) do
    {reply, context} =
      World.call(context, "pullRequests.detail", %{
        "projectId" => World.project(context).id,
        "repository" => context.repository,
        "number" => 42
      })

    Map.put(context, :reply, reply)
  end

  # --- a code host's refusal, named --------------------------------------------------

  # What the host prints turning a push away, the way GitHub, `gh` and GitLab say it,
  # and whether trying again could help.
  @host_answers %{
    "an authentication failure" =>
      {"fatal: Authentication failed for 'https://github.com/acme/shop.git/'", false},
    "a rate limit" => {"API rate limit exceeded for user ID 1.", true},
    "a missing pull request" =>
      {"GraphQL: Could not resolve to a PullRequest with the number of 42. (repository.pullRequest)",
       false},
    "a missing merge request" => {"404 Merge Request Not Found", false}
  }

  step ~r/^the host answers a push with (?<condition>.+)$/, %{args: [condition]} = context do
    {said, retryable} = Map.fetch!(@host_answers, condition)
    hook = Path.join([context.bare, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\necho #{inspect(said)} >&2\nexit 1\n")
    File.chmod!(hook, 0o755)
    File.write!(Path.join(context.cwd, "cart.ts"), "export const cart = []\n")
    World.git!(context.cwd, ~w(add cart.ts))
    World.git!(context.cwd, ~w(commit -q -m cart))
    Map.put(context, :retryable, retryable)
  end

  step "the error says whether retrying could help", context do
    failed = Enum.find(context.git_events, &(&1["kind"] == "action_failed"))
    assert %{"retryable" => retryable} = failed
    assert retryable == context.retryable
    context
  end

  # There is a change to commit, and the remote turns every push away.
  step "the push will be rejected by the remote", context do
    hook = Path.join([context.bare, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\necho 'pushes are frozen' >&2\nexit 1\n")
    File.chmod!(hook, 0o755)
    File.write!(Path.join(context.cwd, "cart.ts"), "export const cart = []\n")
    Map.put(context, :head_before, World.git!(context.cwd, ~w(rev-parse HEAD)))
  end

  step "GitHub refuses the push because the sign-in lacks the workflow scope", context do
    hook = Path.join([context.bare, "hooks", "pre-receive"])

    File.write!(hook, """
    #!/bin/sh
    echo 'refusing to allow an OAuth App to create or update workflow `.github/workflows/ci.yml` without `workflow` scope' >&2
    exit 1
    """)

    File.chmod!(hook, 0o755)
    File.write!(Path.join(context.cwd, "cart.ts"), "export const cart = []\n")
    context
  end

  step "GitHub refuses the push because the token lacks the workflows permission", context do
    hook = Path.join([context.bare, "hooks", "pre-receive"])

    File.write!(hook, """
    #!/bin/sh
    echo 'refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission' >&2
    exit 1
    """)

    File.chmod!(hook, 0o755)
    File.write!(Path.join(context.cwd, "cart.ts"), "export const cart = []\n")
    context
  end

  # The Background's origin is GitHub's `acme/<project>` already.
  step "the repository's remote is the GitHub one {string}", %{args: [repository]} = context do
    assert context.repository == repository
    context
  end

  step "the repository's remote is not on GitHub", context do
    World.git!(context.cwd, ["remote", "set-url", "origin", context.bare])
    context
  end

  step "the failure says the push changes a workflow file and the sign-in lacks the workflow scope",
       context do
    assert World.failure(context) =~
             "GitHub refused it because it changes a workflow file and the sign-in that " <>
               "pushed lacks the workflow scope."

    context
  end

  step "the failure says the GitHub App that pushed lacks the Workflows permission", context do
    failure = World.failure(context)
    assert failure =~ "the GitHub App whose token pushed lacks the Workflows permission"
    assert failure =~ "Grant the App read and write access to Workflows"
    refute failure =~ "gh auth refresh"
    context
  end

  step "the failure tells a user pushing with the GitHub CLI's sign-in to run {string}",
       %{args: [command]} = context do
    assert World.failure(context) =~
             "If this machine pushes with the GitHub CLI's sign-in, run `#{command}`"

    context
  end

  step "the failure offers {string} to copy {string}", %{args: [label, command]} = context do
    assert %{"kind" => "copy_command", "label" => ^label, "command" => ^command} =
             failure_cta(context)

    context
  end

  step "the failure offers {string} to open {string}", %{args: [label, url]} = context do
    assert %{"kind" => "open_url", "label" => ^label, "url" => ^url} = failure_cta(context)
    context
  end

  step "the failure offers nothing to do", context do
    World.failure(context)
    assert failure_cta(context) == nil
    context
  end

  defp failure_cta(context), do: List.last(context.git_events)["cta"]

  step "the commit is kept and the status shows the branch ahead of its upstream", context do
    refute World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert status["hasUpstream"]
    assert status["aheadCount"] == 1
    refute status["hasWorkingTreeChanges"]
    context
  end

  step "the failure is reported with the push step that failed", context do
    failed = List.last(context.git_events)
    assert failed["kind"] == "action_failed"
    assert failed["phase"] == "push"
    assert failed["message"] =~ "push"
    context
  end

  # A `.git` file pointing nowhere makes `git init` exit non-zero.
  step "git exits with an error while initializing {string}", %{args: [title]} = context do
    root = World.project(context, title).root
    File.rm_rf!(Path.join(root, ".git"))
    File.write!(Path.join(root, ".git"), "gitdir: /nonexistent\n")
    context
  end

  step "the error names the git command, the folder and the exit code", context do
    assert {:error, message, detail} = context.reply
    root = World.project(context, "shop").root
    assert message =~ root
    assert detail["command"] == "git init"
    assert detail["cwd"] == root
    assert is_integer(detail["exitCode"]) and detail["exitCode"] != 0
    context
  end

  # A stand-in for git (`:git_command`) that misbehaves the way the row names, with
  # limits small enough to reach at once (`:vcs_status_limits`).
  step ~r/^a git command (?<condition>runs past its time limit|prints more than the limit|cannot be started)$/,
       %{args: [condition]} = context do
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "runaway-git")
    script = Path.join(dir, "git")

    {command, limits} =
      case condition do
        "runs past its time limit" ->
          File.write!(script, "#!/bin/sh\nexec sleep 60\n")
          {script, timeout: 200}

        "prints more than the limit" ->
          File.write!(script, "#!/bin/sh\nhead -c 200000 /dev/zero | tr '\\0' 'x'\n")
          {script, max_bytes: 100_000}

        "cannot be started" ->
          {Path.join(dir, "no-such-git"), []}
      end

    if File.exists?(script), do: File.chmod!(script, 0o755)
    World.put_app_env(:git_command, command)
    World.put_app_env(:vcs_status_limits, limits)
    context
  end

  step ~r/^the user is told the command (?<result>timed out|produced too much output|could not be started)$/,
       %{args: [result]} = context do
    assert {:error, message, detail} = context.reply
    root = World.project(context, "shop").root
    assert detail["_tag"] == "GitCommandError"
    assert detail["command"] == "git"
    assert detail["cwd"] == root
    assert detail["detail"] =~ result
    assert message =~ result
    context
  end

  # A committed change on the named branch, then the remote turning its push away:
  # a declining pre-receive hook, or the remote having moved on without it.
  step ~r/^git reports the push of "(?<branch>[^"]+)" as (?<rejection>rejected by the remote \(a declining hook\)|rejected as not a fast-forward)$/,
       %{args: [branch, rejection]} = context do
    World.git!(context.cwd, ["checkout", "-q", "-b", branch])
    World.commit!(context.cwd, %{"src/tax.ts" => "export const tax = 1\n"}, "Add tax")

    case rejection do
      "rejected by the remote (a declining hook)" ->
        hook = Path.join([context.bare, "hooks", "pre-receive"])
        File.write!(hook, "#!/bin/sh\necho 'pushes are frozen' >&2\nexit 1\n")
        File.chmod!(hook, 0o755)
        Map.put(context, :remote_said, "pushes are frozen")

      "rejected as not a fast-forward" ->
        World.git!(context.cwd, ["push", "-q", "origin", branch])
        World.git!(context.cwd, ["reset", "-q", "--hard", "HEAD~1"])
        World.commit!(context.cwd, %{"src/tax.ts" => "export const tax = 2\n"}, "Add tax again")
        Map.put(context, :remote_said, "non-fast-forward")
    end
  end

  step "the failure quotes none of the remote's output", context do
    message = World.failure(context)
    refute message =~ context.remote_said
    refute message =~ "hint:"
    refute message =~ "remote:"
    context
  end

  # Git refuses to switch to a branch another worktree holds: a message git words
  # itself, which the MC names a cause for (`reason`) without quoting any of it.
  step "a git command fails with a well-known error", context do
    World.git!(context.cwd, ["branch", "feature/busy"])
    elsewhere = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "busy-worktree"), "wt")
    World.git!(context.cwd, ["worktree", "add", "-q", elsewhere, "feature/busy"])
    context
  end

  step "the failure is shown", context do
    {reply, context} =
      World.call(context, "vcs.switchRef", %{"cwd" => context.cwd, "refName" => "feature/busy"})

    Map.put(context, :reply, reply)
  end

  step "the message names the cause", context do
    assert {:error, message, detail} = context.reply
    assert detail["reason"] == "branch_checked_out_in_worktree"
    assert message =~ "(branch_checked_out_in_worktree)"
    context
  end

  # The remote's branch is rewritten and the checkout fetches without a forcing `+`, so
  # git itself rejects the fetch as not a fast-forward.
  step "git rejects a fetch of {string} as not a fast-forward", %{args: [branch]} = context do
    World.git!(context.cwd, ["checkout", "-q", "-b", branch])
    World.commit!(context.cwd, %{"src/tax.ts" => "export const tax = 1\n"}, "Add tax")
    World.git!(context.cwd, ["push", "-q", "-u", "origin", branch])

    World.git!(context.cwd, [
      "config",
      "remote.origin.fetch",
      "refs/heads/*:refs/remotes/origin/*"
    ])

    other = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "rewriter"), "clone")
    World.git!(context.cwd, ["clone", "-q", "--branch", branch, context.bare, other])
    World.git!(other, ["reset", "-q", "--hard", "HEAD~1"])
    World.commit!(other, %{"src/tax.ts" => "export const tax = 2\n"}, "Add tax again")
    World.git!(other, ["push", "-q", "--force", "origin", branch])

    {out, status} =
      System.cmd("git", ["fetch", "origin"], cd: context.cwd, stderr_to_stdout: true)

    assert status != 0 and out =~ "non-fast-forward"
    context
  end

  # The MC fetches a branch's upstream whenever it refreshes the status.
  step "the user fetches", context do
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :reply, reply)
  end

  step "the failure does not say the remote has commits this branch doesn't have", context do
    case context.reply do
      {:error, message, _} -> refute message =~ "The remote has commits this branch doesn't have"
      {:ok, _} -> :ok
    end

    context
  end

  # --- Bitbucket's API, through the MC's request gate ----------------------------------

  alias HalC2.SourceControl
  alias HalC2.SourceControl.HostGate
  alias HalC2.Test.FakeHttp

  @bb_lookups "/2.0/repositories/acme/shop/pullrequests"
  @bb_pr "/2.0/repositories/acme/shop/pullrequests/5"
  @bb_pull %{
    "id" => 5,
    "title" => "Add the tax table",
    "state" => "OPEN",
    "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/shop/pull-requests/5"}},
    "source" => %{
      "branch" => %{"name" => "feature/tax"},
      "commit" => %{"hash" => "5f1d2c0a9e8b"},
      "repository" => %{"full_name" => "acme/shop"}
    },
    "destination" => %{
      "branch" => %{"name" => "main"},
      "repository" => %{"full_name" => "acme/shop"}
    }
  }

  # A fake Bitbucket in place of its API, on a clock the scenario moves. Each request
  # answers with `answer` (`{status, headers, body}`), or, while that is nil, tells the
  # scenario it came (`{:bitbucket_asked, handler}`) and waits for
  # `{:bitbucket_answer, answer}`. It counts the requests out at once (`most`).
  defp fake_bitbucket(context, routes \\ %{}) do
    # Started for the scenario, so a pause on its clock goes with it.
    HalC2.Test.Mc.ensure(HostGate)
    test = self()

    bb =
      ExUnit.Callbacks.start_supervised!(
        {Agent, fn -> %{out: 0, most: 0, now: 1_000_000, answer: nil} end},
        id: make_ref()
      )

    serve = fn conn ->
      Agent.update(bb, &%{&1 | out: &1.out + 1, most: max(&1.most, &1.out + 1)})

      {status, headers, body} =
        Agent.get(bb, & &1.answer) ||
          (
            send(test, {:bitbucket_asked, self()})

            receive do
              {:bitbucket_answer, answer} -> answer
            end
          )

      Agent.update(bb, &%{&1 | out: &1.out - 1})

      headers
      |> Enum.reduce(conn, fn {k, v}, conn -> Plug.Conn.put_resp_header(conn, k, v) end)
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end

    {base, log} = FakeHttp.start(Map.merge(%{@bb_lookups => serve, @bb_pr => serve}, routes))
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token")
    World.put_app_env(:bitbucket_clock, fn -> Agent.get(bb, & &1.now) end)
    Map.merge(context, %{bb: bb, bb_log: log})
  end

  defp bb_sent(context), do: length(FakeHttp.requests(context.bb_log))

  defp lookup(branch),
    do:
      "/repositories/acme/shop/pullrequests?q=" <>
        URI.encode_www_form(~s(source.branch.name = "#{branch}"))

  # A background read at `at` (ms on the scenario's clock): its result, and whether it
  # reached Bitbucket.
  defp bb_read(context, at, answer) do
    Agent.update(context.bb, &%{&1 | now: at, answer: answer})
    before = bb_sent(context)
    result = SourceControl.bitbucket_request(lookup("feature/later"))
    {result, bb_sent(context) > before}
  end

  @stalls %{
    "sends no response" => nil,
    "sends a success header and then stops sending the body" => 200,
    "sends an error header and then stops sending the body" => 503
  }

  step ~r/^Bitbucket (?<stall>sends (?:no response|a success header and then stops sending the body|an error header and then stops sending the body))$/,
       %{args: [stall]} = context do
    status = Map.fetch!(@stalls, stall)

    stalled = fn conn ->
      conn =
        if status do
          {:ok, conn} = conn |> Plug.Conn.send_chunked(status) |> Plug.Conn.chunk(~s({"id": 5,))
          conn
        else
          conn
        end

      receive do
        :never -> conn
      end
    end

    # Bitbucket's 30 seconds, shortened for the scenario.
    World.put_app_env(:bitbucket_timeout, 300)
    fake_bitbucket(context, %{@bb_pr => stalled})
  end

  step "the MC reads a pull request from Bitbucket", context do
    started = System.monotonic_time(:millisecond)
    result = SourceControl.bitbucket_request("/repositories/acme/shop/pullrequests/5")

    Map.merge(context, %{
      bb_result: result,
      bb_took: System.monotonic_time(:millisecond) - started
    })
  end

  step "the request fails as timed out after 30 seconds", context do
    assert {:error, {:timeout, detail}} = context.bb_result
    assert detail =~ "did not answer"
    assert context.bb_took >= 300 and context.bb_took < 10_000
    Application.delete_env(:hal_c2, :bitbucket_timeout)
    assert SourceControl.bitbucket_timeout() == 30_000
    context
  end

  step "nothing waits on it any longer", context do
    assert [%{"path" => @bb_pr}] = FakeHttp.requests(context.bb_log)
    assert %{out: 0} = HostGate.state("bitbucket.org")
    context
  end

  step "the MC is looking up the pull requests of 20 thread branches on Bitbucket", context do
    context = fake_bitbucket(context)
    test = self()

    for i <- 1..20 do
      Task.start_link(fn ->
        send(
          test,
          {:bitbucket_looked_up, SourceControl.bitbucket_request(lookup("feature/#{i}"))}
        )
      end)
    end

    asked =
      for _ <- 1..4 do
        assert_receive {:bitbucket_asked, handler}, 5_000
        handler
      end

    Map.put(context, :bb_asked, asked)
  end

  step "Bitbucket answers one lookup with {string}",
       %{args: ["429 Too Many Requests"]} = context do
    [limited | rest] = context.bb_asked
    send(limited, {:bitbucket_answer, {429, [{"retry-after", "120"}], %{"type" => "error"}}})

    # The limited lookup and the 16 waiting their turn come back before the others answer.
    held =
      for _ <- 1..17 do
        assert_receive {:bitbucket_looked_up, result}, 5_000
        result
      end

    for handler <- rest, do: send(handler, {:bitbucket_answer, {200, [], %{"values" => []}}})

    answered =
      for _ <- rest do
        assert_receive {:bitbucket_looked_up, result}, 5_000
        result
      end

    Map.merge(context, %{bb_held: held, bb_answered: answered})
  end

  step "no more than 4 Bitbucket requests are ever out at once", context do
    assert Agent.get(context.bb, & &1.most) == 4
    assert %{out: 0} = HostGate.state("bitbucket.org")
    context
  end

  step "the remaining lookups fail as rate limited without being sent", context do
    assert Enum.all?(context.bb_held, &match?({:error, {:rate_limited, _}}, &1))
    assert Enum.all?(context.bb_answered, &match?({:ok, %{"values" => []}}, &1))
    assert bb_sent(context) == 4
    context
  end

  step "Bitbucket is asked again once its Retry-After has passed, or after 30 seconds doubling to at most 15 minutes",
       context do
    limit = {429, [], %{"type" => "error"}}
    limited_at = 1_000_000

    # Held until the Retry-After of 120 seconds has passed.
    assert {{:error, {:rate_limited, _}}, false} = bb_read(context, limited_at + 119_999, limit)
    assert {{:error, {:rate_limited, _}}, true} = bb_read(context, limited_at + 120_000, limit)

    # Then, with no Retry-After, 30 seconds doubling up to 15 minutes.
    last =
      Enum.reduce([30, 60, 120, 240, 480, 900, 900], limited_at + 120_000, fn seconds, at ->
        due = at + seconds * 1000
        assert {{:error, {:rate_limited, _}}, false} = bb_read(context, due - 1, limit)
        assert {{:error, {:rate_limited, _}}, true} = bb_read(context, due, limit)
        due
      end)

    # An answer after the pause ends the doubling.
    ok = {200, [], %{"values" => []}}
    assert {{:ok, _}, true} = bb_read(context, last + 900_000, ok)
    assert {{:error, {:rate_limited, _}}, true} = bb_read(context, last + 900_001, limit)
    assert {_, false} = bb_read(context, last + 930_000, ok)
    assert {{:ok, _}, true} = bb_read(context, last + 930_001, ok)
    context
  end

  step "the MC's background reads of Bitbucket are paused by a rate limit", context do
    World.git!(context.cwd, ~w(remote set-url origin git@bitbucket.org:acme/shop.git))
    context = fake_bitbucket(context)
    limit = {429, [{"retry-after", "600"}], %{"type" => "error"}}
    assert {{:error, {:rate_limited, _}}, true} = bb_read(context, 1_000_000, limit)
    assert {{:error, {:rate_limited, _}}, false} = bb_read(context, 1_000_001, limit)
    Agent.update(context.bb, &%{&1 | answer: {200, [], @bb_pull}})
    context
  end

  step "the user checks out a Bitbucket pull request", context do
    {reply, context} =
      World.call(context, "git.resolvePullRequest", %{"cwd" => context.cwd, "reference" => "5"})

    Map.put(context, :reply, reply)
  end

  step "the checkout reads the pull request from Bitbucket", context do
    assert {:ok, %{"pullRequest" => %{"number" => 5}}} = context.reply
    assert Enum.any?(FakeHttp.requests(context.bb_log), &(&1["path"] == @bb_pr))
    context
  end

  # --- a requested reviewer GitHub hides from the app ---------------------------------

  # GitHub answers with the reviewer null and an error beside the data (gh exits 1):
  # a team or user the app's token may not see.
  defp hidden_reviewer(path),
    do: %{
      "type" => "FORBIDDEN",
      "path" => path ++ ["reviewRequests", "nodes", 1, "requestedReviewer"],
      "message" => "Resource not accessible by integration"
    }

  @requests %{
    "nodes" => [
      %{"requestedReviewer" => %{"login" => "hubot", "name" => "Hubot", "avatarUrl" => nil}},
      %{"requestedReviewer" => nil}
    ]
  }

  step "GitHub refuses to show the app one of pull request 42's requested reviewers",
       context do
    HalC2.PullRequests.invalidate(%{})
    pr = ["repository", "pullRequest"]

    threads = %{
      "data" => %{
        "viewer" => %{"login" => "monalisa"},
        "repository" => %{
          "pullRequest" => %{
            "reviewThreads" => %{
              "pageInfo" => %{"hasNextPage" => false},
              "nodes" => [review_thread("T1")]
            },
            "author" => %{"login" => "octocat", "avatarUrl" => nil},
            "reactionGroups" => [],
            "comments" => %{"nodes" => []},
            "reviews" => %{"nodes" => []},
            "reviewRequests" => @requests,
            "latestReviews" => %{"nodes" => []},
            "reviewDismissals" => %{"nodes" => []},
            "commits" => %{"nodes" => []}
          }
        }
      },
      "errors" => [hidden_reviewer(pr)]
    }

    summary = %{
      "number" => 42,
      "title" => "Add the tax table",
      "url" => "https://github.com/acme/shop/pull/42",
      "state" => "OPEN",
      "isDraft" => false,
      "headRefName" => "feature/42",
      "baseRefName" => "main",
      "updatedAt" => "2026-09-20T00:00:00Z",
      "author" => %{"login" => "octocat"},
      "reviewRequests" => @requests,
      "latestReviews" => %{"nodes" => []},
      "commits" => %{"nodes" => []},
      "comments" => %{"nodes" => []},
      "reviews" => %{"nodes" => []}
    }

    context
    |> Map.put(:pr_errors, [hidden_reviewer(pr)])
    |> HalC2.Steps.SourceControl.Shared.open_pull_request(42, %{"reviewRequests" => @requests})
    |> World.cli_rules([
      %{
        "args" => ["pr view 42", "author,comments,reviews,commits"],
        "stdout" => %{
          "author" => %{"login" => "octocat"},
          "comments" => [],
          "reviews" => [],
          "commits" => []
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["reviewThreads(first"],
        "stdout" => threads,
        "exit" => 1
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["viewerViewedState"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "pullRequest" => %{
                "files" => %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => []}
              }
            }
          }
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "summaries" => %{"acme/shop#42" => summary},
        "errors" => [hidden_reviewer(["s0", "pullRequest"])],
        "exit" => 1
      }
    ])
  end

  defp review_thread(id),
    do: %{
      "id" => id,
      "path" => "src/cart.ts",
      "line" => 12,
      "diffSide" => "RIGHT",
      "isResolved" => false,
      "isOutdated" => false,
      "comments" => %{
        "totalCount" => 1,
        "pageInfo" => %{"hasNextPage" => false},
        "nodes" => [
          %{
            "id" => "RC_#{id}",
            "author" => %{"login" => "hubot", "avatarUrl" => nil},
            "body" => "Should this round?",
            "createdAt" => "2026-09-03T12:00:00Z",
            "reactionGroups" => []
          }
        ]
      }
    }

  step "the MC reads pull request {int} and its review threads", %{args: [number]} = context do
    ref = %{
      "projectId" => World.project(context).id,
      "repository" => context.repository,
      "number" => number
    }

    {detail, context} = World.call(context, "pullRequests.detail", ref)
    {activity, context} = World.call(context, "pullRequests.activity", ref)
    Map.merge(context, %{detail: detail, activity: activity})
  end

  step "the pull request, its checks and its review threads are read", context do
    assert {:ok, %{"title" => "Add the tax table"} = detail} = context.detail
    assert [_ | _] = detail["checks"]
    assert Enum.map(detail["reviewers"], & &1["login"]) == ["hubot"]
    assert {:ok, %{"reviewThreads" => [%{"id" => "T1"}]}} = context.activity
    context
  end

  # The watch reads its summary in the batched read the linked pull requests sync by.
  step "watching pull request {int} goes on", %{args: [number]} = context do
    ref = %{"host" => "github.com", "repository" => context.repository, "number" => number}

    assert %{^ref => %{"number" => ^number, "state" => "open"}} =
             HalC2.PullRequests.summaries([ref])

    context
  end

  # `gh api user` is refused with a plain 403; GraphQL still names the account.
  step "the GitHub credential can read pull requests but is refused its user profile",
       context do
    HalC2.PullRequests.invalidate(%{})

    context
    |> HalC2.Steps.SourceControl.Shared.open_pull_request(42)
    |> World.cli_rules([
      %{
        "args" => ["api user"],
        "stderr" => "gh: Resource not accessible by personal access token (HTTP 403)\n",
        "exit" => 1
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["viewer { databaseId login }"],
        "stdout" => %{"data" => %{"viewer" => %{"databaseId" => 7, "login" => "monalisa"}}}
      }
    ])
  end

  # The project is "shop"; its pull requests are on GitHub's `acme/shop`.
  step "the MC reads pull request {int}", %{args: [number]} = context do
    {reply, context} =
      World.call(context, "pullRequests.detail", %{
        "projectId" => World.project(context).id,
        "repository" => context.repository,
        "number" => number
      })

    assert {:ok, detail} = reply
    Map.put(context, :detail, detail)
  end

  step "the account is confirmed another way and the pull request is read", context do
    assert %{"title" => _} = context.detail
    assert World.cli_calls(context, "api user") != []
    assert World.cli_calls(context, "api graphql") |> Enum.any?(&(&1["stdin"] =~ "viewer {"))
    context
  end

  # --- a repository or link named in a failure ---------------------------------------

  step ~r/^the user looks up (?<named>.+) and the host refuses it$/, %{args: [named]} = context do
    named = typed(named)

    # A host that echoes the name as it was typed, whatever it holds.
    context =
      World.cli_rules(context, %{
        "cmd" => "gh",
        "args" => ["repo view"],
        "stderr" => "GraphQL: Could not resolve to a Repository with the name '#{named}'.\n",
        "exit" => 1
      })

    {{reply, context}, log} =
      with_log(fn ->
        World.call(context, "sourceControl.lookupRepository", %{
          "provider" => "github",
          "repository" => named
        })
      end)

    Map.merge(context, %{reply: reply, looked_up: named, log: log})
  end

  step ~r/^the failure names (?<shown>"[^"]*"(?: with each one shown as a space)?|its first 256 characters)$/,
       %{args: [shown]} = context do
    named = context.looked_up
    shown = shown(shown, named)
    assert {:error, message, detail} = context.reply
    said = [message | for({_key, value} <- detail, is_binary(value), do: value)]

    assert String.contains?(message, shown), "#{inspect(message)} does not name #{inspect(shown)}"
    assert String.contains?(detail["detail"], shown)

    for text <- [context.log | said] do
      refute String.contains?(text, String.slice(named, 0, 257)),
             "#{inspect(text)} carries #{inspect(named)}"

      refute text =~ ~r/s3cret|token=abc|#readme/
    end

    refute Enum.any?(said, &(&1 =~ ~r/[\n\t]/))

    context
  end

  # A name the outline describes rather than quotes.
  defp typed(~s("acme/shop" typed with a line break and a tab inside)), do: "acme/\nsh\top"
  defp typed("a name of 1,000 characters"), do: "acme/" <> String.duplicate("x", 995)
  defp typed(~s(") <> quoted), do: String.trim_trailing(quoted, ~s("))

  defp shown(~s("acme/shop" with each one shown as a space), named),
    do: String.replace(named, ["\n", "\t"], " ")

  defp shown("its first 256 characters", named), do: String.slice(named, 0, 256)
  defp shown(~s(") <> quoted, _named), do: String.trim_trailing(quoted, ~s("))

  step "the user is told the repository could not be found on GitHub", context do
    assert {:error, message, detail} = context.reply
    assert detail["provider"] == "github"
    assert message =~ "Could not resolve to a Repository"
    context
  end
end
