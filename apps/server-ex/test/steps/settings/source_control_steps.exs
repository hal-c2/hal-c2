defmodule HalC2.Steps.Settings.SourceControl do
  @moduledoc """
  The Source Control settings panel's MC half: the tools `server.discoverSourceControl`
  reports, the credentials the MC talks to hosts with (the fake `gh` and a loopback
  `HalC2.Test.FakeHttp` Bitbucket, never the network), and what a client coming back
  to its window does to a checkout's status (`HalC2.BackgroundPolicy`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.SourceControl.HostTokens
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{CloneGate, FakeHttp, FakeOp, Mc, TokenClis}
  alias HalC2.Test.Mc.World

  @bitbucket_env ~w(HAL_C2_BITBUCKET_ACCESS_TOKEN HAL_C2_BITBUCKET_EMAIL HAL_C2_BITBUCKET_API_TOKEN HAL_C2_BITBUCKET_API_BASE_URL)

  # The first bytes of an x86_64 Mach-O: no Linux or Apple Silicon kernel runs it.
  @intel_only <<0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00>>

  defp unset_env(name) do
    previous = System.get_env(name)
    System.delete_env(name)
    ExUnit.Callbacks.on_exit(fn -> if previous, do: System.put_env(name, previous) end)
  end

  # Only the tools a scenario put in place are found: the machine's own would answer.
  defp discover(context) do
    for exe <- ~w(jj gh glab az fj tea),
        Application.get_env(:hal_c2, :"#{exe}_command") in [nil, exe],
        do: World.put_app_env(:"#{exe}_command", "hal-c2-test-no-#{exe}")

    started = System.monotonic_time(:millisecond)
    {result, context} = World.call!(context, "server.discoverSourceControl", %{})
    took = System.monotonic_time(:millisecond) - started
    Map.merge(context, %{discovery: result, discovery_took: took})
  end

  defp discovered(context, label) do
    %{"versionControlSystems" => vcs, "sourceControlProviders" => providers} = context.discovery
    Enum.find(vcs ++ providers, &(&1["label"] == label)) || flunk("#{label} was not reported")
  end

  step("the panel loads", context, do: discover(context))

  step("the user rescans Git and hosting integrations", context, do: discover(context))

  # --- credentials -----------------------------------------------------------------------

  step "no GitHub token is saved in Settings", context do
    Mc.ensure(HalC2.Settings)
    refute inspect(HalC2.Settings.settings()) =~ ~r/token/i
    context
  end

  step "{string} is set for the MC", %{args: [name]} = context do
    value = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    Shared.put_env(name, value)
    Map.put(context, :env_token, {name, value})
  end

  # The fake `gh` writes the token it was given next to its log.
  step "the MC talks to GitHub", context do
    context = World.fake_cli(context, ["gh"])
    seen = Path.join(Path.dirname(context.cli.log), "gh-token")
    {name, _} = context.env_token

    context =
      World.cli_rules(context, [
        %{
          "args" => ["repo view", "acme/shop"],
          "run" => ~s(printf %s "$#{name}" > '#{seen}'),
          "stdout" => %{
            "nameWithOwner" => "acme/shop",
            "url" => "https://github.com/acme/shop",
            "sshUrl" => "git@github.com:acme/shop.git"
          }
        }
      ])

    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => "github",
        "repository" => "acme/shop"
      })

    Map.merge(context, %{token_seen: seen, talk: reply})
  end

  step "it uses {string}", %{args: [name]} = context do
    assert {:ok, %{"nameWithOwner" => "acme/shop"}} = context.talk
    assert {^name, value} = context.env_token
    assert File.read!(context.token_seen) == value
    context
  end

  step "no Bitbucket credential is saved", context do
    for name <- @bitbucket_env, do: unset_env(name)
    {base, log} = FakeHttp.start(%{})
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Map.put(context, :bitbucket_log, log)
  end

  step "no request is made to Bitbucket", context do
    assert FakeHttp.requests(context.bitbucket_log) == []
    context
  end

  # --- tokens saved for hosts ---------------------------------------------------------------

  @settings_script Path.expand("../../support/v3_update_settings.ts", __DIR__)
  @token_saved %{"valueRedacted" => true}
  @other_host "github.example.com"

  defp settings_file, do: Path.join(HalC2.Paths.config_dir(), "settings.json")
  defp new_token(name), do: "saved-#{name}-#{System.unique_integer([:positive])}"

  defp host_entry(provider, token), do: %{"provider" => provider, "token" => token}

  # A client's save of the hosts it changes, over the settings it read.
  defp save_hosts(context, hosts, extra \\ %{}) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.SecretResolver)
    {read, context} = World.call!(context, "hal-c2.readSettings")
    settings = read["settings"] |> Map.merge(extra) |> Map.put("sourceControlHosts", hosts)

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => settings,
        "version" => read["version"]
      })

    HalC2.SecretResolver.await_idle()
    context
  end

  # Everything a client is sent that holds the settings, read by one that saved nothing.
  defp client_payloads(context) do
    {plain, context} = World.call!(context, "server.getSettings", %{}, "reader")
    {read, context} = World.call!(context, "hal-c2.readSettings", %{}, "reader")

    client =
      context
      |> World.client("reader")
      |> Mc.sub(9_001, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} =
      Mc.await(client, &(&1["id"] == 9_001 and inspect(&1, limit: :infinity) =~ "valueRedacted"))

    context = World.put_client(context, "reader", client)
    Map.put(context, :payloads, [plain, read, frame])
  end

  # Each `sourceControlHosts` a payload holds, however deep.
  defp hosts_in(%{"sourceControlHosts" => hosts} = map),
    do: [hosts | map |> Map.delete("sourceControlHosts") |> hosts_in()]

  defp hosts_in(%{} = map), do: map |> Map.values() |> hosts_in()
  defp hosts_in(list) when is_list(list), do: Enum.flat_map(list, &hosts_in/1)
  defp hosts_in(_value), do: []

  defp assert_only_saved(context) do
    {host, entry, token} = context.saved

    for payload <- context.payloads do
      assert [_ | _] = shown = hosts_in(payload)
      assert Enum.all?(shown, &(&1[host] == Map.put(entry, "token", @token_saved)))
      refute inspect(payload, limit: :infinity, printable_limit: :infinity) =~ token
    end

    context
  end

  step "the user saved a Bitbucket API token on the environment", context do
    token = new_token("bitbucket")
    entry = Map.put(host_entry("bitbucket", %{"value" => token}), "email", "ada@example.com")
    context = save_hosts(context, %{"bitbucket.org" => entry})
    Map.put(context, :saved, {"bitbucket.org", entry, token})
  end

  step "the user saved a secret for a source control host", context do
    token = new_token("github")
    entry = host_entry("github", %{"value" => token})
    context = save_hosts(context, %{"github.com" => entry})
    Map.put(context, :saved, {"github.com", entry, token})
  end

  step("a client reads the server settings", context, do: client_payloads(context))
  step("the user opens that host's settings on any client", context, do: client_payloads(context))
  step("the client learns only that a token is set", context, do: assert_only_saved(context))

  step("the field says a secret is saved without showing it", context,
    do: assert_only_saved(context)
  )

  step "the token is not written to the settings file", context do
    {host, _entry, token} = context.saved
    stored = File.read!(settings_file())
    # That one is saved, and which of the MC's files holds it.
    assert %{"valueRedacted" => true, "id" => _} =
             saved = JSON.decode!(stored)["sourceControlHosts"][host]["token"]

    assert map_size(saved) == 2
    refute stored =~ token
    # It is saved all the same: the MC can use it.
    assert {:ok, %{token: ^token}} = HostTokens.fetch("bitbucket", host)
    context
  end

  step ~r/^the (?<host>GitHub|Bitbucket) token is a reference to "(?<label>[^"]+)", which cannot be read$/,
       %{args: [host, label]} = context do
    FakeOp.lock(FakeOp.install(Mc.tmp_dir(context.mc, "op")))
    ref = %{"provider" => "work", "reference" => "op://vault/host/token"}

    {address, provider} =
      if host == "GitHub", do: {"github.com", "github"}, else: {"bitbucket.org", "bitbucket"}

    save_hosts(context, %{address => host_entry(provider, %{"secret" => ref})}, work(label))
  end

  # Settings with the 1Password account `label` as the secret provider "work".
  defp work(label) do
    account = %{"account" => "team.1password.com"}
    provider = %{"kind" => "one_password", "label" => label, "config" => account}
    %{"secretProviders" => %{"work" => provider}}
  end

  # Both: a token in the environment, and gh signed in as somebody else.
  step "a GitHub login is available from the environment or the host's command-line tool",
       context do
    context = signed_in_gh(context)
    other = "somebody-elses-token"
    Shared.put_env("GH_TOKEN", other)
    Map.merge(context, %{env_token: {"GH_TOKEN", other}, used: &gh_logins/1})
  end

  step "a Bitbucket login is available from the environment or the host's command-line tool",
       context do
    context = signed_in_gh(context)
    for name <- @bitbucket_env, do: unset_env(name)

    {base, log} =
      FakeHttp.start(%{
        "/2.0/user" => {200, %{"username" => "somebody-else"}},
        "/2.0/repositories/acme/shop" => {200, %{"full_name" => "acme/shop"}}
      })

    # Where a saved token would go, so a request with it would be seen too.
    World.put_app_env(:bitbucket_cloud_api, base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "somebody-elses-token")
    Mc.ensure(HalC2.SourceControl.HostGate)
    Map.merge(context, %{bitbucket_log: log, used: &bitbucket_logins/1})
  end

  # A gh signed in to github.com and github.example.com, as its own configuration has it.
  defp signed_in_gh(context) do
    config = Mc.tmp_dir(context.mc, "gh-config")
    for name <- TokenClis.tokens("gh") ++ ~w(GH_HOST GH_REPO), do: unset_env(name)
    Shared.put_env("GH_CONFIG_DIR", config)
    TokenClis.configure(config, "gh", ["github.com", @other_host])

    account = fn host ->
      %{"state" => "success", "active" => true, "host" => host, "login" => "somebody-else"}
    end

    context = World.fake_cli(context, ["gh"])
    # By its path, so the scan (`discover/1`) leaves it in place.
    World.put_app_env(:gh_command, Path.join(context.cli.bin, "gh"))

    World.cli_rules(context, [
      %{"args" => ["--version"], "stdout" => "gh version 2.106.0"},
      %{
        "args" => ["auth status", @other_host],
        "stdout" => %{"hosts" => %{@other_host => [account.(@other_host)]}}
      },
      %{
        "args" => ["auth status"],
        "stdout" => %{"hosts" => %{"github.com" => [account.("github.com")]}}
      }
    ])
  end

  # What went to github.com: any call of gh's but its version, unless it is kept on
  # another host.
  defp gh_logins(context) do
    for %{"cmd" => "gh", "args" => args} = call <- World.cli_calls(context),
        args != ["--version"],
        call["ghHost"] != @other_host,
        @other_host not in args,
        do: args
  end

  defp bitbucket_logins(context), do: FakeHttp.requests(context.bitbucket_log)

  step "the MC talks to Bitbucket", context do
    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => "bitbucket",
        "repository" => "acme/shop"
      })

    Map.put(context, :talk, reply)
  end

  step "it fails with an error naming the secret provider {string}",
       %{args: [label]} = context do
    assert {:error, _error, _detail} = context.talk
    assert inspect(context.talk) =~ ~s(secret provider \\"#{label}\\")
    Map.put(context, :secret_provider, label)
  end

  step "the other login is not used", context do
    assert context.used.(context) == []
    context
  end

  step ~r/^the (?<host>GitHub|Bitbucket) status in Settings shows that error$/,
       %{args: [host]} = context do
    context = discover(context)
    auth = discovered(context, host)["auth"]
    assert auth["status"] == "unknown"
    assert auth["account"] == %{"_tag" => "None"}
    assert %{"_tag" => "Some", "value" => shown} = auth["detail"]
    assert shown =~ ~s(secret provider "#{context.secret_provider}")
    # Nor does the scan ask the host who the other login is.
    assert context.used.(context) == []
    context
  end

  step "startup and the other hosts are unaffected", context do
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    HalC2.SecretResolver.await_idle()
    token = new_token("other")
    context = save_hosts(context, %{@other_host => host_entry("github", %{"value" => token})})

    context =
      World.cli_rules(context, [
        %{
          "args" => ["repo view", "#{@other_host}/acme/shop"],
          "stdout" => %{
            "nameWithOwner" => "acme/shop",
            "url" => "https://#{@other_host}/acme/shop",
            "sshUrl" => "git@#{@other_host}:acme/shop.git"
          }
        }
      ])

    {found, context} =
      World.call!(context, "sourceControl.lookupRepository", %{
        "provider" => "github",
        "repository" => "https://#{@other_host}/acme/shop"
      })

    assert found["url"] == "https://#{@other_host}/acme/shop"

    assert [%{"ghHost" => @other_host, "ghEnterpriseToken" => ^token, "ghToken" => none}] =
             World.cli_calls(context, "repo view #{@other_host}")

    assert none in [nil, ""]
    # Still not after the restart, which starts the MC's background work again.
    assert context.used.(context) == []
    context
  end

  step "tokens are saved for {string} and {string}", %{args: hosts} = context do
    tokens = Map.new(hosts, &{&1, new_token("first")})
    entries = Map.new(tokens, fn {h, t} -> {h, host_entry("github", %{"value" => t})} end)
    context |> save_hosts(entries) |> Map.put(:tokens, tokens)
  end

  # Through the client's own settings code, which sends the host it was given.
  step "a client saves a new token for {string} alone", %{args: [host]} = context do
    token = new_token("second")
    update_hosts(context, %{host => host_entry("github", %{"value" => token})})
    assert {:ok, %{token: ^token}} = HostTokens.fetch("github", host)
    put_in(context, [:tokens, host], token)
  end

  defp update_hosts(context, hosts),
    do: update_settings(context, %{"sourceControlHosts" => hosts})

  defp update_settings(context, patch) do
    {:ok, %{"credential" => credential}} =
      HalC2.Auth.create_pairing_link(%{
        "label" => "Settings",
        "scopes" => HalC2.Auth.standard_scopes()
      })

    {:ok, access, _expires, _scopes} = HalC2.Auth.exchange(credential, %{"label" => "Settings"})
    {:ok, ticket, _} = HalC2.Auth.issue_ticket(access)
    url = "ws://127.0.0.1:#{context.mc.port}/ws?wsTicket=#{ticket}"
    args = [@settings_script, url, context.mc.environment, JSON.encode!(patch)]
    {out, status} = System.cmd("bun", args, stderr_to_stdout: true)
    assert status == 0, out
  end

  step "the token for {string} is still saved", %{args: [host]} = context do
    assert HostTokens.fetch("github", host) ==
             {:ok, %{token: context.tokens[host], email: nil}}

    context
  end

  step "removing the token for {string} leaves {string} saved too",
       %{args: [removed, kept]} = context do
    update_hosts(context, %{removed => nil})
    assert HostTokens.fetch("github", removed) == :none
    assert HostTokens.fetch("github", kept) == {:ok, %{token: context.tokens[kept], email: nil}}
    assert HostTokens.hosts("github") == [kept]
    context
  end

  # --- tokens kept in a secret provider --------------------------------------------------------

  # Bitbucket's two credentials are one saved token: with an account's email beside it, it
  # is that account's API token.
  step ~r/^the user sets the Bitbucket (?<credential>access token|API token) to the reference "(?<reference>[^"]+)"$/,
       %{args: [credential, reference]} = context do
    for name <- @bitbucket_env, do: unset_env(name)
    value = new_token("in-the-vault")
    FakeOp.hold(FakeOp.install(Mc.tmp_dir(context.mc, "op")), reference, value)

    {base, log} =
      FakeHttp.start(%{
        "/2.0/repositories/acme/shop" =>
          {200,
           %{
             "full_name" => "acme/shop",
             "links" => %{
               "html" => %{"href" => "https://bitbucket.org/acme/shop"},
               "clone" => [
                 %{"name" => "https", "href" => "https://bitbucket.org/acme/shop.git"},
                 %{"name" => "ssh", "href" => "git@bitbucket.org:acme/shop.git"}
               ]
             }
           }}
      })

    World.put_app_env(:bitbucket_cloud_api, base <> "/2.0")
    Mc.ensure(HalC2.SourceControl.HostGate)
    ref = %{"provider" => "work", "reference" => reference}
    entry = host_entry("bitbucket", %{"secret" => ref})

    {entry, authorization} =
      case credential do
        "access token" ->
          {entry, "Bearer " <> value}

        "API token" ->
          {Map.put(entry, "email", "ada@example.com"),
           "Basic " <> Base.encode64("ada@example.com:" <> value)}
      end

    context
    |> save_hosts(%{"bitbucket.org" => entry}, work("Work"))
    |> Map.merge(%{
      bitbucket_log: log,
      reference: {"bitbucket.org", entry, value},
      authorization: authorization
    })
  end

  step "the reference is saved and shown as written, not copied into the secret store",
       context do
    context = assert_reference_shown(context)
    refute_copied(context)
    context
  end

  step "the MC reads the secret through the reference when it talks to Bitbucket", context do
    {_host, %{"token" => %{"secret" => %{"reference" => reference}}}, _value} = context.reference
    assert Enum.any?(FakeOp.calls(System.get_env("FAKE_OP_DIR")), &(&1 =~ reference))

    {found, context} =
      World.call!(context, "sourceControl.lookupRepository", %{
        "provider" => "bitbucket",
        "repository" => "acme/shop"
      })

    assert found["nameWithOwner"] == "acme/shop"
    assert [_ | _] = requests = FakeHttp.requests(context.bitbucket_log)
    assert Enum.all?(requests, &(&1["authorization"] == context.authorization))
    # Having used it, the MC keeps the reference and no copy of what it read.
    refute_copied(context)
    context
  end

  # Another host's token is saved already, and the client sends the one it changes.
  step ~r/^the user points the token for "(?<host>[^"]+)" at "(?<reference>[^"]+)" in "(?<label>[^"]+)"$/,
       %{args: [host, reference, label]} = context do
    kept = new_token("other")
    context = save_hosts(context, %{@other_host => host_entry("github", %{"value" => kept})})
    value = new_token("in-the-vault")
    FakeOp.hold(context.op, reference, value)
    ref = %{"provider" => context.secret_providers[label], "reference" => reference}
    entry = host_entry("github", %{"secret" => ref})
    update_hosts(context, %{host => entry})
    HalC2.SecretResolver.await_idle()
    Map.merge(context, %{reference: {host, entry, value}, tokens: %{@other_host => kept}})
  end

  step ~r/^the MC reads the token from "(?<_label>[^"]+)" when it talks to GitHub$/, context do
    {_host, %{"token" => %{"secret" => %{"reference" => reference}}}, value} = context.reference
    assert Enum.any?(FakeOp.calls(context.op), &(&1 =~ reference))
    context = signed_in_gh(context)
    Shared.put_env("GH_TOKEN", "somebody-elses-token")
    {found, context} = look_up_shop(context, "github.com")
    assert found["nameWithOwner"] == "acme/shop"
    assert [_ | _] = calls = World.cli_calls(context, "repo view")
    assert Enum.all?(calls, &(&1["ghToken"] == value))
    context
  end

  step "the settings show the reference as written", context do
    context = assert_reference_shown(context)
    refute_copied(context)
    context
  end

  step "the token for {string} is still saved as it was", %{args: [host]} = context do
    token = context.tokens[host]
    assert HostTokens.fetch("github", host) == {:ok, %{token: token, email: nil}}
    {found, context} = look_up_shop(context, host)
    assert found["url"] == "https://#{host}/acme/shop"
    assert [%{"ghEnterpriseToken" => ^token}] = World.cli_calls(context, "repo view #{host}")
    context
  end

  defp look_up_shop(context, host) do
    context =
      World.cli_rules(context, [
        %{
          "args" => ["repo view", "acme/shop"],
          "stdout" => %{
            "nameWithOwner" => "acme/shop",
            "url" => "https://#{host}/acme/shop",
            "sshUrl" => "git@#{host}:acme/shop.git"
          }
        }
      ])

    World.call!(context, "sourceControl.lookupRepository", %{
      "provider" => "github",
      "repository" => "https://#{host}/acme/shop"
    })
  end

  # The settings file holds the host as the user wrote it, and so does what a client is sent.
  defp assert_reference_shown(context) do
    {host, entry, value} = context.reference
    assert JSON.decode!(File.read!(settings_file()))["sourceControlHosts"][host] == entry
    {read, context} = World.call!(context, "hal-c2.readSettings", %{}, "reader")
    {plain, context} = World.call!(context, "server.getSettings", %{}, "reader")

    for shown <- [read, plain] do
      assert [_ | _] = hosts = hosts_in(shown)
      assert Enum.all?(hosts, &(&1[host] == entry))
      refute inspect(shown, limit: :infinity, printable_limit: :infinity) =~ value
    end

    context
  end

  # None of the MC's own files holds what the reference stands for. The scenario's fake
  # tools, one of them the vault itself, keep theirs in `tmp`.
  defp refute_copied(context) do
    {_host, _entry, value} = context.reference
    fakes = Path.join(context.mc.home, "tmp") <> "/"

    files =
      for dir <- Enum.uniq([HalC2.Paths.data_dir(), HalC2.Paths.config_dir()]),
          file <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
          File.regular?(file) and not String.starts_with?(file, fakes),
          do: file

    assert settings_file() in files
    for file <- files, do: refute(File.read!(file) =~ value, "#{file} holds the secret")
  end

  # --- which hosts are offered ------------------------------------------------------------------

  @switches "offeredSourceControlProviders"

  # Nor is any in use: no project is on one, and no login for one is set.
  step "the user has not changed which source control hosts are offered on the environment",
       context do
    Mc.ensure(HalC2.Settings)
    for name <- @bitbucket_env, do: unset_env(name)
    assert HalC2.Settings.settings()[@switches] in [nil, %{}]
    context
  end

  step("the user opens Settings > Source control", context, do: discover(context))

  step "GitHub is switched on and every other hosting provider is switched off", context do
    switches =
      Map.new(context.discovery["sourceControlProviders"], &{&1["kind"], &1["offered"]})

    assert switches == %{
             "github" => true,
             "gitlab" => false,
             "forgejo" => false,
             "azure-devops" => false,
             "bitbucket" => false
           }

    context
  end

  # Each picker lists the hosts this answer offers, whichever client asks.
  step "Add project, New project publish and the Publish Repository dialog list only GitHub",
       context do
    assert_offered(context, ["github"])
  end

  step ~r/^the user turns (?<host>GitLab) (?<state>on|off) in Settings > Source control$/,
       %{args: [host, state]} = context do
    switch(context, host, state == "on")
  end

  step "GitLab is saved for that environment and appears in Add project and publish pickers",
       context do
    assert JSON.decode!(File.read!(settings_file()))[@switches] == %{"gitlab" => true}
    # The other environments keep their own.
    refute @switches in HalC2.Settings.Shared.document_keys()
    assert_offered(context, ["github", "gitlab"])
  end

  step "projects already added from a switched-off host keep their pull request features",
       context do
    context = gitlab_project(context, "infra")
    switch(context, "GitLab", false)
    context = assert_offered(context, ["github"])
    context = World.fake_cli(context, ["glab"])
    World.put_app_env(:glab_command, Path.join(context.cli.bin, "glab"))
    created = "2026-12-01T10:00:00Z"

    context =
      World.cli_rules(context, [
        %{"cmd" => "glab", "args" => ["api user"], "stdout" => %{"username" => "ada"}},
        %{"cmd" => "glab", "args" => ["config get token"], "stdout" => "glpat-offered\n"},
        %{
          "cmd" => "glab",
          "args" => ["api", "state=opened", "&page=1"],
          "stdout" => [
            %{
              "iid" => 7,
              "title" => "Rotate the keys",
              "state" => "opened",
              "web_url" => "https://gitlab.com/acme/infra/-/merge_requests/7",
              "author" => %{"username" => "ada"},
              "source_branch" => "rotate",
              "target_branch" => "main",
              "created_at" => created,
              "updated_at" => created
            }
          ]
        },
        %{"cmd" => "glab", "args" => ["api", "merge_requests"], "stdout" => []}
      ])

    {listed, context} = World.call!(context, "pullRequests.list", %{"state" => "open"})
    id = World.project(context, "infra").id

    assert [%{"projectId" => ^id, "number" => 7, "title" => "Rotate the keys"}] =
             listed["entries"]

    context
  end

  # The hosts' addresses lead to a repository on disk.
  step "cloning by Git URL still works for any host", context do
    context = assert_offered(context, ["github"])
    source = World.git_repo(context, "shop")
    hosted = Mc.tmp_dir(context.mc, "hosted")
    World.git!(source, ["clone", "-q", "--bare", source, Path.join(hosted, "acme/shop.git")])

    for host <- ["gitlab.com", "codeberg.org", "git.example.com"], reduce: context do
      context ->
        url = "https://#{host}/"
        ExUnit.Callbacks.on_exit(CloneGate.git_config(%{"url.#{hosted}/.insteadOf" => url}))
        into = Path.join(Mc.tmp_dir(context.mc, "cloned"), host)

        {cloned, context} =
          World.call!(context, "sourceControl.cloneRepository", %{
            "remoteUrl" => url <> "acme/shop.git",
            "destinationPath" => into
          })

        assert cloned["cwd"] == into
        assert World.git!(into, ~w(rev-parse HEAD)) == World.git!(source, ~w(rev-parse HEAD))
        context
    end
  end

  step("a project of the environment is on GitLab", context, do: gitlab_project(context, "infra"))

  step ~r/^GitLab is (?<state>offered|no longer offered) for adding and publishing projects$/,
       %{args: [state]} = context do
    offered = if state == "offered", do: ["github", "gitlab"], else: ["github"]
    assert_offered(context, offered)
  end

  defp switch(context, host, on?) do
    kind = %{"GitLab" => "gitlab"}[host]
    update_settings(context, %{@switches => %{kind => on?}})
    context
  end

  # As another client is told.
  defp assert_offered(context, kinds) do
    {found, context} = World.call!(context, "server.discoverSourceControl", %{}, "reader")

    assert for(%{"offered" => true} = p <- found["sourceControlProviders"], do: p["kind"]) ==
             kinds

    context
  end

  defp gitlab_project(context, title) do
    context = World.create_project(context, title)
    project = World.project(context, title)
    World.git!(project.root, ~w(remote add origin git@gitlab.com:acme/infra.git))
    :ok = HalC2.Projects.identify_repository(project.id)
    # Its row, where the MC reads which hosts its projects are on, is written after a moment.
    :ok = HalC2.Streams.flush_shell(project.id)
    context
  end

  step "a source control host has saved settings and a token", context do
    for name <- @bitbucket_env, do: unset_env(name)
    {base, log} = FakeHttp.start(%{"/2.0/user" => {200, %{"username" => "ada"}}})
    World.put_app_env(:bitbucket_cloud_api, base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "environment-token")
    Mc.ensure(HalC2.SourceControl.HostGate)
    token = new_token("removed")
    entry = Map.put(host_entry("bitbucket", %{"value" => token}), "email", "ada@example.com")
    context = save_hosts(context, %{"bitbucket.org" => entry})

    # The saved settings are what the host is asked with until they are removed.
    assert {:ok, _} = HalC2.SourceControl.bitbucket_request("/user")
    basic = "Basic " <> Base.encode64("ada@example.com:" <> token)
    assert [%{"authorization" => ^basic}] = FakeHttp.requests(log)
    Map.merge(context, %{bitbucket_log: log, saved: {"bitbucket.org", entry, token}})
  end

  step("the user removes that host's settings", context,
    do: save_hosts(context, %{elem(context.saved, 0) => nil})
  )

  step "the host's settings and token are gone and the host falls back to its environment or CLI sign-in",
       context do
    {host, _entry, token} = context.saved
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    refute is_map_key(settings["sourceControlHosts"] || %{}, host)
    refute File.read!(settings_file()) =~ host

    held = Path.wildcard(Path.join([HalC2.Paths.data_dir(), "secrets", "*"]), match_dot: true)
    refute Enum.any?(held, &(File.regular?(&1) and File.read!(&1) == token))

    assert {:ok, _} = HalC2.SourceControl.bitbucket_request("/user")

    assert %{"authorization" => "Bearer environment-token"} =
             List.last(FakeHttp.requests(context.bitbucket_log))

    context
  end

  @unshipped %{
    "git.sr.ht" => %{"provider" => "sourcehut", "token" => "srht-token", "refs" => %{"a" => 1}}
  }

  step "the settings file holds settings for a source control host this MC does not ship",
       context do
    Mc.ensure(HalC2.Settings)

    mc =
      Mc.restart(context.mc, fn ->
        File.mkdir_p!(Path.dirname(settings_file()))
        File.write!(settings_file(), JSON.encode!(%{"sourceControlHosts" => @unshipped}))
      end)

    %{context | mc: mc, clients: %{}}
  end

  # A setting of another kind, by a client that sends back the hosts as it read them, and
  # another host's.
  step "the MC saves other settings", context do
    {read, context} = World.call!(context, "hal-c2.readSettings")
    refute inspect(read) =~ "srht-token"

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        read
        | "settings" => Map.put(read["settings"], "enableProviderUpdateChecks", false)
      })

    save_hosts(context, %{"github.com" => host_entry("github", %{"value" => new_token("g")})})
  end

  step "that host's settings are still in the file", context do
    stored = JSON.decode!(File.read!(settings_file()))
    assert stored["enableProviderUpdateChecks"] == false
    assert Map.take(stored["sourceControlHosts"], ["git.sr.ht"]) == @unshipped
    assert is_map_key(stored["sourceControlHosts"], "github.com")
    context
  end

  # The account check's 3 seconds, shortened for the scenario; the step after the scan
  # checks the real default.
  step "Bitbucket has a saved token but its server never answers", context do
    for name <- @bitbucket_env, do: unset_env(name)

    never = fn conn ->
      receive do
        :never -> conn
      end
    end

    {base, log} = FakeHttp.start(%{"/2.0/user" => never})
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token")
    World.put_app_env(:bitbucket_probe_timeout, 300)
    Map.put(context, :bitbucket_log, log)
  end

  step "the scan finishes within {int} seconds", %{args: [seconds]} = context do
    assert context.discovery_took < seconds * 1000
    context
  end

  step "Bitbucket's sign-in is shown as unknown after {int} seconds",
       %{args: [seconds]} = context do
    assert [%{"path" => "/2.0/user"}] = FakeHttp.requests(context.bitbucket_log)
    auth = discovered(context, "Bitbucket")["auth"]
    assert auth["status"] == "unknown"
    assert %{"value" => "Bitbucket access token is configured."} = auth["detail"]
    assert context.discovery_took >= 300
    Application.delete_env(:hal_c2, :bitbucket_probe_timeout)
    assert HalC2.SourceControl.bitbucket_probe_timeout() == seconds * 1000
    context
  end

  step "the other tools are listed as usual", context do
    for label <- ["Git", "Jujutsu", "GitHub", "GitLab", "Forgejo / Gitea", "Azure DevOps"],
        do: assert(discovered(context, label)["status"])

    context
  end

  step "Bitbucket is shown as not signed in", context do
    assert discovered(context, "Bitbucket")["auth"]["status"] == "unauthenticated"
    context
  end

  # --- a tool built for another processor --------------------------------------------------

  defp intel_only(context, exe) do
    path = Path.join([Mc.tmp_dir(context.mc, "intel-#{exe}"), "usr", "local", "bin", exe])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @intel_only)
    File.chmod!(path, 0o755)
    World.put_app_env(:"#{exe}_command", path)
    path
  end

  step "the first {string} on the server's path is {string}, built only for Intel",
       %{args: [exe, _shown]} = context do
    Map.put(context, :intel_only, %{exe => intel_only(context, exe)})
  end

  step "the server is an Apple Silicon Mac that cannot run it", context do
    for {_exe, path} <- context.intel_only do
      {_, status} = System.cmd("/bin/sh", ["-c", ~s('#{path}' 2>/dev/null)])
      assert status != 0
    end

    context
  end

  step "GitHub is not available", context do
    refute discovered(context, "GitHub")["status"] == "available"
    context
  end

  defp assert_other_processor(item, path) do
    refute item["status"] == "available"
    assert item["installHint"] =~ path
    assert item["installHint"] =~ "built for another processor"
    assert item["installHint"] =~ "Remove it, or replace it"
  end

  step "its hint says {string} is built for another processor and should be removed or replaced",
       %{args: [_shown]} = context do
    assert_other_processor(discovered(context, "GitHub"), context.intel_only["gh"])
    context
  end

  step "the same holds for a {string} or {string} built for another processor",
       %{args: [git, jj]} = context do
    paths = %{git => intel_only(context, git), jj => intel_only(context, jj)}
    context = discover(context)
    assert_other_processor(discovered(context, "Git"), paths[git])
    assert_other_processor(discovered(context, "Jujutsu"), paths[jj])
    context
  end

  # --- coming back to the window -------------------------------------------------------------

  defp git(context, args), do: World.git!(context.cwd, args)

  # Someone else pushes to the remote.
  defp upstream_moves(context) do
    other = Mc.tmp_dir(context.mc, "other-#{System.unique_integer([:positive])}")
    World.git!(other, ["clone", "-q", context.bare, "."])

    World.git!(
      other,
      ~w(-c user.email=o@example.com -c user.name=O commit -q --allow-empty -m remote)
    )

    World.git!(other, ~w(push -q origin HEAD:main))
    context
  end

  defp lease(context, in_front?) do
    HalC2.BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => "client-1",
      "clientKind" => "desktop",
      "visible" => true,
      "focused" => in_front?,
      "scopes" => [%{"type" => "vcs-status", "cwd" => context.cwd}]
    })

    # Leases are cast; a call behind it sees the lease in place, and the watcher has
    # handled whatever the lease sent it once a call to it returns.
    assert HalC2.BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] ==
             if(in_front?, do: 1, else: 0)

    [{watcher, _}] = Registry.lookup(HalC2.Vcs.Registry, context.cwd)
    _ = :sys.get_state(watcher)
    context
  end

  # The default branch fell one behind at the last fetch, and the remote moved on since.
  # The client looked away while a stray file made the checkout dirty, and the file has
  # gone: the status the client last saw is stale.
  step "the default branch is clean and was behind its remote when last fetched", context do
    context = Shared.thread_in_git_project(context, "shop")

    id = World.project(context, "shop").id

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"defaultAutoPull" => true}}
    })

    context = upstream_moves(context)
    git(context, ~w(fetch -q origin))
    stray = Path.join(context.cwd, "stray.txt")
    File.write!(stray, "scratch\n")

    context = World.watch_vcs(context, context.cwd)
    assert context.vcs.local["hasWorkingTreeChanges"] == true
    context = lease(context, false)
    File.rm!(stray)
    context = upstream_moves(context)

    Map.merge(context, %{
      head_before: git(context, ~w(rev-parse HEAD)),
      tracking_before: git(context, ~w(rev-parse origin/main))
    })
  end

  step("the user comes back to the window", context, do: lease(context, true))

  step "Git does not fetch and the branch is not pulled", context do
    assert git(context, ~w(rev-parse origin/main)) == context.tracking_before
    assert git(context, ~w(rev-parse HEAD)) == context.head_before
    context
  end

  step "the branch's local status still refreshes", context do
    {event, context} =
      World.await_vcs(context, &(&1["_tag"] == "localUpdated"))

    assert event["local"]["hasWorkingTreeChanges"] == false
    context
  end

  # --- a tool that is there but cannot be used ----------------------------------------------

  # A fake tool standing in for `exe`: `body` is its shell script.
  defp fake_tool(context, exe, body) do
    path = Path.join(Mc.tmp_dir(context.mc, "tool-#{exe}"), exe)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    World.put_app_env(:"#{exe}_command", path)
    path
  end

  # Long enough for a real `git --version` on a busy machine, short enough for a scenario.
  defp hung_tool(context, exe) do
    World.put_app_env(:source_control_probe_timeout, 2_000)
    fake_tool(context, exe, "exec sleep 60\n")
  end

  # What a broken tool says can name a token from its config file.
  defp broken_tool(context, exe),
    do: fake_tool(context, exe, "echo 'bad config: token=glpat-s3cret' >&2\nexit 3\n")

  defp assert_probe_failure(item, path, what) do
    assert item["status"] == "missing"
    assert item["installHint"] =~ "`#{path} "
    assert item["installHint"] =~ what
    refute item["installHint"] =~ "Install"
    assert %{"value" => _} = item["detail"]
    refute inspect(item) =~ "s3cret"
  end

  step ~r/^(?<cli>gh|fj) is on the MC's PATH but its version probe (?<failure>.+)$/,
       %{args: [cli, failure]} = context do
    {path, what} =
      case failure do
        "exits with a non-zero status" -> {broken_tool(context, cli), "exited with status 3"}
        "times out" <> _ -> {hung_tool(context, cli), "timed out after 2000 ms"}
      end

    Map.put(context, :probe_failure, {path, what})
  end

  step ~r/^(?<host>GitHub|Forgejo \/ Gitea) reports the probe failure and the resolved executable path instead of showing install instructions$/,
       %{args: [host]} = context do
    {path, what} = context.probe_failure
    item = discovered(context, host)
    assert_probe_failure(item, path, what)
    assert item["auth"]["status"] == "unknown"
    context
  end

  step "Git or Jujutsu is on PATH but its version probe exits non-zero or times out", context do
    Map.put(context, :vcs_failures, %{
      "Git" => {broken_tool(context, "git"), "exited with status 3"},
      "Jujutsu" => {hung_tool(context, "jj"), "timed out after 2000 ms"}
    })
  end

  step("the MC discovers available source-control tools", context, do: discover(context))

  step "the status reports the probe failure without advising the user to install Git or Jujutsu",
       context do
    for {label, {path, what}} <- context.vcs_failures,
        do: assert_probe_failure(discovered(context, label), path, what)

    context
  end

  # --- a tool installed since the MC started -------------------------------------------------

  # The tool goes by a name only the scenario's folder has, so the machine's own is not found.
  step "{string} was not on PATH when the MC started", %{args: [exe]} = context do
    name = "hal-c2-test-#{exe}-#{System.unique_integer([:positive])}"
    World.put_app_env(:"#{exe}_command", name)
    Mc.ensure(HalC2.LoginShell.Refresh)
    context = discover(context)
    assert discovered(context, "GitHub")["status"] == "missing"
    Map.put(context, :installed_tool, name)
  end

  step "the user installs {string} into a directory on their login shell PATH",
       %{args: [_exe]} = context do
    dir = Mc.tmp_dir(context.mc, "login-bin")
    tool = Path.join(dir, context.installed_tool)
    File.write!(tool, "#!/bin/sh\necho 'gh version 2.80.0'\n")
    File.chmod!(tool, 0o755)

    # A login shell whose profile adds the folder: it runs what the MC asks it to.
    shell = Path.join(Mc.tmp_dir(context.mc, "login-shell"), "sh")
    File.write!(shell, "#!/bin/sh\nPATH=#{sh(dir)}:$PATH\nexport PATH\nexec /bin/sh -c \"$2\"\n")
    File.chmod!(shell, 0o755)

    Shared.put_env("SHELL", shell)
    Shared.put_env("PATH", System.get_env("PATH"))
    World.put_app_env(:login_shell, true)
    Map.put(context, :login_dir, dir)
  end

  step("the user triggers Rescan in Source Control settings", context, do: discover(context))

  step "the MC refreshes the login shell PATH and detects {string}",
       %{args: [_exe]} = context do
    assert context.login_dir in String.split(System.get_env("PATH"), ":")
    assert discovered(context, "GitHub")["status"] == "available"
    context
  end

  # --- signed in somewhere else -------------------------------------------------------------

  # Since 1.79 `glab auth status` checks its default host alone; `--all` exits non-zero
  # when any host fails.
  step "glab's default host is signed out", context do
    fake_tool(context, "glab", """
    case "$*" in
      --version) echo 'glab 1.80.0' ;;
      "auth status") echo 'x gitlab.com: not logged in' >&2; exit 1 ;;
      "auth status --all")
        echo 'x gitlab.com: not logged in' >&2
        echo '  Logged in to gitlab.example.com as tanya (/home/tanya/config.yml)' >&2
        echo '  Git operations use https protocol.' >&2
        echo '  API calls are made over https protocol.' >&2
        exit 1 ;;
    esac
    """)

    context
  end

  step("another host glab knows is signed in", context, do: context)

  step "GitLab is authenticated", context do
    auth = discovered(context, "GitLab")["auth"]
    assert auth["status"] == "authenticated"
    assert auth["account"] == %{"_tag" => "Some", "value" => "tanya"}
    assert auth["host"] == %{"_tag" => "Some", "value" => "gitlab.example.com"}
    context
  end

  # What the clients offer both on: the tool there and signed in.
  step "GitLab publish and add project are available", context do
    item = discovered(context, "GitLab")
    assert {item["status"], item["auth"]["status"]} == {"available", "authenticated"}
    context
  end

  # --- an HTTP-only Forgejo host -------------------------------------------------------------

  step "{string} is logged in to an HTTP-only Forgejo host and probing it fails with a TLS or transport error",
       %{args: [exe]} = context do
    keys = Path.join(Mc.tmp_dir(context.mc, "fj-keys"), "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{"forge.local:3000" => %{"type" => "Application", "token" => "t"}},
        "aliases" => %{}
      })
    )

    World.put_app_env(:fj_keys_paths, [keys])

    fake_tool(context, exe, """
    case "$*" in
      version) echo 'fj v0.6.0' ;;
      *) echo 'Error: error sending request for url (https://forge.local:3000/api/v1/user)' >&2; exit 1 ;;
    esac
    """)

    context
  end

  step("the MC scans Forgejo status", context, do: discover(context))

  step "the Forgejo tool status is reported as unknown rather than unauthenticated", context do
    item = discovered(context, "Forgejo / Gitea")
    assert item["executable"] == "fj"
    assert item["auth"]["status"] == "unknown"
    assert %{"value" => "Could not reach " <> _} = item["auth"]["detail"]
    context
  end
end
