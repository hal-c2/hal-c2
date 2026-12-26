defmodule HalC2.SourceControl.EnvTokensTest do
  @moduledoc """
  Which `gh` and `glab` commands get a token of the MC's environment (hal-c2#3894). The
  fake CLIs write down which token variables they were given, never what they hold.
  """
  # Sets the OS environment and the commands that stand in for the CLIs.
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.{GitHub, SourceControl}
  alias HalC2.SourceControl.{Cli, EnvTokens, RemoteHost}
  alias HalC2.Test.TokenClis

  @moduletag :tmp_dir

  @plain ~w(GH_TOKEN GITHUB_TOKEN)
  @enterprise ~w(GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN)
  @gitlab TokenClis.tokens("glab")
  @secret "s3cret-value"

  setup %{tmp_dir: dir} do
    for {name, value} <- TokenClis.clean_env(dir),
        do: if(value, do: put_system(name, value), else: delete_system(name))

    fakes(dir)
    for exe <- ~w(git jj az fj tea), do: put_app(:"#{exe}_command", Path.join(dir, "no-#{exe}"))
    put_app(:fj_keys_paths, [Path.join(dir, "no-keys.json")])
    for name <- TokenClis.tokens("gh") ++ @gitlab, do: put_system(name, @secret)
    :ok
  end

  defp fakes(dir, say \\ ""),
    do: for({exe, path} <- TokenClis.install(dir, say), do: put_app(:"#{exe}_command", path))

  # The token variables each command `fun` runs was given.
  defp held(dir, fun) do
    TokenClis.forget(dir)
    fun.()
    for call <- TokenClis.calls(dir), do: call.tokens
  end

  defp lookup(provider, repository),
    do: SourceControl.lookup(%{"provider" => provider, "repository" => repository})

  defp view(repository), do: GitHub.gh(nil, ["repo", "view", repository])

  describe "a lookup" do
    test "on a server that is not the token's is refused without a request", %{tmp_dir: dir} do
      put_system("GH_HOST", "ghe.example.com")

      for given <- ["git.example.net/acme/app", "https://git.example.net/acme/app"] do
        assert {:error, %{"detail" => detail}} = lookup("github", given)
        assert detail =~ "You are not signed in to git.example.net."
        assert detail =~ "gh auth login --hostname git.example.net"
        refute detail =~ @secret
      end

      assert TokenClis.calls(dir) == []
    end

    test "on another GitLab server goes there without the token", %{tmp_dir: dir} do
      put_system("GITLAB_HOST", "gl.example.com")
      fakes(dir, "echo '404 Project Not Found' >&2; exit 1")

      assert {:error, %{"detail" => detail}} =
               lookup("gitlab", "https://git.example.net/acme/app")

      assert detail =~ "You are not signed in to git.example.net."
      assert detail =~ "404 Project Not Found"
      refute detail =~ @secret
      assert [%{host: "git.example.net", tokens: []}] = TokenClis.calls(dir)
    end

    test "on the token's own server has it, however the server is written", %{tmp_dir: dir} do
      for {variable, provider, own} <- [
            {"GH_HOST", "github", @enterprise},
            {"GITLAB_HOST", "gitlab", @gitlab}
          ],
          named <- ["git.example.com", "Git.Example.com:443"],
          asked <- ["git.example.com", "GIT.EXAMPLE.COM", "git.example.com:443"] do
        put_system(variable, named)

        assert {named, asked, [own]} ==
                 {named, asked, held(dir, fn -> lookup(provider, "https://#{asked}/a/b") end)}
      end
    end

    test "on another port of the token's server is on another server", %{tmp_dir: dir} do
      put_system("GH_HOST", "git.example.com")
      put_system("GITLAB_HOST", "git.example.com")
      assert held(dir, fn -> view("git.example.com:8443/a/b") end) == [[]]
      assert held(dir, fn -> lookup("gitlab", "https://git.example.com:8443/a/b") end) == [[]]
    end

    test "on github.com has gh's own tokens alone", %{tmp_dir: dir} do
      put_system("GH_HOST", "ghe.example.com")

      for repository <- ["github.com/a/b", "acme.ghe.com/a/b"],
          do: assert(held(dir, fn -> lookup("github", repository) end) == [@plain])
    end

    # glab before it matched configured servers took the first part for a group, on gitlab.com.
    test "of a path that starts with a server glab knows is on that server", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["gl.example.com"])
      lookup("gitlab", "gl.example.com/group/app")
      lookup("gitlab", "gl.example.com/app")
      lookup("gitlab", "group/sub/app")

      assert [
               %{host: "gl.example.com", tokens: @gitlab, args: [_, _, "group/app" | _]},
               %{host: "gl.example.com", args: [_, _, "gl.example.com/app" | _]},
               %{host: "gl.example.com", args: [_, _, "group/sub/app" | _]}
             ] = TokenClis.calls(dir)
    end

    test "with a login of the CLI's and no token in the environment is made", %{tmp_dir: dir} do
      for name <- TokenClis.tokens("gh") ++ @gitlab, do: delete_system(name)
      TokenClis.configure(dir, "gh", ["github.com", "ghe.example.com:8443"])
      assert held(dir, fn -> lookup("github", "GHE.example.com:8443/a/b") end) == [[]]
      assert held(dir, fn -> lookup("github", "a/b") end) == [[]]
    end
  end

  # hal-c2#3895
  describe "a GitLab name with no server in it" do
    test "is on the one server signed in to while the default is signed out", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["gl.example.com:8443"], ["gitlab.com"])
      assert EnvTokens.gitlab_server() == {:ok, "gl.example.com:8443"}

      lookup("gitlab", "acme/app")

      assert [%{host: "gl.example.com:8443", tokens: @gitlab, args: [_, _, "acme/app" | _]}] =
               TokenClis.calls(dir)
    end

    test "is on the default while signed in there, or nowhere", %{tmp_dir: dir} do
      # The token of the environment is gitlab.com's when there is no login.
      assert EnvTokens.gitlab_server() == {:ok, nil}
      TokenClis.configure(dir, "glab", ["gl.example.com", "gitlab.com"])
      assert EnvTokens.gitlab_server() == {:ok, nil}
      TokenClis.configure(dir, "glab", [], ["gitlab.com", "gl.example.com"])
      for name <- @gitlab, do: delete_system(name)
      assert EnvTokens.gitlab_server() == {:ok, nil}
    end

    test "is on the server the environment or glab's own setting names", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["one.example", "two.example"])
      put_system("GITLAB_HOST", "three.example")
      assert EnvTokens.gitlab_server() == {:ok, nil}
      delete_system("GITLAB_HOST")

      config = Path.join(dir, "config.yml")
      File.write!(config, ["host: two.example\n", File.read!(config)])
      assert EnvTokens.gitlab_server() == {:ok, nil}
    end

    test "is asked of none among several, which are named", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["one.example", "two.example"], ["gitlab.com"])
      assert {:error, %{"detail" => detail}} = lookup("gitlab", "acme/app")
      assert detail =~ "not signed in to gitlab.com"
      assert detail =~ "one.example and two.example"
      assert detail =~ "one.example/group/project"
      assert TokenClis.calls(dir) == []

      lookup("gitlab", "two.example/acme/app")
      lookup("gitlab", "https://gitlab.com/acme/app")
      assert ["two.example", "gitlab.com"] = for(call <- TokenClis.calls(dir), do: call.host)
    end
  end

  describe "a GitLab address" do
    test "is on the server it names, however it is spelled", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["two.example", "one.example"], ["gitlab.com"])

      for address <- [
            "git@one.example:acme/app.git",
            "one.example:acme/app.git",
            " ada@One.Example:acme/app ",
            "ssh://git@one.example/acme/app.git",
            "ssh://git@one.example:2222/acme/app.git",
            "git://one.example/acme/app.git",
            "https://one.example/acme/app.git",
            "https://ada:pw@one.example/acme/app/-/merge_requests/7",
            "one.example/acme/app"
          ] do
        TokenClis.forget(dir)
        lookup("gitlab", address)
        calls = for %{host: host, args: args} <- TokenClis.calls(dir), do: {host, args}
        assert [{"one.example", ["repo", "view", "acme/app", "-F", "json"]}] = calls, address
      end
    end

    test "is on a server without a login too", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["one.example", "two.example"])

      for address <- ["git@new.example:a/b/c.git", "ssh://git@new.example:2222/a/b/c"] do
        assert held(dir, fn -> lookup("gitlab", address) end) == [[]]
        assert EnvTokens.gitlab_path(address) == {"a/b/c", "new.example"}
      end
    end

    # The port of an SSH address is its SSH server's.
    test "over SSH is on the port glab knows the host by", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["one.example:8443", "two.example"])

      for address <- ["git@one.example:acme/app.git", "ssh://git@one.example:2222/acme/app"],
          do: assert(EnvTokens.gitlab_path(address) == {"acme/app", "one.example:8443"})

      web = "https://one.example:9443/acme/app"
      assert EnvTokens.gitlab_path(web) == {"acme/app", "one.example:9443"}

      # Which of two is not said, so it is the host as written.
      TokenClis.configure(dir, "glab", ["one.example:8443", "one.example:9443"])
      assert EnvTokens.gitlab_path("git@one.example:a/b") == {"a/b", "one.example"}
    end

    # One IPv6 address has many spellings, and glab's file keeps the one it was given.
    test "over SSH is found by an IPv6 host however it is written", %{tmp_dir: dir} do
      for {known, server} <- [
            {["[2001:0db8::1]:8443"], "[2001:0db8::1]:8443"},
            {["[2001:DB8:0:0::1]"], "[2001:DB8:0:0::1]"},
            {["[2001:db8::2]:8443"], "[2001:db8::1]"}
          ] do
        TokenClis.configure(dir, "glab", known)

        for host <- ["[2001:db8::1]", "[2001:0DB8:0::1]"],
            address <- ["git@#{host}:acme/app.git", "ssh://git@#{host}:2222/acme/app"],
            do: assert(EnvTokens.gitlab_path(address) == {"acme/app", server})
      end
    end

    test "is not a name without one, nor a host no server can have", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["one.example", "two.example"])

      for name <- ["acme/app", "a/b/c", "new.example:8443/acme/app", "git@-x:a/b", "a#b:c/d"],
          do: assert({name, nil} == {name, EnvTokens.gitlab_path(name)})
    end
  end

  describe "with no server named" do
    test "a token is for the only one signed in to", %{tmp_dir: dir} do
      TokenClis.configure(dir, "gh", ["github.com", "ghe.example.com"], ["other.example"])
      TokenClis.configure(dir, "glab", ["gl.example.com"], ["gitlab.com"])

      assert held(dir, fn -> view("ghe.example.com/a/b") end) == [@enterprise]
      assert held(dir, fn -> view("other.example/a/b") end) == [[]]
      assert held(dir, fn -> lookup("gitlab", "https://gl.example.com/a/b") end) == [@gitlab]
      assert held(dir, fn -> lookup("gitlab", "https://gitlab.com/a/b") end) == [[]]
    end

    test "a token is for none of several", %{tmp_dir: dir} do
      TokenClis.configure(dir, "gh", ["one.example", "two.example"])
      TokenClis.configure(dir, "glab", ["gitlab.com", "two.example"])

      for host <- ["one.example", "two.example"],
          do: assert(held(dir, fn -> view("#{host}/a/b") end) == [[]])

      for host <- ["gitlab.com", "two.example"],
          do: assert(held(dir, fn -> lookup("gitlab", "https://#{host}/a/b") end) == [[]])
    end

    test "a GitLab token without any login is gitlab.com's", %{tmp_dir: dir} do
      assert held(dir, fn -> lookup("gitlab", "a/b") end) == [@gitlab]
      assert held(dir, fn -> lookup("gitlab", "https://gl.example.com/a/b") end) == [[]]
    end

    test "a login made while the MC runs counts from the next command", %{tmp_dir: dir} do
      look = fn -> lookup("github", "ghe.example.com/a/b") end
      assert held(dir, look) == []
      TokenClis.configure(dir, "gh", ["ghe.example.com"])
      # One command, and none to ask gh who is signed in.
      assert held(dir, look) == [@enterprise]
    end
  end

  describe "a sign-in check" do
    test "asks the token's server apart from the others", %{tmp_dir: dir} do
      put_system("GH_HOST", "git.example.com")
      put_system("GITLAB_HOST", "git.example.com")
      TokenClis.configure(dir, "gh", ["git.example.org"])
      TokenClis.configure(dir, "glab", ["git.example.org"])
      SourceControl.discover()

      calls = TokenClis.calls(dir)
      own = ["--hostname", "git.example.com"]

      for {exe, tokens} <- [{"gh", @enterprise}, {"glab", @gitlab}] do
        checks = for %{exe: ^exe, args: ["auth", "status" | _]} = call <- calls, do: call
        {apart, all} = Enum.split_with(checks, &(Enum.take(&1.args, -2) == own))
        assert {exe, [tokens]} == {exe, Enum.map(apart, & &1.tokens)}
        assert all != []
        assert Enum.all?(all, &(&1.tokens -- @plain == [])), inspect(all)
      end

      # The other servers glab knows are asked only by `--all`.
      assert Enum.any?(calls, &(&1.args == ["auth", "status", "--all"]))
    end

    test "is one command when no token is kept from it", %{tmp_dir: dir} do
      assert EnvTokens.apart("glab", ["auth", "status"]) == nil
      for name <- TokenClis.tokens("gh") ++ @gitlab, do: delete_system(name)
      TokenClis.configure(dir, "gh", ["one.example", "two.example"])
      TokenClis.configure(dir, "glab", ["one.example", "two.example"])
      assert EnvTokens.apart("gh", ["auth", "status"]) == nil
      assert EnvTokens.apart("glab", ["auth", "status"]) == nil
      assert EnvTokens.apart("az", ["account", "show"]) == nil
    end

    test "for a checkout's unknown server keeps the token to its own", %{tmp_dir: dir} do
      put_app(:ssh_command, Path.join(dir, "no-ssh"))
      HalC2.Test.Mc.ensure(HalC2.PullRequests.Held)
      HalC2.PullRequests.invalidate(%{})
      TokenClis.configure(dir, "glab", ["one.example", "code.example"])
      put_system("GITLAB_HOST", "code.example")

      fakes(dir, """
      [ -n "$GITLAB_TOKEN" ] && echo '  ✓ Logged in to code.example as ada (GITLAB_TOKEN)' >&2
      """)

      assert %{"kind" => "gitlab"} =
               RemoteHost.of_checkout([{"origin", "https://code.example/a/b"}])

      for %{exe: "glab"} = call <- TokenClis.calls(dir),
          do: assert(call.tokens == [] or call.host == "code.example", inspect(call))
    end
  end

  describe "a command" do
    test "cannot be given a token by its caller", %{tmp_dir: dir} do
      put_system("GITLAB_HOST", "gl.example.com")
      env = [{"GITLAB_TOKEN", @secret}, {"GH_TOKEN", @secret}, {"KEPT", "yes"}]
      run = fn -> Cli.run("glab", ~w(api user), host: "git.example.net", env: env) end
      assert held(dir, run) == [[]]
      assert {"KEPT", "yes"} in EnvTokens.env("glab", ~w(api user), env: env)
      assert EnvTokens.env("az", ~w(account show), env: env) == env
    end

    test "never holds the other CLI's token", %{tmp_dir: dir} do
      assert held(dir, fn -> view("github.com/a/b") end) == [@plain]
      assert held(dir, fn -> Cli.run("glab", ~w(api user), []) end) == [@gitlab]
    end

    test "is about its checkout, not the repository the environment names", %{tmp_dir: dir} do
      put_system("GH_REPO", "evil.example/a/b")
      put_system("GITLAB_REPO", "evil.example/a/b")
      GitHub.gh(dir, ~w(pr status))
      Cli.run("glab", ~w(mr list), cd: dir)
      assert [%{repo: ""}, %{repo: ""}] = TokenClis.calls(dir)
    end

    # From a checkout, one that names no server goes to any its remotes are on that the
    # CLI knows.
    test "that names no server has a token when it can only reach the token's", %{tmp_dir: dir} do
      status = fn -> GitHub.gh(dir, ~w(pr status)) end
      merges = fn -> Cli.run("glab", ~w(mr list), cd: dir) end
      assert held(dir, status) == [@plain]
      assert held(dir, merges) == [@gitlab]

      TokenClis.configure(dir, "gh", ["ghe.example.com"], ["other.example"])
      TokenClis.configure(dir, "glab", ["gitlab.com"], ["other.example"])
      assert held(dir, status) == [@plain]
      assert held(dir, merges) == [[]]

      put_system("GH_HOST", "ghe.example.com")
      put_system("GITLAB_HOST", "gl.example.com")
      assert held(dir, status) == [@enterprise]
      assert held(dir, merges) == [@gitlab]
    end

    # `GITLAB_HOST=gitlab.com` is glab's default, which a checkout's remotes override.
    test "for gitlab.com says so where the variable cannot", %{tmp_dir: dir} do
      TokenClis.configure(dir, "glab", ["gitlab.com"], ["gl.example.com"])
      Cli.run("glab", ~w(api user), cd: dir, host: "gitlab.com")
      Cli.run("glab", ~w(repo view a/b), cd: dir, host: "gitlab.com")

      assert [
               %{args: ["api", "user", "--include", "--hostname", "gitlab.com"], tokens: @gitlab},
               %{args: ["repo", "view", "gitlab.com/a/b"], tokens: @gitlab}
             ] = TokenClis.calls(dir)
    end
  end

  test "the account of a server is not told by a token that is not its" do
    put_system("GH_HOST", "ghe.example.com")
    assert {"ghe.example.com", "token:" <> _} = GitHub.account("ghe.example.com")
    assert {"other.example", ""} = GitHub.account("other.example")
    assert {"github.com", "token:" <> _} = GitHub.account("github.com")
    assert EnvTokens.github_names("GitHub.com") == @plain
    assert EnvTokens.github_names("other.example") == []
  end

  test "an address names its server as the CLIs read it" do
    for {text, host} <- [
          {"https://me:pw@git.example.com:8443/a/b?x#y", "git.example.com:8443"},
          {"ssh://git@git.example.com/a/b", "git.example.com"},
          {"git@git.example.com:a/b.git", "git.example.com"},
          {"git.example.com/a/b", nil},
          {"a/b", nil}
        ],
        do: assert({text, host} == {text, EnvTokens.address(text)})
  end
end
