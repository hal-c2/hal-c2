defmodule HalC2.Steps.HubSetup do
  @moduledoc """
  Installs the repository's CLIProxyAPI plugin in the scenario's MC (copied in
  as a user would), turns it on with the fake binary, and adds hubs through
  the plugin's page calls, as the page does. Shared by the usage-limit source
  scenarios and the hub parts of the subscription-limits scenarios.
  """

  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "cliproxyapi"
  @binary Path.expand("../../support/fake_cli_proxy_api.sh", __DIR__)

  @doc "The plugin's data folder in this MC."
  def dir, do: HalC2.Plugins.Host.data_dir(@id)

  @doc "A hub's management key as the plugin keeps it, or \"\"."
  def hub_key(id) do
    case File.read(hub_key_path(id)) do
      {:ok, key} -> key
      _ -> ""
    end
  end

  @doc "The file with a hub's key, by the name the ledger has for it; the hub's id without one."
  def hub_key_path(id) do
    name =
      with {:ok, text} <- File.read(Path.join(dir(), "hubs.json")),
           %{"keyFile" => name} <- Enum.find(JSON.decode!(text), &(&1["id"] == id)),
           do: name,
           else: (_ -> id)

    Path.join([dir(), "hub-keys", Base.url_encode64(name, padding: false) <> ".key"])
  end

  @doc "Deletes a hub's key file, as a lost secret would."
  def drop_hub_key(id), do: File.rm!(hub_key_path(id))

  @doc """
  Copies the package into the MC (once per scenario), points it at the fake
  binary on an unused port, and turns it on. The plugin's own proxy never
  answers there, which its hubs do not care about.
  """
  def ensure_plugin(%{cliproxyapi_plugin: true} = context), do: context

  def ensure_plugin(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Plugins)
    Mc.ensure(HalC2.UsageLimitSources)

    previous = Application.get_env(:hal_c2, :cliproxyapi)

    Application.put_env(:hal_c2, :cliproxyapi,
      releases: "http://127.0.0.1:1/releases",
      path: "",
      drain_ms: 3_600_000
    )

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :cliproxyapi, previous),
        else: Application.delete_env(:hal_c2, :cliproxyapi)
    end)

    # The package ships bundled with the MC (priv/bundled-plugins.txt); from
    # a checkout it is found in place, so there is nothing to copy in. Its
    # upgrade migration runs on this scan.
    {:ok, _} = HalC2.Plugins.handle("rescan", %{})

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"mode" => "run", "binaryPath" => @binary, "port" => unused_port()}
      })

    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => @id,
        "acceptPermissions" => ["providers:configure"]
      })

    assert %{"status" => "running"} =
             HalC2.Plugins.handle("list", %{})
             |> elem(1)
             |> Map.fetch!("plugins")
             |> Enum.find(&(&1["id"] == @id))

    # These scenarios are about hubs, not routing: the user deletes the
    # plugin's provider instances (which stays deleted), so provider checks
    # measure the MC's own Codex and Claude alone.
    {view, context} = call!(context, "status")
    ids = Enum.map(view["status"]["instances"], & &1["instanceId"])

    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    settings =
      Map.put(settings, "providerInstances", Map.drop(settings["providerInstances"] || %{}, ids))

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{"settings" => settings, "version" => version})

    Map.put(context, :cliproxyapi_plugin, true)
  end

  @doc """
  Adds a hub through the plugin and answers its id. `extra` may set `label`,
  or `enabled: false` (switched off after adding, as the page does).
  """
  def add_hub(context, url, key \\ "hub-key", extra \\ %{}) do
    context = ensure_plugin(context)
    input = %{"url" => url, "key" => key}
    input = if extra["label"], do: Map.put(input, "label", extra["label"]), else: input

    {view, context} = call!(context, "addHub", input)
    hub = view["hubs"] |> Enum.find(&(&1["url"] == url))
    assert hub, "the plugin did not list the hub at #{url}"

    context =
      if extra["enabled"] == false do
        {_, context} = call!(context, "toggleHub", %{"id" => hub["id"], "enabled" => false})
        context
      else
        context
      end

    {hub["id"], context}
  end

  @doc "A `plugins.call` to the CLIProxyAPI plugin, asserted."
  def call!(context, method, input \\ %{}) do
    World.call!(context, "plugins.call", %{
      "id" => @id,
      "method" => method,
      "input" => input
    })
  end

  defp unused_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end

