defmodule HalC2.Steps.Plugins.PluginCatalog do
  @moduledoc "Steps for `features/plugins/plugin-catalog.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.{AcpRegistry, Fixtures, Packages}
  alias HalC2.Test.Mc.World
  alias HalC2.Test.PluginZips

  # --- searching the registry ------------------------------------------------------

  step "at most {int} matching agents are listed, best match first",
       %{args: [limit]} = context do
    assert {:ok, %{"agents" => agents}} = context.reply
    assert length(agents) == limit
    assert hd(agents)["id"] == "code"
    context
  end

  step "agents that cannot run on this platform are left out", context do
    {:ok, %{"agents" => agents}} = context.reply
    refute Enum.any?(agents, &(&1["id"] == "code-elsewhere"))
    context
  end

  # --- installing ------------------------------------------------------------------

  step "the registry lists a checksum for the agent {string}", %{args: [id]} = context do
    context = AcpRegistry.ensure(context)
    AcpRegistry.publish(context, [AcpRegistry.agent(context, id)])
  end

  step "the user adds {string} and the download does not match the checksum",
       %{args: [id]} = context do
    # The archive changes after the registry listed its checksum.
    File.write!(Path.join(context.registry.served, "fake.tar.gz"), "tampered")
    add(context, id)
  end

  step "the install fails saying the checksum did not match", context do
    assert {:error, _, %{"_tag" => "AcpRegistryOperationError", "reason" => "checksum_mismatch"}} =
             context.reply

    context
  end

  step "no instance of {string} is created", %{args: [id]} = context do
    # Nothing was installed (a failed download leaves at most empty directories).
    assert installed_files(context, id) == []

    refute Enum.any?(
             HalC2.Settings.settings()["providerInstances"] || %{},
             fn {_, i} -> get_in(i, ["config", "agentId"]) == id end
           )

    context
  end

  step "the registry points the agent {string} at a plain HTTP address on another machine",
       %{args: [id]} = context do
    context = AcpRegistry.ensure(context)

    AcpRegistry.publish(context, [
      AcpRegistry.agent(context, id, %{
        "distribution" => %{
          "binary" => %{
            HalC2.Acp.Catalog.platform() => %{
              "archive" => "http://192.0.2.10/acme.tar.gz",
              "cmd" => "./bin/fake"
            }
          }
        }
      })
    ])
  end

  # The registry in play is the plugin fixture's (`context.registry`) or, in
  # `providers/acp-registry.feature`, the one `HalC2.Test.AcpFixtures` serves.
  step "the user adds {string}", %{args: [id]} = context do
    if context[:registry] do
      add(context, id)
    else
      {reply, ctx} = World.call(context, "server.prepareAcpRegistryAgent", %{"agentId" => id})
      # A client creates the instance only once the agent is prepared.
      if match?({:ok, _}, reply), do: HalC2.Test.AcpFixtures.add_registry_instance(id, id)
      Map.put(ctx, :reply, reply)
    end
  end

  step "the install is refused", context do
    assert {:error, _, %{"_tag" => "AcpRegistryOperationError"}} = context.reply
    assert installed_files(context, "acme") == []
    context
  end

  # --- uninstalling ----------------------------------------------------------------

  step "the instance {string} uses the registry agent {string}",
       %{args: [instance, id]} = context do
    context = AcpRegistry.ensure(context)
    context = AcpRegistry.publish(context, [AcpRegistry.agent(context, id)])

    {{:ok, _}, context} =
      World.call(context, "server.prepareAcpRegistryAgent", %{"agentId" => id})

    AcpRegistry.add_instance(context, instance, id)
  end

  step "the user tries to uninstall {string}", %{args: [id]} = context do
    {reply, context} =
      World.call(context, "server.uninstallAcpRegistryManagedBinary", %{"agentId" => id})

    Map.merge(context, %{reply: reply, agent_id: id})
  end

  step "the agent's files are kept", context do
    assert [_ | _] =
             Path.wildcard(
               Path.join(AcpRegistry.tools_dir(context, context.agent_id), "**/bin/fake")
             )

    context
  end

  step "the MC reports that nothing was removed", context do
    assert {:ok, %{"removed" => false}} = context.reply
    context
  end

  # --- offline ---------------------------------------------------------------------

  step "the MC fetched the registry earlier", context do
    context = AcpRegistry.ensure(context)
    context = AcpRegistry.publish(context, [AcpRegistry.agent(context, "acme")])

    {{:ok, %{"agents" => [_]}}, context} =
      HalC2.Test.AcpFixtures.with_runners(context, fn ->
        World.call(context, "server.searchAcpRegistry", %{"query" => ""})
      end)

    context
  end

  step "the registry cannot be reached now", context do
    File.rm!(Path.join(context.registry.served, "registry.json"))
    # A fresh process has only what the MC wrote to disk.
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    context
  end

  step "results come from the last fetched copy", context do
    assert {:ok, %{"agents" => [%{"id" => "acme"}]}} = context.reply
    context
  end

  defp installed_files(context, id) do
    Path.join(AcpRegistry.tools_dir(context, id), "**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
  end

  defp add(context, id) do
    {reply, context} = World.call(context, "server.prepareAcpRegistryAgent", %{"agentId" => id})
    # A client creates the instance only once the agent is prepared.
    context =
      if match?({:ok, _}, reply), do: AcpRegistry.add_instance(context, id, id), else: context

    Map.put(context, :reply, reply)
  end

  # --- MC plugins per environment ------------------------------------------------------

  step "two environments with different MC plugins", context do
    context |> Fixtures.install("gitea") |> Fixtures.install_on_peer("ntfy")
  end

  step "the user opens the plugin list for the second environment", context do
    {plugins, context} = Fixtures.list(context, context.peer_environment)
    Map.put(context, :plugin_list, plugins)
  end

  step "only that environment's MC plugins are listed", context do
    assert context.plugin_list
           |> Enum.reject(&(&1["source"] == "bundled"))
           |> Enum.map(& &1["id"]) == ["ntfy"]

    context
  end

  step "the MC plugin {string} was granted access to project remotes",
       %{args: [id]} = context do
    context = context |> Fixtures.install(id)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => id,
        "settings" => %{"baseUrl" => "https://git.example.com"}
      })

    Fixtures.enable(context, id)
  end

  step "the user opens {string} in the plugin list", %{args: [id]} = context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    Map.put(context, :plugin_entry, Enum.find(plugins, &(&1["id"] == id)))
  end

  step "the granted permissions are shown", context do
    assert context.plugin_entry["permissions"] == [
             %{"id" => "project-remotes", "label" => "Read project remotes", "granted" => true}
           ]

    context
  end

  # --- installing from a zip ---------------------------------------------------------

  step "a zip file of the package {string}", %{args: [id]} = context do
    Map.merge(Fixtures.ensure(context), %{zip: package_zip(id), plugin: id})
  end

  step "the user installs it on an environment", context do
    {upload, context} = upload(context, context.zip)
    {reply, context} = World.call(context, "plugins.install", %{"attachmentId" => upload})
    Map.put(context, :reply, reply)
  end

  step "{string} is listed on that environment as disabled", %{args: [id]} = context do
    assert {:ok, %{"plugin" => %{"id" => ^id, "status" => "disabled"}}} = context.reply
    {plugins, context} = Fixtures.list(context, context.mc.environment)

    assert %{"source" => "package", "status" => "disabled"} =
             Enum.find(plugins, &(&1["id"] == id))

    context
  end

  step "turning it on asks for its permissions like any plugin", context do
    id = context.plugin
    {reply, context} = World.call(context, "plugins.enable", %{"id" => id})
    assert {:error, _, %{"_tag" => "PluginConsentRequired", "permissions" => asked}} = reply

    assert asked == ~w(pullRequests:read pullRequests:write threads:create)

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => asked})

    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  step "the package {string} is served as a zip at an address", %{args: [id]} = context do
    context = Fixtures.ensure(context)
    served = HalC2.Test.Mc.tmp_dir(context.mc, "zips")
    File.write!(Path.join(served, "#{id}.zip"), package_zip(id))

    server =
      HalC2.Test.Mc.ensure(
        Supervisor.child_spec(
          {Bandit, plug: {AcpRegistry.Files, served}, port: 0, ip: :loopback},
          id: :plugin_zips
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Map.merge(context, %{zip_url: "http://127.0.0.1:#{port}/#{id}.zip", plugin: id})
  end

  step "the user installs that address on an environment", context do
    {reply, context} = World.call(context, "plugins.install", %{"url" => context.zip_url})
    Map.put(context, :reply, reply)
  end

  step "the user is warned that the plugin is not signed", context do
    assert {:error, message, %{"_tag" => "PluginUnsigned"}} = context.reply
    assert message =~ "not signed"
    context
  end

  step "{string} is listed on that environment as disabled only after the user confirms",
       %{args: [id]} = context do
    assert Fixtures.entry(id) == nil

    {reply, context} =
      World.call(context, "plugins.install", %{"url" => context.zip_url, "acceptUnsigned" => true})

    assert {:ok, %{"plugin" => %{"id" => ^id, "status" => "disabled"}}} = reply
    assert %{"source" => "package", "status" => "disabled"} = Fixtures.entry(id)
    context
  end

  step ~r/^a zip file (?<problem>without a plugin\.json|holding two packages|with a file outside its package folder|whose plugin\.json does not parse)$/,
       %{args: [problem]} = context do
    context = Fixtures.ensure(context)
    files = PluginZips.files_under("gitea", Packages.files("gitea"))

    {zip, reason} =
      case problem do
        "without a plugin.json" ->
          {PluginZips.zip(Map.delete(files, "gitea/plugin.json")), "gitea has no plugin.json."}

        "holding two packages" ->
          {PluginZips.zip(
             Map.merge(files, PluginZips.files_under("ntfy", Packages.files("ntfy")))
           ), "The zip holds gitea, ntfy: one package per zip."}

        "with a file outside its package folder" ->
          {PluginZips.zip(Map.put(files, "gitea/../../outside.ex", "IO.puts(:escaped)")),
           "gitea/../../outside.ex lies outside the package's folder."}

        "whose plugin.json does not parse" ->
          {PluginZips.zip(Map.put(files, "gitea/plugin.json", "{\"id\": \"gitea\",")),
           "plugin.json"}
      end

    Map.merge(context, %{zip: zip, reason: reason, plugins_before: plugins_folder(context)})
  end

  step "the install is refused with the reason", context do
    assert {:error, message, %{"_tag" => "PluginInstallError"}} = context.reply
    assert message =~ context.reason
    context
  end

  step "nothing is added to the MC's plugins folder", context do
    assert plugins_folder(context) == context.plugins_before
    assert Fixtures.entry("gitea") == nil
    # Nothing the unpacking staged is left beside the plugins folder either.
    assert Path.wildcard(Path.join(HalC2.Paths.data_dir(), ".plugin-*"), match_dot: true) == []
    context
  end

  step "{string} version {word} is installed with custom settings",
       %{args: [id, version]} = context do
    context = Packages.install(context, id, manifest: %{"version" => version})
    settings = %{"repositories" => ["acme/shop"], "skipDrafts" => false}

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => id, "settings" => settings})

    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => id,
        "acceptPermissions" => ~w(pullRequests:read pullRequests:write threads:create)
      })

    assert %{"status" => "running", "version" => ^version} = Fixtures.entry(id)
    Map.merge(context, %{plugin: id, settings: Fixtures.entry(id)["settings"]})
  end

  step "the user installs a zip of {string} version {word} on that environment",
       %{args: [id, version]} = context do
    {upload, context} = upload(context, package_zip(id, manifest: %{"version" => version}))
    {reply, context} = World.call(context, "plugins.install", %{"attachmentId" => upload})
    Map.put(context, :reply, reply)
  end

  step "{string} runs version {word} with the same settings", %{args: [id, version]} = context do
    assert {:ok, %{"plugin" => %{"version" => ^version}}} = context.reply

    assert %{"status" => "running", "version" => ^version, "settings" => settings} =
             Fixtures.entry(id)

    assert settings == context.settings
    assert %{"repositories" => ["acme/shop"], "skipDrafts" => false} = settings
    # The new version's code is the one running.
    assert Packages.dir(context, id) |> Path.join("plugin.json") |> File.read!() =~ version
    context
  end

  defp package_zip(id, opts \\ []),
    do: PluginZips.zip(PluginZips.files_under(id, Packages.files(id, opts)))

  # As a client uploads a file: an upload URL, then the bytes.
  defp upload(context, zip) do
    {%{"attachmentId" => upload, "relativeUrl" => "/api/attachments/upload/" <> token}, context} =
      World.call!(context, "attachments.createUploadUrl", %{
        "type" => "file",
        "name" => "plugin.zip",
        "mimeType" => "application/zip",
        "sizeBytes" => byte_size(zip)
      })

    :ok = HalC2.Attachments.store(token, zip)
    {upload, context}
  end

  defp plugins_folder(context) do
    case File.ls(Path.join(context.mc.home, "plugins")) do
      {:ok, names} -> Enum.sort(names)
      {:error, _} -> []
    end
  end
end
