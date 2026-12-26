defmodule HalC2.SourceControl.PublishTest do
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.SourceControl
  alias HalC2.SourceControl.HostGate
  alias HalC2.Test.{Env, FakeHttp}

  @moduletag :tmp_dir

  # A checkout with one commit, whose SSH and HTTPS addresses on github.com both lead to a
  # folder that is not there unless a test makes it.
  setup %{tmp_dir: dir} do
    # A rewrite of github.com in the user's own git config would win over the ones below,
    # and the pushes here would go to GitHub.
    Env.put_system("GIT_CONFIG_GLOBAL", "/dev/null")
    # Nor is this machine's own sign-in to a GitLab server one here.
    for {name, value} <- HalC2.Test.TokenClis.clean_env(dir),
        name != "HOME",
        do: if(value, do: Env.put_system(name, value), else: Env.delete_system(name))

    cwd = Path.join(dir, "notes")
    File.mkdir_p!(cwd)
    git!(cwd, ~w(init -q -b main))
    git!(cwd, ~w(config user.name t))
    git!(cwd, ~w(config user.email t@example.test))
    git!(cwd, ~w(commit -q --allow-empty -m one))

    for address <- ["https://github.com/", "git@github.com:"],
        do: git!(cwd, ["config", "--add", "url.#{dir}/hosted/.insteadOf", address])

    {:ok, cwd: cwd, log: Path.join(dir, "calls.log")}
  end

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    String.trim(out)
  end

  # `exe` as a script that logs its arguments and then runs `body`.
  defp cli(%{tmp_dir: dir, log: log}, exe, body) do
    path = Path.join(dir, "fake-#{exe}")
    File.write!(path, "#!/bin/sh\necho \"$*\" >> #{sh(log)}\n#{body}\n")
    File.chmod!(path, 0o755)
    Env.put_app(:"#{exe}_command", path)
  end

  defp calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  defp bitbucket(answer) do
    {base, log} = FakeHttp.start(%{"/2.0/repositories/acme/notes" => answer})
    Env.put_system("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Env.put_system("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")
    log
  end

  defp publish(cwd, provider, repository, more) do
    %{"cwd" => cwd, "provider" => provider, "repository" => repository, "protocol" => "https"}
    |> Map.merge(more)
    |> SourceControl.publish()
  end

  defp refusal(cwd, provider, repository, more \\ %{}) do
    assert {:error, %{"_tag" => "SourceControlRepositoryError", "detail" => detail}} =
             publish(cwd, provider, repository, more)

    detail
  end

  # hal-c2#3895
  describe "a GitLab project" do
    setup context do
      for {exe, path} <-
            HalC2.Test.TokenClis.install(context.tmp_dir, """
            case "$*" in
              *namespaces/acme*) echo '{"id": 9, "full_path": "acme"}' ;;
              *projects*) echo '{"message": "has already been taken"}' >&2; exit 1 ;;
            esac
            """),
          do: Env.put_app(:"#{exe}_command", path)

      :ok
    end

    # Each call's server, with the group it looks up or creates the project in.
    defp asked(dir) do
      for call <- HalC2.Test.TokenClis.calls(dir),
          do: {call.host, Enum.find(call.args, &String.starts_with?(&1, "namespace"))}
    end

    defp signed_in(dir, hosts),
      do: HalC2.Test.TokenClis.configure(dir, "glab", hosts, ["gitlab.com"])

    test "is created on the one server signed in to while the default is signed out",
         %{cwd: cwd, tmp_dir: dir} do
      signed_in(dir, ["gl.example.test"])
      assert refusal(cwd, "gitlab", "acme/notes") =~ "already been taken"

      assert asked(dir) == [
               {"gl.example.test", "namespaces/acme"},
               {"gl.example.test", "namespace_id=9"}
             ]
    end

    test "is created on the server its name starts with", %{cwd: cwd, tmp_dir: dir} do
      signed_in(dir, ["one.example.test", "two.example.test"])
      assert refusal(cwd, "gitlab", "two.example.test/acme/notes") =~ "already been taken"

      assert asked(dir) == [
               {"two.example.test", "namespaces/acme"},
               {"two.example.test", "namespace_id=9"}
             ]
    end

    test "is created on the server its address names", %{cwd: cwd, tmp_dir: dir} do
      signed_in(dir, ["one.example.test", "two.example.test"])

      for address <- [
            "git@two.example.test:acme/notes.git",
            "ssh://git@two.example.test/acme/notes.git",
            "ssh://git@two.example.test:2222/acme/notes",
            "https://two.example.test/acme/notes.git"
          ] do
        HalC2.Test.TokenClis.forget(dir)
        assert refusal(cwd, "gitlab", address) =~ "already been taken"

        assert {address, asked(dir)} ==
                 {address,
                  [
                    {"two.example.test", "namespaces/acme"},
                    {"two.example.test", "namespace_id=9"}
                  ]}
      end
    end

    # The logins say which server a name without one is on, and glab's answer to the
    # create may say nothing of the project.
    test "is looked up on the server it was created on, whatever the logins say since",
         %{cwd: cwd, tmp_dir: dir} do
      # Nothing is pushed to a real server.
      for host <- ["gitlab.com", "one.example.test", "two.example.test"],
          do: git!(cwd, ["config", "--add", "url.#{dir}/hosted/.insteadOf", "https://#{host}/"])

      config = Path.join(dir, "config.yml")
      later = Path.join(dir, "later.yml")

      # Whoever is asked has a project of that name.
      HalC2.Test.TokenClis.install(dir, """
      host="${GITLAB_HOST:-gitlab.com}"
      case "$*" in
        *namespaces/acme*) echo '{"id": 9, "full_path": "acme"}' ;;
        *"--method POST"*) cp #{sh(later)} #{sh(config)}; echo created ;;
        *"repo view"*) echo "{\\"path_with_namespace\\": \\"acme/notes\\", \\"web_url\\": \\"https://$host/acme/notes\\"}" ;;
      esac
      """)

      default = fn -> HalC2.Test.TokenClis.configure(dir, "glab", ["gitlab.com"]) end
      one = fn -> signed_in(dir, ["one.example.test"]) end
      two = fn -> signed_in(dir, ["two.example.test"]) end

      for {before, since, server} <- [
            {one, two, "one.example.test"},
            {default, two, "gitlab.com"},
            {two, default, "two.example.test"}
          ] do
        since.()
        File.rename!(config, later)
        before.()
        HalC2.Test.TokenClis.forget(dir)
        _ = publish(cwd, "gitlab", "acme/notes", %{})

        assert [_namespace, %{host: created}, _view] = HalC2.Test.TokenClis.calls(dir)
        assert created in ["", server]
        # As it is stored: `get-url` would apply the rewrites above.
        assert git!(cwd, ~w(config remote.origin.url)) == "https://#{server}/acme/notes"
        git!(cwd, ~w(remote remove origin))
      end
    end

    test "is created nowhere while it could go to several", %{cwd: cwd, tmp_dir: dir} do
      signed_in(dir, ["one.example.test", "two.example.test"])

      for name <- ["acme/notes", "notes"] do
        detail = refusal(cwd, "gitlab", name)
        assert detail =~ "one.example.test and two.example.test"
        refute detail =~ "may have been created"
      end

      assert asked(dir) == []
      assert git!(cwd, ~w(remote)) == ""
    end
  end

  describe "before the host is asked" do
    test "a folder that is not a repository, or a remote name git refuses, creates nothing",
         %{tmp_dir: dir, cwd: cwd} = context do
      cli(context, "gh", "echo https://github.com/acme/notes")
      bare = Path.join(dir, "plain")
      File.mkdir_p!(bare)

      # The folder is under this repository's own checkout, which git would find.
      Env.put_system("GIT_CEILING_DIRECTORIES", dir)
      assert refusal(bare, "github", "acme/notes") =~ "is not a git repository"
      assert refusal(cwd, "github", "acme/notes", %{"remoteName" => "a b"}) =~ "remote name"
      assert refusal(cwd, "github", "acme/notes", %{"remoteName" => "-f"}) =~ "remote name"
      assert calls(context.log) == []
    end

    test "a Bitbucket name that is not workspace/repository creates nothing", %{cwd: cwd} do
      log = bitbucket({200, %{}})

      for name <- ["notes", "acme/", "/notes", "acme/tools/notes", "acme/..", "."] do
        assert refusal(cwd, "bitbucket", name) =~
                 "Bitbucket repositories must be specified as workspace/repository."
      end

      assert FakeHttp.requests(log) == []
    end
  end

  describe "the create" do
    test "one that is not answered is not asked again, and may have happened",
         %{cwd: cwd} = context do
      cli(context, "gh", "echo 'HTTP 502: Bad Gateway' >&2; exit 1")

      detail = refusal(cwd, "github", "acme/notes")
      assert detail =~ "HTTP 502"
      assert detail =~ "may have been created: look for it on GitHub before publishing again."
      assert calls(context.log) == ["repo create acme/notes --private"]
      assert git!(cwd, ~w(remote)) == ""
    end

    test "one the host refused did not happen", %{cwd: cwd} = context do
      cli(context, "gh", "echo 'GraphQL: Name already exists on this account' >&2; exit 1")

      detail = refusal(cwd, "github", "acme/notes")
      assert detail =~ "Name already exists"
      refute detail =~ "may have been created"
    end

    test "only a repository asked to be public is", %{cwd: cwd} do
      log = bitbucket({400, %{"error" => %{"message" => "Repository already exists."}}})

      for visibility <- ["private", "internal", "secret", nil, "public"] do
        assert refusal(cwd, "bitbucket", "acme/notes", %{"visibility" => visibility}) =~
                 "Repository already exists."
      end

      assert for(
               %{"body" => body} <- FakeHttp.requests(log),
               do: JSON.decode!(body)["is_private"]
             ) ==
               [true, true, true, true, false]
    end

    test "GitLab's answer for a group named by a number is that group's, not the id's",
         %{cwd: cwd} = context do
      cli(context, "glab", ~S(echo '{"id":42,"full_path":"someone/else"}'))

      assert refusal(cwd, "gitlab", "42/notes") =~ ~s(GitLab has no group "42")
      assert calls(context.log) == ["api namespaces/42 --include"]
    end

    test "GitLab is asked while its rate limit pauses background reads",
         %{cwd: cwd} = context do
      HalC2.Test.Mc.ensure(HostGate)
      limited = fn -> {{:limited, 60_000}, :limited} end
      now = fn -> System.monotonic_time(:millisecond) end
      assert :limited = HostGate.run("gitlab.com", :background, limited, now)

      cli(context, "glab", "echo 'has already been taken' >&2; exit 1")

      assert {:error, {:rate_limited, _}} = SourceControl.Cli.run("glab", ["api", "user"])
      assert refusal(cwd, "gitlab", "notes") == "has already been taken"
      assert ["api --method POST projects " <> _] = calls(context.log)
    end
  end

  describe "after the repository exists" do
    test "a host that does not say where it is, is asked once", %{cwd: cwd} = context do
      # It is created, and neither its answer nor the lookup after it can be read.
      cli(
        context,
        "gh",
        ~S([ "$2" = view ] && { echo 'no such repository' >&2; exit 1; }; echo ok)
      )

      detail = refusal(cwd, "github", "acme/notes")
      assert detail =~ "acme/notes was created on GitHub, but its address could not be read"
      assert detail =~ "rather than publish again"

      assert ["repo create acme/notes --private", "repo view acme/notes " <> _] =
               calls(context.log)
    end

    test "a Bitbucket answer that cannot be read still says it was created", %{cwd: cwd} do
      log =
        bitbucket(fn
          %{method: "POST"} = conn -> Plug.Conn.send_resp(conn, 201, "<html>")
          _ -> {404, %{}}
        end)

      assert refusal(cwd, "bitbucket", "acme/notes") =~ "acme/notes was created on Bitbucket, but"
      assert [%{"method" => "POST"}, %{"method" => "GET"}] = FakeHttp.requests(log)
    end

    test "a push that fails says where the repository is and leaves its remote",
         %{cwd: cwd} = context do
      cli(context, "gh", "echo https://github.com/acme/notes")

      detail = refusal(cwd, "github", "acme/notes")

      assert detail =~
               ~s(acme/notes was created on GitHub at https://github.com/acme/notes and is the ) <>
                 ~s(remote "origin", but the first push failed: )

      assert detail =~ "Push again rather than publish again."
      # It went over HTTPS already.
      refute detail =~ "set-url"
      assert git!(cwd, ~w(config remote.origin.url)) == "https://github.com/acme/notes"
      assert calls(context.log) == ["repo create acme/notes --private"]
    end

    test "a remote the user already had for it is never moved to HTTPS",
         %{cwd: cwd} = context do
      cli(context, "gh", "echo https://github.com/acme/notes")
      git!(cwd, ~w(remote add mine git@github.com:acme/notes.git))
      # What ssh says when the host refuses the key, from git's own `ssh`.
      git!(cwd, ~w(config --unset-all url.#{context.tmp_dir}/hosted/.insteadOf))
      git!(cwd, ["config", "core.sshCommand", "echo 'Permission denied (publickey).' >&2; false"])

      detail = refusal(cwd, "github", "acme/notes", %{"protocol" => "auto"})
      assert detail =~ ~s(is the remote "mine", but the first push failed: )
      assert detail =~ "Permission denied (publickey)"
      assert detail =~ "run: git remote set-url mine https://github.com/acme/notes"
      assert git!(cwd, ~w(config remote.mine.url)) == "git@github.com:acme/notes.git"
      assert git!(cwd, ~w(remote)) == "mine"
    end

    test "a remote that pushes to another repository is left alone, and another one added",
         %{cwd: cwd} = context do
      cli(context, "gh", "echo https://github.com/acme/notes")
      git!(context.tmp_dir, ~w(init -q --bare hosted/acme/notes))
      git!(context.tmp_dir, ~w(init -q --bare hosted/acme/mirror))
      git!(cwd, ~w(remote add origin https://github.com/acme/notes))
      git!(cwd, ~w(config remote.origin.pushurl https://github.com/acme/mirror))
      # One that pushes to both is not only the new repository's either.
      git!(cwd, ~w(remote add both https://github.com/acme/notes))
      git!(cwd, ~w(config --add remote.both.pushurl https://github.com/acme/notes))
      git!(cwd, ~w(config --add remote.both.pushurl https://github.com/acme/mirror))
      configured = ["config", "--get-regexp", "^remote\\.(origin|both)\\."]
      before = git!(cwd, configured)

      assert {:ok, %{"status" => "pushed", "remoteName" => "origin-1", "remoteUrl" => url}} =
               publish(cwd, "github", "acme/notes", %{})

      assert url == "https://github.com/acme/notes"
      hosted = Path.join(context.tmp_dir, "hosted/acme")
      assert git!(Path.join(hosted, "notes"), ~w(branch)) =~ "main"
      assert git!(Path.join(hosted, "mirror"), ~w(branch)) == ""
      assert git!(cwd, configured) == before
    end

    test "a remote that pushes to the repository over its other protocol is used",
         %{cwd: cwd} = context do
      cli(context, "gh", "echo https://github.com/acme/notes")
      git!(context.tmp_dir, ~w(init -q --bare hosted/acme/notes.git))
      git!(cwd, ~w(remote add mine https://github.com/acme/notes.git))
      git!(cwd, ~w(config remote.mine.pushurl git@github.com:acme/notes.git))

      assert {:ok, %{"status" => "pushed", "remoteName" => "mine"}} =
               publish(cwd, "github", "acme/notes", %{})

      assert git!(cwd, ~w(remote)) == "mine"
    end
  end
end
