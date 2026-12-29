defmodule HalC2.Steps.SourceControl.RepositoryDiscoveryClonePublish do
  @moduledoc """
  Steps for `features/source-control/repository-discovery-clone-publish.feature`:
  tool discovery against fake host CLIs, lookups, clones from local bare
  repositories, project clones (`HalC2.ProjectClones`) and publishing.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.CloneGate
  alias HalC2.Test.FakeHttp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.Host
  alias HalC2.Test.Mc.World
  alias HalC2.Test.TokenClis
  alias HalC2.SourceControl
  alias HalC2.SourceControl.Forgejo
  alias HalC2.Steps.SourceControl.FakeBitbucket
  alias HalC2.Steps.SourceControl.Shared

  # tool => {label, version line, auth rule (nil for version control), account host}
  @tools %{
    "jj" => {"Jujutsu", "jj 0.30.0", nil, nil},
    "gh" =>
      {"GitHub", "gh version 2.81.0 (2025-10-01)",
       %{
         "args" => ["auth status"],
         "stdout" => %{
           "hosts" => %{
             "github.com" => [
               %{
                 "state" => "success",
                 "active" => true,
                 "login" => "octocat",
                 "host" => "github.com"
               }
             ]
           }
         }
       }, "github.com"},
    "glab" =>
      {"GitLab", "glab 1.50.0 (2025-01-10)",
       %{
         "args" => ["auth status"],
         "stderr" =>
           "gitlab.com\n  ✓ Logged in to gitlab.com as octocat (/home/u/.config/glab-cli/config.yml)\n"
       }, "gitlab.com"},
    "tea" =>
      {"Forgejo / Gitea", "Version: 0.10.1",
       %{
         "args" => ["login list"],
         "stdout" => [
           %{
             "name" => "codeberg",
             "url" => "https://codeberg.org",
             "user" => "octocat",
             "default" => "true",
             "valid" => "true"
           }
         ]
       }, "codeberg.org"},
    "az" =>
      {"Azure DevOps", "azure-cli 2.60.0",
       %{"args" => ["account show"], "stdout" => "octocat@example.com\n"}, "dev.azure.com"}
  }

  # --- discovery -----------------------------------------------------------------

  step "git is installed and signed in on the MC's machine", context do
    {version, 0} = System.cmd("git", ["--version"])
    Map.merge(context, %{tool: "Git", version: String.trim(version), account: nil})
  end

  step ~r/^(?<tool>jj|gh|glab|tea|az) is installed and signed in on the MC's machine$/,
       %{args: [tool]} = context do
    {label, version, auth, host} = Map.fetch!(@tools, tool)

    rules =
      [%{"cmd" => tool, "args" => ["--version"], "stdout" => version <> "\n"}] ++
        if auth, do: [Map.put(auth, "cmd", tool)], else: []

    context
    |> World.fake_cli([tool])
    |> World.cli_rules(rules)
    |> Map.merge(%{
      tool: label,
      version: version,
      account: auth && if(tool == "az", do: "octocat@example.com", else: "octocat"),
      host: host
    })
  end

  step("the user asks which source control tools are available", context, do: scan(context))

  defp scan(context) do
    # Only the tools the scenario installed are found: a CLI the machine itself has
    # (a CI runner's `az` takes seconds to start) would answer instead.
    for exe <- ~w(jj gh glab az fj tea),
        !(context[:cli] && File.exists?(Path.join(context.cli.bin, exe))),
        !Map.has_key?(context[:token_clis] || %{}, exe),
        do: World.put_app_env(:"#{exe}_command", "hal-c2-test-no-#{exe}")

    {result, context} = World.call!(context, "server.discoverSourceControl", %{})
    Map.put(context, :discovery, result)
  end

  step ~r/^(?<name>.+) is reported available with its version and signed-in account$/,
       %{args: [name]} = context do
    assert name == context.tool
    item = discovered(context, name)
    assert item["status"] == "available"
    assert item["version"] == %{"_tag" => "Some", "value" => context.version}

    if context.account do
      assert item["auth"]["status"] == "authenticated"
      assert item["auth"]["account"] == %{"_tag" => "Some", "value" => context.account}
      assert item["auth"]["host"] == %{"_tag" => "Some", "value" => context.host}
    else
      refute Map.has_key?(item, "auth")
    end

    context
  end

  step "GitHub is reported missing with how to install the GitHub CLI", context do
    item = discovered(context, "GitHub")
    assert item["status"] == "missing"
    assert item["installHint"] =~ "https://cli.github.com/"
    context
  end

  step "GitHub is reported not authenticated and the user is told to run gh auth login",
       context do
    item = discovered(context, "GitHub")
    assert item["status"] == "available"
    assert item["auth"]["status"] == "unauthenticated"
    assert %{"_tag" => "Some", "value" => detail} = item["auth"]["detail"]
    assert detail =~ "gh auth login"
    context
  end

  step "the MC was started with a Bitbucket access token in its environment", context do
    Shared.fake_bitbucket(context)
  end

  step "Bitbucket is reported available and signed in", context do
    item = discovered(context, "Bitbucket")
    assert item["status"] == "available"
    assert item["auth"]["status"] == "authenticated"
    assert item["auth"]["account"] == %{"_tag" => "Some", "value" => "octocat"}
    context
  end

  # The MC reads Bitbucket's environment: a closed port stands for an unreachable
  # Bitbucket, and "names the account" starts the fake one.
  step ~r/^the MC was started with (?<credentials>an access token|an email address and an API token|an email address without an API token|nothing)$/,
       %{args: [credentials]} = context do
    for name <-
          ~w(HAL_C2_BITBUCKET_ACCESS_TOKEN HAL_C2_BITBUCKET_EMAIL HAL_C2_BITBUCKET_API_TOKEN HAL_C2_BITBUCKET_API_BASE_URL),
        do: unset_env(name)

    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", "http://127.0.0.1:1/2.0")

    case credentials do
      "an access token" ->
        Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", FakeBitbucket.token())

      "an email address and an API token" ->
        Shared.put_env("HAL_C2_BITBUCKET_EMAIL", FakeBitbucket.email())
        Shared.put_env("HAL_C2_BITBUCKET_API_TOKEN", FakeBitbucket.api_token())

      "an email address without an API token" ->
        Shared.put_env("HAL_C2_BITBUCKET_EMAIL", FakeBitbucket.email())

      "nothing" ->
        :ok
    end

    context
  end

  step ~r/^Bitbucket (?<answer>names the account|cannot be reached|is not asked) when asked who the account is$/,
       %{args: [answer]} = context do
    if answer == "names the account", do: start_fake_bitbucket_api(context), else: context
  end

  step "Bitbucket is reported signed in as that account", context do
    item = discovered(context, "Bitbucket")
    assert item["auth"]["status"] == "authenticated"
    assert item["auth"]["account"] == %{"_tag" => "Some", "value" => "octocat"}
    context
  end

  step ~r/^Bitbucket is reported configured, with "(?<detail>[^"]+)" and no account$/,
       %{args: [detail]} = context do
    item = assert_bitbucket_unknown(context, detail)
    refute match?(%{"_tag" => "Some"}, item["auth"]["account"])
    context
  end

  step ~r/^Bitbucket is reported configured as the email address, with "(?<detail>[^"]+)"$/,
       %{args: [detail]} = context do
    item = assert_bitbucket_unknown(context, detail)
    assert item["auth"]["account"] == %{"_tag" => "Some", "value" => FakeBitbucket.email()}
    context
  end

  step "Bitbucket is reported not authenticated and told which variables to set", context do
    item = discovered(context, "Bitbucket")
    assert item["auth"]["status"] == "unauthenticated"
    assert %{"_tag" => "Some", "value" => detail} = item["auth"]["detail"]
    assert detail =~ "HAL_C2_BITBUCKET_EMAIL"
    assert detail =~ "HAL_C2_BITBUCKET_ACCESS_TOKEN"
    context
  end

  # fj's keys.json names the server without a scheme; a server under a subpath keeps
  # its path, which fj 0.6 cannot serve. The account lookup after `whoami` finds
  # nothing listening, which leaves fj reported with an unknown account.
  step ~r/^both fj and tea are installed and fj holds a login for "(?<server>[^"]+)"$/,
       %{args: [server]} = context do
    server = if server == "codeberg.org", do: "127.0.0.1:1", else: server
    keys = Path.join(Mc.tmp_dir(context.mc, "forgejo-cli"), "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{server => %{"type" => "Application", "token" => "fj-token"}},
        "aliases" => %{}
      })
    )

    previous = Application.get_env(:hal_c2, :fj_keys_paths)
    Application.put_env(:hal_c2, :fj_keys_paths, [keys])
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:hal_c2, :fj_keys_paths, previous) end)

    context
    |> World.fake_cli(["fj", "tea"])
    |> World.cli_rules([
      %{"cmd" => "fj", "args" => ["version"], "stdout" => "fj v0.6.0\n"},
      %{"cmd" => "fj", "args" => ["whoami"], "stdout" => "octocat\n"},
      %{"cmd" => "tea", "args" => ["--version"], "stdout" => "Version: 0.10.1\n"},
      %{"cmd" => "tea", "args" => ["login list"], "stdout" => []}
    ])
  end

  step ~r/^Forgejo is reported through (?<cli>fj|tea)$/, %{args: [cli]} = context do
    item = discovered(context, "Forgejo / Gitea")
    assert item["executable"] == cli
    assert item["status"] == "available"
    context
  end

  # --- Forgejo logins and reads ------------------------------------------------------
  # fj is the Forgejo CLI, tea the Gitea CLI. A scenario that does not use fj has it
  # uninstalled and its storage pointed at a file that does not exist.

  step ~r/^the Forgejo CLIs hold (?<logins>.+)$/, %{args: [logins]} = context do
    hold_logins(context, logins)
  end

  step ~r/^the MC reads a Forgejo repository whose remote is (?<remote>.+)$/,
       %{args: [remote]} = context do
    cwd = Mc.tmp_dir(context.mc, "forgejo-remote")
    Map.put(context, :reply, Forgejo.resolve(cwd, remote_url: remote_address(remote)))
  end

  step ~r/^(?:that login|the default login) is used$/, context do
    assert {:ok, %{login: login}} = context.reply
    assert login == context.expected_login
    context
  end

  step ~r/^the user is told (?<what>to choose a default login|no matching login was found)$/,
       %{args: [what]} = context do
    fragment =
      if what == "to choose a default login",
        do: "choose a default",
        else: "No matching Forgejo login"

    assert {:error, {:unauthenticated, message}} = context.reply
    assert message =~ fragment, "#{inspect(message)} does not say #{inspect(fragment)}"
    context
  end

  step ~r/^the Forgejo CLI is signed in to "(?<server>[^"]+)" and stores its tokens in its data folder$/,
       %{args: [server]} = context do
    data = Mc.tmp_dir(context.mc, "xdg-data")
    File.mkdir_p!(Path.join(data, "forgejo-cli"))
    keys = keys_map(%{server => fj_host("data-token")})
    File.write!(Path.join([data, "forgejo-cli", "keys.json"]), JSON.encode!(keys))
    Shared.put_env("XDG_DATA_HOME", data)
    # config/test.exs empties the keys path list; this scenario reads fj's default location.
    World.put_app_env(:fj_keys_paths, nil)

    context
    |> Map.put(:keys_map, keys)
    |> with_forgejo_api(%{"/api/v1/repos/acme/notes" => {200, repo_json("acme/notes", server)}})
    |> fj_installed([whoami_rule("octocat")])
  end

  step "the MC reads a repository on {string}", %{args: [_server]} = context do
    {reply, context} = lookup_forgejo(context, "acme/notes")
    assert {:ok, _} = reply, "the read failed: #{inspect(reply)}"
    Map.put(context, :reply, reply)
  end

  step ~r/^the stored token of "[^"]+" is used for the request$/, context do
    requests = FakeHttp.requests(context.forgejo)
    assert requests != []
    assert Enum.all?(requests, &(&1["authorization"] == "token data-token"))
    context
  end

  step "the server is reached over https unless the checkout's remote is an explicit http address of that server",
       context do
    assert [%{"url" => "https://codeberg.org"}] = Forgejo.logins_from_keys(context.keys_map)

    assert [%{"url" => "http://codeberg.org"}] =
             Forgejo.logins_from_keys(context.keys_map, "http://codeberg.org/acme/notes.git")

    context
  end

  step "the Forgejo CLI's stored credentials cannot be read", context do
    dir = Mc.tmp_dir(context.mc, "forgejo-unreadable")
    context |> with_fj_storage(dir) |> fj_installed()
  end

  step "the Forgejo CLI's stored credentials are damaged", context do
    context |> fj_storage_file("{not json") |> fj_installed()
  end

  step "stored credentials remain from an uninstalled Forgejo CLI and the Gitea CLI has a login",
       context do
    context
    |> fj_storage_file(JSON.encode!(keys_map(%{"codeberg.org" => fj_host("stale-token")})))
    |> fj_missing()
    |> tea_logins([tea_login("codeberg", "https://codeberg.org", "true")], [
      tea_api_rule("codeberg", "https://codeberg.org", "acme/notes", "codeberg.org", "200 OK")
    ])
  end

  step "the Gitea CLI's login is used", context do
    assert {:ok, _} = context.reply
    assert World.cli_calls(context, "api") != []
    context
  end

  step "the Forgejo CLI has no credentials for the server after it renewed them", context do
    path = Path.join(Mc.tmp_dir(context.mc, "forgejo-renewed"), "keys.json")

    context =
      fj_storage_file(
        context,
        JSON.encode!(keys_map(%{"codeberg.org" => fj_host("gone-token")})),
        path
      )

    fj_installed(context, [
      whoami_rule("octocat", "printf '%s' '#{JSON.encode!(keys_map(%{}))}' > #{path}")
    ])
  end

  step "the Forgejo CLI holds an expired token for {string}", %{args: [server]} = context do
    path = Path.join(Mc.tmp_dir(context.mc, "forgejo-expired"), "keys.json")
    renewed = JSON.encode!(keys_map(%{server => fj_host("renewed-token")}))

    context =
      context
      |> fj_storage_file(JSON.encode!(keys_map(%{server => fj_host("expired-token")})), path)
      |> with_forgejo_api(%{
        "/api/v1/repos/acme/notes" => {200, repo_json("acme/notes", server)},
        "/api/v1/repos/acme/other" => {200, repo_json("acme/other", server)}
      })

    fj_installed(context, [whoami_rule("octocat", "printf '%s' '#{renewed}' > #{path}")])
  end

  step "the MC reads two repositories there within half a minute", context do
    {first, context} = lookup_forgejo(context, "acme/notes")
    {second, context} = lookup_forgejo(context, "acme/other")
    Map.put(context, :replies, [first, second])
  end

  step "the Forgejo CLI is asked to renew its token once", context do
    assert [_] = World.cli_calls(context, "whoami")
    context
  end

  step "both reads use the renewed token", context do
    assert Enum.all?(context.replies, &match?({:ok, _}, &1))
    requests = FakeHttp.requests(context.forgejo)
    assert length(requests) == 2
    assert Enum.all?(requests, &(&1["authorization"] == "token renewed-token"))
    context
  end

  step ~r/^the Forgejo CLI is signed in to "(?<server>[^"]+)" as "(?<login>[^"]+)"$/,
       %{args: [server, login]} = context do
    context
    |> with_forgejo_api(%{
      "/api/v1/user" => {200, %{"login" => login}},
      "/api/v1/repos/ada/notes" => {200, repo_json("ada/notes", server)},
      "/api/v1/repos/acme/notes" => {200, repo_json("acme/notes", server)}
    })
    |> fj_storage_file(JSON.encode!(keys_map(%{server => fj_host("ada-token")})))
    |> fj_installed([whoami_rule(login)])
  end

  # fj reads the repository it is started in, and fails in one with no commits.
  step ~r/^the Forgejo CLI is signed in to "(?<server>[^"\/]+)"$/, %{args: [server]} = context do
    empty = "if git rev-parse --git-dir >/dev/null 2>&1; then git rev-parse -q --verify HEAD; fi"

    context
    |> with_forgejo_api(%{"/api/v1/user" => {200, %{"login" => "ada"}}})
    |> fj_storage_file(JSON.encode!(keys_map(%{server => fj_host("ada-token")})))
    |> fj_installed([whoami_rule("ada", empty)])
  end

  step "Forgejo is not reported as signed out", context do
    assert {:ok, %{"status" => "remote_added"}} = context.reply
    assert [_ | _] = World.cli_calls(context, "whoami")
    context
  end

  step ~r/^the repository read is "(?<read>[^"]+)"$/, %{args: [read]} = context do
    if String.starts_with?(read, "nothing") do
      assert {:error, _, _} = context.reply

      assert World.failure(context) =~
               "Specify a Forgejo repository as owner/repository or its full server URL."

      assert FakeHttp.requests(context.forgejo) == []
    else
      assert {:ok, %{"nameWithOwner" => ^read}} = context.reply
      path = "/api/v1/repos/#{read}"
      assert Enum.any?(FakeHttp.requests(context.forgejo), &(&1["path"] == path))
    end

    context
  end

  # A server mounted under a path: fj cannot serve it, so the login is tea's.
  step ~r/^the Forgejo CLI is signed in to "(?<server>[^"]+\/[^"]+)"$/,
       %{args: [server]} = context do
    context
    |> no_fj()
    |> tea_logins([tea_login("forgejo", "https://#{server}", "true")], [
      tea_api_rule("forgejo", "https://#{server}", "acme/notes", server, "200 OK")
    ])
  end

  step ~r/^the MC reads the repository "(?<repository>[^"]+)" there$/,
       %{args: [repository]} = context do
    {reply, context} = lookup_forgejo(context, repository)
    Map.put(context, :reply, reply)
  end

  step ~r/^the request goes to the server's api below "(?<server>[^"]+)"$/,
       %{args: [server]} = context do
    assert [_ | _] = World.cli_calls(context, "https://#{server}/api/v1/repos/acme/notes")
    context
  end

  step ~r/^the repository is named "(?<name>[^"]+)" without the prefix$/,
       %{args: [name]} = context do
    assert {:ok, %{"nameWithOwner" => ^name}} = context.reply
    context
  end

  # fj is installed with a token for codeberg.org, so its own HTTP path serves the read.
  step ~r/^the repository is read through (?<cli>fj|tea)$/, %{args: [cli]} = context do
    case cli do
      "fj" ->
        context
        |> fj_storage_file(JSON.encode!(keys_map(%{"codeberg.org" => fj_host("ada-token")})))
        # fj's sign-in check answers here, not from another scenario's cached token.
        |> fj_installed([whoami_rule("ada")])
        |> Map.put(:forgejo_cli, :fj)

      "tea" ->
        no_fj(context)
    end
  end

  step ~r/^the Forgejo server answers with (?<answer>"[^"]+"(?: or "[^"]+")?)$/,
       %{args: [answer]} = context do
    status =
      case answer do
        "\"not found\"" -> "404 Not Found"
        "\"unauthorized\" or \"forbidden\"" -> "403 Forbidden"
        "\"too many requests\"" -> "429 Too Many Requests"
      end

    if Map.get(context, :forgejo_cli) == :fj do
      {code, _} = Integer.parse(status)
      with_forgejo_api(context, %{"/api/v1/repos/acme/notes" => {code, %{"message" => status}}})
    else
      tea_logins(context, [tea_login("codeberg", "https://codeberg.org", "true")], [
        tea_api_rule("codeberg", "https://codeberg.org", "acme/notes", "codeberg.org", status)
      ])
    end
  end

  step "the MC reads a Forgejo repository", context do
    {reply, context} = lookup_forgejo(context, "acme/notes")

    # Only fj's own HTTP path leaves a request in the Forgejo API log.
    if Map.get(context, :forgejo_cli) == :fj,
      do:
        assert(
          Enum.any?(
            FakeHttp.requests(context.forgejo),
            &(&1["path"] == "/api/v1/repos/acme/notes")
          )
        )

    Map.put(context, :reply, reply)
  end

  # git.example.com: fj's calls reach the scenario's own server with fj's token, tea's
  # are answered by the fake `tea`, so which of the two served a call shows in their logs.
  step ~r/^the Forgejo CLI (?<fj>is not installed|has no login for the server|has a login for (?:the server|"git\.example\.com")) and the Gitea CLI has (?:a login for the server|one(?: too)?)$/,
       %{args: [fj]} = context do
    git_example(context, fj)
  end

  step "the Forgejo CLI and the Gitea CLI both have a login for \"git.example.com\"", context do
    git_example(context, "has a login")
  end

  step "{string} refuses the Forgejo CLI's token", %{args: ["git.example.com"]} = context do
    refusal = {403, %{"message" => "token does not have the required scope"}}
    with_forgejo_api(context, %{"/api/v1/repos/acme/notes" => refusal})
  end

  step "the MC reads a Forgejo repository on {string}", %{args: [server]} = context do
    {reply, context} = lookup_forgejo(context, "https://#{server}/acme/notes")
    Map.put(context, :reply, reply)
  end

  step ~r/^the read goes through the (?<cli>Gitea|Forgejo) CLI$/, %{args: [cli]} = context do
    assert {:ok, %{"nameWithOwner" => "acme/notes"}} = context.reply
    sent = Enum.map(FakeHttp.requests(context.forgejo), &{&1["path"], &1["authorization"]})

    case cli do
      "Forgejo" ->
        assert sent == [{"/api/v1/repos/acme/notes", "token example-token"}]
        assert World.cli_calls(context, "api") == []

      "Gitea" ->
        assert sent == []
        assert [%{"cmd" => "tea"}] = World.cli_calls(context, "api")
    end

    context
  end

  step "the user is told the refusal", context do
    assert World.failure(context) ==
             "Could not look up https://git.example.com/acme/notes: Forgejo API request failed (HTTP 403): " <>
               JSON.encode!(%{"message" => "token does not have the required scope"})

    context
  end

  step "the Gitea CLI is not tried", context do
    assert [_] = FakeHttp.requests(context.forgejo)
    assert Enum.filter(World.cli_calls(context), &(&1["cmd"] == "tea")) == []
    context
  end

  step "the MC posts a comment on {string} and the server answers with a failure",
       %{args: [server]} = context do
    failure = {500, %{"message" => "the comment could not be saved"}}

    context =
      with_forgejo_api(context, %{"/api/v1/repos/acme/notes/issues/7/comments" => failure})

    pull = %{
      cwd: Mc.tmp_dir(context.mc, "forgejo-comment"),
      remote_url: "https://#{server}/acme/notes.git",
      repository: "acme/notes",
      number: 7
    }

    Map.put(context, :reply, HalC2.PullRequests.Forgejo.comment(pull, "Looks good"))
  end

  step "the user is told the failure", context do
    assert {:error, {:failed, detail}} = context.reply
    assert detail =~ "(HTTP 500)"
    assert detail =~ "the comment could not be saved"
    context
  end

  step "the comment is not sent again", context do
    assert [%{"method" => "POST", "body" => body}] = FakeHttp.requests(context.forgejo)
    assert JSON.decode!(body) == %{"body" => "Looks good"}
    assert World.cli_calls(context, "api") == []
    context
  end

  step "the Gitea CLI's request to the server is answered with an HTTP error but the CLI exits without an error",
       context do
    failed =
      "codeberg"
      |> tea_api_rule("https://codeberg.org", "acme/notes", "codeberg.org", "500 Server Error")
      |> Map.merge(%{"stdout" => %{"message" => "the database is locked"}, "exit" => 0})

    context
    |> no_fj()
    |> tea_logins([tea_login("codeberg", "https://codeberg.org", "true")], [failed])
  end

  step "the read fails with the server's error", context do
    assert World.failure(context) ==
             "Could not look up acme/notes: Forgejo API request failed (HTTP 500). the database is locked"

    assert [%{"cmd" => "tea"}] = World.cli_calls(context, "api")
    context
  end

  # fj and tea are both there, each signed in to another server: only the address tells
  # that this one is mounted under a path.
  step "a Forgejo server is hosted under a URL subpath such as {string}",
       %{args: [server]} = context do
    context
    |> fj_storage_file(JSON.encode!(keys_map(%{"codeberg.org" => fj_host("ada-token")})))
    |> fj_installed([whoami_rule("ada")])
    |> tea_logins([tea_login("codeberg", "https://codeberg.org", "true")])
    |> Map.put(:subpath_server, server)
  end

  step "the user is not signed in to that host", context do
    root = Mc.tmp_dir(context.mc, "forgejo-subpath")
    World.git!(root, ["init", "--quiet"])
    World.git!(root, ["remote", "add", "origin", "#{context.subpath_server}/acme/notes.git"])
    Map.put(context, :subpath_checkout, root)
  end

  # Told for a repository the user names, and for a checkout whose remote is there.
  step "the MC reports the sign-in hint for that Forgejo host", context do
    {named, context} = lookup_forgejo(context, "#{context.subpath_server}/acme/notes")
    {plain, context} = lookup_forgejo(context, "https://git.example.com/acme/notes")
    assert {:error, {:unauthenticated, checkout}} = Forgejo.resolve(context.subpath_checkout)

    Map.merge(context, %{
      hints: [World.failure(%{reply: named}), checkout],
      plain_hint: World.failure(%{reply: plain})
    })
  end

  step "the hint directs the user to sign in with {string} instead of looping on {string}",
       %{args: ["tea", "fj"]} = context do
    for hint <- context.hints do
      assert hint =~ "Run `tea login add`"
      refute hint =~ ~r/`fj .*auth/
    end

    # A server at the root of its host may be fj's as well as tea's.
    assert context.plain_hint =~ "`fj auth add-token`"
    assert context.plain_hint =~ "`tea login add`"
    context
  end

  step "neither the Forgejo CLI nor the Gitea CLI is installed", context do
    World.put_app_env(:tea_command, "hal-c2-test-no-tea")
    no_fj(context)
  end

  step "the Forgejo CLI is installed with no login for the server and the Gitea CLI is not installed",
       context do
    World.put_app_env(:tea_command, "hal-c2-test-no-tea")

    context
    |> fj_storage_file(JSON.encode!(keys_map(%{})))
    |> fj_installed()
  end

  step "the user is told to install the Forgejo CLI 0.6 or later or the Gitea CLI 0.16 or later",
       context do
    assert World.failure(context) =~
             "Install Forgejo CLI (`fj` 0.6 or later) or Gitea CLI (`tea` 0.16 or later)"

    context
  end

  # --- tools that answer late, oddly or with too much ----------------------------------

  # The limit is shortened for the scenario; the step after the scan checks the real one.
  step ~r/^the (?<name>GitHub|Azure) CLI takes longer than (?<seconds>\d+) seconds to answer when probed$/,
       %{args: [name, seconds]} = context do
    {kind, exe} = %{"GitHub" => {"github", "gh"}, "Azure" => {"azure-devops", "az"}}[name]
    limits = Map.new(~w(git jj gh glab fj tea az), &{&1, 60_000})
    World.put_app_env(:source_control_probe_timeout, %{limits | exe => 300})

    context
    |> all_tools()
    |> World.cli_rules([%{"cmd" => exe, "args" => ["--version"], "sleep" => 120}])
    |> Map.put(:slow, %{kind: kind, exe: exe, seconds: String.to_integer(seconds)})
  end

  step ~r/^the (?:GitHub|Azure) CLI is reported unavailable without its version or account$/,
       context do
    %{kind: kind, exe: exe, seconds: seconds} = context.slow
    item = Enum.find(context.discovery["sourceControlProviders"], &(&1["kind"] == kind))
    assert item["status"] == "missing"
    assert item["version"] == %{"_tag" => "None"}
    assert %{"_tag" => "Some", "value" => detail} = item["detail"]
    assert detail =~ ~r/#{exe} --version` timed out after 300 ms$/
    assert %{"status" => "unknown", "account" => %{"_tag" => "None"}} = item["auth"]

    Application.delete_env(:hal_c2, :source_control_probe_timeout)
    assert SourceControl.Probe.timeout(exe) == seconds * 1000
    context
  end

  step "the other tools are reported as usual", context do
    assert discovered(context, "Git")["status"] == "available"

    for {tool, {label, version, auth, _host}} <- @tools, tool != context.slow.exe do
      item = discovered(context, label)
      assert item["status"] == "available"
      assert item["version"] == %{"_tag" => "Some", "value" => version}
      if auth, do: assert(item["auth"]["status"] == "authenticated")
    end

    context
  end

  # GitLab's tool is the one that fails; the scan's clock is the scenario's.
  step "the user asked which source control tools are available a moment ago", context do
    Mc.ensure(SourceControl.RecentTools)
    clock = :atomics.new(1, signed: true)
    World.put_app_env(:source_control_clock, fn -> :atomics.get(clock, 1) end)

    context =
      context
      |> all_tools()
      |> World.cli_rules([
        %{"cmd" => "glab", "args" => ["--version"], "stderr" => "glab: broken", "exit" => 1}
      ])
      |> scan()

    assert discovered(context, "GitLab")["status"] == "missing"
    asked = context |> World.cli_calls() |> Enum.map(& &1["cmd"]) |> Enum.uniq() |> Enum.sort()
    assert asked == ~w(az gh glab jj tea)
    Map.merge(context, %{earlier: context.discovery, scan_clock: clock})
  end

  step "the user asks again within a few seconds", context do
    :atomics.put(context.scan_clock, 1, 4_000)
    File.write!(context.cli.log, "")
    # An answer read again would be told apart from the earlier one.
    context
    |> World.cli_rules([
      %{"cmd" => "gh", "args" => ["--version"], "stdout" => "gh version 9.9.9\n"},
      %{"cmd" => "glab", "args" => ["--version"], "stdout" => "glab 1.50.0\n"}
    ])
    |> scan()
  end

  step "the earlier answer is returned without probing the tools again", context do
    for label <- ["Git", "Jujutsu", "GitHub", "Forgejo / Gitea", "Azure DevOps"],
        do: assert(discovered(context, label) == discovered(%{discovery: context.earlier}, label))

    assert Enum.all?(World.cli_calls(context), &(&1["cmd"] == "glab"))
    context
  end

  step "a tool that failed to answer is probed again", context do
    assert discovered(context, "GitLab")["status"] == "available"
    context
  end

  step "the GitHub CLI on the MC's machine is older than version 2.81", context do
    context
    |> World.fake_cli(["gh"])
    |> World.cli_rules([
      %{"cmd" => "gh", "args" => ["--version"], "stdout" => "gh version 2.80.0 (2025-09-23)\n"},
      %{
        "cmd" => "gh",
        "args" => ["auth status --json"],
        "stderr" => "unknown flag: --json\n\nUsage:  gh auth status [flags]\n",
        "exit" => 1
      }
    ])
  end

  step "GitHub is reported with a note that the GitHub CLI must be updated to list its accounts",
       context do
    item = discovered(context, "GitHub")
    assert item["status"] == "available"
    assert %{"status" => "unknown", "detail" => %{"value" => note}} = item["auth"]
    assert note =~ "GitHub CLI is too old to list its accounts. Update `gh` to 2.81.0 or newer"
    context
  end

  # In a gh configuration of the scenario's own: this machine's is never read.
  step "the GitHub CLI is signed in to {string}", %{args: [host]} = context do
    World.gh_sign_in_enterprise(context, host)
  end

  step "the GitHub CLI is signed in to {string} and {string} on the same host and {string} is active",
       %{args: [first, second, active]} = context do
    accounts =
      for login <- [first, second],
          do: %{
            "state" => "success",
            "active" => login == active,
            "login" => login,
            "host" => "github.com"
          }

    context
    |> World.fake_cli(["gh"])
    |> World.cli_rules([
      %{"cmd" => "gh", "args" => ["--version"], "stdout" => "gh version 2.81.0\n"},
      %{
        "cmd" => "gh",
        "args" => ["auth status"],
        "stdout" => %{"hosts" => %{"github.com" => accounts}}
      }
    ])
  end

  step "GitHub is reported with the account {string}", %{args: [account]} = context do
    auth = discovered(context, "GitHub")["auth"]
    assert auth["status"] == "authenticated"
    assert auth["account"] == %{"_tag" => "Some", "value" => account}
    context
  end

  step "the GitHub CLI's status output includes a line with the token", context do
    token = "gho_" <> String.duplicate("a1B2", 9)

    context
    |> World.fake_cli(["gh"])
    |> World.cli_rules([
      %{"cmd" => "gh", "args" => ["--version"], "stdout" => "gh version 2.81.0\n"},
      %{
        "cmd" => "gh",
        "args" => ["auth status"],
        "stderr" =>
          "  - Token: #{token}\n  - Token scopes: 'repo'\n  X github.com: authentication failed\n",
        "exit" => 1
      }
    ])
    |> Map.put(:printed_token, token)
  end

  step "the account detail shown to the client has no token line", context do
    assert %{"status" => "unauthenticated", "detail" => %{"value" => detail}} =
             discovered(context, "GitHub")["auth"]

    assert detail == "X github.com: authentication failed"
    refute JSON.encode!(context.discovery) =~ context.printed_token
    context
  end

  step "the GitLab CLI's login can no longer be renewed and glab answers {string}",
       %{args: [answer]} = context do
    context = World.create_project(context, "shop")
    root = World.project(context, "shop").root
    World.git!(root, ["remote", "add", "origin", "https://gitlab.com/acme/shop.git"])

    context
    |> World.fake_cli(["glab"])
    |> glab_fails(~s(Post "https://gitlab.com/oauth/token": oauth2: "#{answer}"))
  end

  step("the user opens the pull requests of a GitLab project", context, do: list_gitlab(context))

  step "a glab network failure is not reported as a sign-in problem", context do
    context =
      context
      |> glab_fails(
        ~s(Get "https://gitlab.com/api/v4/user": dial tcp: lookup gitlab.com: no such host)
      )
      |> list_gitlab()

    assert context.told =~ "no such host"
    refute context.told =~ ~r/authenticated|sign/i
    context
  end

  defp glab_fails(context, said),
    do:
      World.cli_rules(context, [
        %{"cmd" => "glab", "args" => [], "stderr" => said <> "\n", "exit" => 1}
      ])

  # What the list says of the host it could not read.
  defp list_gitlab(context) do
    HalC2.PullRequests.invalidate(%{})
    {result, context} = World.call!(context, "pullRequests.list", %{"state" => "open"})
    assert %{"providers" => [%{"host" => "gitlab.com", "configured" => false} = gitlab]} = result
    Map.put(context, :told, gitlab["detail"])
  end

  # Every tool of `@tools`, installed and signed in.
  defp all_tools(context) do
    rules =
      for {tool, {_label, version, auth, _host}} <- @tools,
          rule <- [%{"args" => ["--version"], "stdout" => version <> "\n"}, auth],
          rule != nil,
          do: Map.put(rule, "cmd", tool)

    context |> World.fake_cli(Map.keys(@tools)) |> World.cli_rules(rules)
  end

  # --- which host a checkout is on ----------------------------------------------------

  step ~r/^the checkout's remotes are (?<remotes>.+)$/, %{args: [remotes]} = context do
    found =
      Regex.scan(~r/"([^"]+)" on (GitLab|GitHub|an unknown server|another unknown)/, remotes)

    assert length(found) == 2, "cannot read the remotes #{inspect(remotes)}"

    remotes =
      for [_, name, on] <- found, into: %{} do
        {name,
         case on do
           "GitLab" -> "https://gitlab.com"
           "GitHub" -> "https://github.com"
           "an unknown server" -> "https://git.one.example"
           "another unknown" -> "https://git.two.example"
         end}
      end

    context
    |> host_checkout(for {name, base} <- remotes, do: {name, base <> "/acme/shop.git"})
    |> Map.put(:remote_hosts, remotes)
  end

  step ~r/^the host is the one of "(?<remote>[^"]+)"(?:, the first)?$/,
       %{args: [remote]} = context do
    assert context.host["baseUrl"] == Map.fetch!(context.remote_hosts, remote)
    context
  end

  # Cloned from this machine and then pointed at the address: git keeps the filter of the
  # clone, which is what it lists beside the remote.
  step "the checkout is a partial clone of {string} made with a blob filter",
       %{args: [url]} = context do
    source = World.git_repo(context, "partial-source")
    World.git!(source, ~w(config uploadpack.allowFilter true))
    root = Path.join(Mc.tmp_dir(context.mc, "partial"), "shop")
    World.git!(source, ["clone", "-q", "--filter=blob:none", "file://#{source}", root])
    World.git!(root, ["remote", "set-url", "origin", url])
    assert World.git!(root, ~w(remote -v)) =~ " (fetch) [blob:none]"

    context
    |> World.create_project("shop", %{"workspaceRoot" => root})
    |> host_tools()
    |> Map.put(:cwd, root)
  end

  step "the checkout's only remote is {string}", %{args: [remote]} = context do
    host_checkout(context, [{"origin", remote}])
  end

  step "the checkout's remote is on {string}, which is not a well-known host",
       %{args: [server]} = context do
    # A server on a port of this machine is reached without TLS.
    scheme = if server =~ "localhost", do: "http", else: "https"

    context
    |> host_checkout([{"origin", "#{scheme}://#{server}/acme/shop.git"}])
    |> Map.put(:server, server)
  end

  step "the GitLab CLI has a login for it", context do
    glab_login(context, context.server)
  end

  step "the GitLab CLI has a login for {string}", %{args: [host]} = context do
    glab_login(context, host)
  end

  step "the Forgejo CLI has a login for it", context do
    context
    |> fj_storage_file(JSON.encode!(keys_map(%{context.server => fj_host("a-token")})))
    |> fj_installed([whoami_rule("ada")])
  end

  # Each tool is signed in, elsewhere.
  step "no hosting tool has a login for it", context do
    context
    |> glab_login("gitlab.elsewhere.example")
    |> fj_storage_file(JSON.encode!(keys_map(%{"codeberg.org" => fj_host("a-token")})))
    |> fj_installed([whoami_rule("ada")])
    |> tea_logins([tea_login("other", "https://git.elsewhere.example", "true")])
  end

  # gh keeps a host in its `hosts.yml` when the login there expires, and the server refuses it.
  step ~r/^the GitHub CLI lists "(?<host>[^"]+)" with (?<account>a working login|an expired login)$/,
       %{args: [host, account]} = context do
    working? = account == "a working login"
    context = World.gh_sign_in_enterprise(context, host)
    login = %{"active" => true, "login" => "monalisa", "host" => host}

    status = %{
      "cmd" => "gh",
      "args" => ["auth status"],
      "stdout" => %{
        "hosts" => %{
          host => [Map.put(login, "state", if(working?, do: "success", else: "error"))]
        }
      }
    }

    answers =
      if working?,
        do: [
          %{
            "args" => ["api user", "--hostname #{host}"],
            "stdout" => %{"id" => 7, "login" => "monalisa"}
          },
          %{
            "args" => ["api graphql", "--hostname #{host}"],
            "repository" => "acme/shop",
            "pulls" => [Shared.gh_pr("acme/shop", 7)]
          }
        ],
        else: [
          %{
            "args" => ["api", "--hostname #{host}"],
            "stderr" => "gh: Bad credentials (HTTP 401)\n",
            "exit" => 1
          }
        ]

    context |> World.cli_rules([status | answers]) |> Map.put(:signed_in?, working?)
  end

  step "the user asks which host the checkout is on", context do
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert %{"kind" => _, "name" => _, "baseUrl" => _} = host = status["sourceControlProvider"]
    Map.merge(context, %{status: status, host: host})
  end

  step ~r/^the host is reported as "(?<name>[^"]+)"$/, %{args: [name]} = context do
    kind =
      case name do
        "GitHub" <> _ -> "github"
        "GitLab" <> _ -> "gitlab"
        "Bitbucket" <> _ -> "bitbucket"
        "Azure DevOps" -> "azure-devops"
        "Forgejo" -> "forgejo"
        _ -> "unknown"
      end

    assert %{"name" => ^name, "kind" => ^kind} = context.host
    context
  end

  step "the host is reported as Forgejo", context do
    assert %{"name" => "Forgejo", "kind" => "forgejo"} = context.host
    context
  end

  # `gh pr list` asks the server the checkout's remote is on.
  step "the checkout's branch has a pull request there", context do
    World.git!(context.cwd, ~w(checkout -q -b feature/7))
    World.git!(context.cwd, ~w(update-ref refs/remotes/origin/feature/7 HEAD))
    url = "https://#{context.server}/acme/shop/pull/7"

    World.cli_rules(context, %{
      "cmd" => "gh",
      "args" => ["pr list", "--head feature/7"],
      "stdout" => [Map.put(Shared.gh_pr("acme/shop", 7), "url", url)]
    })
  end

  step "the user looks at the checkout", context do
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    Map.put(context, :status, status)
  end

  step "that pull request is shown, read from {string}", %{args: [host]} = context do
    url = "https://#{host}/acme/shop/pull/7"
    assert %{"number" => 7, "headRef" => "feature/7", "url" => ^url} = context.status["pr"]
    assert [_ | _] = asked = World.cli_calls(context, "pr list")
    assert Enum.all?(asked, &(Path.basename(&1["cwd"]) == Path.basename(context.cwd)))
    context
  end

  step "no pull request is shown and GitHub is asked for none", context do
    assert context.status["pr"] == nil
    asked = for %{"cmd" => "gh", "args" => args} <- World.cli_calls(context), do: args
    refute Enum.any?(asked, &(hd(&1) in ["api", "pr"])), inspect(asked)
    context
  end

  # A server nothing here knows is called by its own name.
  step "the host is reported as unknown", context do
    assert %{"kind" => "unknown", "name" => name} = context.host
    assert name == context.server
    context
  end

  step "the host is reported as GitHub for {string}", %{args: [repository]} = context do
    assert context.host == %{
             "kind" => "github",
             "name" => "GitHub",
             "baseUrl" => "https://github.com"
           }

    {{:ok, result}, context} =
      context
      |> World.cli_rules([
        %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "monalisa"}},
        %{
          "args" => ["api graphql"],
          "repository" => repository,
          "pulls" => [Shared.gh_pr(repository, 7)]
        }
      ])
      |> list_open()

    assert listed(result) == [{"github.com", repository, 7}]
    context
  end

  step "{string} is listed among the checkout's remotes", %{args: [remote]} = context do
    assert context.status["hasPrimaryRemote"]

    {%{"refs" => refs}, context} =
      World.call!(context, "vcs.listRefs", %{
        "cwd" => context.cwd,
        "includeMatchingRemoteRefs" => true
      })

    assert remote in for(%{"remoteName" => name} <- refs, do: name), inspect(refs)
    context
  end

  # Every request is that server's, the one an expired login has refused too.
  step ~r/^the checkout's pull requests are listed from "(?<host>[^"]+)", not github.com$/,
       %{args: [host]} = context do
    {reply, context} = list_open(context)

    if context.signed_in? do
      assert {:ok, result} = reply
      assert listed(result) == [{host, "acme/shop", 7}]
    else
      assert {:error, _, %{"provider" => "github", "reason" => "cli-unauthenticated"}} = reply
    end

    asked = for call <- World.cli_calls(context, ~r"^api "), do: Enum.join(call["args"], " ")
    assert asked != []
    for args <- asked, do: assert(args =~ "--hostname #{host}")
    context
  end

  defp list_open(context) do
    HalC2.PullRequests.invalidate(%{})
    World.call(context, "pullRequests.list", %{"state" => "open"})
  end

  defp listed(result),
    do: for(pr <- result["entries"], do: {pr["host"], pr["repository"], pr["number"]})

  # The project "shop" with `remotes` (`[{name, url}]`), added last first: the order git
  # lists them in is by name, not by age.
  defp host_checkout(context, remotes) do
    context = World.create_project(context, "shop")
    root = World.project(context, "shop").root
    for {name, url} <- Enum.reverse(remotes), do: World.git!(root, ["remote", "add", name, url])
    context |> host_tools() |> Map.put(:cwd, root)
  end

  # Every hosting tool is the scenario's, signed in nowhere until a step says otherwise,
  # and so are gh's hosts and the SSH configuration: this machine's own are never read.
  defp host_tools(context) do
    Host.home(context)

    context
    |> World.gh_config()
    |> World.fake_cli(["gh", "glab", "ssh"])
    |> World.cli_rules([
      %{"cmd" => "ssh", "args" => [], "stderr" => "no such host\n", "exit" => 255},
      %{"cmd" => "glab", "args" => [], "stderr" => "not logged in\n", "exit" => 1}
    ])
    |> no_fj()
    |> tea_logins([])
  end

  # glab exits 1 when any server it knows is signed out, and lists the others.
  defp glab_login(context, host) do
    World.cli_rules(context, %{
      "cmd" => "glab",
      "args" => ["auth status"],
      "exit" => 1,
      "stderr" => """
      gitlab.com
        x gitlab.com: API call failed: 401 Unauthorized
      #{host}
        ✓ Logged in to #{host} as octocat (/home/u/.config/glab-cli/config.yml)
      """
    })
  end

  # --- tokens and trust --------------------------------------------------------------

  # Every GitHub read goes through gh, which adds the token itself: a gh that is never
  # started sends none. The fake one answers any lookup, so a refusal is the MC's.
  step "the MC has a GitHub token", context do
    Shared.put_env("GH_TOKEN", "ghp_test_token")

    context
    |> World.fake_cli(["gh"])
    |> World.cli_rules([
      %{
        "cmd" => "gh",
        "args" => ["repo view"],
        "stdout" => %{
          "nameWithOwner" => "o/n",
          "url" => "https://evil.com/o/n",
          "sshUrl" => "git@evil.com:o/n.git"
        }
      }
    ])
  end

  # The real CLIs' answers: a server is signed in to when they were given the token for it.
  @token_answers """
  case "$*" in
    --version) echo "$(basename "$0") 9.9.9 (2026-12-01)" ;;
    "auth status"*--json*)
      if [ -n "$GH_ENTERPRISE_TOKEN" ]; then
        echo '{"hosts":{"git.example.com":[{"state":"success","active":true,"login":"octocat","host":"git.example.com"}]}}'
      else
        echo '{"hosts":{"git.example.org":[{"state":"error","active":true,"login":"ada","host":"git.example.org","error":"HTTP 401"}]}}'
      fi ;;
    "auth status"*)
      [ -n "$GITLAB_TOKEN" ] && echo "  ✓ Logged in to git.example.com as octocat (GITLAB_TOKEN)" >&2
      echo "  x git.example.org: API call failed: 401 Unauthorized" >&2
      exit 1 ;;
    *) echo "404 Not Found" >&2; exit 1 ;;
  esac
  """

  step ~r/^the login of (?<tool>gh|glab) on "(?<host>[^"]+)" has expired$/,
       %{args: [tool, host]} = context do
    context = token_clis(context)
    TokenClis.configure(context.token_dir, tool, [host])
    context
  end

  step ~r/^the MC's environment has a (?<tool>gh|glab) token for "(?<host>[^"]+)"$/,
       %{args: [tool, host]} = context do
    {token, server} =
      if tool == "gh",
        do: {"GH_ENTERPRISE_TOKEN", "GH_HOST"},
        else: {"GITLAB_TOKEN", "GITLAB_HOST"}

    context = token_clis(context)
    Shared.put_env(token, "test_token")
    Shared.put_env(server, host)
    Map.merge(context, %{token: token, token_host: host, token_tool: tool})
  end

  step ~r/^the user looks up "(?<repository>[^"]+)" on (?<name>GitHub|GitLab) with only that token$/,
       %{args: [repository, name]} = context do
    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => String.downcase(name),
        "repository" => repository
      })

    Map.put(context, :reply, reply)
  end

  step "the token is not sent to {string}", %{args: [host]} = context do
    calls = TokenClis.calls(context.token_dir)
    assert for(%{tokens: [_ | _]} = call <- calls, do: call) == []
    # gh would ask with whatever it has, so it is not asked; glab may show a public project.
    if context.token_tool == "glab",
      do: assert([%{host: ^host}] = calls),
      else: assert(calls == [])

    context
  end

  step "the user is told that they are not signed in to {string}", %{args: [host]} = context do
    assert {:error, _, %{"_tag" => "SourceControlRepositoryError"}} = context.reply
    said = World.failure(context)
    assert said =~ "You are not signed in to #{host}."
    assert said =~ "#{context.token_tool} auth login --hostname #{host}"
    context
  end

  step "{string} is asked without that token", %{args: [_host]} = context do
    checks =
      for %{args: ["auth", "status" | _]} = call <- TokenClis.calls(context.token_dir), do: call

    # A check that names no server asks every one of them.
    {own, all} = Enum.split_with(checks, &(context.token_host in &1.args))
    assert [_ | _] = all
    assert for(%{tokens: [_ | _]} = call <- all, do: call) == []
    assert Enum.map(own, & &1.tokens) == [[context.token]]
    context
  end

  step ~r/^(?<name>GitHub|GitLab) is reported signed in to "(?<host>[^"]+)"$/,
       %{args: [name, host]} = context do
    auth = discovered(context, name)["auth"]
    assert auth["status"] == "authenticated"
    assert auth["host"] == %{"_tag" => "Some", "value" => host}
    assert auth["account"] == %{"_tag" => "Some", "value" => "octocat"}
    context
  end

  # A gh and a glab that write down which tokens they are given, on a machine with none.
  defp token_clis(%{token_dir: _} = context), do: context

  defp token_clis(context) do
    dir = Mc.tmp_dir(context.mc, "token-clis")

    for {name, value} <- TokenClis.clean_env(dir), name != "HOME" do
      Shared.put_env(name, value || "")
    end

    clis = TokenClis.install(dir, @token_answers)
    for {exe, path} <- clis, do: World.put_app_env(:"#{exe}_command", path)
    Map.merge(context, %{token_dir: dir, token_clis: clis})
  end

  step "a client looks up the repository {string}", %{args: [repository]} = context do
    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => "github",
        "repository" => repository
      })

    Map.put(context, :reply, reply)
  end

  step "the lookup is refused as a repository it cannot read", context do
    assert {:error, _, %{"_tag" => "SourceControlRepositoryError"}} = context.reply
    assert World.failure(context) =~ "The repository's host is not a plain host name."
    context
  end

  step "no request carrying the token leaves the MC", context do
    assert World.cli_calls(context, "") == []
    context
  end

  step ~r/^the Forgejo server (?<answer>answers with (?:more|text) .+|redirects to .+|does not answer .+)$/,
       %{args: [answer]} = context do
    {elsewhere, elsewhere_log} = FakeHttp.start(%{})
    elsewhere = String.replace(elsewhere, "127.0.0.1", "localhost") <> "/api/v1/repos/acme/notes"
    repository = JSON.encode!(repo_json("acme/notes", "codeberg.org"))
    scenario = self()

    serve =
      case answer do
        # A good answer but for its size: the space after it is still JSON.
        "answers with more than 8 MB" ->
          padding = String.duplicate(" ", 8 * 1024 * 1024)
          &Plug.Conn.send_resp(&1, 200, repository <> padding)

        "answers with text that is invalid" ->
          &Plug.Conn.send_resp(&1, 200, String.replace(repository, "notes", "n\xFFtes"))

        "redirects to another server" ->
          fn conn ->
            conn
            |> Plug.Conn.put_resp_header("location", elsewhere)
            |> Plug.Conn.send_resp(302, "")
          end

        "does not answer within 30 seconds" ->
          # The 30 seconds, shortened for the scenario.
          assert Forgejo.request_timeout() == 30_000
          World.put_app_env(:forgejo_timeout, 300)

          fn conn ->
            ref = Process.monitor(scenario)
            receive do: ({:DOWN, ^ref, _, _, _} -> conn)
          end
      end

    context
    |> with_forgejo_api(%{"/api/v1/repos/acme/notes" => serve})
    |> Map.put(:elsewhere, elsewhere_log)
  end

  step "the redirect is not followed and the token is not sent there", context do
    assert World.failure(context) =~ "Forgejo redirected away from this server's API"

    # The token did go to the server it is for.
    assert [%{"authorization" => "token ada-token"}] = FakeHttp.requests(context.forgejo)
    assert FakeHttp.requests(context.elsewhere) == []
    context
  end

  # Both ways an answer can point away: the first page, a full one, names its next page on
  # the other server, and the second, asked for on Bitbucket all the same, redirects there.
  step "a Bitbucket answer links to the next page or a redirect on a different host", context do
    {elsewhere, elsewhere_log} = FakeHttp.start(%{})
    elsewhere = String.replace(elsewhere, "127.0.0.1", "localhost")
    path = "/2.0/repositories/acme/shop/pullrequests"

    pages = fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      if conn.query_params["page"] == "1" do
        rows = for id <- 1..50, do: bitbucket_pull(id)
        {200, %{"values" => rows, "next" => elsewhere <> path <> "?page=2"}}
      else
        conn
        |> Plug.Conn.put_resp_header("location", elsewhere <> path)
        |> Plug.Conn.send_resp(302, "")
      end
    end

    context
    |> bitbucket_project()
    |> with_bitbucket_api(%{path => pages})
    |> Map.put(:elsewhere, elsewhere_log)
  end

  step "the MC reads the list", context do
    {{:ok, reply}, context} = list_bitbucket(context, 100)
    assert [error] = reply["errors"]
    # The scenario says "that host" for the other server's name.
    told = error |> inspect() |> String.replace("pointed at localhost,", "pointed at that host,")
    Map.put(context, :told, told)
  end

  step "the link is not followed and no Bitbucket credential is sent there", context do
    assert ["1", "2"] = Enum.map(bitbucket_lists(context), &query(&1)["page"])
    assert FakeHttp.requests(context.elsewhere) == []
    context
  end

  step "Bitbucket redirects a request more times than the MC allows", context do
    path = "/2.0/repositories/acme/shop"

    with_bitbucket_api(context, %{
      path => fn conn ->
        conn |> Plug.Conn.put_resp_header("location", path) |> Plug.Conn.send_resp(302, "")
      end
    })
  end

  step "the MC makes the request", context do
    Map.put(context, :reply, SourceControl.bitbucket_request("/repositories/acme/shop"))
  end

  step "the request fails instead of following the redirects forever", context do
    assert context.reply == {:error, {:failed, "Bitbucket redirected too many times."}}
    # The request and the three redirects followed.
    assert length(FakeHttp.requests(context.bitbucket)) == 4
    context
  end

  step "the MC lists Bitbucket pull requests asking for 500 at a time", context do
    context =
      context
      |> bitbucket_project()
      |> with_bitbucket_api(%{
        "/2.0/repositories/acme/shop/pullrequests" => {200, %{"values" => [bitbucket_pull(1)]}}
      })

    {{:ok, reply}, context} = list_bitbucket(context, 500)
    assert %{"errors" => [], "entries" => [%{"number" => 1}]} = reply
    context
  end

  step "at most 50 are asked for, the most recently updated first", context do
    assert [request] = bitbucket_lists(context)
    assert %{"pagelen" => "50", "sort" => "-updated_on"} = query(request)
    context
  end

  step "a Bitbucket answer larger than the allowed size is refused", context do
    page = JSON.encode!(%{"values" => [bitbucket_pull(1)]})
    huge = page <> String.duplicate(" ", 8 * 1024 * 1024)

    context =
      with_bitbucket_api(context, %{
        "/2.0/repositories/acme/shop/pullrequests" => &Plug.Conn.send_resp(&1, 200, huge)
      })

    {{:ok, reply}, context} = list_bitbucket(context, 500)
    assert %{"entries" => [], "errors" => [error]} = reply
    assert inspect(error) =~ "Bitbucket answered with more than 8 MB."
    context
  end

  # --- lookup and clone ----------------------------------------------------------

  step "the repository's name, web address and clone addresses are returned", context do
    assert {:ok, repository} = context.reply
    assert repository["nameWithOwner"] == context.looked_up
    [_owner, name] = String.split(context.looked_up, "/")
    assert repository["url"] =~ ~r{^https://.+/#{name}(\.git)?$}
    assert repository["sshUrl"] =~ ~r{^git@.+/#{name}(\.git)?$}
    context
  end

  step ~r/^the user clones "(?<repository>[^"]+)" from GitHub over (?<protocol>ssh|https)$/,
       %{args: [repository, protocol]} = context do
    bare = World.git_remote(context, World.git_repo(context, "shop"))
    urls = %{"sshUrl" => bare, "url" => "file://" <> bare}
    context = World.cli_rules(context, lookup_rule(repository, urls))
    dest = Path.join(Mc.tmp_dir(context.mc, "clones"), "shop")

    {reply, context} =
      World.call(context, "sourceControl.cloneRepository", %{
        "provider" => "github",
        "repository" => repository,
        "protocol" => protocol,
        "destinationPath" => dest
      })

    Map.merge(context, %{reply: reply, urls: urls, dest: dest})
  end

  step ~r/^the clone uses the repository's (?<protocol>ssh|https) address$/,
       %{args: [protocol]} = context do
    url = if protocol == "ssh", do: context.urls["sshUrl"], else: context.urls["url"]
    assert {:ok, %{"remoteUrl" => ^url, "cwd" => cwd}} = context.reply
    assert World.git!(cwd, ~w(remote get-url origin)) == url
    assert File.exists?(Path.join(cwd, "README.md"))
    context
  end

  step "the user clones without naming a repository or address", context do
    dest = Path.join(Mc.tmp_dir(context.mc, "clones"), "nothing")

    {reply, context} =
      World.call(context, "sourceControl.cloneRepository", %{"destinationPath" => dest})

    Map.put(context, :reply, reply)
  end

  # --- project clones --------------------------------------------------------------

  # The GitHub address is rewritten (git's `url.<base>.insteadOf`) to a local bare
  # repository, so the clone runs git's real transport and progress.
  step "the user adds a project by cloning {string}", %{args: [url]} = context do
    bare = World.git_remote(context, World.git_repo(context, "shop"))
    # A page's address too, down to its repository: git is never to ask the host for either.
    repository = url |> String.split("/") |> Enum.take(5) |> Enum.join("/")
    Shared.put_env("GIT_CONFIG_COUNT", "1")
    Shared.put_env("GIT_CONFIG_KEY_0", "url.file://#{bare}.insteadOf")
    Shared.put_env("GIT_CONFIG_VALUE_0", repository)
    Shared.put_env("GIT_ALLOW_PROTOCOL", "file")

    context
    |> start_clone(%{"remoteUrl" => url})
    |> Map.put(:remote_url, url)
  end

  step "{string} is cloned", %{args: [repository]} = context do
    id = context.clone_id
    ended = await_clones(&(clone(&1, id)["phase"] in ["done", "failed", "cancelled"]))
    assert %{"phase" => "done"} = clone(ended, id)
    assert World.git!(context.dest, ~w(config remote.origin.url)) == repository
    assert File.exists?(Path.join(context.dest, "README.md"))
    context
  end

  # The client suggests it before the MC is asked, from the address the user gave.
  step "the suggested folder is named {string}", %{args: [folder]} = context do
    helper =
      Path.expand("../../../../../packages/client-runtime/src/operations/projects.ts", __DIR__)

    script =
      "import(process.argv[1]).then((m) => console.log(m.getCloneDirectoryName(process.argv[2])))"

    {out, status} =
      System.cmd("bun", ["-e", script, helper, context.remote_url], stderr_to_stdout: true)

    assert {status, String.trim(out)} == {0, folder}
    context
  end

  step "the project appears straight away", context do
    assert {:ok, %{"projectId" => id, "cwd" => cwd}} = context.reply
    row = World.await_row(id, & &1)
    assert row["workspaceRoot"] == cwd
    assert File.dir?(cwd)
    context
  end

  step "the clone's progress is streamed until the files are in place", context do
    id = context.clone_id
    done = await_clones(&match?(%{"phase" => "done"}, clone(&1, id)))
    seen = Process.get(:clone_snapshots, [])
    stages = for list <- seen, %{"stage" => stage} <- [clone(list, id)], uniq: true, do: stage
    assert "receiving" in stages, "no progress was streamed: #{inspect(stages)}"
    assert %{"percent" => 100, "remoteUrl" => url} = clone(done, id)
    assert url == context.remote_url
    assert File.exists?(Path.join(context.dest, "README.md"))
    context
  end

  # The host answers with an address behind a gate that holds git's fetch, so the
  # clone is in progress until it is cancelled. The held gate is the receipt that git
  # is running: the clone's "running" phase is reported before git starts, and a git
  # that fails at once would end the clone before the cancel arrives.
  step "a clone of {string} is in progress", %{args: [repository]} = context do
    context = World.fake_cli(context, ["gh"])
    bare = CloneGate.repo(Mc.tmp_dir(context.mc, "repos"), %{"README.md" => "hi"})
    url = CloneGate.transport_url(CloneGate.listen(), "cancel", bare)
    Shared.put_env("GIT_CONFIG_COUNT", "1")
    Shared.put_env("GIT_CONFIG_KEY_0", "protocol.ext.allow")
    Shared.put_env("GIT_CONFIG_VALUE_0", "always")

    context
    |> World.cli_rules(lookup_rule(repository, %{"url" => url, "sshUrl" => url}))
    |> start_clone(%{"repository" => repository, "protocol" => "https"})
    |> Map.put(:gate, CloneGate.await("cancel"))
    |> Map.put(:cancel, fn context ->
      {reply, context} =
        World.call(context, "projectClone.cancel", %{"projectId" => context.clone_id})

      Map.put(context, :reply, reply)
    end)
  end

  step "the clone stops and is reported as cancelled", context do
    assert {:ok, %{"applied" => true}} = context.reply
    id = context.clone_id
    list = await_clones(&match?(%{"phase" => "cancelled"}, clone(&1, id)))
    assert %{"endedAt" => ended} = clone(list, id)
    assert is_binary(ended)
    # Cancelling again finds nothing running.
    {reply, context} = World.call(context, "projectClone.cancel", %{"projectId" => id})
    assert reply == {:ok, %{"applied" => false}}
    context
  end

  # The host's address points at a repository that is not reachable yet.
  step "the clone of {string} failed because the network dropped",
       %{args: [repository]} = context do
    context = failed_clone(context, repository)
    # The network is back: the host's repository can be reached again.
    World.git_remote(context, World.git_repo(context, "shop")) |> File.rename!(context.bare)
    context
  end

  step "the user retries it", context do
    if context[:planner] do
      HalC2.Steps.Planning.Planner.retry(context)
    else
      {reply, context} =
        World.call(context, "projectClone.retry", %{"projectId" => context.clone_id})

      Map.put(context, :reply, reply)
    end
  end

  step "the clone starts again into the same project", context do
    assert {:ok, %{"applied" => true}} = context.reply
    id = context.clone_id
    list = await_clones(&match?(%{"phase" => "done"}, clone(&1, id)))
    assert clone(list, id)["destinationPath"] == context.dest
    assert File.exists?(Path.join(context.dest, "README.md"))
    context
  end

  step "one clone finished and another failed", context do
    context = failed_clone(context, "acme/broken")
    failed = %{id: context.clone_id, dest: context.dest, bare: context.bare}
    bare = World.git_remote(context, World.git_repo(context, "shop"))
    context = start_clone(context, %{"remoteUrl" => bare})
    done_id = context.clone_id
    await_clones(&match?(%{"phase" => "done"}, clone(&1, done_id)))
    Map.merge(context, %{done_id: done_id, failed: failed})
  end

  # A finished clone is forgotten when its timer (`@forget_done_after`) fires; the
  # step delivers that timer's message now, to every clone, instead of waiting.
  step "some time passes", context do
    flush_clones()
    for id <- [context.done_id, context.failed.id], do: send(HalC2.ProjectClones, {:forget, id})
    context
  end

  step "the finished clone is no longer reported", context do
    list = await_clones(&(clone(&1, context.done_id) == nil))
    assert %{"phase" => "failed"} = clone(list, context.failed.id)
    context
  end

  step "the failed clone is still reported until it is retried", context do
    %{id: id, bare: bare} = context.failed
    {:ok, list} = HalC2.ProjectClones.subscribe(self())
    assert %{"phase" => "failed"} = clone(list, id)
    World.git_remote(context, World.git_repo(context, "broken")) |> File.rename!(bare)

    {{:ok, %{"applied" => true}}, context} =
      World.call(context, "projectClone.retry", %{"projectId" => id})

    await_clones(&match?(%{"phase" => phase} when phase in ["running", "done"], clone(&1, id)))
    context
  end

  # --- addresses that start with a dash ---------------------------------------------

  # Both ways the MC clones: `sourceControl.cloneRepository` hands git the address as it
  # was typed, and a project's clone makes one that names a local folder absolute. The
  # repository "--bare" lies beside the destination, where git looks for a relative one.
  step "the user clones the repository {string} into the folder {string}",
       %{args: [address, folder]} = context do
    bare = World.git_remote(context, World.git_repo(context, "shop"))

    [plain, tracked] =
      for name <- ["plain", "tracked"] do
        parent = Mc.tmp_dir(context.mc, name)
        World.git!(parent, ["clone", "-q", "--bare", "--", bare, address])
        %{repository: Path.join(parent, address), dest: Path.join(parent, folder)}
      end

    {reply, context} =
      World.call(context, "sourceControl.cloneRepository", %{
        "remoteUrl" => address,
        "destinationPath" => plain.dest
      })

    context =
      start_clone(context, %{"remoteUrl" => address, "destinationPath" => tracked.dest})

    Map.merge(context, %{plain_reply: reply, plain: plain, tracked: tracked, address: address})
  end

  step "both are taken as the repository and the destination", context do
    %{plain: plain, tracked: tracked, address: address} = context
    dest = plain.dest
    assert {:ok, %{"cwd" => ^dest, "remoteUrl" => ^address}} = context.plain_reply
    assert {:ok, %{"cwd" => cwd}} = context.reply
    assert cwd == tracked.dest
    await_clones(&(clone(&1, context.clone_id)["phase"] in ["done", "failed"]))

    for %{repository: repository, dest: dest} <- [plain, tracked] do
      assert File.exists?(Path.join(dest, "README.md")), "nothing was cloned into #{dest}"
      # A checkout, not the bare repository the option `--bare` makes.
      assert World.git!(dest, ~w(rev-parse --is-bare-repository)) == "false"
      origin = World.git!(dest, ~w(config remote.origin.url))
      git_dir = &World.git!(&1, ~w(rev-parse --absolute-git-dir))
      assert origin |> Path.expand(Path.dirname(dest)) |> git_dir.() == git_dir.(repository)
    end

    context
  end

  step "the clone does not fail with a git option error", context do
    assert {:ok, _} = context.plain_reply
    {:ok, list} = HalC2.ProjectClones.subscribe(self())
    assert %{"phase" => "done"} = clone = clone(list, context.clone_id)
    refute clone["error"]
    context
  end

  # --- a clone into the folder a failed one left --------------------------------------

  step "the clone of {string} into {string} failed and left the folder empty",
       %{args: [repository, folder]} = context do
    Mc.Host.home(context)
    dest = Mc.Host.path(context, folder)
    context = failed_clone(context, repository, %{"destinationPath" => dest})
    assert File.ls!(dest) == []
    Map.merge(context, %{dest: dest, left: context.clone_id})
  end

  # The same clone once more, this time with a helper left in the folder before it fails.
  step "a helper that clone's git started still works in the folder", context do
    %{left: left, dest: dest} = context
    ExUnit.Callbacks.on_exit(CloneGate.git_config(%{"protocol.ext.allow" => "always"}))
    bare = CloneGate.repo(Mc.tmp_dir(context.mc, "repos"), %{"README.md" => "hi"})
    url = CloneGate.transport_url(CloneGate.listen(), "left", bare)
    :ok = HalC2.ProjectClones.discard(left)
    context = start_clone(context, %{"remoteUrl" => url, "destinationPath" => dest})
    assert {:ok, %{"projectId" => ^left}} = context.reply
    gate = CloneGate.await("left")
    helper = CloneGate.leave_helper(gate, dest)
    flush_clones()
    CloneGate.release(gate, "access denied")
    await_clones(&match?(%{"phase" => "failed"}, clone(&1, left)))
    assert File.ls!(dest) == []
    Map.merge(context, %{helper: helper, dest: dest})
  end

  step "that clone is refused before git starts, naming the helper", context do
    %{left: left, dest: dest, helper: helper} = context
    refusal = World.failure(context)
    assert refusal =~ "may still be writing to this folder (process #{helper.pid})"
    # Neither the project left behind nor a new one has a clone.
    assert {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert [^left] = for(%{"workspaceRoot" => ^dest} = p <- HalC2.Projects.stored(), do: p["id"])
    assert File.ls!(dest) == []
    context
  end

  step "the file the helper then writes is kept", context do
    %{dest: dest, helper: helper} = context
    CloneGate.order(helper, "write #{dest}/late")
    refused = request_clone(context, context.cloned)
    assert World.failure(refused) == "Destination path already exists and is not empty."
    assert File.ls!(dest) == ["late"]
    context
  end

  step "the helper has ended and the user clones {string} into the emptied folder",
       %{args: [repository]} = context do
    %{dest: dest, helper: helper} = context
    assert context.cloned["repository"] == repository
    CloneGate.end_helper(helper)
    File.rm!(Path.join(dest, "late"))
    flush_clones()
    request_clone(context, context.cloned)
  end

  step "the MC restarted since", context do
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the user clones {string} into {string} again",
       %{args: [repository, folder]} = context do
    World.git_remote(context, World.git_repo(context, "shop")) |> File.rename!(context.bare)
    flush_clones()
    clone_into(context, repository, folder)
  end

  step "the user clones {string} into {string}", %{args: [repository, folder]} = context do
    bare = World.git_remote(context, World.git_repo(context, "origin"))

    context
    |> World.cli_rules(lookup_rule(repository, %{"url" => bare, "sshUrl" => bare}))
    |> clone_into(repository, folder)
  end

  step "the clone runs for the project the failed clone left", context do
    %{left: left, dest: dest} = context
    assert {:ok, %{"projectId" => ^left, "cwd" => ^dest}} = context.reply
    await_clones(&match?(%{"phase" => "done", "destinationPath" => ^dest}, clone(&1, left)))
    assert File.exists?(Path.join(dest, "README.md"))
    assert HalC2.ProjectClones.thread_block(left) == :ok
    context
  end

  step "no second project is added for that folder", context do
    %{left: left, dest: dest, clone_id: asked} = context
    assert asked != left

    assert [^left] =
             for(%{"workspaceRoot" => ^dest} = p <- HalC2.Projects.stored(), do: p["id"])

    assert HalC2.Shell.row(node(), asked) == nil
    context
  end

  step "the project {string} has a thread and its folder {string} is empty",
       %{args: [title, folder]} = context do
    Mc.Host.home(context)
    root = Mc.Host.path(context, folder)
    File.mkdir_p!(root)
    context = World.create_project(context, title, %{"workspaceRoot" => root})
    context = World.create_thread(context, "Plan the shop", title)
    Map.put(context, :before, HalC2.Projects.stored())
  end

  step "the clone is refused, as the folder is the project's", context do
    %{id: id, root: root} = World.project(context)
    assert World.failure(context) == "Workspace #{root} already belongs to project #{id}."
    # A client opens the project it names instead.
    assert {:error, _, %{"_tag" => "WorkspaceInUse", "projectId" => ^id}} = context.reply
    assert {:ok, []} = HalC2.ProjectClones.subscribe(self())
    assert File.ls!(root) == []
    context
  end

  step "{string} is as it was, and takes another thread", %{args: [title]} = context do
    assert [%{"title" => ^title}] = context.before
    assert HalC2.Projects.stored() == context.before
    World.create_thread(context, "Open the shop", title)
  end

  # --- one repository, one identity ----------------------------------------------------

  step "a checkout has the remote URL {string}", %{args: [url]} = context do
    Map.put(context, :checkouts, [checkout(context, "checkout", url)])
  end

  step("the MC identifies its repository", context, do: identify(context))

  step "the repository identity is {string}", %{args: [name]} = context do
    assert [%{"displayName" => ^name, "canonicalKey" => key} = identity] = context.identities
    assert key == "github.com/" <> name
    assert "#{identity["owner"]}/#{identity["name"]}" == name
    context
  end

  step "a repository remote is configured as {string}", %{args: [url]} = context do
    Map.put(context, :checkouts, [checkout(context, "scp", url)])
  end

  step("the MC normalises its repository identity", context, do: identify(context))

  step "it matches the identity produced for {string}", %{args: [url]} = context do
    [identity] = context.identities
    context = context |> Map.put(:checkouts, [checkout(context, "ssh", url)]) |> identify()
    [other] = context.identities

    assert %{"canonicalKey" => "2001:db8::1/acme/shop", "displayName" => "acme/shop"} = identity

    for field <- ~w(canonicalKey displayName owner name),
        do: assert(identity[field] == other[field])

    context
  end

  step "a project's remote URL and a pull request or commit URL name the same repository with different percent-encoding or casing",
       context do
    root = checkout(context, "escaped", "https://git.example.org/Team/My%20Sh%6fp.git")

    context
    |> World.create_project("escaped", %{"workspaceRoot" => root})
    |> World.named_thread("review", "escaped")
    |> Map.merge(%{
      checkouts: [root],
      pull_request: "https://git.example.org/te%61m/my%20shop/-/merge_requests/7"
    })
  end

  step "the MC resolves the canonical repository key for both URLs", context do
    context = identify(context)
    link = HalC2.Projection.PullRequests.parse_change_request_url(context.pull_request)

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, "review"),
        "host" => link.host,
        "repository" => link.repository,
        "number" => link.number,
        "url" => context.pull_request,
        "source" => "manual"
      })

    assert {:ok, _} = context.reply
    World.await_row(World.thread_id(context, "review"), &match?([_], &1["pullRequests"]))
    Map.put(context, :pull_request_key, "#{link.host}/#{link.repository}")
  end

  step "both resolve to the same canonical repository key so the pull request or commit matches the project",
       context do
    assert [%{"canonicalKey" => key}] = context.identities
    assert key == "git.example.org/team/my%20shop"
    assert context.pull_request_key == key

    # Asked for by the project, whose repository is written as its remote writes it, the
    # pull request linked by its own address is found.
    {{:ok, %{"threads" => threads}}, context} =
      World.call(context, "pullRequests.linkedThreads", %{
        "projectId" => World.project(context, "escaped").id,
        "repository" => "Team/My%20Sh%6fp",
        "number" => 7
      })

    assert Enum.map(threads, & &1["id"]) == [World.thread_id(context, "review")]
    context
  end

  # --- a pasted GitLab address ---------------------------------------------------------

  # glab answers only for the project path, and for the host it was sent to.
  step "the user adds a GitLab project", context do
    context
    |> World.fake_cli(["glab"])
    |> Map.put(:lookup_provider, "gitlab")
  end

  step "the user pastes {string}", %{args: [address]} = context do
    asked = Path.join(Mc.tmp_dir(context.mc, "glab"), "host")

    context =
      World.cli_rules(context, %{
        "cmd" => "glab",
        "args" => ["repo view group/sub/app "],
        "run" => "printf %s \"$GITLAB_HOST\" > #{sh(asked)}",
        "stdout" => %{
          "path_with_namespace" => "group/sub/app",
          "web_url" => "https://git.example.org/group/sub/app",
          "http_url_to_repo" => "https://git.example.org/group/sub/app.git",
          "ssh_url_to_repo" => "git@git.example.org:group/sub/app.git"
        }
      })

    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => context.lookup_provider,
        "repository" => address
      })

    Map.merge(context, %{reply: reply, asked_host: asked})
  end

  step "the MC looks up {string} on {string} and offers its clone addresses",
       %{args: [path, host]} = context do
    assert {:ok, %{"nameWithOwner" => ^path, "url" => url, "sshUrl" => ssh}} = context.reply
    assert [%{"args" => ["repo", "view", ^path | _]}] = World.cli_calls(context, "repo view")
    assert File.read!(context.asked_host) == host
    assert url == "https://#{host}/#{path}"
    assert ssh == "git@#{host}:#{path}.git"
    context
  end

  # --- a GitLab project named without its server -------------------------------------

  step ~r/^the GitLab CLI is signed in to "(?<host>[^"]+)"(?: and "(?<other>[^"]+)")? but not to gitlab.com$/,
       %{args: [host | other]} = context do
    context = World.fake_cli(context, ["glab"])
    dir = Mc.tmp_dir(context.mc, "glab-config")

    TokenClis.configure(dir, "glab", [host | Enum.reject(other, &(&1 in [nil, ""]))], [
      "gitlab.com"
    ])

    World.put_os_env("GLAB_CONFIG_DIR", dir)
    for name <- ~w(GITLAB_HOST GITLAB_URI GL_HOST), do: World.put_os_env(name, nil)
    context
  end

  step "only {string} is asked", %{args: [host]} = context do
    assert {:ok, _} = context.reply
    assert [_ | _] = calls = World.cli_calls(context, ~r"^(api|repo) ")
    assert Enum.uniq(for(call <- calls, do: call["gitlabHost"])) == [host]
    context
  end

  step "the user is told to name {string} or {string}", %{args: [one, two]} = context do
    assert {:error, _, _} = context.reply
    said = World.failure(context)
    assert said =~ "You are not signed in to gitlab.com, but to #{one} and #{two}."
    assert said =~ "#{one}/group/project"
    context
  end

  step "GitLab is not asked", context do
    assert World.cli_calls(context, ~r"^(api|repo) ") == []
    context
  end

  # --- publish ---------------------------------------------------------------------

  step "the project {string} is a git repository with commits and no remote",
       %{args: [title]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    assert World.git!(root, ~w(remote)) == ""
    Map.put(context, :cwd, root)
  end

  step "the project {string} is a git repository with no commits", %{args: [title]} = context do
    root = Mc.tmp_dir(context.mc, World.slug(title))
    World.git!(root, ~w(init -q -b main))
    context = World.create_project(context, title, %{"workspaceRoot" => root})
    Map.put(context, :cwd, root)
  end

  step "the project {string} is a git repository with commits", %{args: [title]} = context do
    context = World.create_project(context, title)
    Map.put(context, :cwd, World.project(context, title).root)
  end

  step "it has no remote", context do
    assert World.git!(context.cwd, ~w(remote)) == ""
    context
  end

  step ~r/^it already has (?:a|the) remote "(?<name>[^"]+)" that points at (?<where>another|the new) repository$/,
       %{args: [name, where]} = context do
    # Over SSH, where the publish chooses HTTPS: either address is the same repository.
    url =
      if where == "another",
        do: "https://github.com/acme/elsewhere.git",
        else: ssh_address("github", "acme/notes")

    World.git!(context.cwd, ["remote", "add", name, url])
    existing_remote(context, name)
  end

  step "its remote {string} points at the new repository but pushes to another",
       %{args: [name]} = context do
    World.git!(context.cwd, ["remote", "add", name, https_address("github", "acme/notes")])

    # git serves the other repository from disk too, so a push there reaches no host.
    elsewhere = https_address("github", "acme/elsewhere")
    bare = Path.join(Mc.tmp_dir(context.mc, "elsewhere"), "elsewhere.git")
    World.git!(context.cwd, ["init", "-q", "--bare", bare])
    World.git!(context.cwd, ["config", "url.#{bare}.insteadOf", elsewhere])
    World.git!(context.cwd, ["remote", "set-url", "--push", name, elsewhere])

    context |> existing_remote(name) |> Map.put(:elsewhere_bare, bare)
  end

  step ~r/^the user publishes "(?<title>[^"]+)" to (?<host>GitHub|GitLab)(?: as a (?<visibility>private|public) repository)?$/,
       %{args: [title, host | rest]} = context do
    publish(context, title, host, visibility: List.first(rest) || "private", protocol: "https")
  end

  # Each address of the new repository is served from a bare repository of its own, so
  # each protocol can be checked against the address it was given.
  step ~r/^the user publishes "(?<title>[^"]+)" to GitHub choosing (?<protocol>https|ssh)$/,
       %{args: [title, protocol]} = context do
    publish(context, title, "GitHub", protocol: protocol)
  end

  step "the user publishes {string} to GitHub with the remote name {string}",
       %{args: [title, remote]} = context do
    publish(context, title, "GitHub", protocol: "https", remote: remote)
  end

  step ~r/^the user publishes "(?<title>[^"]+)" to (?<host>GitLab|Azure DevOps) as "(?<repository>[^"]+)"$/,
       %{args: [title, host, repository]} = context do
    publish(context, title, host, repository: repository)
  end

  step ~r/^the user publishes "(?<title>[^"]+)" to (?<host>Forgejo|Bitbucket) as a (?<visibility>private|public) repository named "(?<repository>[^"]+)"$/,
       %{args: [title, host, visibility, repository]} = context do
    publish(context, title, host, repository: repository, visibility: visibility)
  end

  step "the user publishes {string} to Forgejo on {string}",
       %{args: [title, server]} = context do
    publish(context, title, "Forgejo",
      repository: "ada/notes",
      asked: "https://#{server}/ada/notes"
    )
  end

  # Named without a project, as `az` then creates it in the one it defaults to.
  step "the user publishes {string} to Azure DevOps as a public repository",
       %{args: [title]} = context do
    publish(context, title, "Azure DevOps", repository: "notes", visibility: "public")
  end

  step ~r/^the remote added to "(?<title>[^"]+)" uses the (?<protocol>https|ssh) address of the new repository$/,
       %{args: [_title, protocol]} = context do
    address = if protocol == "ssh", do: context.published.ssh, else: context.published.https
    assert remote_url(context, "origin") == address
    context
  end

  step ~r/^the repository is created on (?:GitHub|GitLab) as (?<visibility>private|public)$/,
       %{args: [visibility]} = context do
    assert_created(context, visibility)
  end

  step "the repository is created and no visibility is asked of Azure DevOps", context do
    assert {:ok, %{"status" => "pushed", "remoteUrl" => url}} = context.reply
    assert url == context.published.https
    assert [%{"args" => args}] = World.cli_calls(context, "repos create")
    assert Enum.take(args, 6) == ~w(repos create --detect true --name notes)
    refute Enum.any?(args, &(&1 =~ ~r/private|public|internal|visibility/))
    context
  end

  # The repository was created and nothing else: no visibility of its own was set.
  step "it is as visible as its Azure DevOps project is", context do
    assert for(%{"args" => args} <- World.cli_calls(context, "repos "), do: Enum.take(args, 2)) ==
             [~w(repos create)]

    context
  end

  step "the repository is created and added as the remote", context do
    context = assert_created(context, "private")
    assert remote_url(context, "origin") == context.published.https
    context
  end

  # --- where a repository is created -----------------------------------------------------

  step "the repository is created in the group {string}", %{args: [group]} = context do
    context = assert_created(context, "private")
    assert {:ok, %{"repository" => %{"nameWithOwner" => name}}} = context.reply
    assert name == group <> "/notes"
    # The group's id, as the fake GitLab gave it for that path.
    assert "namespace_id=42" in created_fields(context)
    context
  end

  step "the repository is created under the signed-in user's own namespace", context do
    context = assert_created(context, "private")
    refute Enum.any?(created_fields(context), &(&1 =~ "namespace"))
    assert World.cli_calls(context, "namespaces") == []
    context
  end

  step ~r/^the repository is created in the Azure DevOps project "(?<project>[^"]+)"$/,
       %{args: [project]} = context do
    assert {:ok, %{"status" => "pushed"}} = context.reply
    assert [%{"args" => args}] = World.cli_calls(context, "repos create")
    assert Enum.slice(args, 4, 4) == ["--name", "notes", "--project", project]
    context
  end

  # `az` reads its defaults, and the checkout it runs in.
  step "the repository is created in the project the checkout's tool defaults to", context do
    assert {:ok, %{"status" => "pushed"}} = context.reply
    assert [%{"args" => args, "cwd" => cwd}] = World.cli_calls(context, "repos create")
    assert Enum.take(args, 6) == ~w(repos create --detect true --name notes)
    refute "--project" in args
    # The folder itself, however a link in its path is written.
    assert File.stat!(cwd).inode == File.stat!(context.cwd).inode
    context
  end

  step ~r/^the repository is created (?<where>under the signed-in account|in the organization "acme")$/,
       %{args: [where]} = context do
    path =
      if where == "under the signed-in account", do: "user/repos", else: "orgs/acme/repos"

    assert [%{"path" => "/api/v1/" <> ^path}] = posts(context)
    assert {:ok, %{"status" => "pushed", "repository" => %{"url" => url}}} = context.reply
    assert url == context.published.https
    context
  end

  step ~r/^it is created empty and (?<visibility>private|public)$/,
       %{args: [visibility]} = context do
    assert [%{"body" => body}] = posts(context)

    assert JSON.decode!(body) == %{
             "name" => "notes",
             "private" => visibility == "private",
             "auto_init" => false
           }

    context
  end

  step ~r/^the repository is created in the workspace "(?<workspace>[^"]+)" as (?<visibility>private|public)$/,
       %{args: [workspace, visibility]} = context do
    assert [%{"path" => path, "body" => body}] = posts(context)
    assert path == "/2.0/repositories/#{workspace}/notes"

    assert JSON.decode!(body) == %{"scm" => "git", "is_private" => visibility == "private"}

    assert {:ok, %{"status" => "pushed", "repository" => repository}} = context.reply
    assert repository["nameWithOwner"] == "#{workspace}/notes"
    assert remote_url(context, "origin") == context.published.https
    assert_pushed(context, context.published.bare)
  end

  step ~r/^the user is told "(?<said>Bitbucket repositories must [^"]+)" and nothing is created$/,
       %{args: [said]} = context do
    assert {:error, _, _} = context.reply
    assert World.failure(context) =~ said
    assert FakeHttp.requests(context.created) == []
    assert World.git!(context.cwd, ~w(remote)) == ""
    context
  end

  # --- a publish the host refuses, or that fails part way -----------------------------------

  step "GitHub refuses the repository name", context do
    refuse(context, "gh", ["repo create"], "GraphQL: Name already exists on this account")
  end

  step "GitLab has no group {string}", %{args: [group]} = context do
    path = "namespaces/" <> URI.encode_www_form(group)
    refuse(context, "glab", ["api", path], "glab: 404 Namespace Not Found (HTTP 404)")
  end

  step ~r/^the user is told why (?:GitHub|GitLab) refused it$/, context do
    assert {:error, _, _} = context.reply
    assert World.failure(context) =~ context.refusal

    # A group that is not there is named, and no project is asked for without it.
    if context.published.provider == "gitlab" do
      assert World.failure(context) =~ ~s("acme/tools")
      assert World.cli_calls(context, "POST projects") == []
    end

    context
  end

  step "{string} still has no remote", %{args: [_title]} = context do
    assert World.git!(context.cwd, ~w(remote)) == ""
    assert File.read!(Path.join(context.cwd, ".git/config")) == context.published.config
    context
  end

  step "GitHub has not yet made the new repository visible to lookups", context do
    refuse(context, "gh", ["repo view"], "GraphQL: Could not resolve to a Repository")
  end

  step "the remote is the address GitHub printed when it created the repository", context do
    assert remote_url(context, "origin") == "https://github.com/acme/notes"
    assert World.cli_calls(context, "repo view") == []
    context
  end

  step "the branch is pushed to it", context do
    assert {:ok, %{"status" => "pushed"}} = context.reply
    assert_pushed(context, context.published.bare)
  end

  # The publish itself runs in the When, once GitHub's answer to the push is set up.
  step ~r/^the user publishes "(?<title>[^"]+)" to GitHub (?<choice>over SSH|choosing SSH|without choosing a protocol)$/,
       %{args: [title, choice]} = context do
    # The registry of checkouts whose status clients follow.
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
    context = World.create_project(context, title)
    protocol = if choice == "without choosing a protocol", do: "auto", else: "ssh"
    Map.merge(context, %{cwd: World.project(context, title).root, publishing: {title, protocol}})
  end

  step "GitHub refuses the user's SSH key", context do
    refuse_ssh_key(context)
  end

  step ~r/^the repository is created (?:but the first push fails|and the first push is refused)$/,
       context do
    publish_over_ssh(context)
  end

  step "the repository is created and added as {string} but the first push fails",
       %{args: [remote]} = context do
    context = refuse_ssh_key(context)

    # As the project's Git actions follow it: nothing asks for the status again.
    assert %{"local" => %{"hasPrimaryRemote" => false}} =
             HalC2.Vcs.Watch.subscribe(context.cwd, self())

    context = publish_over_ssh(context)
    assert {:error, _, _} = context.reply
    assert remote_url(context, remote) == context.published.ssh
    context
  end

  step "the user is told the repository was created and the push was refused", context do
    assert {:error, _, _} = context.reply
    said = World.failure(context)
    assert said =~ "acme/notes was created on GitHub at https://github.com/acme/notes"
    assert said =~ "Permission denied (publickey)"
    assert World.git!(context.published.bare, ~w(for-each-ref)) == ""
    assert_created(context, "private")
  end

  step "they are told to push again rather than publish again", context do
    assert World.failure(context) =~ "Push again rather than publish again."
    context
  end

  # The command is run as it is given, and the push then goes over HTTPS.
  step "they are given the command that switches the remote to HTTPS", context do
    assert [_, command] = Regex.run(~r/run: (git remote set-url .+)$/, World.failure(context))
    {_, 0} = System.cmd("sh", ["-c", command], cd: context.cwd, stderr_to_stdout: true)
    assert remote_url(context, "origin") == "https://github.com/acme/notes"
    World.git!(context.cwd, ~w(push -q -u origin main))
    assert_pushed(context, context.published.bare)
  end

  step "the remote is switched to the HTTPS address and the push is tried again", context do
    assert {:ok, %{"status" => "pushed", "remoteUrl" => url}} = context.reply
    assert url == context.published.https
    assert remote_url(context, "origin") == url
    assert ssh_attempts(context) == 1
    assert_pushed(context, context.published.bare) |> assert_created("private")
  end

  step "the publish says the push was refused, as before", context do
    assert {:error, _, _} = context.reply
    assert World.failure(context) =~ "the first push failed"
    assert World.failure(context) =~ "Permission denied (publickey)"
    assert remote_url(context, "origin") == context.published.ssh
    assert ssh_attempts(context) == 1
    assert World.git!(context.published.bare, ~w(for-each-ref)) == ""
    assert_created(context, "private")
  end

  step "the project's Git actions offer to push to {string} rather than to publish",
       %{args: [remote]} = context do
    cwd = context.cwd
    assert_receive {:hal_c2_vcs, ^cwd, %{"local" => %{"hasPrimaryRemote" => true}}}, 5_000
    assert HalC2.Git.primary_remote(cwd) == remote
    context
  end

  step "{string} is grouped with other checkouts of its new repository",
       %{args: [title]} = context do
    other = World.git_repo(context, "other")
    World.git!(other, ["remote", "add", "origin", context.published.https])
    context = World.create_project(context, "other", %{"workspaceRoot" => other})

    [published, other] =
      for project <- [title, "other"] do
        World.await_row(World.project(context, project).id, & &1["repositoryIdentity"])
      end

    assert published["repositoryIdentity"]["canonicalKey"] ==
             other["repositoryIdentity"]["canonicalKey"]

    context
  end

  step ~r/^the remote is added as "(?<name>[^"]+)"(?<rest> and "backup" is not changed)?$/,
       %{args: [name | _]} = context do
    assert {:ok, %{"status" => "pushed", "remoteName" => ^name} = result} = context.reply
    assert result["upstreamBranch"] == "#{name}/main"
    assert remote_url(context, name) == context.published.https

    with {existing, config} <- context[:existing_remote] do
      assert existing != name
      assert remote_config(context, existing) == config
    end

    with bare when is_binary(bare) <- context[:elsewhere_bare],
         do: assert(World.git!(bare, ~w(for-each-ref)) == "")

    assert_pushed(context, context.published.bare)
  end

  step ~r/^"(?<name>[^"]+)" is used and no remote is added$/, %{args: [name]} = context do
    {^name, config} = context.existing_remote
    assert {:ok, %{"status" => "pushed", "remoteName" => ^name}} = context.reply
    assert World.git!(context.cwd, ~w(remote)) == name
    assert remote_config(context, name) == config
    assert_pushed(context, context.published.ssh_bare)
  end

  # --- naming a Bitbucket repository ---------------------------------------------------------

  step "the user names the Bitbucket repository {string}", %{args: [name]} = context do
    context = bitbucket_api(context, %{})

    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => "bitbucket",
        "repository" => name
      })

    Map.put(context, :reply, reply)
  end

  step "the MC says to use {string}", %{args: [form]} = context do
    assert {:error, _, _} = context.reply
    assert World.failure(context) =~ "must be specified as #{form}."
    context
  end

  step "it does not fall back to the repository of the MC's working directory", context do
    assert FakeHttp.requests(context.created) == []
    context
  end

  # A pull request given by its number alone is read from the checkout's repository.
  step "leaving the repository out still uses the current checkout", context do
    root = World.git_repo(context, "shop")
    World.git!(root, ~w(remote add origin git@bitbucket.org:acme/shop.git))

    {_, context} =
      World.call(context, "git.resolvePullRequest", %{"cwd" => root, "reference" => "7"})

    assert [%{"path" => "/2.0/repositories/acme/shop/pullrequests/7"} | _] =
             FakeHttp.requests(context.created)

    context
  end

  step "it is added as the remote and the current branch is pushed and tracked", context do
    %{bare: bare} = context.published
    assert {:ok, %{"status" => "pushed", "upstreamBranch" => "origin/main"}} = context.reply
    assert remote_url(context, "origin") == context.published.https
    assert World.git!(context.cwd, ~w(rev-parse --abbrev-ref main@{upstream})) == "origin/main"
    assert World.git!(bare, ~w(rev-parse main)) == World.git!(context.cwd, ~w(rev-parse HEAD))
    context
  end

  step "the result says the remote was added without pushing", context do
    assert {:ok, %{"status" => "remote_added"} = result} = context.reply
    refute Map.has_key?(result, "upstreamBranch")
    assert World.git!(context.published.bare, ~w(for-each-ref)) == ""
    context
  end

  # --- helpers -------------------------------------------------------------------

  step "the repository {string} is looked up", %{args: [repository]} = context do
    assert Enum.any?(
             World.cli_calls(context, "repo view"),
             &(Enum.join(&1["args"], " ") =~ "repo view #{repository} ")
           ),
           inspect(World.cli_calls(context, "repo view"))

    context
  end

  defp discovered(context, label) do
    %{"versionControlSystems" => vcs, "sourceControlProviders" => providers} = context.discovery
    Enum.find(vcs ++ providers, &(&1["label"] == label)) || flunk("#{label} was not reported")
  end

  defp lookup_rule(repository, urls),
    do: %{
      "cmd" => "gh",
      "args" => ["repo view #{repository} "],
      "stdout" => Map.put(urls, "nameWithOwner", repository)
    }

  defp https_address("github", repository), do: "https://github.com/#{repository}"
  defp https_address("gitlab", repository), do: "https://gitlab.com/#{repository}"
  defp https_address("azure-devops", name), do: "https://dev.azure.com/acme/shop/_git/#{name}"
  defp https_address("bitbucket", repository), do: "https://bitbucket.org/#{repository}.git"
  defp https_address("forgejo", repository), do: "https://codeberg.org/#{repository}.git"

  defp ssh_address("github", repository), do: "git@github.com:#{repository}.git"
  defp ssh_address("gitlab", repository), do: "git@gitlab.com:#{repository}.git"
  defp ssh_address("azure-devops", name), do: "git@ssh.dev.azure.com:v3/acme/shop/#{name}"
  defp ssh_address("bitbucket", repository), do: "git@bitbucket.org:#{repository}.git"
  defp ssh_address("forgejo", repository), do: "git@codeberg.org:#{repository}.git"

  # Publishes `title` to a fake `host` that creates `:repository` (`:asked` when the user
  # names it another way). git serves the new repository's addresses from two bare
  # repositories on disk; its SSH one from the fake `ssh` when a step refused the key.
  defp publish(context, title, host, opts) do
    provider = Shared.provider(host)
    repository = opts[:repository] || "acme/" <> World.slug(title)
    name = repository |> String.split("/") |> List.last()
    dir = Mc.tmp_dir(context.mc, "published")
    cwd = World.project(context, title).root

    published = %{
      provider: provider,
      repository: repository,
      https: https_address(provider, if(provider == "azure-devops", do: name, else: repository)),
      ssh: ssh_address(provider, if(provider == "azure-devops", do: name, else: repository)),
      bare: Path.join(dir, "#{name}.git"),
      ssh_bare: Path.join(dir, "#{name}-ssh.git")
    }

    World.git!(cwd, ["config", "url.#{published.bare}.insteadOf", published.https])

    unless context[:ssh_log],
      do: World.git!(cwd, ["config", "url.#{published.ssh_bare}.insteadOf", published.ssh])

    published = Map.put(published, :config, File.read!(Path.join(cwd, ".git/config")))
    context = context |> Map.put(:published, published) |> new_repository(provider, published)

    input =
      %{
        "cwd" => cwd,
        "provider" => provider,
        "repository" => opts[:asked] || repository,
        "visibility" => opts[:visibility] || "private",
        "protocol" => opts[:protocol] || "https"
      }

    input = if opts[:remote], do: Map.put(input, "remoteName", opts[:remote]), else: input
    {reply, context} = World.call(context, "sourceControl.publishRepository", input)
    Map.put(context, :reply, reply)
  end

  # What the host does when it is asked to create the repository. Rules go after the
  # scenario's own, so a refusal it set up answers first.
  defp new_repository(context, provider, published) when provider in ["forgejo", "bitbucket"] do
    for bare <- [published.bare, published.ssh_bare],
        do: World.git!(Path.dirname(bare), ["init", "-q", "--bare", bare])

    if provider == "bitbucket" do
      links = [
        %{"name" => "https", "href" => published.https},
        %{"name" => "ssh", "href" => published.ssh}
      ]

      bitbucket_api(context, %{
        "/2.0/repositories/#{published.repository}" =>
          posted(%{"full_name" => published.repository, "links" => %{"clone" => links}})
      })
    else
      created = posted(repo_json(published.repository, "codeberg.org"))

      with_forgejo_api(context, %{
        "/api/v1/user" => {200, %{"login" => "ada"}},
        "/api/v1/user/repos" => created,
        "/api/v1/orgs/acme/repos" => created
      })
      |> then(&Map.put(&1, :created, &1.forgejo))
    end
  end

  defp new_repository(context, provider, published) do
    context = World.fake_cli(context, ["gh", "glab", "az"])

    run =
      "git init -q --bare #{sh(published.bare)} && git init -q --bare #{sh(published.ssh_bare)}"

    rules =
      case provider do
        "github" ->
          [
            %{
              "cmd" => "gh",
              "args" => ["repo create #{published.repository} "],
              "run" => run,
              "stdout" => published.https <> "\n"
            }
          ]

        "gitlab" ->
          # A name with no group is created under the signed-in user.
          full =
            if published.repository =~ "/",
              do: published.repository,
              else: "octocat/" <> published.repository

          group = full |> String.split("/") |> Enum.drop(-1) |> Enum.join("/")

          [
            %{
              "cmd" => "glab",
              "args" => ["api namespaces/#{URI.encode_www_form(group)}"],
              "stdout" => %{"id" => 42, "full_path" => group}
            },
            %{
              "cmd" => "glab",
              "args" => ["api --method POST projects "],
              "run" => run,
              "stdout" => %{
                "path_with_namespace" => full,
                "web_url" => published.https,
                "http_url_to_repo" => published.https <> ".git",
                "ssh_url_to_repo" => published.ssh
              }
            }
          ]

        "azure-devops" ->
          [
            %{
              "cmd" => "az",
              "args" => ["repos create", "--name notes "],
              "run" => run,
              "stdout" => %{
                "name" => "notes",
                "project" => %{"name" => "shop"},
                "remoteUrl" => published.https,
                "sshUrl" => published.ssh
              }
            }
          ]
      end

    existing = context.cli.rules |> File.read!() |> JSON.decode!()
    File.write!(context.cli.rules, JSON.encode!(existing ++ rules))
    context
  end

  # The answer to a POST; a repository is not there to be read just after.
  defp posted(answer) do
    fn
      %{method: "POST"} -> {201, answer}
      _ -> {404, %{}}
    end
  end

  # Bitbucket's API serving `routes`, with a token; `:created` is the log of its requests.
  defp bitbucket_api(context, routes) do
    {base, log} = FakeHttp.start(routes)
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", FakeBitbucket.token())
    Map.put(context, :created, log)
  end

  defp posts(context),
    do: Enum.filter(FakeHttp.requests(context.created), &(&1["method"] == "POST"))

  defp refuse(context, cmd, args, said) do
    context
    |> World.fake_cli(["gh", "glab"])
    |> World.cli_rules([%{"cmd" => cmd, "args" => args, "stderr" => said <> "\n", "exit" => 1}])
    |> Map.put(:refusal, said)
  end

  # `ssh` answers as GitHub does for a key it does not know, noting each time it is run.
  defp refuse_ssh_key(context) do
    dir = Mc.tmp_dir(context.mc, "ssh")
    ssh = Path.join(dir, "ssh")
    log = Path.join(dir, "ssh.log")

    File.write!(ssh, """
    #!/bin/sh
    echo asked >> #{sh(log)}
    echo 'git@github.com: Permission denied (publickey).' >&2
    exit 255
    """)

    File.chmod!(ssh, 0o755)
    Shared.put_env("GIT_SSH_COMMAND", sh(ssh))
    # What the machine's own `gh` prefers when the user chose nothing.
    rule = %{"cmd" => "gh", "args" => ["config get git_protocol"], "stdout" => "ssh\n"}
    context |> World.cli_rules([rule]) |> Map.put(:ssh_log, log)
  end

  defp publish_over_ssh(%{publishing: {title, protocol}} = context),
    do: publish(context, title, "GitHub", protocol: protocol)

  defp ssh_attempts(context), do: context.ssh_log |> File.stream!() |> Enum.count()

  # The address as configured, before git serves it from disk.
  defp remote_url(context, name), do: World.git!(context.cwd, ["config", "remote.#{name}.url"])

  # All that is configured for the remote, its push addresses too.
  defp remote_config(context, name),
    do: World.git!(context.cwd, ["config", "--get-regexp", "^remote\\.#{name}\\."])

  defp existing_remote(context, name),
    do: Map.put(context, :existing_remote, {name, remote_config(context, name)})

  defp assert_pushed(context, bare) do
    assert World.git!(bare, ~w(rev-parse main)) == World.git!(context.cwd, ~w(rev-parse HEAD))
    context
  end

  # Bitbucket: the environment is cleared, and restored when the scenario ends.
  defp unset_env(name) do
    previous = System.get_env(name)
    System.delete_env(name)
    ExUnit.Callbacks.on_exit(fn -> if previous, do: System.put_env(name, previous) end)
  end

  defp start_fake_bitbucket_api(context) do
    server = Mc.ensure({Bandit, plug: FakeBitbucket, port: 0, ip: :loopback})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", "http://127.0.0.1:#{port}/2.0")
    context
  end

  defp assert_bitbucket_unknown(context, detail) do
    item = discovered(context, "Bitbucket")
    assert item["auth"]["status"] == "unknown"
    assert item["auth"]["detail"] == %{"_tag" => "Some", "value" => detail}
    item
  end

  # Forgejo logins. fj's logins come from its keys (`keys_map/2`); tea's from its list.
  defp hold_logins(context, phrase) do
    git = "https://git.example.com"

    case phrase do
      "one login for \"git.example.com\"" ->
        context
        |> no_fj()
        |> tea_logins([tea_login("git", git, "false")])
        |> Map.put(:expected_login, "git")

      "one login for \"git.example.com\" with the SSH alias \"ssh.example\"" ->
        keys =
          keys_map(%{"git.example.com" => fj_host("alias-token")}, %{
            "ssh.example" => "git.example.com"
          })

        context
        |> fj_storage_file(JSON.encode!(keys))
        |> fj_installed([whoami_rule("octocat")])
        |> tea_logins([])
        |> Map.put(:expected_login, "git.example.com")

      "two logins for \"git.example.com\", one of them the default" ->
        context
        |> no_fj()
        |> tea_logins([tea_login("work", git, "false"), tea_login("home", git, "true")])
        |> Map.put(:expected_login, "home")

      "two logins for \"git.example.com\", neither the default" ->
        no_fj(context)
        |> tea_logins([tea_login("work", git, "false"), tea_login("home", git, "false")])

      "logins for two servers" ->
        no_fj(context)
        |> tea_logins([
          tea_login("one", git, "false"),
          tea_login("two", "https://other.example.com", "false")
        ])

      "a login for \"git.example.com/forgejo\"" ->
        no_fj(context)
        |> tea_logins([tea_login("forgejo", git <> "/forgejo", "false")])
    end
  end

  defp remote_address(remote) do
    case remote do
      "an https address on \"git.example.com\"" -> "https://git.example.com/acme/notes.git"
      "an SSH address on \"ssh.example\"" -> "git@ssh.example:acme/notes.git"
      "an https address on a third server" -> "https://third.example.com/acme/notes.git"
      "an address on \"git.example.com/other\"" -> "https://git.example.com/other/acme/notes.git"
    end
  end

  # fj uninstalled, and its storage a file that does not exist.
  defp no_fj(context) do
    context
    |> with_fj_storage(Path.join(Mc.tmp_dir(context.mc, "forgejo-none"), "keys.json"))
    |> fj_missing()
  end

  # The Gitea CLI signed in to git.example.com, and the Forgejo CLI as `fj` says.
  defp git_example(context, fj) do
    host = "git.example.com"

    context =
      context
      |> with_forgejo_api(%{"/api/v1/repos/acme/notes" => {200, repo_json("acme/notes", host)}})
      |> tea_logins([tea_login("example", "https://#{host}", "true")], [
        tea_api_rule("example", "https://#{host}", "acme/notes", host, "200 OK")
      ])

    case fj do
      "is not installed" ->
        no_fj(context)

      "has no login" <> _ ->
        context
        |> fj_storage_file(JSON.encode!(keys_map(%{"codeberg.org" => fj_host("ada-token")})))
        |> fj_installed([whoami_rule("ada")])

      "has a login" <> _ ->
        context
        |> fj_storage_file(JSON.encode!(keys_map(%{host => fj_host("example-token")})))
        |> fj_installed([whoami_rule("ada")])
    end
  end

  defp fj_missing(context) do
    World.put_app_env(:fj_command, "hal-c2-test-no-fj")
    context
  end

  defp with_fj_storage(context, path) do
    World.put_app_env(:fj_keys_paths, [path])
    context
  end

  # fj's storage holds `json` (or, given a path, is written there).
  defp fj_storage_file(context, json, path \\ nil) do
    path = path || Path.join(Mc.tmp_dir(context.mc, "forgejo-keys"), "keys.json")
    File.write!(path, json)

    context
    |> with_fj_storage(path)
    |> Map.put(:keys_path, path)
  end

  # fj's token is believed for thirty seconds in a `persistent_term` that outlives the
  # scenario, so a scenario must start without one: it would otherwise skip `fj whoami`
  # when an earlier scenario happened to warm it, and fail when none did.
  defp fj_installed(context, rules \\ []) do
    key = {HalC2.SourceControl.Forgejo, :authenticated}
    :persistent_term.erase(key)
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)

    context
    |> World.fake_cli(["fj"])
    |> World.cli_rules([
      %{"cmd" => "fj", "args" => ["version"], "stdout" => "fj v0.6.0\n"} | rules
    ])
  end

  defp whoami_rule(account, run \\ nil) do
    rule = %{"cmd" => "fj", "args" => ["whoami"], "stdout" => "#{account}\n"}
    if run, do: Map.put(rule, "run", run), else: rule
  end

  defp tea_logins(context, logins, extra \\ []) do
    context
    |> World.fake_cli(["tea"])
    |> World.cli_rules([
      %{"cmd" => "tea", "args" => ["--version"], "stdout" => "Version: 0.10.1\n"},
      %{"cmd" => "tea", "args" => ["login list"], "stdout" => logins} | extra
    ])
  end

  defp tea_login(name, url, default) do
    %{"name" => name, "url" => url, "user" => "octocat", "default" => default, "valid" => "true"}
  end

  defp tea_api_rule(login, base, repository, host, status) do
    %{
      "cmd" => "tea",
      "args" => ["api", "--login #{login}", "#{base}/api/v1/repos/#{repository}"],
      "stderr" => "HTTP/2.0 #{status}\n",
      "stdout" =>
        if(String.starts_with?(status, "200"), do: repo_json(repository, host), else: %{})
    }
  end

  defp keys_map(hosts, aliases \\ %{}), do: %{"hosts" => hosts, "aliases" => aliases}

  defp fj_host(token), do: %{"type" => "Application", "token" => token}

  defp repo_json(repository, host) do
    %{
      "full_name" => repository,
      "clone_url" => "https://#{host}/#{repository}.git",
      "ssh_url" => "git@#{host}:#{repository}.git"
    }
  end

  # The server the Forgejo API calls reach (`HAL_C2_FORGEJO_API_BASE_URL`); `:forgejo`
  # is the log of its requests.
  defp with_forgejo_api(context, routes) do
    {base, log} = FakeHttp.start(routes)
    Shared.put_env("HAL_C2_FORGEJO_API_BASE_URL", base)
    Map.put(context, :forgejo, log)
  end

  # --- a checkout that is not on Bitbucket ---------------------------------------------------

  step "the checkout {string} has only a remote that is not on Bitbucket",
       %{args: [title]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:acme/#{title}.git"])
    context |> with_bitbucket_api(%{}) |> Map.put(:checkout, title)
  end

  # Both ways to ask for them: the checkout's list, and one by its number.
  step "the user looks up its Bitbucket pull requests", context do
    asked = %{
      "projectId" => World.project(context, context.checkout).id,
      "host" => "bitbucket.org"
    }

    {list, context} = World.call(context, "pullRequests.list", Map.put(asked, "state", "open"))
    one = Map.merge(asked, %{"repository" => "acme/shop", "number" => 7})
    {detail, context} = World.call(context, "pullRequests.detail", one)
    Map.merge(context, %{list: list, detail: detail})
  end

  step "the user is told that no Bitbucket repository remote was detected for the checkout",
       context do
    assert {:ok, %{"entries" => [], "errors" => [%{"message" => listed}]}} = context.list

    assert {:error, opened, %{"_tag" => "PullRequestUnavailableError"}} = context.detail

    for told <- [listed, opened] do
      assert told ==
               "No Bitbucket repository remote was detected for #{context.checkout}, whose " <>
                 "remote is on gitlab.com. Use a project cloned from Bitbucket, or point this " <>
                 "one's origin there."
    end

    assert FakeHttp.requests(context.bitbucket) == []
    context
  end

  # A project whose origin is acme/shop on bitbucket.org.
  defp bitbucket_project(context) do
    context = World.create_project(context, "shop")
    root = World.project(context, "shop").root
    World.git!(root, ["remote", "add", "origin", "git@bitbucket.org:acme/shop.git"])
    context
  end

  # The server Bitbucket's API calls reach, signed in to with a token of the scenario's
  # own; `:bitbucket` is the log of its requests.
  defp with_bitbucket_api(context, routes) do
    Mc.ensure(HalC2.SourceControl.HostGate)
    account = %{"/2.0/user" => {200, %{"username" => "ada"}}}
    {base, log} = FakeHttp.start(Map.merge(account, routes))
    for name <- ~w(EMAIL API_TOKEN), do: unset_env("HAL_C2_BITBUCKET_" <> name)
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token")
    Map.put(context, :bitbucket, log)
  end

  defp list_bitbucket(context, limit) do
    World.call(context, "pullRequests.list", %{
      "projectId" => World.project(context, "shop").id,
      "state" => "open",
      "limit" => limit
    })
  end

  defp bitbucket_lists(context),
    do:
      Enum.filter(
        FakeHttp.requests(context.bitbucket),
        &String.ends_with?(&1["path"], "/pullrequests")
      )

  defp query(request), do: URI.decode_query(request["query"])

  defp bitbucket_pull(id) do
    side = fn branch ->
      %{"branch" => %{"name" => branch}, "repository" => %{"full_name" => "acme/shop"}}
    end

    %{
      "id" => id,
      "title" => "Change #{id}",
      "state" => "OPEN",
      "created_on" => "2026-09-01T00:00:00+00:00",
      "updated_on" => "2026-09-01T00:00:00+00:00",
      "links" => %{"html" => %{"href" => "https://bitbucket.org/acme/shop/pull-requests/#{id}"}},
      "source" => side.("change-#{id}"),
      "destination" => side.("main")
    }
  end

  defp lookup_forgejo(context, repository) do
    World.call(context, "sourceControl.lookupRepository", %{
      "provider" => "forgejo",
      "repository" => repository
    })
  end

  # Created as `visibility`, and asked for once.
  defp assert_created(%{published: %{provider: provider}} = context, visibility)
       when provider in ["forgejo", "bitbucket"] do
    assert [%{"body" => body}] = posts(context)
    field = if provider == "forgejo", do: "private", else: "is_private"
    assert JSON.decode!(body)[field] == (visibility == "private")
    context
  end

  defp assert_created(%{published: %{provider: "gitlab"}} = context, visibility) do
    assert ["path=notes", "name=notes", "visibility=" <> ^visibility | _] =
             created_fields(context)

    context
  end

  defp assert_created(context, visibility) do
    asked = "repo create #{context.published.repository} --#{visibility}"
    calls = World.cli_calls(context, "repo create")
    assert [%{"cmd" => "gh", "args" => args}] = calls
    assert Enum.join(args, " ") == asked
    context
  end

  # The fields of the one project GitLab was asked to create.
  defp created_fields(context) do
    assert [%{"cmd" => "glab", "args" => args}] = World.cli_calls(context, "POST projects")

    for [option, field] <- args |> Enum.drop(4) |> Enum.chunk_every(2),
        option == "--raw-field",
        do: field
  end

  # Asks for a clone into a folder of the user's, which may be refused.
  defp clone_into(context, repository, folder) do
    source = %{
      "repository" => repository,
      "protocol" => "https",
      "destinationPath" => Mc.Host.path(context, folder)
    }

    context |> request_clone(source) |> Map.put(:cloned, source)
  end

  # Starts a project clone of `source` into a new folder, following its snapshots.
  defp start_clone(context, source) do
    context = request_clone(context, source)
    assert {:ok, _} = context.reply
    context
  end

  # As `start_clone/2`, whether it is accepted or refused.
  defp request_clone(context, source) do
    Mc.ensure(HalC2.ProjectClones)
    {:ok, _} = HalC2.ProjectClones.subscribe(self())
    id = "clone-#{System.unique_integer([:positive])}"
    dest = Path.join(Mc.tmp_dir(context.mc, "clones"), id)

    input =
      Map.merge(
        %{
          "projectId" => id,
          "title" => "shop",
          "createdAt" => World.iso_from_now(0),
          "destinationPath" => dest
        },
        source
      )

    {reply, context} = World.call(context, "projectClone.start", input)
    Map.merge(context, %{reply: reply, clone_id: id, dest: input["destinationPath"]})
  end

  defp failed_clone(context, repository, fields \\ %{}) do
    bare = Path.join(Mc.tmp_dir(context.mc, "unreachable"), "shop.git")

    context =
      World.cli_rules(context, lookup_rule(repository, %{"url" => bare, "sshUrl" => bare}))

    source = Map.merge(%{"repository" => repository, "protocol" => "https"}, fields)
    context = start_clone(context, source)
    id = context.clone_id
    await_clones(&match?(%{"phase" => "failed"}, clone(&1, id)))
    Map.put(context, :bare, bare)
  end

  defp checkout(context, name, url) do
    root = World.git_repo(context, name)
    World.git!(root, ["remote", "add", "origin", url])
    root
  end

  defp identify(context),
    do:
      Map.put(
        context,
        :identities,
        Enum.map(context.checkouts, &HalC2.Projects.repository_identity/1)
      )

  defp clone(list, id), do: Enum.find(list, &(&1["projectId"] == id))

  # The next snapshot list (from the subscription) for which `fun` holds; every list
  # seen is kept in the process dictionary.
  defp await_clones(fun) do
    receive do
      {:hal_c2_project_clones, _node, list} ->
        Process.put(:clone_snapshots, Process.get(:clone_snapshots, []) ++ [list])
        if fun.(list), do: list, else: await_clones(fun)
    after
      10_000 ->
        flunk(
          "no clone snapshot matched; last: #{inspect(List.last(Process.get(:clone_snapshots, [])))}"
        )
    end
  end

  defp flush_clones do
    receive do
      {:hal_c2_project_clones, _node, _list} -> flush_clones()
    after
      0 -> :ok
    end
  end
end
