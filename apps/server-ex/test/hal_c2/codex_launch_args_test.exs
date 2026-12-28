defmodule HalC2.CodexLaunchArgsTest do
  # #3919: `codex app-server` refuses `--oss`, `--local-provider` and `--profile`.
  use ExUnit.Case, async: false

  alias HalC2.Codex.{LaunchArgs, Provider}
  alias HalC2.Settings

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  defp args(home, text),
    do: LaunchArgs.app_server(OptionParser.split(text), fn -> {:ok, home} end)

  defp profile!(home, name, text), do: File.write!(Path.join(home, "#{name}.config.toml"), text)
  defp config!(home, text), do: File.write!(Path.join(home, "config.toml"), text)

  # The overrides of `-c`, in order, once every other argument is as it was.
  defp added(home, text, kept \\ []) do
    assert {:ok, args} = args(home, text)
    {before, added} = Enum.split(args, length(kept))
    assert before == kept
    for ["-c", override] <- Enum.chunk_every(added, 2), do: override
  end

  describe "arguments that ask for none of the three" do
    test "are the same, and no home is read" do
      home = fn -> flunk("asked for the home") end

      for text <- [
            "",
            "--strict-config -c model_provider=mine --listen stdio://",
            # Values of other options that look like one of them.
            "-c --oss",
            "--config --profile",
            "--enable --local-provider",
            "--log-dir -p",
            "-c=profile=work",
            # Not Codex's to read as options.
            "-- --oss --profile work"
          ] do
        args = OptionParser.split(text)
        assert LaunchArgs.app_server(args, home) == {:ok, args}
      end
    end
  end

  describe "--oss and --local-provider" do
    test "become the provider, its model and its shown reasoning", %{tmp_dir: home} do
      ollama = [
        ~s(model_provider="ollama"),
        ~s(model="gpt-oss:20b"),
        "show_raw_agent_reasoning=true"
      ]

      for text <- [
            "--oss --local-provider ollama",
            "--oss --local-provider=ollama",
            "--local-provider ollama --oss",
            "--local-provider ollama"
          ],
          do: assert(added(home, text) == ollama)

      assert [~s(model_provider="lmstudio"), ~s(model="openai/gpt-oss-20b") | _] =
               added(home, "--oss --local-provider lmstudio")

      # Codex says itself that it does not know this one.
      assert [~s(model_provider="other"), "show_raw_agent_reasoning=true"] =
               added(home, "--oss --local-provider other")
    end

    test "--oss alone follows Codex's own choice", %{tmp_dir: home} do
      config!(home, ~s(oss_provider = "lmstudio"\n))
      assert [~s(model_provider="lmstudio") | _] = added(home, "--oss")

      profile!(home, "work", ~s(oss_provider = "ollama"\n))
      assert ~s(model_provider="ollama") in added(home, "--oss --profile work")

      kept = ["-c", "oss_provider=lmstudio"]

      assert ~s(model_provider="lmstudio") in added(
               home,
               "-c oss_provider=lmstudio --oss --profile work",
               kept
             )
    end

    test "come after the user's own overrides, as they win in Codex", %{tmp_dir: home} do
      kept = [
        "-c",
        "model_provider=mine",
        "-c",
        "show_raw_agent_reasoning=false",
        "--strict-config"
      ]

      assert added(
               home,
               "-c model_provider=mine --oss -c show_raw_agent_reasoning=false " <>
                 "--local-provider ollama --strict-config",
               kept
             ) == [~s(model_provider="ollama"), ~s(model="gpt-oss:20b")]
    end

    test "--oss with no provider anywhere is an error that says what to add", %{tmp_dir: home} do
      assert {:error, why} = args(home, "--oss")
      assert why =~ "`--oss`"
      assert why =~ "--local-provider ollama"
      assert why =~ Path.join(home, "config.toml")
    end
  end

  describe "--profile" do
    test "becomes what its file sets, however it is spelled", %{tmp_dir: home} do
      profile!(home, "work", """
      model = "acme-1"
      model_provider = "acme"
      model_instructions_file = "notes.md"
      [model_providers.acme]
      base_url = "http://127.0.0.1:1/v1"
      env_key = "ACME_KEY"
      """)

      expected = [
        ~s(model="acme-1"),
        ~s(model_instructions_file="#{home}/notes.md"),
        ~s(model_provider="acme"),
        ~s(model_providers.acme.base_url="http://127.0.0.1:1/v1"),
        ~s(model_providers.acme.env_key="ACME_KEY")
      ]

      for text <- ["--profile work", "--profile=work", "-p work", "-p=work", "-pwork"],
          do: assert(added(home, text) == expected)

      # Before the `--` that ends the options.
      assert {:ok, args} = args(home, "-p work -- x")
      assert Enum.take(args, -2) == ["--", "x"]
      assert length(args) == 2 * length(expected) + 2
    end

    test "gives way to the user's own overrides, key by key", %{tmp_dir: home} do
      profile!(home, "work", """
      model_provider = "acme"
      [features]
      a = true
      b = true
      c = true
      [mcp_servers."do.cs"]
      command = "docs"
      """)

      kept =
        ~w(-c model_provider=mine --disable a -cfeatures.b=false) ++
          ["-c", "mcp_servers.other={command='x'}"]

      # A name with a dot is no override's key, so its table goes whole, with the user's.
      assert added(
               home,
               "-p work -c model_provider=mine --disable a -cfeatures.b=false " <>
                 ~s(-c "mcp_servers.other={command='x'}"),
               kept
             ) == [
               "features.c=true",
               ~S(mcp_servers={"do.cs"={command="docs"}, other={command="x"}})
             ]
    end

    test "is found in config.toml's own table when it has no file", %{tmp_dir: home} do
      config!(home, "[profiles.work]\nmodel_provider = \"acme\"\n")
      assert added(home, "--profile work") == [~s(model_provider="acme")]
    end

    test "that Codex does not have, or that cannot be read, is an error naming it",
         %{tmp_dir: home} do
      assert {:error, why} = args(home, "--profile gone")
      assert why =~ "`--profile gone`"
      assert why =~ "create #{home}/gone.config.toml"

      profile!(home, "bad", "model = \"a\"\nmodel_provider =\n")
      assert {:error, why} = args(home, "-p bad")
      assert why =~ "`-p bad`"
      assert why =~ "bad.config.toml is not valid TOML at line 2"

      assert {:error, why} = args(home, "--profile ../work")
      assert why =~ "`--profile ../work` is no profile name"
    end

    # Every setting of Codex's (0.180.0) that can hold a credential, and names a later one may have.
    test "that holds a key is an error: arguments show in the process list", %{tmp_dir: home} do
      for {setting, path} <- [
            {~s([model_providers.acme]\nexperimental_bearer_token = "sk-hidden"),
             "model_providers.acme.experimental_bearer_token"},
            {~s([model_providers.acme.http_headers]\nX-Team = "sk-hidden"),
             "model_providers.acme.http_headers"},
            {~s([model_providers.acme.query_params]\nkey = "sk-hidden"),
             "model_providers.acme.query_params.key"},
            {~s([model_providers.acme]\nbase_url = "https://me:sk-hidden@acme.test/v1"),
             "model_providers.acme.base_url"},
            {~s([model_providers.acme]\nbase_url = "https://sk-hidden@acme.test/v1"),
             "model_providers.acme.base_url"},
            {~s([mcp_servers.docs]\nenv = { KEY = "sk-hidden" }), "mcp_servers.docs.env"},
            {~s([mcp_servers.docs.http_headers]\nKey = "sk-hidden"),
             "mcp_servers.docs.http_headers"},
            {~s([mcp_servers.docs]\nbearer_token = "sk-hidden"), "mcp_servers.docs.bearer_token"},
            {~s([mcp_servers.docs.oauth]\nclient_id = "a"\nclient_secret = "sk-hidden"),
             "mcp_servers.docs.oauth.client_secret"},
            {~s([mcp_servers.docs]\nurl = "https://docs.test/mcp?docsApiKey=sk-hidden"),
             "mcp_servers.docs.url"},
            {~s([mcp_enterprise_managed_auth.idp]\nclient_secret = "sk-hidden"),
             "mcp_enterprise_managed_auth.idp.client_secret"},
            {~s([features.multi_agent_v2.message_board_remote]\nbearer_token = "sk-hidden"),
             "features.multi_agent_v2.message_board_remote.bearer_token"},
            {~s([features.network_proxy]\nproxy_url = "http://me:sk-hidden@127.0.0.1:1"),
             "features.network_proxy.proxy_url"},
            {~s([shell_environment_policy.set]\nA = "sk-hidden"), "shell_environment_policy.set"},
            {~s([otel.trace_exporter.otlp-http.headers]\nx-team = "sk-hidden"),
             "otel.trace_exporter.otlp-http.headers"},
            # In a list of tables.
            {~s([[hooks.Stop]]\n[[hooks.Stop.hooks]]\ntype = "mcp"\ninput = { api_key = "sk-hidden" }),
             "hooks.Stop.hooks.input.api_key"},
            {~s(later = [1, { a = [{ "Pass-Word" = "", passphrase = "sk-hidden" }] }]),
             "later.a.passphrase"},
            # Codex has none of these yet.
            {~s(openai_api_key = "sk-hidden"), "openai_api_key"},
            {~s([later]\nprivateKey = "sk-hidden"), "later.privateKey"},
            {~s([later]\nauth-tokens = ["", "sk-hidden"]), "later.auth-tokens"},
            {~s([later]\ndbPassword = """\nsk-hidden"""), "later.dbPassword"}
          ] do
        profile!(home, "work", setting)
        assert {:error, why} = args(home, "--profile work"), "#{path} was let through"
        assert why =~ "`--profile work`"
        assert why =~ " sets #{path}, which"
        refute why =~ "sk-hidden"
      end
    end

    test "that only says where a key is, or has none, is followed", %{tmp_dir: home} do
      for setting <- [
            ~s(model_auto_compact_token_limit = 1000),
            ~s(tool_output_token_limit = 1000),
            ~s(mcp_oauth_credentials_store = "file"),
            ~s(features.multi_agent_v2.message_board_remote.bearer_token_env_var = "A_KEY"),
            ~s(features.network_proxy.credentials.acme.env = ["ACME_TOKEN"]),
            ~s(features.network_proxy.credentials.acme.header = "Authorization"),
            ~s(features.network_proxy.proxy_url = "http://127.0.0.1:1"),
            ~s(mcp_servers.docs.bearer_token_env_var = "DOCS_TOKEN"),
            ~s(mcp_servers.docs.env = {}),
            ~s(mcp_servers.docs.env_vars = ["DOCS_TOKEN"]),
            ~s(mcp_servers.docs.env_http_headers.Authorization = "DOCS_TOKEN"),
            ~s(mcp_servers.docs.http_headers_helper = "docs-headers"),
            ~s(mcp_servers.docs.url = "https://docs.test/mcp?project=a"),
            ~s(later.repository = "ssh://git@docs.test/mcp.git"),
            ~s(model_providers.acme.env_key = "ACME_KEY"),
            ~s(model_providers.acme.credential_file = "/home/me/acme.json"),
            ~s(model_providers.acme.query_params.api-version = "2026-01-01"),
            ~s(otel.exporter.otlp-http.tls.client-private-key = "/home/me/key.pem"),
            ~s(later.token = 5)
          ] do
        profile!(home, "work", setting)
        [name, _] = String.split(setting, " = ", parts: 2)

        assert {:ok, ["-c", override]} = args(home, "--profile work")
        assert String.starts_with?(override, name <> "=")
      end
    end
  end

  test "one without a name, or given twice, is an error naming it", %{tmp_dir: home} do
    for text <- ["--profile", "--profile --strict-config", "--profile="] do
      assert {:error, why} = args(home, text)
      assert why == "the launch argument `--profile` needs a name after it"
    end

    assert {:error, why} = args(home, "--local-provider ollama --local-provider=lmstudio")
    assert why =~ "`--local-provider` is given more than once"
  end

  test "overrides are read as Codex reads them" do
    args =
      ~w(--enable a -c model=gpt-5 -c=model_provider="acme" -cx.y=1 --config=x.z=[1] --disable b) ++
        ["-c", "x = {w = true}", "-c", "none", "--log-dir", "-c", "--", "-c", "after=1"]

    assert LaunchArgs.overrides(args) == %{
             "features" => %{"a" => true, "b" => false},
             "model" => "gpt-5",
             "model_provider" => "acme",
             "x" => %{"w" => true}
           }
  end

  describe "the app-servers of an instance" do
    setup %{tmp_dir: dir} do
      home = Path.join(dir, "codex-home")
      File.mkdir_p!(home)
      trace = Path.join(dir, "codex.log")
      before = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, Path.join(dir, "mc"))
      Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
      System.put_env("FAKE_CODEX_TRACE", trace)
      start_supervised!(Settings)

      on_exit(fn ->
        System.delete_env("FAKE_CODEX_TRACE")
        Application.delete_env(:hal_c2, :codex_command)
        Provider.record_models("codex", nil)
        Provider.record_check("codex", nil)

        if before,
          do: Application.put_env(:hal_c2, :home, before),
          else: Application.delete_env(:hal_c2, :home)
      end)

      %{home: home, trace: trace}
    end

    defp launch!(home, args) do
      {:ok, _} =
        Settings.update(
          &Map.put(&1, "providers", %{"codex" => %{"homePath" => home, "launchArgs" => args}})
        )
    end

    defp argvs(trace) do
      for line <- trace |> File.read!() |> String.split("\n", trim: true),
          %{"argv" => argv} <- [JSON.decode!(line)],
          do: argv
    end

    test "read the profile of the instance's home, or of the one Codex starts with",
         %{home: home, tmp_dir: dir} do
      launch!(home, "--profile work")
      profile!(home, "work", ~s(model_provider = "acme"\n))
      assert Provider.app_server_args("codex") == {:ok, ["-c", ~s(model_provider="acme")]}
      # `codex exec` has the argument itself.
      assert Provider.launch_args("codex") == {:ok, ["--profile", "work"]}

      other = Path.join(dir, "project-home")
      File.mkdir_p!(other)
      profile!(other, "work", ~s(model_provider = "project"\n))

      assert Provider.app_server_args("codex", nil, [{"CODEX_HOME", other}]) ==
               {:ok, ["-c", ~s(model_provider="project")]}
    end

    test "say which endpoint its turns go to", %{home: home} do
      endpoint = fn args, env ->
        environment = for {name, value} <- env, do: %{"name" => name, "value" => value}

        {:ok, _} =
          Settings.update(
            &Map.put(&1, "providerInstances", %{
              "codex" => %{
                "driver" => "codex",
                "environment" => environment,
                "config" => %{"homePath" => home, "launchArgs" => args}
              }
            })
          )

        Provider.custom_base_url("codex")
      end

      hub = "-c model_provider=hub -c model_providers.hub.base_url=http://127.0.0.1:8317/v1/"
      openai = %{"OPENAI_BASE_URL" => " https://proxy.test/api/ "}

      assert endpoint.("", %{}) == nil
      assert endpoint.(hub, %{}) == "http://127.0.0.1:8317"
      # The variable is OpenAI's own provider's alone, and goes before its setting.
      assert endpoint.(hub, openai) == "http://127.0.0.1:8317"
      assert endpoint.("-c openai_base_url=https://other.test/v1", %{}) == "https://other.test"

      assert endpoint.("-c openai_base_url=https://other.test/v1", openai) ==
               "https://proxy.test/api"

      assert endpoint.("-c model_provider=unknown", openai) == nil
    end

    # Codex reads a relative `CODEX_HOME` against its own folder, not the MC's.
    test "read a relative home in the folder Codex starts in", %{home: home, tmp_dir: dir} do
      launch!(home, "--profile work")
      project = Path.join(dir, "project")
      File.mkdir_p!(Path.join(project, "own"))
      profile!(Path.join(project, "own"), "work", ~s(model_provider = "project"\n))
      translated = {:ok, ["-c", ~s(model_provider="project")]}

      assert Provider.app_server_args("codex", project, [{"CODEX_HOME", "own"}]) == translated

      # The one it inherits from the MC, when nothing names another.
      launch!("", "--profile work")
      HalC2.Test.Env.put_system("CODEX_HOME", "own")
      assert Provider.app_server_args("codex", project) == translated
      # One taken out of its environment leaves Codex its default.
      assert {:error, why} =
               Provider.app_server_args("codex", project, [{"CODEX_HOME", false}])

      assert why =~ Path.join(HalC2.Paths.user_home(), ".codex/work.config.toml")
    end

    test "that reads a project's skills finds a relative home in that project",
         %{trace: trace, tmp_dir: dir} do
      project = Path.join(dir, "project")
      File.mkdir_p!(Path.join(project, "own"))
      profile!(Path.join(project, "own"), "work", ~s(model_provider = "project"\n))

      {:ok, _} =
        Settings.update(
          &Map.put(&1, "providerInstances", %{
            "codex" => %{
              "driver" => "codex",
              "environment" => [%{"name" => "CODEX_HOME", "value" => "own"}],
              "config" => %{"launchArgs" => "--profile work"}
            }
          })
        )

      Provider.refresh_workspace("codex", project)
      assert [argv] = argvs(trace)
      assert ["-c", ~s(model_provider="project")] == Enum.take(argv, 2)
    end

    test "that check it and read a project's skills start on the local provider",
         %{home: home, trace: trace, tmp_dir: dir} do
      launch!(home, "--oss --local-provider ollama")
      Provider.load("codex")
      Provider.refresh_workspace("codex", dir)

      assert [_, _ | _] = argvs = argvs(trace)

      for argv <- argvs do
        assert ["-c", ~s(model_provider="ollama")] == Enum.take(argv, 2)
        refute "--oss" in argv
      end
    end

    test "that cannot follow an argument are not started, and say which",
         %{home: home, trace: trace, tmp_dir: dir} do
      launch!(home, "--profile gone")
      Provider.load("codex")
      assert Provider.entry("codex")["message"] =~ "--profile gone"
      assert {:error, why} = Provider.refresh_workspace("codex", dir)
      assert why =~ "--profile gone"
      refute File.exists?(trace)
    end
  end
end
