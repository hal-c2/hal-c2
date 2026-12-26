unless Code.ensure_loaded?(HalC2Plugins.CodeReview.Checkout),
  do: Code.require_file("../../../../../plugins/code-review/mc/checkout.ex", __DIR__)

defmodule HalC2.SourceControl.HostTokensTest do
  @moduledoc """
  Tokens saved in Settings for source control hosts (hal-c2#2555): how they are kept, and
  which login each host is sent. The fake `gh` writes down the server and the token it was
  started with, and Bitbucket Cloud is a local server.
  """
  # Sets the OS environment and the commands that stand in for the CLIs.
  use ExUnit.Case, async: false

  import HalC2.Test.Env

  alias HalC2.Attachments.GitHubMedia
  alias HalC2.{GitHub, PullRequests, Rpc, SecretResolver, Settings, SourceControl}
  alias HalC2.SourceControl.HostTokens
  alias HalC2.Test.{FakeHttp, FakeOp, Mc, TokenClis}
  alias HalC2Plugins.CodeReview.Checkout

  @moduletag :tmp_dir

  @saved %{"valueRedacted" => true}
  @env_token "login-of-the-environment"
  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  setup %{tmp_dir: dir} do
    mc = Mc.start(dir)
    op = FakeOp.install(Path.join(dir, "op"))
    for service <- [Settings, SecretResolver, SourceControl.HostGate], do: Mc.ensure(service)

    clis = Path.join(dir, "clis")
    File.mkdir_p!(clis)

    for {name, value} <- TokenClis.clean_env(clis),
        do: if(value, do: put_system(name, value), else: delete_system(name))

    # Which server each start of gh was for, and with which token. Asked for its version, it
    # talks to none.
    say = """
    case "${0##*/} $1" in "gh --version" | glab*) ;; *)
      printf '%s %s%s\\n' "$GH_HOST" "$GH_TOKEN" "$GH_ENTERPRISE_TOKEN" >> "$HOME/sent"
      printf '%s|%s\\n' "$GH_REPO" "$*" >> "$HOME/calls" ;;
    esac
    echo '{"hosts":{}}'
    """

    for {exe, path} <- TokenClis.install(clis, say), do: put_app(:"#{exe}_command", path)
    for exe <- ~w(git jj az fj tea), do: put_app(:"#{exe}_command", Path.join(dir, "no-#{exe}"))
    put_app(:fj_keys_paths, [Path.join(dir, "no-keys.json")])

    {elsewhere, elsewhere_log} = FakeHttp.start(%{"/2.0/there" => {200, %{}}})

    {base, bitbucket} =
      FakeHttp.start(%{
        "/2.0/user" => {200, %{"username" => "octo"}},
        "/2.0/away" => fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", elsewhere <> "/2.0/there")
          |> Plug.Conn.send_resp(302, "")
        end
      })

    put_app(:bitbucket_cloud_api, base <> "/2.0")

    for name <- ~w(EMAIL API_TOKEN API_BASE_URL ACCESS_TOKEN),
        do: delete_system("HAL_C2_BITBUCKET_#{name}")

    {:ok, mc: mc, op: op, clis: clis, bitbucket: bitbucket, elsewhere: elsewhere_log}
  end

  defp read, do: elem({:ok, _} = Rpc.handle("hal-c2.readSettings", %{}), 1)

  # A client's save of the hosts it changes, over the settings it read.
  defp write(hosts, extra \\ %{}, %{"settings" => settings, "version" => version} \\ read()) do
    settings = settings |> Map.merge(extra) |> Map.put("sourceControlHosts", hosts)
    Rpc.handle("hal-c2.writeSettings", %{"settings" => settings, "version" => version})
  end

  defp save(hosts, extra \\ %{}) do
    assert {:ok, _} = write(hosts, extra)
    SecretResolver.await_idle()
  end

  defp github(token), do: %{"provider" => "github", "token" => %{"value" => token}}
  defp bitbucket(token), do: %{"provider" => "bitbucket", "token" => %{"value" => token}}

  defp reference(provider, ref),
    do: %{
      "provider" => provider,
      "token" => %{"secret" => %{"provider" => "work", "reference" => ref}}
    }

  # What `:host_tokens_hook` calls, at each step of a save (`:stored`, `:written` and
  # `:published`) and once a reader has the settings (`:found`).
  def at_stage(_fun, :found), do: :ok
  def at_stage(fun, stage), do: fun.(stage)

  def stop_at(stage, stage), do: Process.exit(self(), :kill)
  def stop_at(_stage, _other), do: :ok

  def replaced(test, entry, :found) do
    Application.delete_env(:hal_c2, :host_tokens_hook)
    save(%{"bitbucket.org" => entry})
    send(test, :replaced)
  end

  defp token_files(dir),
    do: dir |> Path.join("**/secrets/host-token-*") |> Path.wildcard() |> Enum.sort()

  defp settings_file, do: Path.join(HalC2.Paths.config_dir(), "settings.json")
  defp hosts, do: Settings.settings()["sourceControlHosts"]
  defp shown, do: read()["settings"]["sourceControlHosts"]

  # `{server, token}` of each start of gh while `fun` ran.
  defp sent(clis, fun) do
    for log <- ~w(sent calls), do: File.rm(Path.join(clis, log))
    fun.()

    case File.read(Path.join(clis, "sent")) do
      {:ok, log} ->
        for line <- String.split(log, "\n", trim: true),
            do: line |> String.split(" ", parts: 2) |> List.to_tuple()

      _ ->
        []
    end
  end

  # The bytes of a private image on GitHub, and the sign-ins its server was sent.
  defp media(dir) do
    HalC2.PersistentTerm.put(
      {GitHubMedia, :token},
      {System.system_time(:millisecond), @env_token}
    )

    on_exit(fn -> :persistent_term.erase({GitHubMedia, :token}) end)

    image = fn conn ->
      conn |> Plug.Conn.put_resp_content_type("image/png", nil) |> Plug.Conn.send_resp(200, "png")
    end

    {origin, log} = FakeHttp.start(%{"/a.png" => image})
    put_app(:github_media_origin, origin)
    expires = System.system_time(:millisecond) + 60_000
    claims = %{"url" => "https://github.com/a.png", "cwd" => dir, "expiresAt" => expires}
    {:ok, status, _headers, _body} = GitHubMedia.serve(claims, %{})
    {status, Enum.map(FakeHttp.requests(log), & &1["authorization"])}
  end

  # What a review's fetch of a GitHub repository answers, and what git would sign in with
  # there and at another server: the git here asks its credential helper and fetches nothing.
  defp review(dir) do
    :ok = Checkout.start()
    asked = Path.join(dir, "asked")
    git = Path.join(dir, "asking-git")

    File.write!(git, """
    #!/bin/sh
    case " $* " in *" fetch "*) ;; *) exec '#{System.find_executable("git")}' "$@" ;; esac
    asked=${0%/*}/asked
    printf '%s\\n' "$*" >> "$asked.args"
    ask() {
      printf 'protocol=https\\nhost=%s\\n\\n' "$host" |
        '#{System.find_executable("git")}' "$@" credential fill 2>/dev/null |
        sed -n "s/^password=/$host /p" >> "$asked"
    }
    # The options before the command, which hold the sign-in.
    fetch=
    for arg; do
      shift
      [ "$arg" = fetch ] && fetch=1
      [ "$fetch" ] || set -- "$@" "$arg"
    done
    for host in github.com evil.example; do ask "$@"; done
    exit 1
    """)

    File.chmod!(git, 0o755)
    put_app(:git_command, git)
    remote = %{"url" => "https://github.com/a/b.git", "gh" => true}
    clone = Path.join(dir, "clone.git")
    {:error, message} = Checkout.prepare(clone, Path.join(dir, "tree"), remote, 1, "main", nil)

    read = fn path ->
      case File.read(path) do
        {:ok, text} -> text
        _ -> ""
      end
    end

    {message, read.(asked), read.(asked <> ".args")}
  end

  # A project whose checkout has the remote `url`, and how a client names one of its pull
  # requests on `host`, acting as an account it expects.
  defp checkout(dir, url, host \\ nil) do
    put_app(:git_command, System.find_executable("git"))
    id = "p#{System.unique_integer([:positive])}"
    root = Path.join(dir, id)
    {_, 0} = System.cmd("git", ["init", "-q", root])
    {_, 0} = System.cmd("git", ["-C", root, "remote", "add", "origin", url])
    project = %{"projectId" => id, "title" => id, "workspaceRoot" => root}
    {:ok, _} = HalC2.Projects.mutate(Map.put(project, "type", "project.create"))
    await_project(id)
    ref = %{"projectId" => id, "repository" => "acme/shop", "number" => 1}
    {root, Map.merge(ref, %{"host" => host, "expectedAccountId" => "7"})}
  end

  defp await_project(id) do
    assert_receive {:hal_c2_shell, {:rows, _, rows}}, HalC2.Test.Wait.ms()
    unless List.keymember?(rows, id, 0), do: await_project(id)
  end

  # `{GH_REPO, arguments}` of each start of gh since `sent/2` was last asked.
  defp calls(clis) do
    for line <- clis |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true),
        do: line |> String.split("|", parts: 2) |> List.to_tuple()
  end

  defp holding(dir, text) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        File.read!(path) =~ text,
        do: path
  end

  describe "saving" do
    test "keeps a token in the secret store alone", %{tmp_dir: dir, clis: clis} do
      save(%{"github.com" => github("ghp-kept"), "bitbucket.org" => bitbucket("atatt-kept")})
      File.rm_rf!(clis)

      for {host, provider, token} <- [
            {"github.com", "github", "ghp-kept"},
            {"bitbucket.org", "bitbucket", "atatt-kept"}
          ] do
        assert HostTokens.fetch(provider, host) == {:ok, %{token: token, email: nil}}
        assert [path] = holding(dir, token)
        assert Path.basename(Path.dirname(path)) == "secrets"
        assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
        assert shown()[host] == %{"provider" => provider, "token" => @saved}
      end
    end

    test "changes only the hosts it names" do
      save(%{"github.com" => github("one"), "github.example.com" => github("two")})
      save(%{"github.com" => github("three")})
      assert {:ok, %{token: "three"}} = HostTokens.fetch("github", "github.com")
      assert {:ok, %{token: "two"}} = HostTokens.fetch("github", "github.example.com")

      save(%{"github.com" => %{"token" => nil}})
      assert hosts()["github.com"] == %{"provider" => "github"}
      assert HostTokens.fetch("github", "github.com") == :none
      assert {:ok, %{token: "two"}} = HostTokens.fetch("github", "github.example.com")

      save(%{"github.com" => nil})
      assert Map.keys(hosts()) == ["github.example.com"]
    end

    test "of other settings leaves the hosts alone, from a client that knows none of them" do
      save(%{"github.com" => github("one")})
      older = Map.update!(read(), "settings", &Map.delete(&1, "sourceControlHosts"))
      # Nothing of the hosts is changed, so it needs no more than any other setting.
      scopes = ~w(orchestration:read settings:write)
      assert {:ok, _} = Rpc.handle_with_scopes("hal-c2.writeSettings", older, scopes)
      assert {:ok, %{token: "one"}} = HostTokens.fetch("github", "github.com")
    end

    # Clients send a token only to an MC that says so: an older one would store it in the open.
    test "is something the MC says it can do" do
      assert %{"sourceControlHostTokens" => true} =
               HalC2.Environment.descriptor()["capabilities"]
    end

    test "by two clients at once lands both" do
      both = read()
      assert {:ok, _} = write(%{"github.com" => github("one")}, %{}, both)

      assert {:error, %{"_tag" => "StaleSettings"}} =
               write(%{"github.example.com" => github("two")}, %{}, both)

      # A refused save leaves no token behind, and the client sends the same again.
      assert HostTokens.fetch("github", "github.example.com") == :none
      save(%{"github.example.com" => github("two")})
      assert {:ok, %{token: "one"}} = HostTokens.fetch("github", "github.com")
      assert {:ok, %{token: "two"}} = HostTokens.fetch("github", "github.example.com")
    end

    test "over hosts another client removed one of since is stale, not refused" do
      save(%{"github.com" => github("one"), "github.example.com" => github("two")})
      before = %{"settings" => %{"sourceControlHosts" => hosts}} = read()
      save(%{"github.example.com" => nil})

      # A client that sends every host back as it read them.
      assert {:error, %{"_tag" => "StaleSettings"}} =
               write(Map.put(hosts, "github.com", github("three")), %{}, before)

      assert {:ok, %{token: "one"}} = HostTokens.fetch("github", "github.com")
      assert HostTokens.fetch("github", "github.example.com") == :none
    end

    test "over settings changed since is stale before it is not allowed" do
      save(%{"github.com" => github("one")})
      scopes = ~w(orchestration:read settings:write)
      write = &Rpc.handle_with_scopes("hal-c2.writeSettings", &1, scopes)
      # A client that only asks for what it was told, over a host saved since.
      before = read()

      save(%{"github.com" => reference("github", "op://v/gh/token")}, %{
        "secretProviders" => %{"work" => @work}
      })

      assert {:error, %{"_tag" => "StaleSettings"}} = write.(before)

      # What it changed counts once it has read the settings as they are, and the scope every
      # write needs always does.
      change = put_in(read(), ["settings", "sourceControlHosts"], %{"github.com" => nil})

      assert {:error, %{"requiredPermission" => "terminal:operate"}} = write.(change)

      assert {:error, %{"requiredPermission" => "settings:write"}} =
               Rpc.handle_with_scopes("hal-c2.writeSettings", before, ~w(orchestration:read))
    end

    test "that cannot delete a removed token changes nothing", %{tmp_dir: dir} do
      save(%{"github.com" => github("kept-one"), "ghe.example.com" => github("kept-two")})
      # A folder with something in it cannot be deleted as a file, whoever runs the MC.
      [path] = holding(dir, "kept-one")
      File.rm!(path)
      File.mkdir_p!(Path.join(path, "in the way"))
      before = {hosts(), File.read!(settings_file()), token_files(dir)}

      for change <- [nil, %{"token" => nil}, github("new-one")] do
        assert {:error, %{"message" => _}} =
                 write(%{"ghe.example.com" => github("new-two"), "github.com" => change})

        assert {hosts(), File.read!(settings_file()), token_files(dir)} == before
        assert {:ok, %{token: "kept-two"}} = HostTokens.fetch("github", "ghe.example.com")
      end

      # One that is gone already is as the save wants it.
      File.rm_rf!(path)
      save(%{"github.com" => nil})
      assert Map.keys(hosts()) == ["ghe.example.com"]
    end

    test "is read whole at every step, by one that began before it too", %{tmp_dir: dir} do
      mail = &%{"provider" => "bitbucket", "email" => &1, "token" => %{"value" => "of-" <> &1}}
      save(%{"bitbucket.org" => mail.("one@example.com")})
      test = self()
      seen = &send(test, {&1, HostTokens.fetch("bitbucket", "bitbucket.org")})
      put_app(:host_tokens_hook, {__MODULE__, :at_stage, [seen]})
      whole = &{:ok, %{email: &1, token: "of-" <> &1}}

      save(%{"bitbucket.org" => mail.("two@example.com")})

      for {stage, email} <- [stored: "one", written: "one", published: "two"] do
        expected = whole.(email <> "@example.com")
        assert_received {^stage, ^expected}
      end

      # The settings are read, and the token they name replaced before it is.
      put_app(:host_tokens_hook, {__MODULE__, :replaced, [self(), mail.("three@example.com")]})
      assert HostTokens.fetch("bitbucket", "bitbucket.org") == whole.("three@example.com")
      assert_received :replaced
      assert [_] = token_files(dir)
    end

    test "that stops midway leaves the old token or the new, and no other file", %{
      mc: mc,
      tmp_dir: dir
    } do
      save(%{"github.com" => github("before"), "ghe.example.com" => github("other")})

      for {stage, left} <- [
            stored: "before",
            written: "after-written",
            published: "after-published"
          ] do
        put_app(:host_tokens_hook, {__MODULE__, :stop_at, [stage]})
        assert {:killed, _} = catch_exit(write(%{"github.com" => github("after-#{stage}")}))
        put_app(:host_tokens_hook, nil)

        Mc.restart(mc)
        assert {:ok, %{token: ^left}} = HostTokens.fetch("github", "github.com")
        assert {:ok, %{token: "other"}} = HostTokens.fetch("github", "ghe.example.com")
        assert length(token_files(dir)) == 2
        assert File.read!(settings_file()) =~ hosts()["github.com"]["token"]["id"]
      end
    end

    test "a reference forgets the token it replaces", %{tmp_dir: dir, op: op} do
      save(%{"github.com" => github("ghp-replaced")})
      FakeOp.hold(op, "op://v/gh/token", "from-op")

      save(%{"github.com" => reference("github", "op://v/gh/token")}, %{
        "secretProviders" => %{"work" => @work}
      })

      assert {:ok, %{token: "from-op"}} = HostTokens.fetch("github", "github.com")
      assert holding(dir, "ghp-replaced") == []
      assert %{"token" => %{"secret" => %{"provider" => "work"}}} = shown()["github.com"]
    end

    test "refuses what could not be used, without repeating the token" do
      for {host, entry, why} <- [
            {"not a host", github("s3cret"), "is not a host name"},
            {"https://github.com", github("s3cret"), "under \"github.com\""},
            {"GitHub.com", github("s3cret"), "under \"github.com\""},
            {"api.github.com", github("s3cret"), "under \"github.com\""},
            {"git.example.com:443", github("s3cret"), "under \"git.example.com\""},
            {"github.localhost", github("s3cret"), "not reached over https"},
            {"bitbucket.org", github("s3cret"), "is not a GitHub host"},
            {"github.com", bitbucket("s3cret"), "is not a Bitbucket host"},
            {"github.com", github("s3cret two"), "has a space"},
            {"github.com", github("s3cret\r\nx: y"), "has a space"},
            {"github.com", %{"provider" => "github", "token" => @saved}, "Enter it again"},
            {"bitbucket.org", Map.put(bitbucket("s3cret"), "email", "nobody"), "not an email"},
            {"codeberg.org", %{github("s3cret") | "provider" => "forgejo"}, "cannot save a token"}
          ] do
        assert {:error, %{"message" => message}} = write(%{host => entry}), inspect({host, why})
        assert message =~ why
        refute message =~ "s3cret"
        assert hosts() == nil
      end
    end

    test "a host by one provider's name does not take another's token over" do
      save(%{"github.com" => github("one")})
      assert {:error, _} = write(%{"github.com" => %{"provider" => "bitbucket"}})
      assert {:ok, %{token: "one"}} = HostTokens.fetch("github", "github.com")
    end
  end

  describe "a settings file written by hand" do
    defp by_hand(mc, hosts) do
      Mc.restart(mc, fn ->
        path = settings_file()
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, JSON.encode!(%{"sourceControlHosts" => hosts}))
      end)

      Mc.ensure(Settings)
      Mc.ensure(SecretResolver)
    end

    test "has its tokens moved out, and one of no known shape is an error", context do
      by_hand(context.mc, %{
        "github.com" => %{"provider" => "github", "token" => "ghp-by-hand"},
        "ghe.example.com" => %{"provider" => "github", "token" => ["ghp-by-hand"]}
      })

      refute File.read!(settings_file()) =~ "ghp-by-hand"
      assert {:ok, %{token: "ghp-by-hand"}} = HostTokens.fetch("github", "github.com")
      assert {:error, message} = HostTokens.fetch("github", "ghe.example.com")
      assert message =~ "could not be read. Save it again in Settings."
    end

    test "does not give one host the token of another by its marker", context do
      save(%{"github.com" => github("one")})
      %{"id" => id} = marker = hosts()["github.com"]["token"]
      by_hand(context.mc, Map.put(hosts(), "ghe.example.com", hosts()["github.com"]))

      assert {:ok, %{token: "one"}} = HostTokens.fetch("github", "github.com")
      assert {:error, message} = HostTokens.fetch("github", "ghe.example.com")
      assert message =~ "Save it again in Settings."

      # Nor does a client, which is not told the id, by naming it.
      refute inspect(shown()) =~ id
      entry = %{"provider" => "github", "token" => marker}
      assert {:error, %{"message" => message}} = write(%{"git.example.com" => entry})
      assert message =~ "Enter it again"
    end

    test "keeps a host of a provider this MC does not know, which no client reads", context do
      kept = %{"provider" => "sourcehut", "token" => "srht-token", "extra" => %{"a" => 1}}
      by_hand(context.mc, %{"git.sr.ht" => kept, "blank" => %{"provider" => " "}})
      assert shown() == %{"git.sr.ht" => %{"provider" => "sourcehut"}}

      save(%{"github.com" => github("one")}, %{"enableAssistantStreaming" => true})
      stored = JSON.decode!(File.read!(settings_file()))
      assert stored["sourceControlHosts"]["git.sr.ht"] == kept
    end

    test "without a host it had forgets its token, and stays as the user wrote it", context do
      save(%{"github.com" => github("one"), "ghe.example.com" => github("two")})
      assert [_, _] = token_files(context.mc.home)

      one = Map.take(hosts(), ["github.com"])

      for {hosts, left} <- [{one, 1}, {nil, 0}] do
        text = JSON.encode!(%{"sourceControlHosts" => hosts, "mine" => 1}) <> "\n\n"
        File.write!(settings_file(), text)
        send(Settings, :check)
        :sys.get_state(Settings)

        assert File.read!(settings_file()) == text
        assert length(token_files(context.mc.home)) == left
      end
    end
  end

  describe "a saved token" do
    test "goes to its own host, and no other login does", context do
      %{clis: clis, bitbucket: bitbucket} = context
      for name <- ~w(GH_TOKEN GH_ENTERPRISE_TOKEN), do: put_system(name, @env_token)
      put_system("GH_HOST", "ghe.example.com")
      put_system("HAL_C2_BITBUCKET_ACCESS_TOKEN", @env_token)

      save(%{
        "github.com" => github("saved-com"),
        "ghe.example.com:8443" => github("saved-port"),
        "bitbucket.org" => bitbucket("saved-bitbucket")
      })

      view = &sent(clis, fn -> GitHub.gh(nil, ["repo", "view", &1]) end)
      assert view.("github.com/a/b") == [{"github.com", "saved-com"}]
      assert view.("GHE.example.com:8443/a/b") == [{"ghe.example.com:8443", "saved-port"}]
      # The environment's own server, and names that only look like a saved one.
      assert view.("ghe.example.com/a/b") == [{"ghe.example.com", @env_token}]

      for host <- ~w(github.com.evil.example evilgithub.com ghe.example.com:9443),
          {_host, token} <- view.(host <> "/a/b"),
          do: assert({host, token} == {host, ""})

      assert {:ok, _} = SourceControl.bitbucket_request("/user")
      assert [%{"authorization" => "Bearer saved-bitbucket"}] = FakeHttp.requests(bitbucket)
    end

    test "for Bitbucket signs in with its email", %{bitbucket: bitbucket} do
      save(%{"bitbucket.org" => Map.put(bitbucket("atatt"), "email", "me@example.com")})
      assert {:ok, _} = SourceControl.bitbucket_request("/user")
      basic = "Basic " <> Base.encode64("me@example.com:atatt")
      assert [%{"authorization" => ^basic}] = FakeHttp.requests(bitbucket)
    end

    test "is not carried by a redirect to another host", %{elsewhere: elsewhere} do
      save(%{"bitbucket.org" => bitbucket("atatt")})
      assert {:error, {:failed, message}} = SourceControl.bitbucket_request("/away")
      assert message =~ "outside the configured Bitbucket."
      assert FakeHttp.requests(elsewhere) == []
    end

    test "is not sent over plain http, or to one of several servers", %{clis: clis} do
      save(%{"github.com" => github("ghp")})

      assert sent(clis, fn ->
               assert {:error, {:failed, "A saved token is not sent over plain http."}} =
                        GitHub.gh(nil, ["api", "http://api.github.com/user"])

               assert {:error, {:failed, "The GitHub command names more than one server."}} =
                        GitHub.gh(nil, [
                          "pr",
                          "view",
                          "https://github.com/a/b/pull/1",
                          "--repo",
                          "ghe.example.com/a/b"
                        ])
             end) == []
    end
  end

  describe "a server on a port of its own" do
    @port "git.company.test:8443"

    setup do
      :ok = HalC2.Shell.subscribe(self())
      save(%{@port => github("saved-port"), "git.company.test" => github("saved-default")})
    end

    test "is told from the checkout's remote, for the login its commands get", context do
      %{tmp_dir: dir, clis: clis} = context
      default = {"git.company.test", "saved-default"}

      for {url, login, repository} <- [
            {"https://git.company.test:8443/acme/shop.git", {@port, "saved-port"},
             @port <> "/acme/shop"},
            {"https://me@GIT.company.test:8443/acme/shop", {@port, "saved-port"},
             @port <> "/acme/shop"},
            {"https://git.company.test/acme/shop.git", default, ""},
            {"https://git.company.test:443/acme/shop.git", default, ""},
            # The port of ssh is not the web server's.
            {"ssh://git@git.company.test:8443/acme/shop.git", default, ""},
            {"git@git.company.test:acme/shop.git", default, ""}
          ] do
        {root, _ref} = checkout(dir, url)
        assert {url, sent(clis, fn -> GitHub.gh(root, ~w(pr list)) end)} == {url, [login]}
        # gh does not take a remote with a port for a server it knows, and is told.
        assert calls(clis) == [{repository, "pr list"}]
      end
    end

    test "is named to gh api the one way gh takes a port", %{clis: clis} do
      ask = fn -> GitHub.gh(nil, ["api", "--hostname", @port, "user"]) end
      assert sent(clis, ask) == [{@port, "saved-port"}]
      assert calls(clis) == [{"", "api user --include"}]
      assert sent(clis, fn -> GitHub.pinned(@port, "pin", ask) end) == [{@port, "pinpin"}]
      assert calls(clis) == [{"", "api user --include"}]
    end

    test "is where a pull request's own operations go", %{tmp_dir: dir, clis: clis} do
      for {url, host, login} <- [
            {"https://git.company.test:8443/acme/shop.git", @port, {@port, "saved-port"}},
            {"https://git.company.test/acme/shop.git", "git.company.test:443",
             {"git.company.test", "saved-default"}},
            # A remote over ssh does not say the web port; the pull request's address does.
            {"git@git.company.test:acme/shop.git", @port, {@port, "saved-port"}}
          ] do
        {_root, ref} = checkout(dir, url, host)
        asked = sent(clis, fn -> assert {:error, _} = PullRequests.detail(ref) end)

        assert {url, Enum.uniq(asked)} ==
                 {url, [{elem(login, 0), elem(login, 1) <> elem(login, 1)}]}
      end
    end

    test "is not where a pull request of another port is", %{tmp_dir: dir, clis: clis} do
      {_root, ref} = checkout(dir, "https://git.company.test:8443/acme/shop.git")

      for host <- ["git.company.test", "git.company.test:9443"] do
        ask = fn -> assert {:error, _} = PullRequests.detail(%{ref | "host" => host}) end
        assert {host, sent(clis, ask)} == {host, []}
      end
    end

    test "that has a token which cannot be read is named, and nothing is sent", context do
      %{tmp_dir: dir, clis: clis, op: op} = context
      for name <- ~w(GH_TOKEN GH_ENTERPRISE_TOKEN), do: put_system(name, @env_token)
      FakeOp.lock(op)

      save(%{@port => reference("github", "op://v/gh/token")}, %{
        "secretProviders" => %{"work" => @work}
      })

      {root, ref} = checkout(dir, "https://git.company.test:8443/acme/shop.git", @port)

      assert sent(clis, fn ->
               assert {:error, {:failed, message}} = GitHub.gh(root, ~w(pr list))
               assert message =~ ~s(secret provider "Work")
               assert {:error, refused} = PullRequests.detail(ref)
               assert inspect(refused) =~ ~s(secret provider \\"Work)
             end) == []
    end

    test "is in the pull request's address a checkout is made from", context do
      %{tmp_dir: dir, clis: clis} = context
      {root, _ref} = checkout(dir, "https://git.company.test:8443/acme/shop.git")
      url = "https://git.company.test:8443/acme/shop/pull/3"
      ask = fn -> PullRequests.Checkout.resolve(%{"cwd" => root, "reference" => url}) end
      assert sent(clis, ask) == [{@port, "saved-port"}]
      assert [{"", "pr view 3 --repo git.company.test:8443/acme/shop --json " <> _}] = calls(clis)
    end

    # `gh pr checkout` refuses a checkout whose remote has a port.
    test "has its pull requests checked out in place", %{tmp_dir: dir} do
      git = fn cwd, args ->
        env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
        as = ~w(-c user.name=t -c user.email=t@t.test)
        {out, 0} = System.cmd("git", as ++ args, cd: cwd, env: env, stderr_to_stdout: true)
        String.trim(out)
      end

      url = "https://git.company.test:8443/acme/shop.git"
      {root, _ref} = checkout(dir, url)
      origin = Path.join(dir, "origin.git")
      git.(dir, ["init", "-q", "--bare", origin])
      git.(root, ["config", "url.#{origin}.insteadOf", url])
      git.(root, ~w(checkout -q -b main))
      git.(root, ~w(commit -q --allow-empty -m base))
      main = git.(root, ~w(rev-parse HEAD))
      git.(root, ~w(checkout -q --detach))
      git.(root, ~w(commit -q --allow-empty -m head))
      head = git.(root, ~w(rev-parse HEAD))
      git.(root, ~w(push -q origin main HEAD:refs/heads/fix HEAD:refs/pull/3/head))

      for {name, fork?, branch} <- [{"fix", false, "fix"}, {"main", true, "ada/main"}] do
        git.(root, ~w(checkout -q main))

        pr = %{
          "number" => 3,
          "title" => "Fix",
          "url" => "https://git.company.test:8443/acme/shop/pull/3",
          "baseRefName" => "main",
          "headRefName" => name,
          "state" => "OPEN",
          "isCrossRepository" => fork?,
          "headRepositoryOwner" => %{"login" => "ada"},
          "headRefOid" => head
        }

        gh = Path.join(dir, "viewing-gh")

        File.write!(gh, """
        #!/bin/sh
        case "$1 $2" in "pr view") echo '#{JSON.encode!(pr)}' ;; *) exit 1 ;; esac
        """)

        File.chmod!(gh, 0o755)
        put_app(:gh_command, gh)
        input = %{"cwd" => root, "reference" => "3", "mode" => "local"}

        assert {:ok, %{"branch" => ^branch, "isOnPullRequestHead" => true}} =
                 PullRequests.Checkout.prepare(input)

        assert git.(root, ~w(rev-parse --abbrev-ref HEAD)) == branch
        assert git.(root, ~w(rev-parse HEAD)) == head
        assert git.(root, ~w(rev-parse main)) == main
      end
    end
  end

  describe "a saved GitHub token" do
    setup do
      save(%{"github.com" => github("ghp-saved")})
    end

    test "fetches a pull request's private media instead of gh's", %{tmp_dir: dir} do
      assert {200, [sign_in]} = media(dir)
      assert sign_in =~ "ghp-saved"
      refute sign_in =~ @env_token
    end

    test "fetches a review's checkout from its own server alone", context do
      %{tmp_dir: dir, clis: clis} = context

      assert sent(clis, fn ->
               {_message, asked, args} = review(dir)
               assert asked == "github.com ghp-saved\n"
               assert args != ""
               refute args =~ "ghp-saved"
             end) == []
    end
  end

  describe "a token that cannot be read" do
    setup %{op: op, clis: clis} do
      for name <- ~w(GH_TOKEN GH_ENTERPRISE_TOKEN), do: put_system(name, @env_token)
      put_system("HAL_C2_BITBUCKET_ACCESS_TOKEN", @env_token)
      TokenClis.configure(clis, "gh", ["github.com", "ghe.example.com"])
      FakeOp.lock(op)

      save(
        %{
          "github.com" => reference("github", "op://v/gh/token"),
          "bitbucket.org" => reference("bitbucket", "op://v/bb/token")
        },
        %{"secretProviders" => %{"work" => @work}}
      )
    end

    test "is an error naming the secret provider, and nothing is sent", context do
      %{clis: clis, bitbucket: bitbucket} = context

      assert sent(clis, fn ->
               for args <- [
                     ["repo", "view", "github.com/a/b"],
                     ["pr", "comment", "1", "--repo", "github.com/a/b", "--body", "x"],
                     ["api", "user"]
                   ] do
                 assert {:error, {:failed, message}} = GitHub.gh(nil, args)
                 assert message =~ ~s(secret provider "Work")
               end

               assert GitHub.token(nil, "github.com") == nil
             end) == []

      for opts <- [[], [user: true], [method: :post, body: %{}]] do
        assert {:error, {:failed, message}} = SourceControl.bitbucket_request("/user", opts)
        assert message =~ ~s(secret provider "Work")
      end

      assert SourceControl.bitbucket_get("/user") == nil
      assert FakeHttp.requests(bitbucket) == []
    end

    test "fetches no private media and no review's checkout", context do
      %{tmp_dir: dir, clis: clis} = context

      assert sent(clis, fn ->
               assert media(dir) == {502, []}
               assert {message, "", ""} = review(dir)
               assert message =~ ~s(secret provider "Work")
             end) == []
    end

    test "leaves the other hosts' logins as they are", %{clis: clis} do
      save(%{"ghe.example.com" => github("saved-ghe")})
      view = fn -> GitHub.gh(nil, ["repo", "view", "ghe.example.com/a/b"]) end
      assert sent(clis, view) == [{"ghe.example.com", "saved-ghe"}]
    end

    test "is what the host's status in Settings says", context do
      %{clis: clis, bitbucket: bitbucket} = context

      assert sent(clis, fn ->
               {:ok, %{"sourceControlProviders" => rows}} = SourceControl.discover()

               for kind <- ~w(github bitbucket) do
                 %{"auth" => auth} = Enum.find(rows, &(&1["kind"] == kind))
                 assert auth["status"] == "unknown"
                 assert inspect(auth["detail"]) =~ "Work"
               end
             end) == []

      assert FakeHttp.requests(bitbucket) == []
    end
  end
end
