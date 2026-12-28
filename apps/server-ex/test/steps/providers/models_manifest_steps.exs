defmodule HalC2.Steps.Providers.ModelsManifest.Served do
  @moduledoc false
  # Serves the file a scenario publishes its model manifest in, and notes each request
  # in `<file>.requests`.
  @behaviour Plug
  def init(path), do: path

  def call(conn, path) do
    File.write!(path <> ".requests", conn.request_path <> "\n", [:append])

    case File.read(path) do
      {:ok, body} -> Plug.Conn.send_resp(conn, 200, body)
      _ -> Plug.Conn.send_resp(conn, 404, "")
    end
  end
end

defmodule HalC2.Steps.Providers.ModelsManifest do
  @moduledoc """
  More steps for `features/providers/models.feature`: the model manifest an MC
  fetches (`HalC2.ModelManifest`, published here on a loopback server), custom model
  options, older model names, and a provider that cannot change models in a thread.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.ModelManifest
  alias HalC2.StreamState
  alias HalC2.Steps.Plugins.{Fixtures, Turns}
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @nova "claude-nova-9"
  @fetched_at 1_800_000_000_000

  # --- publishing a manifest -----------------------------------------------------------

  # What the manifest's maintainers would publish next: a new Claude model that is
  # also the default, edited after this release was cut.
  defp newer(manifest \\ ModelManifest.bundled()) do
    catalog = manifest["providers"]["claudeAgent"]
    profile = hd(catalog["models"])["profile"]

    nova =
      %{"slug" => @nova, "name" => "Claude Nova 9", "status" => "current"}
      |> then(&if(profile, do: Map.put(&1, "profile", profile), else: &1))

    catalog =
      catalog
      |> Map.update!("models", &[nova | &1])
      |> Map.put("defaults", %{"chat" => @nova})

    manifest
    |> Map.put("updatedAt", "2099-01-01T00:00:00Z")
    |> put_in(["providers", "claudeAgent"], catalog)
    |> update_in(["currentModels", "claudeAgent"], &[@nova | &1 || []])
  end

  # Publishes `body` where the MC fetches its manifest from.
  defp publish(context, body) do
    context = serve(context)
    File.write!(context.manifest_file, body)
    context
  end

  @doc "Publishes a newer catalog than this release's, for steps of other features."
  def publish_newer(context),
    do: context |> World.fake_providers() |> publish(JSON.encode!(newer()))

  defp serve(%{manifest_file: _} = context), do: context

  defp serve(context) do
    file = Path.join(context.mc.home, "published-models.json")

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__.Served, file}, port: 0, ip: :loopback},
        id: :model_manifest_server
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    World.put_app_env(:model_manifest_url, "http://127.0.0.1:#{port}/model-manifest.json")
    fresh(context) |> Map.put(:manifest_file, file)
  end

  # An MC that has read nothing yet; what a scenario leaves in memory goes with it.
  defp fresh(context) do
    ModelManifest.forget()
    ExUnit.Callbacks.on_exit(&ModelManifest.forget/0)
    context
  end

  defp refresh(context) do
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    context
  end

  defp claude_models(context) do
    {providers, context} = World.provider_list(context)
    {Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))["models"], context}
  end

  defp cached(_context),
    do: ModelManifest.cache_path() |> File.read!() |> JSON.decode!() |> Map.fetch!("manifest")

  # --- fetching ----------------------------------------------------------------------------

  step "a newer model manifest is published", context do
    context = context |> World.fake_providers() |> publish(JSON.encode!(newer()))
    {models, context} = claude_models(context)
    refute Enum.any?(models, &(&1["slug"] == @nova))
    context
  end

  step "the MC refreshes the manifest", context do
    refresh(context)
  end

  step "the MC does not fetch the newer model catalog", context do
    refute File.exists?(context.manifest_file <> ".requests")
    assert ModelManifest.current() == ModelManifest.bundled()
    context
  end

  step "models that are only in the newer catalog are not offered", context do
    {models, context} = claude_models(context)
    assert [_ | _] = models
    refute Enum.any?(models, &(&1["slug"] == @nova))
    context
  end

  step "the newer models and defaults are offered", context do
    {models, context} = claude_models(context)

    assert %{"name" => "Claude Nova 9", "isDefault" => true} =
             Enum.find(models, &(&1["slug"] == @nova))

    assert [_] = Enum.filter(models, & &1["isDefault"])

    # It is kept, so the next start uses it without the network.
    assert cached(context) == newer()
    ModelManifest.forget()
    assert ModelManifest.current() == newer()
    context
  end

  step "the MC downloads a manifest that is not valid", context do
    context = context |> World.fake_providers() |> publish(JSON.encode!(newer())) |> refresh()
    assert ModelManifest.current() == newer()

    duplicate =
      update_in(newer(), ["providers", "claudeAgent", "models"], fn [first | _] = models ->
        [first | models]
      end)

    invalid = [
      "<html>not a manifest</html>",
      JSON.encode!(Map.put(newer(), "version", 2)),
      JSON.encode!(Map.delete(newer(), "currentModels")),
      JSON.encode!(Map.put(duplicate, "updatedAt", "2099-06-01T00:00:00Z")),
      JSON.encode!(
        newer()
        |> Map.put("updatedAt", "2099-06-01T00:00:00Z")
        |> put_in(["providers", "claudeAgent", "defaults", "chat"], "claude-not-listed")
      )
    ]

    Enum.reduce(invalid, context, &(&2 |> publish(&1) |> refresh()))
  end

  step "the last usable manifest is kept", context do
    assert ModelManifest.current() == newer()
    assert cached(context) == newer()
    {models, context} = claude_models(context)
    assert %{"isDefault" => true} = Enum.find(models, &(&1["slug"] == @nova))
    context
  end

  # Takes the newer manifest in, then downloads one dated later whose Claude
  # catalog `edit` has spoiled, so only its shape can refuse it.
  defp spoiled(context, edit) do
    context = context |> World.fake_providers() |> publish(JSON.encode!(newer())) |> refresh()
    assert ModelManifest.current() == newer()

    bad = newer() |> Map.put("updatedAt", "2099-06-01T00:00:00Z") |> edit.()
    context |> publish(JSON.encode!(bad)) |> refresh()
  end

  defp gate_first(manifest, gate) do
    update_in(manifest, ["providers", "claudeAgent", "models"], fn [first | rest] ->
      [Map.put(first, "adapter", %{"claudeCode" => gate}) | rest]
    end)
  end

  step "the MC downloads a manifest whose Claude catalog has a model gated by a version that is not a semantic version",
       context do
    spoiled(context, &gate_first(&1, %{"minVersion" => "not-a-version"}))
  end

  step "the MC downloads a manifest whose Claude catalog has a model whose minimum version is not below its maximum",
       context do
    spoiled(context, &gate_first(&1, %{"minVersion" => "2.0.0", "maxVersion" => "2.0.0"}))
  end

  step "the MC downloads a manifest whose Claude catalog has a profile with a malformed effort or context window map",
       context do
    spoiled(context, fn manifest ->
      profile =
        get_in(manifest, ["providers", "claudeAgent", "models"]) |> hd() |> Map.fetch!("profile")

      update_in(manifest, ["providers", "claudeAgent", "profiles", profile], fn p ->
        Map.put(p, "adapter", %{"claudeCode" => %{"effortMap" => %{"high" => 42}}})
      end)
    end)
  end

  # The cached copy is a manifest fetched before this release was cut, naming a model
  # the release no longer carries.
  step "the MC was updated with a manifest newer than its cached copy", context do
    # At a version that can run the release's default.
    context = context |> World.fake_providers(claude_version: "2.1.354") |> fresh()
    bundled = ModelManifest.bundled()

    stale =
      bundled
      |> newer()
      |> Map.put("updatedAt", "2020-01-01T00:00:00Z")

    assert ModelManifest.valid?(stale)
    assert stale["updatedAt"] < bundled["updatedAt"]

    File.mkdir_p!(Path.dirname(ModelManifest.cache_path()))

    File.write!(
      ModelManifest.cache_path(),
      JSON.encode!(%{"fetchedAtMs" => System.system_time(:millisecond), "manifest" => stale})
    )

    context
  end

  step "the bundled manifest is used", context do
    bundled = ModelManifest.bundled()
    assert ModelManifest.current() == bundled
    {models, context} = claude_models(context)
    catalog = bundled["providers"]["claudeAgent"]
    assert [_ | _] = models
    assert Enum.map(models, & &1["slug"]) -- Enum.map(catalog["models"], & &1["slug"]) == []
    # The cached copy's default did not replace the release's.
    assert Enum.all?(models, &(&1["isDefault"] == (&1["slug"] == catalog["defaults"]["chat"])))
    context
  end

  # --- the manifest's schedule ------------------------------------------------------------

  step "the MC fetched the model manifest less than an hour ago", context do
    context |> fetched(:timer.hours(1) - 1) |> publish(JSON.encode!(newer()))
  end

  step "the MC fetched the model manifest a minute ago", context do
    context |> fetched(:timer.minutes(1)) |> publish(JSON.encode!(newer()))
  end

  # The server had none then, and has one since.
  step "the MC's last manifest download failed two minutes ago", context do
    World.put_app_env(:model_manifest_now_ms, @fetched_at)
    context = context |> World.fake_providers() |> serve() |> refresh()
    assert fetches(context) == 1
    World.put_app_env(:model_manifest_now_ms, @fetched_at + :timer.minutes(2))
    publish(context, JSON.encode!(newer()))
  end

  step "five minutes have passed since the failed download", context do
    World.put_app_env(:model_manifest_now_ms, @fetched_at + :timer.minutes(5))
    scheduled(context)
  end

  step "the MC would refresh the manifest", context do
    context =
      if context[:manifest_file],
        do: context,
        else: context |> World.fake_providers() |> publish(JSON.encode!(newer()))

    scheduled(context)
  end

  step "the user refreshes the models", context do
    context |> Map.put(:fetched_before, fetches(context)) |> refresh()
  end

  step "no download is made", context do
    assert fetches(context) == context.fetched_before
    assert ModelManifest.current() == ModelManifest.bundled()
    context
  end

  step "the manifest is downloaded again", context do
    assert fetches(context) == context.fetched_before + 1
    assert ModelManifest.current() == newer()
    {models, context} = claude_models(context)
    assert Enum.any?(models, &(&1["slug"] == @nova))
    context
  end

  # An MC with no copy of its own, then one that downloaded a newer one earlier.
  step "the bundled or last cached manifest is used", context do
    {models, context} = claude_models(context)
    assert [_ | _] = models
    refute Enum.any?(models, &(&1["slug"] == @nova))

    File.mkdir_p!(Path.dirname(ModelManifest.cache_path()))
    cache = %{"fetchedAtMs" => 0, "manifest" => newer()}
    File.write!(ModelManifest.cache_path(), JSON.encode!(cache))
    ModelManifest.forget()
    context = scheduled(context)
    assert fetches(context) == context.fetched_before
    {models, context} = claude_models(context)
    assert Enum.any?(models, &(&1["slug"] == @nova))
    context
  end

  # Connections to it are taken and never answered.
  step "the manifest server does not answer within ten seconds", context do
    context = context |> World.fake_providers() |> publish(JSON.encode!(newer())) |> refresh()
    assert ModelManifest.current() == newer()
    {providers, context} = World.provider_list(context)
    {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    World.put_app_env(:model_manifest_url, "http://127.0.0.1:#{port}/model-manifest.json")
    World.put_app_env(:model_manifest_timeout, 200)
    Map.merge(context, %{silent: silent, shown_before: said(providers)})
  end

  @doc "A manifest server that does not answer was asked, and the user is told nothing of it."
  def no_error(context) do
    {:ok, asked} = :gen_tcp.accept(context.silent, 0)
    assert {:ok, "GET /model-manifest.json" <> _} = :gen_tcp.recv(asked, 0, 0)
    {providers, context} = World.provider_list(context)
    assert said(providers) == context.shown_before
    context
  end

  defp said(providers),
    do: Map.new(providers, &{&1["instanceId"], Map.take(&1, ~w(status message models))})

  # The MC's own refresh comes round once, and is over when this returns.
  defp scheduled(context) do
    World.put_app_env(:model_refresh_ms, 900_000)
    World.put_app_env(:model_refresh_retry_ms, 900_000)

    pid =
      Process.whereis(HalC2.ModelRefresh) ||
        ExUnit.Callbacks.start_supervised!(HalC2.ModelRefresh)

    context = Map.put(context, :fetched_before, fetches(context))
    send(pid, :manifest)
    %{tasks: tasks} = :sys.get_state(pid)

    for task <- Task.Supervisor.children(tasks) do
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, :process, _, _}, 15_000
    end

    context
  end

  # --- opening the model picker ----------------------------------------------------------

  # The MC fetched the manifest at `@fetched_at` and `ago` passed since, in which
  # another one was published. Clients show what the MC pushed to them.
  defp fetched(context, ago) do
    World.put_app_env(:model_manifest_now_ms, @fetched_at)

    context =
      context
      |> World.fake_providers()
      |> publish(JSON.encode!(ModelManifest.bundled()))
      |> refresh()

    assert fetches(context) == 1
    World.put_app_env(:model_manifest_now_ms, @fetched_at + ago)
    context
  end

  defp fetches(context) do
    case File.read(context.manifest_file <> ".requests") do
      {:ok, text} -> length(String.split(text, "\n", trim: true))
      {:error, :enoent} -> 0
    end
  end

  # A picker opens over the providers the client has and asks the MC whether there are
  # newer models. Changed ones come as every change of the providers does.
  @doc "What a client does as its user opens the model picker."
  def open_picker(context) do
    {_, context} =
      if context[:config_sub],
        do: {context.providers, context},
        else: FakeAcp.open_config(context)

    refute listed(FakeAcp.find(context.providers, "claudeAgent"), @nova)

    context =
      Map.merge(context, %{fetched_before: fetches(context), asked: provider_requests(context)})

    {result, context} =
      World.call!(context, "server.refreshProviders", %{"modelCatalogOnly" => true})

    assert result == %{"providers" => []}
    context
  end

  # Whether the picker says anything of `slug`: offered, or what brings it.
  defp listed(provider, slug) do
    Enum.find(provider["models"] ++ (provider["updateRequiredModels"] || []), fn model ->
      model["slug"] == slug
    end)
  end

  defp provider_requests(context),
    do: Map.new(~w(claude codex acp), &{&1, length(World.provider_log(context, &1))})

  step "the MC fetched its model manifest more than five minutes ago", context do
    fetched(context, :timer.minutes(5) + 1)
  end

  step "the MC fetched its model manifest two minutes ago", context do
    context |> fetched(:timer.minutes(2)) |> publish(JSON.encode!(newer())) |> newer_clis()
  end

  step "a new model has been published since", context do
    publish(context, JSON.encode!(newer()))
  end

  step "provider update checks are off", context do
    context
    |> World.fake_providers()
    |> publish(JSON.encode!(newer()))
    |> World.update_settings(%{"enableProviderUpdateChecks" => false})
  end

  # The installed CLIs were replaced behind the MC's back: a probe would say so.
  defp newer_clis(context) do
    {providers, context} = World.provider_list(context)
    versions = Map.new(providers, &{&1["instanceId"], &1["version"]})
    assert %{"claudeAgent" => "2.1.0", "codex" => "0.160.0"} = versions
    for cli <- ~w(claude codex), do: cli_version(context, cli, "9.9.9")
    Map.put(context, :versions, versions)
  end

  defp cli_version(context, cli, version),
    do: File.write!(Path.join(context.fakes.dir, cli <> ".version"), version)

  step "the MC fetches the manifest again", context do
    assert fetches(context) == context.fetched_before + 1
    context
  end

  step "the MC does not fetch the manifest", context do
    assert fetches(context) == context.fetched_before
    assert ModelManifest.current() == ModelManifest.bundled()
    context
  end

  # The check is over once it answered, and reads providers before it does.
  step "no provider is probed", context do
    assert provider_requests(context) == context.asked
    {providers, context} = World.provider_list(context)
    assert Map.new(providers, &{&1["instanceId"], &1["version"]}) == context.versions
    context
  end

  # On the subscription the client has had all along.
  step "the open picker lists the new model without being reopened", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        listed(FakeAcp.find(providers, "claudeAgent"), @nova) != nil
      end)

    assert %{"name" => "Claude Nova 9", "isDefault" => true} =
             Enum.find(FakeAcp.find(providers, "claudeAgent")["models"], &(&1["slug"] == @nova))

    context
  end

  # Claude 2.1.0 from npm. npm on the MC's PATH (a fake) has had 2.2.0 since the MC last
  # asked, for which the new model needs it. `order` holds what npm and Claude were asked.
  step "the MC remembers that Claude's newest version is the one installed", context do
    context = World.fake_providers(context, claude_layout: :npm)
    order = Path.join(context.mc.home, "asked.log")
    npm = Path.join([context.mc.home, "path-bin", "npm"])
    File.mkdir_p!(Path.dirname(npm))

    File.write!(npm, """
    #!/bin/sh
    echo "npm $*" >> #{sh(order)}
    case "$*" in
      outdated*claude-code) echo '{"@anthropic-ai/claude-code":{"latest":"2.2.0"}}' ;;
      *) echo "npm error code E404" >&2 ;;
    esac
    exit 1
    """)

    File.chmod!(npm, 0o755)
    World.put_env("PATH", Path.dirname(npm) <> ":" <> System.get_env("PATH"))
    claude = File.read!(context.fakes.claude)
    asked = "#!/bin/sh\necho \"claude $1\" >> #{sh(order)}\n"
    File.write!(context.fakes.claude, String.replace_prefix(claude, "#!/bin/sh\n", asked))

    HalC2.PersistentTerm.put(
      {HalC2.ProviderUpdates, "claudeAgent"},
      {"2.1.0", System.monotonic_time(:millisecond)}
    )

    World.put_app_env(:provider_update_checks, true)
    {providers, context} = FakeAcp.open_config(context)

    assert %{"status" => "current", "currentVersion" => "2.1.0", "latestVersion" => "2.1.0"} =
             FakeAcp.find(providers, "claudeAgent")["versionAdvisory"]

    Map.put(context, :order, order)
  end

  step "opening the model picker finds a changed manifest", context do
    manifest =
      update_in(newer(), ["providers", "claudeAgent", "models"], fn [nova | rest] ->
        [Map.put(nova, "adapter", %{"claudeCode" => %{"minVersion" => "2.2.0"}}) | rest]
      end)

    context = publish(context, JSON.encode!(manifest))
    File.write!(context.order, "")
    context = open_picker(context)
    assert ModelManifest.current() == manifest
    context
  end

  step "the MC checks Claude's newest version again before probing it", context do
    asked = context.order |> File.read!() |> String.split("\n", trim: true)
    newest = Enum.find_index(asked, &(&1 =~ ~r/^npm outdated .*claude-code$/))
    probed = Enum.find_index(asked, &(&1 =~ ~r/^claude /))
    assert newest != nil and probed != nil and newest < probed, inspect(asked)
    context
  end

  # In the first list that names the model, not in one that follows.
  step "the new model and the Claude update are offered together", context do
    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        listed(FakeAcp.find(providers, "claudeAgent"), @nova) != nil
      end)

    claude = FakeAcp.find(providers, "claudeAgent")

    # Beside the catalog's own models that 2.1.0 is too old for.
    assert %{"slug" => @nova, "name" => "Claude Nova 9", "minVersion" => "2.2.0"} in claude[
             "updateRequiredModels"
           ]

    assert %{
             "status" => "behind_latest",
             "currentVersion" => "2.1.0",
             "latestVersion" => "2.2.0",
             "canUpdate" => true
           } = claude["versionAdvisory"]

    context
  end

  # --- models a newer CLI brings ----------------------------------------------------------

  @codex_nova "gpt-nova"

  step "the manifest lists a current Codex model that needs Codex {string} or newer",
       %{args: [version]} = context do
    model = %{
      "slug" => @codex_nova,
      "name" => "GPT Nova",
      "status" => "current",
      "adapter" => %{"codex" => %{"minVersion" => version}}
    }

    manifest =
      newer()
      |> put_in(["providers", "codex"], %{"profiles" => %{}, "models" => [model]})
      |> put_in(["currentModels", "codex"], [@codex_nova])

    context |> World.fake_providers() |> publish(JSON.encode!(manifest)) |> refresh()
  end

  step "the installed Codex is older and does not offer it", context do
    cli_version(context, "codex", "0.139.9")
    System.put_env("FAKE_CODEX_MODELS", JSON.encode!([%{"model" => "gpt-5.4"}]))
    World.reset_provider_caches()
    :ok = HalC2.Codex.Provider.load()
    assert Acp.provider("codex")["version"] == "0.139.9"
    context
  end

  step "the model is not offered", context do
    assert [%{"slug" => "gpt-5.4"}] = context.models
    context
  end

  # Clients say it from what the MC tells of the model, and open the settings of the
  # instance it came with. A Codex new enough has nothing to be told.
  step ~r/^the picker says to update Codex to v(?<version>[\d.]+) or newer to use it, with a way to the provider's settings$/,
       %{args: [version]} = context do
    codex = Acp.provider("codex")
    assert codex["instanceId"] == "codex"

    assert codex["updateRequiredModels"] == [
             %{"slug" => @codex_nova, "name" => "GPT Nova", "minVersion" => version}
           ]

    cli_version(context, "codex", version)
    HalC2.ProviderUpdates.reread_versions(["codex"])
    assert %{"version" => ^version} = codex = Acp.provider("codex")
    refute Map.has_key?(codex, "updateRequiredModels")
    context
  end

  # --- compatibility policies ------------------------------------------------------------

  defp policy(driver, range, status) do
    %{
      "driver" => driver,
      "halC2Range" => ">=0",
      "recommendedRange" => ">=" <> String.trim_leading(range, "<"),
      "ranges" => [%{"range" => range, "status" => status}]
    }
  end

  # OpenCode 1.20.0 and Grok 0.5.0, the "other provider".
  step "the bundled manifest has compatibility policies for OpenCode and another provider",
       context do
    for key <- [:codex_command, :claude_command],
        do: World.put_app_env(key, ["hal-c2-test-not-installed"])

    bundled =
      Map.put(ModelManifest.bundled(), "compatibility", [
        policy("opencode", "<1.14.19", "broken"),
        policy("grok", "<1.0.0", "unsupported")
      ])

    World.put_app_env(:model_manifest_bundled, bundled)

    context =
      context
      |> fresh()
      |> FakeAcp.install("opencode", %{"version" => "1.20.0"}, enabled: true)
      |> FakeAcp.install("grok", %{"version" => "0.5.0"}, enabled: true)

    # The bundled OpenCode policy has nothing against 1.20.0.
    assert %{"status" => "unknown"} = FakeAcp.probe("opencode")["compatibilityAdvisory"]
    assert %{"status" => "unsupported"} = FakeAcp.probe("grok")["compatibilityAdvisory"]
    context
  end

  step "a newer manifest changes only OpenCode's policy", context do
    fetched =
      ModelManifest.bundled()
      |> Map.put("updatedAt", "2099-01-01T00:00:00Z")
      |> Map.put("compatibility", [policy("opencode", "<2.0.0", "broken")])

    publish(context, JSON.encode!(fetched))
  end

  step "OpenCode's versions are judged by the fetched policy", context do
    {providers, context} = FakeAcp.open_config(context)

    assert %{"status" => "broken", "recommendedRange" => ">=2.0.0", "message" => message} =
             FakeAcp.find(providers, "opencode")["compatibilityAdvisory"]

    assert message =~ "Use >=2.0.0."
    context
  end

  step "the other provider keeps its bundled policy", context do
    assert %{"status" => "unsupported", "recommendedRange" => ">=1.0.0"} =
             FakeAcp.find(context.providers, "grok")["compatibilityAdvisory"]

    context
  end

  # --- custom model options ------------------------------------------------------------------

  # The editor's "copy from" writes the built-in model's options into the custom entry.
  step "the user copies the options of a built-in Claude model into {string}",
       %{args: [slug]} = context do
    context = World.fake_providers(context)
    {models, context} = claude_models(context)

    source =
      Enum.find(models, &match?([_ | _], get_in(&1, ["capabilities", "optionDescriptors"]))) ||
        flunk("no built-in Claude model has options")

    context =
      Acp.write_settings(context, fn settings ->
        update_in(
          settings,
          [
            Access.key("providers", %{}),
            Access.key("claudeAgent", %{}),
            Access.key("customModels", [])
          ],
          &(&1 ++ [%{"slug" => slug, "capabilities" => source["capabilities"]}])
        )
      end)

    Map.put(context, :copied_from, source)
  end

  step "{string} offers the same options", %{args: [slug]} = context do
    {models, context} = claude_models(context)
    custom = Enum.find(models, &(&1["slug"] == slug)) || flunk("#{slug} is not offered")
    assert %{"isCustom" => true} = custom
    assert custom["capabilities"] == context.copied_from["capabilities"]
    refute context.copied_from["isCustom"]
    context
  end

  # --- the new-model mark ------------------------------------------------------------------

  @day 24 * 60 * 60 * 1000
  @now 1_800_000_000_000

  step "{string} was released {word} days ago in the model manifest",
       %{args: [slug, days]} = context do
    ago = %{"six" => 6, "eight" => 8}[days] || flunk("no such age: #{days}")
    released = DateTime.from_unix!(@now - ago * @day, :millisecond) |> DateTime.to_iso8601()
    publish_model(context, slug, %{"releasedAt" => released})
  end

  step "{string} has no release date in the model manifest", %{args: [slug]} = context do
    publish_model(context, slug, %{})
  end

  # The manifest lists `slug` among Claude's current models, with `fields`.
  defp publish_model(context, slug, fields) do
    World.put_app_env(:model_manifest_now_ms, @now)
    model = Map.merge(%{"slug" => slug, "name" => "GPT-6", "status" => "current"}, fields)
    manifest = newer()

    manifest =
      update_in(manifest, ["providers", "claudeAgent", "models"], &[model | &1])
      |> update_in(["currentModels", "claudeAgent"], &[slug | &1])

    context = context |> World.fake_providers() |> publish(JSON.encode!(manifest)) |> refresh()
    Map.put(context, :new_slug, slug)
  end

  step "the user looks through the manifest's models", context do
    {models, context} = claude_models(context)
    Map.put(context, :models, models)
  end

  step "{string} is marked as new", %{args: [slug]} = context do
    assert Enum.find(context.models, &(&1["slug"] == slug))["badge"] == "new"
    context
  end

  step "{string} is not marked as new", %{args: [slug]} = context do
    model = Enum.find(context.models, &(&1["slug"] == slug)) || flunk("#{slug} is not offered")
    refute Map.has_key?(model, "badge")
    context
  end

  # --- older model names -------------------------------------------------------------------

  @alias "gpt-5-codex"

  step "a thread saved with an older alias of a Codex model", context do
    System.put_env(
      "FAKE_CODEX_MODELS",
      JSON.encode!([
        %{"model" => "gpt-6-luna", "displayName" => "GPT-6 Luna", "isDefault" => true},
        %{"model" => "gpt-5.4", "displayName" => "GPT-5.4"}
      ])
    )

    context = World.fake_providers(context)
    HalC2.Codex.Provider.load()

    context
    |> World.create_thread("Old", nil, %{
      "modelSelection" => %{"instanceId" => "codex", "model" => @alias}
    })
    |> Map.put(:current_thread, "Old")
  end

  # A client names a thread's model from its provider's list, by id or alias
  # (`ComposerModel`), and the thread's next turn runs on the model it names today.
  step "the thread shows the current name of that model", context do
    assert %{"instanceId" => "codex", "model" => @alias} =
             World.thread(context, "Old")["modelSelection"]

    models = FakeAcp.find(context.providers, "codex")["models"]
    refute Enum.any?(models, &(&1["slug"] == @alias))

    assert %{"slug" => "gpt-5.4", "name" => "GPT-5.4"} =
             Enum.find(models, &(@alias in (&1["aliases"] || [])))

    context = World.post_message(context, "Old", "hello")
    World.await_value(context, "Old", &(StreamState.list(&1, "run") != []))
    World.await_idle(context, "Old")

    start =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))

    assert get_in(start, ["in", "params", "model"]) == "gpt-5.4"
    context
  end

  # --- a provider that keeps its model for the life of a thread -------------------------------

  step "a provider that cannot change models inside a thread", context do
    capabilities = HalC2.Plugins.ProviderAdapter.capabilities() -- [:model_switching]

    context =
      context
      |> Turns.providers()
      |> Fixtures.install("acme", Fixtures.provider("acme", capabilities: capabilities))
      |> Fixtures.enable("acme")

    {thread_id, context} =
      Turns.send_first(context, "acme", "hello", %{
        "modelSelection" => %{"instanceId" => "acme", "model" => "acme-1"}
      })

    [_] = Turns.await_runs(thread_id, ["completed"])
    Map.put(context, :thread_id, thread_id)
  end

  step "the user picks another model in an existing thread", context do
    command =
      context.thread_id
      |> Turns.message("m2", "try the other model")
      |> Map.put("modelSelection", %{"instanceId" => "acme", "model" => "acme-2"})

    {reply, context} = World.dispatch(context, command)
    Map.put(context, :reply, reply)
  end

  step "the user is offered to start a new thread with that model", context do
    assert {:error, message, _} = context.reply

    assert message ==
             "Acme cannot change the model of a running session. Start a new thread to use acme-2."

    # The provider says so up front, which is what a client offers the new thread on.
    assert %{"requiresNewThreadForModelChange" => true} =
             FakeAcp.find(HalC2.Environment.providers(), "acme")

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.thread_id))
    assert [%{"status" => "completed"}] = StreamState.list(state, "run")

    assert %{"model" => "acme-1"} =
             StreamState.get(state, "thread")[context.thread_id]["modelSelection"]

    context
  end

  # --- the manifest's default and families (Codex) -------------------------------------

  # "model-a" and "model-b" stand for two of Codex's models; the first is one other
  # names point at (`HalC2.Codex.Provider`'s aliases).
  @model_a "gpt-5.4"
  @model_b "gpt-6-astra"
  @dated @model_b <> "-2026-09-01"

  step "a provider reports {string} as its default", %{args: ["model-a"]} = context do
    codex_lists(context, [{@model_a, %{"isDefault" => true}}, {@model_b, %{}}])
  end

  step "the manifest names {string} as that provider's default", %{args: ["model-b"]} = context do
    codex_default(context, @model_b)
  end

  step "the manifest names a default that the provider does not list", context do
    codex_default(context, "gpt-9-unlisted")
  end

  step "the MC has read the provider's model list", context do
    read_codex(context)
  end

  step "{string} stays the default", %{args: ["model-a"]} = context do
    assert codex_defaults(context) == [@model_a]
    context
  end

  step "the names that pointed at {string} as the default now point at {string}",
       %{args: ["model-a", "model-b"]} = context do
    assert by_slug(context, @model_a)["aliases"] == []
    assert by_slug(context, @model_b)["aliases"] == ["5.4", "gpt-5-codex"]
    context
  end

  step "the manifest lists {string} as a current Codex model", %{args: [slug]} = context do
    context = World.fake_providers(context)
    assert slug in ModelManifest.current()["currentModels"]["codex"]
    context
  end

  # Codex offers an upgrade from it, which alone would list it as legacy.
  step "Codex reports a dated variant of {string}", %{args: [@model_b]} = context do
    codex_lists(context, [{@dated, %{"upgrade" => "gpt-9"}}, {@model_a, %{"upgrade" => "gpt-9"}}])
  end

  step "the variant is not labelled legacy", context do
    assert by_slug(context, @dated)["isLegacy"] == false
    # The manifest says nothing of this one, so Codex's offer stands.
    assert by_slug(context, @model_a)["isLegacy"] == true
    context
  end

  # Beside a model of Codex's own that an upgrade is offered from, so is legacy.
  step "the user added a custom model that the manifest does not list", context do
    context = codex_lists(context, [{@model_b, %{}}, {@model_a, %{"upgrade" => "gpt-9"}}])
    refute "my-model" in ModelManifest.current()["currentModels"]["codex"]
    refute "my-model" in ModelManifest.current()["currentModels"]["claudeAgent"]
    custom = %{"customModels" => ["my-model"]}

    World.update_settings(context, %{"providers" => %{"codex" => custom, "claudeAgent" => custom}})
  end

  step "the custom model is not labelled legacy", context do
    {claude, context} = claude_models(context)

    for models <- [context.models, claude] do
      assert Enum.any?(models, & &1["isLegacy"])
      assert %{"isCustom" => true} = custom = Enum.find(models, &(&1["slug"] == "my-model"))
      refute custom["isLegacy"]
    end

    context
  end

  step "the settings for Codex are saved with the custom model {string} named {string}",
       %{args: [slug, name]} = context do
    context = codex_lists(context, [{slug, %{"displayName" => "GPT-5.5"}}, {@model_b, %{}}])
    context = read_codex(context)
    assert by_slug(context, slug)["name"] == "GPT-5.5"
    custom = [%{"slug" => slug, "name" => name}]

    context
    |> Map.put(:own, by_slug(context, slug))
    |> World.update_settings(%{"providers" => %{"codex" => %{"customModels" => custom}}})
  end

  step "Codex's models list {string} once, still built in, named {string}",
       %{args: [slug, name]} = context do
    {providers, context} = World.provider_list(context)
    models = FakeAcp.find(providers, "codex")["models"]

    assert [%{"name" => ^name, "isCustom" => false} = model] =
             Enum.filter(models, &(&1["slug"] == slug))

    # Everything else about it is still Codex's own.
    assert Map.drop(model, ["name", "shortName"]) == Map.drop(context.own, ["name", "shortName"])
    Map.put(context, :renamed, model)
  end

  # Clients show the short name the MC sends, else the model's name.
  step "no client shows its old short name", context do
    refute Map.has_key?(context.renamed, "shortName")
    context
  end

  # --- the bundled Claude catalog ------------------------------------------------------

  step "the current models are {string}, {string}, {string} and {string}",
       %{args: names} = context do
    current = for m <- context.models, m["isLegacy"] == false, do: m["name"]
    assert Enum.sort(current) == names |> Enum.map(&("Claude " <> &1)) |> Enum.sort()
    context
  end

  step ~r/^(?<names>"[^"]+"(?:, "[^"]+")*(?: and "[^"]+")?) (?:is|are) listed as legacy$/,
       %{args: [names]} = context do
    for name <- quoted(names), do: assert(%{"isLegacy" => true} = by_name(context, name))
    context
  end

  step ~r/^the alias(?:es)? (?<aliases>.+) picks? (?<names>.+)$/,
       %{args: [aliases, names]} = context do
    for {short, name} <- Enum.zip_with([quoted(aliases), quoted(names)], &List.to_tuple/1) do
      %{"slug" => slug, "aliases" => own} = by_name(context, name)
      # In the picker's search, and for a thread saved on the short name.
      assert short in own
      assert model_launched(short) == slug
    end

    context
  end

  step ~r/^"(?<name>[^"]+)" is listed among the current models with the effort options and 1M context of (?<other>.+)$/,
       %{args: [name, other]} = context do
    model = by_name(context, name)
    assert model["isLegacy"] == false

    other = by_name(context, other)
    assert %{"options" => [_, _ | _]} = effort = option(model, "effort")
    assert effort == option(other, "effort")

    # Its one window, so there is no option for it.
    for %{"slug" => slug} = model <- [model, other] do
      assert option(model, "contextWindow") == nil
      assert HalC2.Claude.Provider.launch(slug, %{}).context_window == 1_000_000
    end

    context
  end

  step ~r/^the installed Claude is version (?<version>[\d.]+) or newer$/,
       %{args: [version]} = context do
    World.fake_providers(context, claude_version: version)
  end

  step ~r/^the user opens the options for "(?<name>[^"]+)"$/, %{args: [name]} = context do
    {providers, context} = World.provider_list(context)
    context = Map.put(context, :models, FakeAcp.find(providers, "claudeAgent")["models"])
    Map.put(context, :model, by_name(context, name))
  end

  # First is the one a thread starts at: the manifest lists the levels from low to high.
  step ~r/^the user can choose (?<choices>.+), with (?<first>\w+) first$/,
       %{args: [choices, first]} = context do
    options = option(context.model, "effort")["options"]
    offered = Enum.map(options, &String.downcase(&1["label"]))
    assert Enum.sort(offered) == choices |> String.split(~r/, | or /) |> Enum.sort()
    assert [%{"id" => ^first}] = Enum.filter(options, & &1["isDefault"])
    assert HalC2.Claude.Provider.launch(context.model["slug"], %{}).effort == first
    context
  end

  step "there is no fast mode", context do
    assert option(context.model, "fastMode") == nil
    context
  end

  step "the user has not chosen a default Claude model", context do
    context = World.fake_providers(context, claude_version: "2.1.354")
    assert HalC2.Settings.settings()["defaultModelSelection"] == nil
    context
  end

  # Claude is the one agent that is on, and the create names no model.
  step "the user starts a new thread on Claude", context do
    {providers, context} = World.provider_list(context)

    others =
      for %{"instanceId" => id} <- providers, id != "claudeAgent", into: %{} do
        {id, %{"enabled" => false}}
      end

    # The scenario's settings server starts after the shell, which watches it from its own
    # start in an MC.
    :ok = HalC2.Settings.watch(Process.whereis(HalC2.Shell))
    context = World.update_settings(context, %{"providerInstances" => others})

    # What the project's row says a new thread starts on, as a client drafting one reads it.
    World.await_row(World.project(context).id, fn row ->
      get_in(row, ["newThreadModelSelection", "instanceId"]) == "claudeAgent"
    end)

    context
    |> World.create_thread("On Claude", nil, %{"modelSelection" => nil})
    |> Map.put(:providers, providers)
  end

  step "the new Claude thread runs on {string}", %{args: [name]} = context do
    models = FakeAcp.find(context.providers, "claudeAgent")["models"]
    %{"slug" => slug} = by_name(%{models: models}, name)

    assert %{"instanceId" => "claudeAgent", "model" => ^slug} =
             World.thread(context, "On Claude")["modelSelection"]

    assert model_launched(slug) == slug
    context
  end

  defp quoted(text),
    do: ~r/"([^"]+)"/ |> Regex.scan(text, capture: :all_but_first) |> Enum.concat()

  # The catalog's names carry the maker's: "Claude Opus 5.6".
  defp by_name(context, name) do
    Enum.find(context.models, &(&1["name"] == "Claude " <> name)) ||
      flunk("#{name} is not offered")
  end

  defp option(model, id),
    do: Enum.find(model["capabilities"]["optionDescriptors"], &(&1["id"] == id))

  # The model Claude Code is started on, without its context window's suffix.
  defp model_launched(slug),
    do: String.replace_suffix(HalC2.Claude.Provider.launch(slug, %{}).model, "[1m]", "")

  defp codex_lists(context, models) do
    context = World.fake_providers(context)

    listed =
      for {slug, more} <- models,
          do: Map.merge(%{"id" => slug, "model" => slug, "displayName" => slug}, more)

    World.put_os_env("FAKE_CODEX_MODELS", JSON.encode!(listed))
    Map.put(context, :manifest_codex, true)
  end

  defp codex_default(context, slug) do
    manifest =
      ModelManifest.bundled()
      |> Map.put("updatedAt", "2099-01-01T00:00:00Z")
      |> put_in(["providers", "codex"], %{
        "defaults" => %{"chat" => slug},
        "profiles" => %{},
        "models" => [%{"slug" => slug, "name" => slug, "status" => "current"}]
      })

    context = context |> publish(JSON.encode!(manifest)) |> refresh()
    assert ModelManifest.catalog("codex")["defaults"]["chat"] == slug
    context
  end

  defp read_codex(context) do
    HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    Map.put(context, :models, codex["models"])
  end

  defp by_slug(context, slug), do: Enum.find(context.models, &(&1["slug"] == slug))

  defp codex_defaults(context),
    do: for(%{"isDefault" => true, "slug" => slug} <- context.models, do: slug)
end