defmodule HalC2.Steps.Settings.UsageLimitSources do
  @moduledoc """
  Usage limit sources: the CLIProxyAPI plugin's hubs pooled into Limits. A
  local fake hub serves the management API the plugin reads; hub URLs in the
  scenarios stand for it.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.HubSetup
  alias HalC2.Test.{FakeOp, Mc, PrivateHttps}
  alias HalC2.Test.Mc.World
  alias HalC2.UsageLimitSources

  @key "hub-key"

  # A CLIProxyAPI hub: its management API, and the upstream answers its `api-call`
  # relays. `state` is an Agent holding the redeem requests it received, the
  # redemptions it counted, whether to drop redeem requests' connections, the path it
  # is served under, and each request's path and authorization.
  defmodule Hub do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    def init(state), do: state

    def call(conn, state) do
      authorization = get_req_header(conn, "authorization")

      under =
        Agent.get_and_update(state, fn s ->
          {s.under, %{s | asked: s.asked ++ [{conn.request_path, authorization}]}}
        end)

      cond do
        not String.starts_with?(conn.request_path, under <> "/v0/") ->
          send_resp(conn, 404, "")

        authorization != ["Bearer hub-key"] ->
          send_resp(conn, 401, "")

        true ->
          {:ok, body, conn} = read_body(conn)
          request = if body == "", do: nil, else: JSON.decode!(body)
          route(conn, String.replace_prefix(conn.request_path, under, ""), request, state)
      end
    end

    defp route(conn, "/v0/management/auth-files", _, _) do
      json(conn, %{
        "files" => [
          %{
            "id" => "codex-a",
            "auth_index" => "0",
            "provider" => "codex",
            "email" => "a@example.com",
            "id_token" => %{"chatgpt_account_id" => "acct-1", "chatgpt_plan_type" => "plus"}
          },
          %{
            "id" => "claude-b",
            "auth_index" => "1",
            "provider" => "claude",
            "email" => "b@example.com"
          }
        ]
      })
    end

    defp route(conn, "/v0/management/reset-quota", _, _), do: json(conn, %{})

    defp route(conn, "/v0/management/api-call", %{"url" => url} = request, state) do
      data = if is_binary(request["data"]), do: JSON.decode!(request["data"])
      json(conn, %{"status_code" => 200, "body" => JSON.encode!(upstream(url, data, state))})
    end

    # Redemption is keyed by the request id, as the provider does: a repeated id is
    # the same redemption and gets the same answer.
    defp upstream(
           "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume",
           data,
           state
         ) do
      %{"redeem_request_id" => id, "credit_id" => credit} = data

      drop? =
        Agent.get_and_update(state, fn s ->
          {s.drop, %{s | requests: s.requests ++ [id], redeemed: Map.put(s.redeemed, id, credit)}}
        end)

      # The hub redeemed the credit, but the answer never reaches the MC.
      if drop?, do: Process.exit(self(), :kill)
      %{"code" => "reset"}
    end

    defp upstream("https://chatgpt.com/backend-api/wham/usage", _, _) do
      %{
        "plan_type" => "pro",
        "rate_limit" => %{
          "primary_window" => %{
            "used_percent" => 20,
            "reset_at" => 1_790_000_000,
            "limit_window_seconds" => 18_000
          },
          "secondary_window" => %{
            "used_percent" => 5,
            "reset_at" => 1_790_500_000,
            "limit_window_seconds" => 604_800
          }
        }
      }
    end

    defp upstream("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits", _, state) do
      credits =
        if Agent.get(state, &(&1.redeemed == %{})),
          do: [
            %{
              "id" => "c1",
              "status" => "available",
              "reset_type" => "codex_rate_limits",
              "expires_at" => "2099-01-01T00:00:00Z"
            }
          ],
          else: []

      %{"credits" => credits}
    end

    defp upstream("https://api.anthropic.com/api/oauth/usage", _, _) do
      %{
        "five_hour" => %{"utilization" => 40, "resets_at" => "2026-09-24T15:00:00Z"},
        "seven_day" => %{"utilization" => 60, "resets_at" => nil}
      }
    end

    defp json(conn, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(body))
    end
  end

  # Answers every request with one HTTP status.
  defmodule Answers do
    @moduledoc false
    @behaviour Plug
    def init(status), do: status
    def call(conn, status), do: Plug.Conn.send_resp(conn, status, "")
  end

  # The proxy the plugin connects to: `Hub` answers the management API Limits reads
  # (`/v0`), and `HalC2.Test.FakeCliProxyApi` the one the plugin's server drains (`/v8`).
  defmodule OwnProxy do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts

    def call(%{request_path: "/v0/" <> _} = conn, %{hub: state}), do: Hub.call(conn, state)
    def call(conn, %{fake: agent}), do: HalC2.Test.FakeCliProxyApi.call(conn, agent)
  end

  # An admin is a client on the MC's own token: it may read auth access.
  step "an MC the user administers", context do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(UsageLimitSources)
    client = context |> World.client() |> Mc.sub(90, %{"type" => "authAccess"})
    {_, client} = Mc.await(client, &(&1["t"] == "authAccess" and &1["id"] == 90))
    World.put_client(context, client)
  end

  # "https://hub.example" is the fake hub on a local port.
  step "the user added a hub at {string} with its management key", %{args: [_url]} = context do
    add_hub(context)
  end

  step "the user added a hub with its management key", context do
    add_hub(context)
  end

  step "a hub that is unreachable", context do
    # Nothing listens on port 1.
    add_source(context, "http://127.0.0.1:1")
  end

  step "the MC reads its usage sources", context do
    read_sources(context)
  end

  step "the hub's Codex and Claude accounts appear in limits", context do
    assert [%{"id" => id, "label" => label, "accounts" => accounts} = source] = context.sources
    assert id == context.hub.id
    assert source["kind"] == "cliproxyapi"
    refute Map.has_key?(source, "error")
    assert label == "127.0.0.1:#{context.hub.port}"

    assert %{"driver" => "codex", "email" => "a@example.com", "usageLimits" => codex} =
             Enum.find(accounts, &(&1["id"] == "codex-a"))

    assert [_ | _] = codex["windows"]

    assert %{"driver" => "claudeAgent", "usageLimits" => claude} =
             Enum.find(accounts, &(&1["id"] == "claude-b"))

    assert [_ | _] = claude["windows"]
    context
  end

  step "the CLIProxyAPI plugin is connected to its proxy, which holds Codex and Claude accounts",
       context do
    context = serve_hub(context)
    fake = HalC2.Test.FakeCliProxyApi.start()

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         plug: {OwnProxy, %{hub: context.hub.state, fake: fake.agent}}, port: 0, ip: :loopback},
        id: :own_proxy
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    connect(context, "http://127.0.0.1:#{port}") |> put_in([:hub, :port], port)
  end

  step "the user added a hub at that proxy's address, written another way", context do
    add_source(context, "http://localhost:#{context.hub.port}/")
  end

  step "the CLIProxyAPI plugin connects to a proxy that does not answer", context do
    # Nothing listens on port 1.
    connect(context, "http://127.0.0.1:1")
  end

  step "the proxy's Codex and Claude accounts appear in limits as {string}",
       %{args: [label]} = context do
    assert [%{"id" => "cliproxyapi", "label" => ^label, "accounts" => accounts} = source] =
             context.sources

    refute Map.has_key?(source, "error")
    assert %{"driver" => "codex", "email" => "a@example.com"} = Enum.at(accounts, 0)
    assert %{"driver" => "claudeAgent", "email" => "b@example.com"} = Enum.at(accounts, 1)
    context
  end

  step "only {string} is listed, with the proxy's accounts", %{args: [label]} = context do
    assert [%{"label" => ^label, "accounts" => [_, _]} = source] = context.sources
    refute Map.has_key?(source, "error")
    context
  end

  step "{string} is listed with no accounts, saying the proxy does not answer",
       %{args: [label]} = context do
    assert [%{"label" => ^label, "accounts" => [], "error" => error}] = context.sources
    assert error =~ "does not answer"
    context
  end

  step "a client reads the settings", context do
    {{:ok, %{"settings" => settings, "version" => version}}, context} =
      World.call(context, "hal-c2.readSettings")

    Map.merge(context, %{settings: settings, version: version})
  end

  step "the settings do not hold the key", context do
    settings = context[:settings] || read_settings(context)
    refute Map.has_key?(settings, "usageLimitSources")
    refute inspect(settings) =~ @key
    context
  end

  step "the plugin's page shows the hub without its key", context do
    {view, context} = HubSetup.call!(context, "status")
    assert [%{"id" => id}] = view["hubs"]
    assert id == context.hub.id
    refute inspect(view) =~ @key
    context
  end

  step "a hub {string} whose accounts appear in limits", %{args: [label]} = context do
    context = add_hub(context, %{"label" => label})
    :ok = UsageLimitSources.refresh()
    assert [%{"label" => ^label, "accounts" => [_, _]}] = UsageLimitSources.current()
    context
  end

  step "its accounts leave limits", context do
    :ok = UsageLimitSources.refresh()
    assert UsageLimitSources.current() == []
    context
  end

  step "no usage limit sources are reported", context do
    if Map.has_key?(context, :sources), do: assert(context.sources == [])
    assert UsageLimitSources.current() == []
    context
  end

  step "settings written before hubs moved, with a hub and its key sealed by the MC", context do
    context = serve_hub(context)
    Mc.ensure(HalC2.Settings)

    # The core's sealed key file, and the document's marker in place of the key.
    path = legacy_key_path(context, "hub-old")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @key)

    World.update_settings(context, %{
      "usageLimitSources" => %{
        "hub-old" => %{
          "kind" => "cliproxy",
          "label" => "Old hub",
          "url" => "http://127.0.0.1:#{context.hub.port}",
          "managementKey" => "••••••",
          "enabled" => true
        }
      }
    })

    put_in(context.hub.id, "hub-old")
  end

  step "the CLIProxyAPI plugin first runs", context do
    HubSetup.ensure_plugin(context)
  end

  step "the hub is the plugin's, with its label, address and key", context do
    {view, context} = HubSetup.call!(context, "status")

    assert [%{"id" => "hub-old", "label" => "Old hub", "url" => url, "enabled" => true}] =
             view["hubs"]

    assert url == "http://127.0.0.1:#{context.hub.port}"
    assert HubSetup.hub_key("hub-old") == @key
    context
  end

  step "the hub's accounts appear in limits", context do
    :ok = UsageLimitSources.refresh()
    assert [%{"id" => id, "accounts" => [_, _]}] = UsageLimitSources.current()
    assert id == context.hub.id
    context
  end

  step "core settings no longer hold the hub", context do
    settings = read_settings(context)
    refute Map.has_key?(settings, "usageLimitSources")
    refute File.exists?(legacy_key_path(context, "hub-old"))
    context
  end

  step "the hub is still listed with the error", context do
    assert [%{"id" => id, "accounts" => [], "error" => "The hub refused the connection."}] =
             context.sources

    assert id == context.hub.id
    context
  end

  # "the user views limits" (the subscription limits' step) checks the MC's own Codex.
  step ~r/^the hub "(?<label>[^"]+)" (?<fails>presents a certificate from a private authority|answers with HTTP 502|does not answer in time)$/,
       %{args: [label, fails]} = context do
    context = World.fake_providers(context)

    url =
      case fails do
        "presents" <> _ ->
          authority = PrivateHttps.authority(Mc.tmp_dir(context.mc, "authority"))
          "https://localhost:#{PrivateHttps.serve(authority, "localhost", {Answers, 200})}"

        "answers" <> _ ->
          server =
            ExUnit.Callbacks.start_supervised!(
              {Bandit, plug: {Answers, 502}, port: 0, ip: :loopback}
            )

          {:ok, {_, port}} = ThousandIsland.listener_info(server)
          "http://127.0.0.1:#{port}"

        "does not answer" <> _ ->
          # Takes the connection and says nothing.
          {:ok, silent} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
          {:ok, port} = :inet.port(silent)
          "http://127.0.0.1:#{port}"
      end

    context = add_source(context, url, %{"label" => label})
    options = Application.get_env(:hal_c2, :cliproxyapi)
    # Long enough to connect and shake hands, short enough not to wait on.
    if fails =~ "in time",
      do: Application.put_env(:hal_c2, :cliproxyapi, [hub_timeout: 200] ++ options)

    context
  end

  @reasons %{
    "its certificate is not trusted and how to trust its authority" => [
      "certificate is not trusted by this machine",
      "add that authority's certificate to this machine's trusted certificates"
    ],
    "it answered with HTTP 502" => ["The hub answered with HTTP 502."],
    "it timed out" => ["The hub timed out."]
  }

  step ~r/^usage names "(?<label>[^"]+)" and says (?<reason>.+)$/,
       %{args: [label, reason]} = context do
    context = read_sources(context)
    assert [%{"label" => ^label, "accounts" => [], "error" => error}] = context.sources
    for text <- Map.fetch!(@reasons, reason), do: assert(error =~ text)
    refute error =~ @key
    context
  end

  step "the user added a hub with the URL {string} and no label", %{args: [url]} = context do
    context |> World.fake_providers() |> add_source(url) |> Map.put(:hub_url, url)
  end

  step "the hub is listed under its id, with its error", context do
    context = read_sources(context)
    id = context.hub.id

    assert [%{"id" => ^id, "label" => ^id, "accounts" => [], "error" => error}] =
             context.sources

    assert error == "The hub's URL is not valid."
    context
  end

  step "its saved URL is left as it was", context do
    {view, context} = HubSetup.call!(context, "status")
    assert [%{"url" => url}] = view["hubs"]
    assert url == context.hub_url
    context
  end

  # The hub's host is the fake's; its path is the scenario's.
  step ~r/^the user adds the hub "https:\/\/[^"\/]+(?<path>\/[^"]+)"$/,
       %{args: [path]} = context do
    add_hub(context, %{"under" => path})
  end

  step "the MC reads the hub's accounts", context do
    read_sources(context)
  end

  step "it reads them from under {string}", %{args: [path]} = context do
    paths = for {asked, _} <- Agent.get(context.hub.state, & &1.asked), do: asked
    assert (path <> "/v0/management/auth-files") in paths
    assert Enum.all?(paths, &String.starts_with?(&1, path <> "/v0/management/"))
    context
  end

  step ~r/^the user adds a hub whose management key is "(?<reference>[^"]+)" in "(?<label>[^"]+)"$/,
       %{args: [reference, label]} = context do
    FakeOp.hold(context.op, reference, @key)
    add_referring_hub(context, reference, label)
  end

  # As the user's clients see the document, and as it is on disk.
  step ~r/^settings keep only "(?<label>[^"]+)" and the reference, shown to clients as written$/,
       %{args: [label]} = context do
    assert context.hub_key == %{
             "provider" => context.secret_providers[label],
             "reference" => "op://vault/hub/key"
           }

    # Kept under a name the plugin gives each key it saves.
    kept = kept_reference(context)
    file = File.read!(Path.join(HalC2.Paths.config_dir(), "settings.json"))

    for settings <- [read_settings(context), JSON.decode!(file)] do
      assert get_in(settings, ["plugins", "cliproxyapi", "secretReferences"]) == kept
      refute inspect(settings, limit: :infinity, printable_limit: :infinity) =~ @key
    end

    assert key_files() == []
    {view, context} = HubSetup.call!(context, "status")
    refute inspect(view, limit: :infinity, printable_limit: :infinity) =~ @key
    context
  end

  step "the MC reads the key through the reference each time it reads the hub", context do
    HalC2.SecretResolver.await_idle()

    Enum.reduce(1..2, context, fn _, context ->
      Agent.update(context.hub.state, &%{&1 | asked: []})
      context = read_sources(context)
      assert [%{"accounts" => [_, _]} = source] = context.sources
      refute Map.has_key?(source, "error")
      assert authorizations(context) == [["Bearer " <> @key]]
      context
    end)
  end

  step "refreshing secrets reads the key again", context do
    FakeOp.hold(context.op, context.hub_key["reference"], "hub-key-rotated")
    context = World.fake_providers(context)

    {_, context} =
      World.call!(context, "server.refreshProviders", %{"reloadSecrets" => true})

    Agent.update(context.hub.state, &%{&1 | asked: []})
    context = read_sources(context)
    assert authorizations(context) == [["Bearer hub-key-rotated"]]
    context
  end

  step ~r/^a hub's management key is a reference to "(?<label>[^"]+)", which cannot be read$/,
       %{args: [label]} = context do
    context = add_secret_provider(context, label)
    FakeOp.lock(context.op)
    context = add_referring_hub(context, "op://vault/hub/key", label)
    HalC2.SecretResolver.await_idle()
    assert [_ | _] = FakeOp.calls(context.op)
    context
  end

  step ~r/^a hub's management key can be read from the secret provider "(?<label>[^"]+)"$/,
       %{args: [label]} = context do
    context = add_secret_provider(context, label)
    FakeOp.hold(context.op, "op://vault/hub/key", @key)
    add_referring_hub(context, "op://vault/hub/key", label)
  end

  step "a key and a secret reference no hub uses, left by a change that was cut short", context do
    keys = Path.join(HubSetup.dir(), "hub-keys")
    File.mkdir_p!(keys)
    File.write!(Path.join(keys, "left-behind.key"), "a-key")
    File.write!(Path.join(keys, "left-behind.key.tmp"), "a-k")

    references = ["plugins", "cliproxyapi", "secretReferences"]
    {:ok, _} = HalC2.Settings.update(&put_in(&1, references ++ ["left-behind"], context.hub_key))
    assert map_size(get_in(HalC2.Settings.settings(), references)) == 2
    context
  end

  step "the CLIProxyAPI plugin starts again", context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => "cliproxyapi"})

    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => "cliproxyapi",
        "acceptPermissions" => ["providers:configure"]
      })

    context
  end

  step "only the hub's own reference is kept, and no other key", context do
    assert get_in(HalC2.Settings.settings(), ["plugins", "cliproxyapi", "secretReferences"]) ==
             kept_reference(context)

    assert key_files() == []
    context
  end

  step "the hub reports that its key could not be read from the secret provider", context do
    id = context.hub.id
    assert [%{"id" => ^id, "accounts" => [], "error" => error}] = context.sources
    assert error =~ ~s(Could not read the credential from the secret provider "Work".)
    context
  end

  step "the hub is not asked for anything with an empty key", context do
    assert Agent.get(context.hub.state, & &1.asked) == []
    context
  end

  step "a hub account with a banked reset credit", context do
    context = add_hub(context)
    :ok = UsageLimitSources.refresh()
    [%{"accounts" => accounts}] = UsageLimitSources.current()

    assert %{
             "usageLimits" => %{
               "resetCredits" => %{"availableCount" => 1, "nextCreditId" => credit}
             }
           } =
             Enum.find(accounts, &(&1["id"] == "codex-a"))

    Map.put(context, :credit, credit)
  end

  # The HTTP client itself resends a request whose kept-alive connection closed
  # unanswered, so the hub drops every attempt until the user tries again.
  step "the redeem request is sent again after a dropped connection", context do
    Agent.update(context.hub.state, &%{&1 | drop: true})

    input = %{
      "sourceId" => context.hub.id,
      "accountId" => "codex-a",
      "creditId" => context.credit
    }

    {first, context} = World.call(context, "provider.consumeResetCredit", input)
    assert {:error, _, _} = first
    Agent.update(context.hub.state, &%{&1 | drop: false})
    {second, context} = World.call(context, "provider.consumeResetCredit", input)
    Map.put(context, :reply, second)
  end

  step "the hub counts one redemption", context do
    assert {:ok, %{"outcome" => "reset"}} = context.reply
    %{requests: requests, redeemed: redeemed} = Agent.get(context.hub.state, & &1)
    assert [id, _ | _] = requests
    assert Enum.uniq(requests) == [id]
    assert redeemed == %{id => context.credit}
    context
  end

  # What a client is given after the MC has read them anew.
  defp read_sources(context) do
    :ok = UsageLimitSources.refresh()
    client = Mc.sub(World.client(context), 91, config_shape())

    {%{"sources" => sources}, client} =
      Mc.await(client, &(&1["t"] == "config.usageLimitSources" and &1["id"] == 91))

    context |> World.put_client(client) |> Map.put(:sources, sources)
  end

  defp add_hub(context, extra \\ %{}) do
    {under, extra} = Map.pop(extra, "under", "")
    context = serve_hub(context, under)
    add_source(context, "http://127.0.0.1:#{context.hub.port}#{under}", extra)
  end

  defp serve_hub(context, under \\ "") do
    state =
      ExUnit.Callbacks.start_supervised!(
        {Agent, fn -> %{requests: [], redeemed: %{}, drop: false, under: under, asked: []} end}
      )

    server =
      ExUnit.Callbacks.start_supervised!({Bandit, plug: {Hub, state}, port: 0, ip: :loopback})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    Map.put(context, :hub, %{state: state, port: port, id: nil})
  end

  # The hub's key is a reference, as `addHub` takes one in place of a key.
  defp add_referring_hub(context, reference, label) do
    key = %{"provider" => context.secret_providers[label], "reference" => reference}
    context = serve_hub(context)

    context
    |> add_source("http://127.0.0.1:#{context.hub.port}", %{}, key)
    |> Map.put(:hub_key, key)
  end

  # The hub's reference under the name its ledger has for it.
  defp kept_reference(context) do
    id = context.hub.id
    ledger = JSON.decode!(File.read!(Path.join(HubSetup.dir(), "hubs.json")))
    assert [%{"id" => ^id, "secret" => name}] = ledger
    %{name => context.hub_key}
  end

  defp key_files, do: Path.wildcard(Path.join(HubSetup.dir(), "hub-keys/*"))

  # The 1Password account `label` with a fake `op`, whose folder is `context.op`.
  defp add_secret_provider(context, label) do
    op = FakeOp.install(Mc.tmp_dir(context.mc, "op"))
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.SecretResolver)

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{
          "work" => %{
            "kind" => "one_password",
            "label" => label,
            "config" => %{"account" => "team.1password.com"}
          }
        }
      })

    Map.merge(context, %{op: op, secret_providers: %{label => "work"}})
  end

  # What the hub was asked with, each once.
  defp authorizations(context) do
    context.hub.state
    |> Agent.get(& &1.asked)
    |> Enum.map(fn {_path, authorization} -> authorization end)
    |> Enum.uniq()
  end

  defp add_source(context, url, extra \\ %{}, key \\ @key) do
    {id, context} = HubSetup.add_hub(context, url, key, extra)
    Map.put(context, :hub, Map.put(context[:hub] || %{}, :id, id))
  end

  # Switches the plugin to Connect, then drains at once, as the page's refresh does,
  # so the plugin knows whether the proxy answers before Limits reads it.
  defp connect(context, url) do
    context = HubSetup.ensure_plugin(context)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => "cliproxyapi",
        "settings" => %{"mode" => "connect", "url" => url, "managementKey" => @key}
      })

    {_, context} = HubSetup.call!(context, "refresh")
    context
  end

  defp read_settings(context) do
    {%{"settings" => settings}, _context} = World.call!(context, "hal-c2.readSettings")
    settings
  end

  defp legacy_key_path(context, id),
    do:
      Path.join([
        context.mc.home,
        "secrets",
        "usage-limit-source-#{Base.url_encode64(id, padding: false)}.bin"
      ])

  defp config_shape, do: %{"type" => "config", "mc" => Atom.to_string(node())}
end
