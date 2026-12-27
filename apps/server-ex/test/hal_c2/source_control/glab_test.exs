defmodule HalC2.SourceControl.GlabTest do
  @moduledoc """
  A GitLab host's rate limit on the MC's `glab api` calls: the wait its headers give, its
  background reads held back until then while the user's own and other hosts' go out, and
  a branch's change request not taken for gone. `glab` is the fake CLI
  (`test/support/fake_gh.py`).
  """
  use ExUnit.Case, async: false

  alias HalC2.SourceControl.{ChangeRequests, Cli, Glab, HostGate}

  @moduletag :tmp_dir
  @fake Path.expand("../../support/fake_gh.py", __DIR__)

  setup %{tmp_dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake, glab)
    env = for name <- ~w(FAKE_GH_RULES FAKE_GH_LOG), into: %{}, do: {name, System.get_env(name)}
    app = for key <- [:glab_command, :gitlab_clock], do: {key, Application.get_env(:hal_c2, key)}

    on_exit(fn ->
      for {name, value} <- env,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

      for {key, value} <- app,
          do:
            if(value,
              do: Application.put_env(:hal_c2, key, value),
              else: Application.delete_env(:hal_c2, key)
            )
    end)

    Application.put_env(:hal_c2, :glab_command, glab)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "calls.log"))
    HalC2.Test.Mc.ensure(HostGate)
    clock(1_000_000)
    :ok
  end

  defp clock(ms), do: Application.put_env(:hal_c2, :gitlab_clock, fn -> ms end)

  defp glab(dir, rules) do
    File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))
    File.write!(Path.join(dir, "calls.log"), "")
  end

  defp limit(dir, headers, stderr \\ "glab: Too Many Requests (HTTP 429)\n") do
    glab(dir, [
      %{
        "args" => ["api"],
        "head" => %{"status" => "HTTP/2.0 429 Too Many Requests", "headers" => headers}
      },
      %{"args" => ["api"], "stderr" => stderr, "exit" => 1}
    ])
  end

  defp answer(dir, json) do
    glab(dir, [
      %{
        "args" => ["api"],
        "head" => %{"status" => "HTTP/2.0 200 OK", "headers" => %{"A" => "b"}}
      },
      %{"args" => ["api"], "stdout" => json}
    ])
  end

  defp asked(dir),
    do:
      Path.join(dir, "calls.log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Enum.join(JSON.decode!(&1)["args"], " "))

  defp read(dir, host \\ "gitlab.com"),
    do: Cli.run("glab", ["api", "projects/1"], cd: dir, host: host)

  describe "the wait a limited answer gives" do
    @now 1_900_000_000
    @date "Sun, 17 Mar 2030 17:46:40 GMT"

    test "is Retry-After, in seconds or as a date" do
      assert Glab.wait(%{"retry-after" => "120"}) == 120_000
      later = "Sun, 17 Mar 2030 17:47:40 GMT"
      assert Glab.wait(%{"date" => @date, "retry-after" => later}) == 60_000
    end

    test "is RateLimit-Reset without one, counted by GitLab's clock and not ours" do
      headers = %{"date" => @date, "ratelimit-reset" => "#{@now + 45}"}
      assert Glab.wait(headers) == 45_000
      assert Glab.wait(Map.put(headers, "retry-after", "soon")) == 45_000
      assert Glab.wait(Map.put(headers, "retry-after", "30")) == 30_000
    end

    test "is not believed when it is over already, or more than a day off" do
      for headers <- [
            %{},
            %{"retry-after" => "0"},
            %{"retry-after" => "-5"},
            %{"retry-after" => "86401"},
            %{"ratelimit-reset" => "never"},
            %{"date" => @date, "ratelimit-reset" => "#{@now}"},
            %{"date" => @date, "ratelimit-reset" => "#{@now - 60}"},
            %{"date" => @date, "ratelimit-reset" => "#{@now + 86_401}"}
          ],
          do: assert(Glab.wait(headers) == nil, inspect(headers))
    end
  end

  test "an answer is its body, without the headers asked for with it", %{tmp_dir: dir} do
    answer(dir, %{"id" => 1})
    assert {:ok, body, _} = read(dir)
    assert JSON.decode!(body) == %{"id" => 1}
    assert asked(dir) == ["api projects/1 --include"]
  end

  test "a limit holds back that host's reads until its wait is over", %{tmp_dir: dir} do
    limit(dir, %{"Retry-After" => "120"})
    assert {:error, {:rate_limited, met}} = read(dir, "GitLab.com")
    assert met =~ ~r/^gitlab\.com's API rate limit was reached; .* until it resets at .* UTC\.$/

    answer(dir, %{"id" => 1})
    clock(1_119_999)
    assert {:error, {:rate_limited, held}} = read(dir)
    assert held =~ "until it resets at"
    assert asked(dir) == []

    assert {:ok, _, _} = read(dir, "gitlab.acme.test")
    assert length(asked(dir)) == 1

    clock(1_120_000)
    assert {:ok, _, _} = read(dir)
    assert length(asked(dir)) == 2
  end

  test "what the user asked for goes out in the wait, and does not end it", %{tmp_dir: dir} do
    limit(dir, %{"Retry-After" => "120"})
    assert {:error, {:rate_limited, _}} = read(dir)

    answer(dir, %{"id" => 1})
    assert {:ok, _, _} = HalC2.GitHub.asked(fn -> read(dir) end)
    assert {:error, {:rate_limited, _}} = read(dir)
    assert length(asked(dir)) == 1
  end

  test "a limit glab does not name is known by its status", %{tmp_dir: dir} do
    limit(dir, %{}, "glab: slow down\n")
    assert {:error, {:rate_limited, _}} = read(dir)
    assert HostGate.state("gitlab.com").until == 1_030_000
  end

  test "a failure that is no limit holds nothing back", %{tmp_dir: dir} do
    glab(dir, [%{"args" => ["api"], "stderr" => "glab: 404 Not Found (HTTP 404)\n", "exit" => 1}])
    assert {:error, {:not_found, "glab: 404 Not Found (HTTP 404)"}} = read(dir)
    assert HostGate.state("gitlab.com").until == nil
  end

  test "a branch's merge request is unknown in the wait, not gone", %{tmp_dir: dir} do
    remote = %{kind: "gitlab", host: "gitlab.com", repository: "acme/shop"}
    answer(dir, [])
    assert ChangeRequests.for_branch(dir, remote, "feat/a&b") == nil

    assert asked(dir) == [
             "api projects/:fullpath/merge_requests?source_branch=feat%2Fa%26b&state=all&per_page=100 --include"
           ]

    limit(dir, %{"Retry-After" => "120"})
    assert ChangeRequests.for_branch(dir, remote, "feat/a&b") == :unknown
    assert ChangeRequests.for_branch(dir, remote, "feat/a&b") == :unknown
    assert length(asked(dir)) == 1
  end

  # Upstream #29791: a fork's newer merge request from a branch of the same name hid it.
  test "a branch's merge request is the one from the remote's own project", %{tmp_dir: dir} do
    mr = fn number, source ->
      %{
        "iid" => number,
        "title" => "Tax",
        "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/#{number}",
        "source_branch" => "tax",
        "target_branch" => "main",
        "source_project_id" => source,
        "target_project_id" => 1,
        "state" => "opened"
      }
    end

    remote = %{kind: "gitlab", host: "gitlab.com", repository: "Acme/Shop"}
    answer(dir, [mr.(9, 2), mr.(8, 3), mr.(5, 1), mr.(4, 1)])
    assert %{"number" => 5} = ChangeRequests.for_branch(dir, remote, "tax")
    assert length(asked(dir)) == 1

    answer(dir, [mr.(9, 2)])
    assert ChangeRequests.for_branch(dir, remote, "tax") == nil

    # glab lists the parent's for a checkout of a fork.
    glab(dir, [
      %{"args" => ["api projects/kim%2Fshop --include"], "stdout" => %{"id" => 3}},
      %{"args" => ["merge_requests?"], "stdout" => [mr.(9, 2), mr.(8, 3), mr.(5, 1)]}
    ])

    fork = %{remote | repository: "kim/shop"}
    assert %{"number" => 8} = ChangeRequests.for_branch(dir, fork, "tax")
  end

  test "a branch pushed to a fork's remote has the merge request that comes from the fork",
       %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    git!(dir, ["init", "-q", "-b", "main", work])
    git!(work, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m a))
    git!(work, ~w(remote add origin git@gitlab.com:acme/shop.git))
    git!(work, ~w(remote add me git@gitlab.com:kim/shop.git))
    git!(work, ~w(update-ref refs/remotes/origin/main HEAD))
    git!(work, ~w(update-ref refs/remotes/me/tax HEAD))
    git!(work, ~w(branch -q --track tax me/tax))

    mr = fn number, source ->
      %{
        "iid" => number,
        "title" => "Tax",
        "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/#{number}",
        "source_branch" => "tax",
        "target_branch" => "main",
        "source_project_id" => source,
        "target_project_id" => 1,
        "state" => "opened"
      }
    end

    glab(dir, [
      %{"args" => ["api projects/kim%2Fshop --include"], "stdout" => %{"id" => 2}},
      %{"args" => ["merge_requests?"], "stdout" => [mr.(10, 3), mr.(9, 2), mr.(5, 1)]}
    ])

    assert %{"number" => 9} = HalC2.Vcs.branch_pull_request(work, "tax")
  end

  # CodeRabbit on #4256: a pull request's checkout names its branch `hal-c2/pr-5/...` when
  # the head's name is another's, and the host was asked for that.
  test "a branch named otherwise here is asked for by its name on the host",
       %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    git!(dir, ["init", "-q", "-b", "main", work])
    git!(work, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m a))
    git!(work, ~w(remote add origin git@gitlab.com:acme/shop.git))
    git!(work, ~w(update-ref refs/remotes/origin/main HEAD))
    git!(work, ~w(update-ref refs/remotes/origin/feature HEAD))
    git!(work, ~w(branch -q --track hal-c2/pr-5/feature origin/feature))

    glab(dir, [
      %{
        "args" => ["merge_requests?source_branch=feature&"],
        "stdout" => [
          %{
            "iid" => 5,
            "title" => "Tax",
            "web_url" => "https://gitlab.com/acme/shop/-/merge_requests/5",
            "source_branch" => "feature",
            "target_branch" => "main",
            "source_project_id" => 1,
            "target_project_id" => 1,
            "state" => "opened"
          }
        ]
      },
      %{"args" => ["merge_requests?"], "stdout" => []}
    ])

    assert %{"number" => 5, "headRef" => "feature"} =
             HalC2.Vcs.branch_pull_request(work, "hal-c2/pr-5/feature")
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", args,
        cd: dir,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}],
        stderr_to_stdout: true
      )

    out
  end
end
