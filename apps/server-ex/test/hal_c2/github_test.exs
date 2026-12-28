defmodule HalC2.GitHubTest do
  use ExUnit.Case, async: false

  alias HalC2.GitHub
  alias HalC2.GitHub.Limits

  test "a call spends the budget GitHub charges it to" do
    assert GitHub.bucket(~w(api graphql --hostname github.com --input -)) == "graphql"
    assert GitHub.bucket(~w(api --hostname github.com repos/acme/shop/pulls)) == "core"
    assert GitHub.bucket(~w(api -X GET /search/issues -f q=is:pr)) == "search"
    assert GitHub.bucket(~w(api user)) == "core"
    assert GitHub.bucket(~w(run list --repo acme/shop)) == "core"
    assert GitHub.bucket(~w(pr view 42 --json title)) == "graphql"
    # These never touch the budget, and the budget's own reading is free.
    assert GitHub.bucket(~w(api rate_limit --hostname github.com)) == nil
    assert GitHub.bucket(~w(auth token --hostname github.com)) == nil
    assert GitHub.bucket(~w(config get git_protocol)) == nil
  end

  test "a call's host is the one its arguments name" do
    assert GitHub.host(~w(api graphql --hostname GHE.test)) == "ghe.test"
    assert GitHub.host(~w(pr view 1 --repo ghe.test/acme/shop)) == "ghe.test"
    assert GitHub.host(~w(pr view 1 -R acme/shop)) == "github.com"
    assert GitHub.host(~w(repo view GHE.test/acme/shop --json url)) == "ghe.test"
    assert GitHub.host(~w(repo view acme/shop --json url)) == "github.com"
    assert GitHub.host(~w(api user)) == "github.com"
  end

  describe "the account a call is made as" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      for name <-
            ~w(GH_CONFIG_DIR GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN) do
        previous = System.get_env(name)
        System.delete_env(name)

        on_exit(fn ->
          if previous, do: System.put_env(name, previous), else: System.delete_env(name)
        end)
      end

      System.put_env("GH_CONFIG_DIR", dir)

      File.write!(Path.join(dir, "hosts.yml"), """
      github.com:
          git_protocol: ssh
          users:
              user: {}
              monalisa:
                  git_protocol: ssh
              hubot: {}
          user: hubot
      GHE.test:
          user: "octocat"
      """)

      :ok
    end

    test "is the user gh has active on the host, read from its hosts file" do
      assert GitHub.account("github.com") == {"github.com", "user:hubot"}
      assert GitHub.account("ghe.test") == {"ghe.test", "user:octocat"}
      assert GitHub.account("other.test") == {"other.test", ""}
    end

    test "is the token the environment gives gh for the host, which gh prefers" do
      System.put_env("GITHUB_TOKEN", "gho_one")
      {_, one} = GitHub.account("github.com")
      assert "token:" <> _ = one
      refute one =~ "gho_one"
      System.put_env("GH_TOKEN", "gho_two")
      assert {_, two} = GitHub.account("github.com")
      assert two not in [one, "user:hubot"]
      # Enterprise hosts read their own variables.
      assert GitHub.account("ghe.test") == {"ghe.test", "user:octocat"}
      System.put_env("GH_ENTERPRISE_TOKEN", "gho_one")
      assert GitHub.account("ghe.test") == {"ghe.test", one}
    end
  end

  describe "a conditional read" do
    @describetag :tmp_dir

    # The fake answers 304 to a request carrying the ETag it gave, as GitHub does
    # (gh prints the head with --include and exits 1), and 200 otherwise.
    setup %{tmp_dir: dir} do
      gh = Path.join(dir, "gh")

      File.write!(gh, """
      #!/bin/sh
      for a in "$@"; do echo "$a" >> #{Path.join(dir, "args")}; done
      case "$*" in
        *'If-None-Match: "v1"'*)
          printf 'HTTP/2.0 304 Not Modified\r\nEtag: "v1"\r\nX-Ratelimit-Remaining: 4000\r\n\r\n'
          echo 'gh: HTTP 304' >&2
          exit 1 ;;
        *)
          printf 'HTTP/2.0 200 OK\r\nEtag: "v1"\r\nX-Ratelimit-Remaining: 4000\r\n\r\n[]' ;;
      esac
      """)

      File.chmod!(gh, 0o755)
      previous = Application.get_env(:hal_c2, :gh_command)
      Application.put_env(:hal_c2, :gh_command, gh)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :gh_command, previous),
          else: Application.delete_env(:hal_c2, :gh_command)
      end)

      start_supervised!(Limits)
      :ok
    end

    test "answers the ETag, then not modified for it", %{tmp_dir: dir} do
      args = ~w(api repos/acme/shop/issues --hostname github.com)
      assert {:ok, "[]", ~s("v1")} = GitHub.gh(dir, args, etag: nil)
      refute File.read!(Path.join(dir, "args")) =~ "If-None-Match"
      assert {:ok, :not_modified} = GitHub.gh(dir, args, etag: ~s("v1"))
      # A read without the option answers as it always has.
      assert {:ok, "[]"} = GitHub.gh(dir, args)
    end
  end

  # Exile raises on an empty write, so a pull request opened with no body failed.
  @tag :tmp_dir
  test "empty input runs gh with its stdin closed", %{tmp_dir: dir} do
    gh = Path.join(dir, "gh")
    File.write!(gh, "#!/bin/sh\ncat\necho created\n")
    File.chmod!(gh, 0o755)
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, gh)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)
    end)

    start_supervised!(Limits)
    args = ~w(pr create --title Title --body-file -)
    assert {:ok, "created\n"} = GitHub.gh(dir, args, input: "")
  end

  describe "a paused host" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      gh = Path.join(dir, "gh")
      File.write!(gh, "#!/bin/sh\necho asked >> #{Path.join(dir, "calls")}\necho '{}'\n")
      File.chmod!(gh, 0o755)
      previous = Application.get_env(:hal_c2, :gh_command)
      Application.put_env(:hal_c2, :gh_command, gh)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:hal_c2, :gh_command, previous),
          else: Application.delete_env(:hal_c2, :gh_command)
      end)

      start_supervised!(Limits)

      until =
        Limits.limited(GitHub.account("github.com"), "graphql", System.system_time(:millisecond))

      %{calls: Path.join(dir, "calls"), until: until}
    end

    test "turns a read away without running gh", %{calls: calls, tmp_dir: dir} do
      assert {:error, {:rate_limited, detail}} = GitHub.gh(dir, ~w(pr view 1))
      assert detail =~ "paused until it resets at"
      refute File.exists?(calls)
    end

    test "lets through what the user asked for, in tasks it starts too, and stays paused",
         %{calls: calls, tmp_dir: dir, until: until} do
      assert {:ok, _} =
               GitHub.asked(fn ->
                 Task.await(Task.async(fn -> GitHub.gh(dir, ~w(pr view 1)) end))
               end)

      assert File.read!(calls) == "asked\n"
      assert {:paused, ^until} = Limits.check(GitHub.account("github.com"), "graphql", until - 1)
      assert {:error, {:rate_limited, _}} = GitHub.gh(dir, ~w(pr view 1))
    end

    test "a checkout on another host asks that host, which is not paused",
         %{calls: calls, tmp_dir: dir} do
      {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
      {_, 0} = System.cmd("git", ~w(remote add origin git@github.com:me/shop.git), cd: dir)
      # gh asks `upstream`'s host before `origin`'s.
      {_, 0} = System.cmd("git", ~w(remote add upstream git@ghe.test:acme/shop.git), cd: dir)

      assert {:ok, _} = GitHub.gh(dir, ~w(pr view 1))
      assert File.read!(calls) == "asked\n"
    end

    # An address is read whole (upstream #34324), though it is no URL as written.
    test "a checkout of an address with a space in it asks the host it names",
         %{calls: calls, tmp_dir: dir} do
      {_, 0} = System.cmd("git", ~w(init -q), cd: dir)
      url = "https://ghe.test/our team/shop.git"
      {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: dir)

      assert {:ok, _} = GitHub.gh(dir, ~w(pr view 1))
      assert File.read!(calls) == "asked\n"
    end

    test "a failed read whose answer quotes a rate limit is not one", %{tmp_dir: dir} do
      # gh prints a GraphQL answer carrying `errors` on stdout, titles and all.
      File.write!(Path.join(dir, "gh"), """
      #!/bin/sh
      echo '{"data":{"title":"Handle API rate limit exceeded"},"errors":[{"type":"NOT_FOUND"}]}'
      echo 'GraphQL: Could not resolve to a User.' >&2
      exit 1
      """)

      now = System.system_time(:millisecond)
      assert {:error, {:failed, _}} = GitHub.gh(dir, ~w(api graphql --hostname ghe.test))
      assert Limits.check(GitHub.account("ghe.test"), "graphql", now) == :ok
      assert Limits.check(GitHub.account("ghe.test"), "core", now) == :ok
    end

    # Upstream #33676: a proxy in front of GitHub sends `Retry-After` too.
    test "a 403 with a time to retry and no word of a limit is a plain refusal", %{tmp_dir: dir} do
      answer = fn said ->
        File.write!(Path.join(dir, "gh"), """
        #!/bin/sh
        printf 'HTTP/2.0 403 Forbidden\\r\\nRetry-After: 120\\r\\n\\r\\n'
        echo '#{said}' >&2
        exit 1
        """)
      end

      args = ~w(api graphql --include --hostname ghe.test)
      answer.("gh: HTTP 403")
      assert {:error, {:failed, "GitHub returned HTTP 403."}} = GitHub.gh(dir, args)
      now = System.system_time(:millisecond)
      assert Limits.check(GitHub.account("ghe.test"), "graphql", now) == :ok

      answer.("gh: You have exceeded a secondary rate limit. (HTTP 403)")
      assert {:error, {:rate_limited, _}} = GitHub.gh(dir, args)
      assert {:paused, _} = Limits.check(GitHub.account("ghe.test"), "graphql", now)
    end

    test "a failed read whose answer quotes a sign-in message is not signed out",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "gh"), """
      #!/bin/sh
      echo '{"data":{"title":"Document gh auth login and bad credentials"},"errors":[{"type":"NOT_FOUND"}]}'
      echo 'GraphQL: Could not resolve to a User.' >&2
      exit 1
      """)

      assert {:error, {:failed, _}} = GitHub.gh(dir, ~w(api graphql --hostname ghe.test))
    end
  end
end
