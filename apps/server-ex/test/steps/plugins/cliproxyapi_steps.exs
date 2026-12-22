defmodule HalC2.Steps.Plugins.CliProxyApi do
  @moduledoc """
  Steps for `features/plugins/cliproxyapi.feature`, run against the real package in the
  repository's `plugins/cliproxyapi`, copied into the MC's plugins directory as a user
  would install it.

  The proxy is `HalC2.Test.FakeCliProxyApi` (its management API and the release
  downloads) and `test/support/fake_cli_proxy_api.sh` in place of `cli-proxy-api`: the
  plugin's port setting points at the fake's, so the binary it runs listens on nothing
  and the fake answers what the plugin asks. The plugin's timer is an hour, so nothing
  drains behind a scenario's back; the page's `refresh` call drains at once and answers
  what the page would show, the same values its topics carry. What happens on its own
  (a restart, a download, an instance the user deleted) is waited for on the `status`
  topic.
  """
  use Cucumber.StepDefinition

  # The plugin installs when a scenario enables it, so its modules are not compiled yet.
  @compile {:no_warn_undefined, [HalC2Plugins.CliProxyApi, HalC2Plugins.CliProxyApi.Proxy]}
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.FakeCliProxyApi, as: Fake
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "cliproxyapi"
  @package Path.expand("../../../../../plugins/cliproxyapi", __DIR__)
  @binary Path.expand("../../support/fake_cli_proxy_api.sh", __DIR__)
  @version "8.1.35"

  # --- background ------------------------------------------------------------------------

  step "a fake CLIProxyAPI", context do
    fake = Fake.start()
    Mc.ensure(HalC2.Plugins.ProviderRoutes)
    Mc.ensure(HalC2.OAuthCallback)
    previous = Application.get_env(:hal_c2, :cliproxyapi)

    # No PATH lookup, so a cli-proxy-api on this machine is never run.
    Application.put_env(:hal_c2, :cliproxyapi,
      releases: fake.base <> "/releases",
      path: "",
      drain_ms: 3_600_000
    )

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :cliproxyapi, previous),
        else: Application.delete_env(:hal_c2, :cliproxyapi)
    end)

    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)

    context
    |> Fixtures.ensure()
    |> Fixtures.rescan()
    |> Map.put(:fake, fake)
  end

  # --- settings and turning it on --------------------------------------------------------

  step "the CLIProxyAPI plugin is set to run the fake binary", context do
    save(context, run_settings(context, @binary))
  end

  step "the CLIProxyAPI plugin is set to run {string}", %{args: [path]} = context do
    save(context, run_settings(context, path))
  end

  step "the CLIProxyAPI plugin is set to run without a binary", context do
    save(context, run_settings(context, ""))
  end

  step "the CLIProxyAPI plugin runs the fake binary", context do
    context
    |> save(run_settings(context, @binary))
    |> turn_on()
    |> await_status(&(&1["state"] == "running"))
  end

  step("the user turns the CLIProxyAPI plugin on", context, do: turn_on(context))

  step "the user tries to turn the CLIProxyAPI plugin on", context do
    {reply, context} =
      World.call(context, "plugins.enable", %{
        "id" => @id,
        "acceptPermissions" => ["providers:configure"]
      })

    Map.put(context, :reply, reply)
  end

  # hal-c2/hal-c2#1674: a package that never ran has no code to check a save with, so
  # turning it on is refused instead and it stays off, running nothing.
  step "turning the CLIProxyAPI plugin on is refused saying {string}",
       %{args: [text]} = context do
    assert {:error, message, %{"_tag" => "PluginSettingsInvalid"}} = context.reply
    assert message =~ text
    assert message =~ "Change that in its settings, then turn it on."
    assert %{"status" => "disabled"} = Fixtures.entry(@id)
    assert server() == nil
    context
  end

  step("the user turns the CLIProxyAPI plugin off", context, do: turn_off(context))

  step "the user turns the CLIProxyAPI plugin off and on again", context do
    context |> turn_off() |> turn_on()
  end

  step "the user sets the CLIProxyAPI port to {int}", %{args: [port]} = context do
    context = Map.put(context, :pid, status(context)["pid"])

    # The plugin gets its settings by a cast, and publishes the new address once
    # it has moved its instances there.
    context
    |> save(%{"port" => port})
    |> await_status(&(&1["address"] == "http://127.0.0.1:#{port}"))
  end

  # Saved while the plugin is off, after turning it on was refused: it only lands, and
  # turning it on again applies it.
  step "the user switches the CLIProxyAPI plugin to run the fake binary", context do
    save(context, run_settings(context, @binary))
  end

  step "the user switches the CLIProxyAPI plugin to connect to it with the management key {string}",
       %{args: [key]} = context do
    save(context, %{"mode" => "connect", "url" => context.fake.base, "managementKey" => key})
  end

  step "the user connects the CLIProxyAPI plugin to it with the management key {string}",
       %{args: [key]} = context do
    context
    |> save(%{
      "mode" => "connect",
      "url" => context.fake.base,
      "managementKey" => key,
      "binaryPath" => @binary
    })
    |> turn_on()
  end

  step "the user saves Connect to {string} with the management key {string}",
       %{args: [url, key]} = context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => @id,
        "settings" => %{"mode" => "connect", "url" => url, "managementKey" => key}
      })

    Map.put(context, :reply, reply)
  end

  # Saved while the plugin is off, after turning it on was refused: it only lands, and
  # turning it on again applies it.
  step "the user saves Connect to the fake CLIProxyAPI with the management key {string}",
       %{args: [key]} = context do
    save(context, %{"mode" => "connect", "url" => context.fake.base, "managementKey" => key})
  end

  step "the save is refused saying {string}", %{args: [text]} = context do
    assert {:error, message, %{"_tag" => "PluginSettingsInvalid"}} = context.reply
    assert message =~ text
    context
  end

  # The plugin's server, taken down as a crash would: the Agent keeps the settings and
  # `rest_for_one` starts the server again on them. A server held busy first loses the
  # settings changes sent to it meanwhile.
  step "the plugin's server is busy", context do
    :ok = :sys.suspend(server())
    context
  end

  # As the host hands over settings saved while the plugin was off or down: the Agent
  # holds them at once, and this server, busy, takes them up when it starts again.
  step "Connect to {string} with the management key {string} was saved in its place",
       %{args: [url, key]} = context do
    settings = %{
      "mode" => "connect",
      "url" => url,
      "managementKey" => key,
      "binaryPath" => @binary,
      "port" => context.fake.port
    }

    HalC2Plugins.CliProxyApi.settings_changed(server(), settings, nil)
    context
  end

  # The host lists instances from the document it holds, but taking one out saves
  # the document, which reads the file first: an unreadable one refuses the remove.
  step "the settings file cannot be read", context do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.write!(path, "{ not json")
    context
  end

  step "the plugin's server crashes", context do
    old = server()
    {:dictionary, dictionary} = Process.info(old, :dictionary)
    [supervisor | _] = dictionary[:"$ancestors"]
    # Signals are ordered only per sender, so the server's exit can reach the supervisor
    # after a call of ours: the trace says when the exit is in its queue, and a call sent
    # after that returns once it has started the server again. The server applies its
    # settings before it answers a call.
    :erlang.trace(supervisor, true, [:receive])

    try do
      Process.exit(old, :kill)
      assert_receive {:trace, ^supervisor, :receive, {:EXIT, ^old, :killed}}, 5_000
    after
      :erlang.trace(supervisor, false, [:receive])
    end

    :sys.get_state(supervisor)
    assert server() not in [nil, old]
    status(context)
    context
  end

  # --- the fake ----------------------------------------------------------------------

  step "the fake CLIProxyAPI lets agents in with the key {string}", %{args: [key]} = context do
    Fake.update(context.fake, &%{&1 | access: [key]})
    context
  end

  step "sandboxed reviews go through the plugin's proxy", context do
    assert %{base: _, key: _} = HalC2.Plugins.ProviderRoutes.proxy(@id)
    context
  end

  step "sandboxed reviews have no proxy of the plugin's", context do
    assert HalC2.Plugins.ProviderRoutes.proxy(@id) == nil
    context
  end

  # The routes service loses its table with it; the plugin it served runs on.
  step "the MC's provider routes restart", context do
    ExUnit.Callbacks.stop_supervised!(HalC2.Plugins.ProviderRoutes)
    Mc.ensure(HalC2.Plugins.ProviderRoutes)
    context
  end

  step "the fake CLIProxyAPI stops answering", context do
    GenServer.stop(context.fake.server)
    context
  end

  # The agent (what the scenario holds) is the same; only the listener is new, as a
  # proxy replaced at the same address is. Its access keys are the step's, no others.
  step "a fresh fake CLIProxyAPI answers in its place, letting agents in with the key {string}",
       %{args: [key]} = context do
    Fake.update(context.fake, &%{&1 | access: [key]})

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {Fake, context.fake.agent}, port: context.fake.port, ip: :loopback},
        id: make_ref()
      )

    Map.put(context, :fake, %{context.fake | server: server})
  end

  step "the fake CLIProxyAPI refuses every management key saying {string}",
       %{args: [message]} = context do
    Fake.update(context.fake, &%{&1 | refuse: message})
    context
  end

  step "the fake CLIProxyAPI takes the management key again and the user retries", context do
    Fake.update(context.fake, &%{&1 | refuse: nil})
    {_, context} = call!(context, "retry")
    context
  end

  step "the fake CLIProxyAPI keeps no usage, saying {string}", %{args: [message]} = context do
    Fake.update(context.fake, &%{&1 | no_usage: message})
    context
  end

  step "the fake CLIProxyAPI answers the next {string} with {int} saying {string}",
       %{args: [request, status, message]} = context do
    answer(context, request, {status, %{"error" => message}})
  end

  step "the fake CLIProxyAPI hands out the sign-in address {string}", %{args: [url]} = context do
    answer(
      context,
      "GET /oauth/auth-url",
      {200, %{"status" => "ok", "url" => url, "state" => "st-x"}}
    )
  end

  step "the {string} key {string} was added first on the proxy since",
       %{args: [provider, key]} = context do
    group = %{"keys" => [%{"api-key" => key}]}
    Fake.update(context.fake, fn fake -> update_in(fake.keys[provider], &[group | &1 || []]) end)
    context
  end

  step "the fake CLIProxyAPI holds its release downloads", context do
    Fake.update(context.fake, &%{&1 | hold: true})
    context
  end

  step "the fake CLIProxyAPI refuses API keys saying {string}", %{args: [message]} = context do
    Fake.update(context.fake, &%{&1 | refuse_keys: message})
    context
  end

  step "CLIProxyAPI 8.2.0 is released", context do
    Fake.update(context.fake, &%{&1 | latest: "v8.2.0"})
    context
  end

  step "the CLIProxyAPI 8.1.35 release for this machine, with its checksums", context do
    release(context, :match, @version)
  end

  step "the CLIProxyAPI 8.1.35 release for this machine, with a checksum that does not match it",
       context do
    release(context, :mismatch, @version)
  end

  step "the CLIProxyAPI 8.2.0 release for this machine, with its checksums", context do
    release(context, :match, "8.2.0")
  end

  step "the CLIProxyAPI 8.2.0 release for this machine, with a checksum that does not match it",
       context do
    release(context, :mismatch, "8.2.0")
  end

  step "the CLIProxyAPI plugin runs without a binary", context do
    context
    |> save(run_settings(context, ""))
    |> turn_on()
    |> await_status(&(&1["state"] == "running"))
  end

  step "the user updates CLIProxyAPI to 8.2.0 on the page", context do
    use_release(context, "8.2.0")
  end

  step "the user goes back to CLIProxyAPI 8.1.35 on the page", context do
    use_release(context, @version)
  end

  step "the user tries to go back to CLIProxyAPI 8.1.35 on the page", context do
    {reply, context} = call(context, "useRelease", %{"version" => @version})
    Map.put(context, :reply, reply)
  end

  step "the page refuses, saying {string}", %{args: [text]} = context do
    assert {:error, message, _} = context.reply
    assert message =~ text
    context
  end

  step "the user sets the CLIProxyAPI plugin to run the fake binary", context do
    context
    |> save(%{"binaryPath" => @binary})
    |> await_status(&(&1["source"] == "setting" and &1["state"] == "running"))
  end

  step "the user clears the CLIProxyAPI plugin's binary", context do
    context
    |> save(%{"binaryPath" => ""})
    |> await_status(&(&1["source"] == "download" and &1["state"] == "running"))
  end

  step "the proxy runs the binary it was set to", context do
    assert %{"state" => "running", "source" => "setting", "binary" => @binary, "version" => nil} =
             status(context)

    context
  end

  step "the page says CLIProxyAPI 8.2.0 was not installed, saying {string}",
       %{args: [text]} = context do
    context = await_status(context, &match?(%{"state" => "failed"}, &1["update"]))

    assert %{"update" => %{"version" => "8.2.0", "message" => message}, "state" => "running"} =
             status(context)

    assert message =~ text
    context
  end

  step "the same proxy still runs from {string} in the plugin's data folder",
       %{args: [path]} = context do
    status = status(context)
    assert status["pid"] == context.pid
    assert status["binary"] == Path.join(dir(), path)
    assert length(runs()) == 1
    context
  end

  step "the page offers no update", context do
    assert status(context)["latest"] == nil
    context
  end

  step "CLIProxyAPI 8.1.35 was downloaded once", context do
    archives =
      for %{"path" => "/releases/v" <> rest} <- Fake.requests(context.fake),
          String.starts_with?(rest, @version <> "/CLIProxyAPI_"),
          do: rest

    assert length(archives) == 1
    context
  end

  step "nothing of CLIProxyAPI 8.2.0 is left in the plugin's data folder", context do
    refute File.exists?(Path.join([dir(), "bin", "8.2.0"]))
    refute File.exists?(Path.join(dir(), "download"))
    context
  end

  step "the proxy has the {string} account {string}", %{args: [provider, email]} = context do
    account = %{
      "id" => "#{provider}-#{email}.json",
      "name" => "#{provider}-#{email}.json",
      "provider" => provider,
      "email" => email,
      "status" => "active",
      "disabled" => false
    }

    Fake.update(context.fake, &%{&1 | credentials: &1.credentials ++ [account]})
    refresh(context)
  end

  step "the proxy handed out these requests today:", %{datatable: table} = context do
    records =
      for row <- maps(table) do
        %{
          "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "auth_id" => row["account"],
          "model" => row["model"],
          "failed" => row["failed"] == "true",
          "tokens" => %{
            "input_tokens" => String.to_integer(row["input"]),
            "output_tokens" => String.to_integer(row["output"])
          }
        }
      end

    Fake.update(context.fake, &%{&1 | queue: &1.queue ++ records})
    context
  end

  # --- Usage (providers/usage_steps.exs opens it) ---

  step "no agent has a transcript on this machine", context do
    empty = Path.join(context.mc.home, "no-transcripts")

    World.merge_settings(%{
      "providers" => %{
        "claudeAgent" => %{"homePath" => Path.join(empty, "claude")},
        "codex" => %{"homePath" => Path.join(empty, "codex")}
      },
      "providerInstances" => %{
        "grok" => %{
          "driver" => "grok",
          "environment" => [%{"name" => "GROK_HOME", "value" => Path.join(empty, "grok")}]
        }
      }
    })

    Mc.ensure(HalC2.Usage)
    context
  end

  step "Usage shows {string} beside the totals with {int} requests and {int} tokens",
       %{args: [label, requests, tokens]} = context do
    {source, buckets} = proxy_usage(context.usage)
    assert source["label"] == label
    assert source["status"] == "ok"
    assert Enum.sum_by(buckets, & &1["records"]) == requests

    assert Enum.sum_by(buckets, fn %{"totals" => t} ->
             t["uncachedInputTokens"] + t["cachedInputTokens"] + t["cacheCreationTokens"] +
               t["outputTokens"]
           end) == tokens

    context
  end

  step "Usage shows what each of the proxy's accounts used, the most tokens first:",
       %{datatable: table} = context do
    {source, _buckets} = proxy_usage(context.usage)

    expected =
      for row <- maps(table),
          do:
            {row["account"], String.to_integer(row["requests"]), String.to_integer(row["tokens"])}

    assert Enum.map(source["accounts"], &{&1["account"], &1["requests"], &1["totalTokens"]}) ==
             expected

    context
  end

  step "the proxy's {string} requests are in the hour they were handed out",
       %{args: [model]} = context do
    now = DateTime.utc_now()
    hour = %{now | minute: 0, second: 0, microsecond: {0, 0}}
    since = DateTime.add(hour, -23, :hour)
    until = DateTime.add(hour, 1, :hour)

    {{:ok, usage}, context} =
      World.call(context, "server.getUsageSummary", %{
        "sinceDay" => Date.to_iso8601(DateTime.to_date(since)),
        "untilDay" => Date.to_iso8601(DateTime.to_date(until)),
        "timeZone" => "UTC",
        "resolution" => "hour",
        "sinceTime" => DateTime.to_iso8601(since),
        "untilTime" => DateTime.to_iso8601(until)
      })

    {_, buckets} = proxy_usage(usage)
    assert [bucket] = Enum.filter(buckets, &(&1["model"] == model))
    {:ok, start, _} = DateTime.from_iso8601(bucket["hourStart"])
    assert DateTime.compare(start, hour) == :eq
    context
  end

  step "Usage marks the proxy as counted by the agents' own transcripts", context do
    {source, buckets} = proxy_usage(context.usage)
    assert source["countsInTotals"] == false
    # Its buckets are its own, never Claude's or Codex's.
    assert Enum.all?(buckets, &(&1["provider"] == "cliproxyapi"))
    context
  end

  step "the proxy handed out a failed request with credentials in its diagnostics", context do
    record = %{
      "request_id" => "req-secret",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "auth_id" => "claude-user@example.com.json",
      "provider" => "claude",
      "model" => "claude-sonnet-4",
      "failed" => true,
      "status_code" => 429,
      "latency_ms" => 300,
      "ttft_ms" => 40,
      "estimated_cost_usd" => 0.25,
      "api_key" => "sk-upstream-secret",
      "response_headers" => %{"authorization" => "Bearer header-secret"},
      "fail" => %{
        "code" => "rate_limited",
        "status_code" => 429,
        "message" => "Bearer request-secret api_key=sk-query-secret",
        "body" => %{"api_key" => "sk-body-secret", "detail" => "raw upstream body"}
      },
      "tokens" => %{
        "input_tokens" => 50,
        "output_tokens" => 10,
        "cached_tokens" => 5,
        "total_tokens" => 65
      }
    }

    Fake.update(context.fake, &%{&1 | queue: &1.queue ++ [record]})
    context
  end

  step "the proxy reports {int} requests in flight", %{args: [count]} = context do
    Fake.update(context.fake, &%{&1 | in_flight: List.duplicate(%{}, count)})
    context
  end

  step "the page shows sanitized recent requests and their summary", context do
    view = view(context)

    assert %{
             "summary" => %{
               "requests" => 1,
               "failed" => 1,
               "successRate" => +0.0,
               "tokens" => 65,
               "inputTokens" => 50,
               "outputTokens" => 10,
               "cachedTokens" => 5,
               "avgLatencyMs" => 300.0,
               "p95LatencyMs" => 300,
               "avgTtftMs" => 40.0,
               "estimatedCostUsd" => 0.25,
               "inFlight" => 2
             },
             "items" => [item]
           } = view["requests"]

    assert %{
             "id" => "req-secret",
             "statusCode" => 429,
             "errorCode" => "rate_limited",
             "error" => "Bearer [redacted] api_key=[redacted]"
           } = item

    refute Map.has_key?(item, "api_key")
    refute Map.has_key?(item, "response_headers")
    assert status(context)["inFlight"] == 2
    context
  end

  step "the page never shows diagnostic credentials", context do
    encoded = JSON.encode!(view(context))

    for secret <- [
          "sk-upstream-secret",
          "header-secret",
          "request-secret",
          "sk-query-secret",
          "sk-body-secret",
          "raw upstream body"
        ] do
      refute encoded =~ secret
    end

    context
  end

  step "the proxy logs {string} and the page refreshes", %{args: [line]} = context do
    Fake.update(context.fake, &%{&1 | logs: &1.logs ++ [line]})
    refresh(context)
  end

  step "the proxy exits saying {string}", %{args: [_line]} = context do
    # The fake says "fatal: the proxy failed" as it exits on USR1.
    fail_now(context)
  end

  # The fake run on that port again finds it taken as it starts, as the real proxy does
  # when another program listens there.
  step "another program takes the proxy's port and the proxy restarts", context do
    port = config()["server"]["port"]
    File.write!(Path.join(dir(), "fake-taken-#{port}"), "")
    context |> Map.put(:taken_port, port) |> fail_now()
  end

  # --- the port ------------------------------------------------------------------------

  step "the CLIProxyAPI plugin is set to run the fake binary without a port", context do
    save(context, %{"mode" => "run", "binaryPath" => @binary})
  end

  # Nothing answers on the port the plugin picked, so the proxy runs but never answers.
  step "the CLIProxyAPI plugin runs the fake binary without a port", context do
    context
    |> save(%{"mode" => "run", "binaryPath" => @binary})
    |> turn_on()
    |> await_status(&(&1["state"] == "starting"))
  end

  step "the plugin's data folder holds the config of a proxy that ran on port {int}",
       %{args: [port]} = context do
    # As the proxy writes it back after its API changed it: YAML, not the plugin's JSON.
    # Another block's port comes first: only the server's is the proxy's.
    File.write!(
      Path.join(dir(), "config.yaml"),
      "config-version: 8\npprof:\n    port: 6060\nserver:\n    host: 127.0.0.1\n    port: #{port}\n"
    )

    context
  end

  # The fake's management API stands for another CLIProxyAPI on the port the plugin
  # picked: the fake binary started there runs, but the fake answers.
  step "the plugin picked the fake CLIProxyAPI's port", context do
    File.mkdir_p!(dir())
    File.write!(Path.join(dir(), "port"), "#{context.fake.port}\n")
    context
  end

  step "the config listens on 127.0.0.1 at the port the plugin picked", context do
    port = picked()
    assert config()["server"] == %{"host" => "127.0.0.1", "port" => port}
    assert status(context)["address"] == "http://127.0.0.1:#{port}"
    Map.put(context, :picked, port)
  end

  step "the config listens on 127.0.0.1 at the port the plugin picked before", context do
    assert picked() == context.picked
    assert config()["server"] == %{"host" => "127.0.0.1", "port" => context.picked}
    context
  end

  step "the config listens on 127.0.0.1 at port {int}", %{args: [port]} = context do
    assert picked() == port
    assert config()["server"] == %{"host" => "127.0.0.1", "port" => port}
    context
  end

  step "the agent of {string} is sent to the port the plugin picked", %{args: [id]} = context do
    assert HalC2.Settings.instance_env(id)["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:#{picked()}"
    context
  end

  step "the proxy runs on another port the plugin picked", context do
    old = context.taken_port

    context =
      await_status(
        context,
        &(&1["address"] != "http://127.0.0.1:#{old}" and is_integer(&1["pid"]))
      )

    port = picked()
    assert port != old
    assert config()["server"]["port"] == port
    assert alive?(status(context)["pid"])
    context
  end

  # No restart is waiting: the supervisor holds no timer, and no fake it ran still runs.
  step "the proxy is not started again", context do
    assert %{"state" => "failed", "pid" => nil, "taken" => true} =
             HalC2Plugins.CliProxyApi.Proxy.status()

    assert :sys.get_state(HalC2Plugins.CliProxyApi.Proxy).timer == nil
    refute Enum.any?(runs(), &alive?(&1.pid))
    context
  end

  step "the proxy runs on port {int}", %{args: [port]} = context do
    context = await_status(context, &is_integer(&1["pid"]))
    assert config()["server"]["port"] == port
    assert alive?(status(context)["pid"])
    context
  end

  step "the fake CLIProxyAPI holds custom user config", context do
    custom = %{
      "routing" => %{"strategy" => "round-robin", "cooldown" => 30},
      "requests" => %{"max-retries" => 4},
      "observability" => %{"logs" => %{"user-detail" => true}, "custom" => "kept"},
      "oauth" => %{"custom" => "kept"},
      "upstream" => %{"timeout" => 60}
    }

    Fake.update(context.fake, &%{&1 | config: custom})
    context
  end

  step "the user chooses the {string} routing strategy", %{args: [strategy]} = context do
    {_, context} = call!(context, "setRouting", %{"strategy" => strategy})
    context
  end

  step "the page shows the routing strategy {string}", %{args: [strategy]} = context do
    assert status(context)["routingStrategy"] == strategy
    context
  end

  step "the proxy config preserves user sections and the routing strategy {string}",
       %{args: [strategy]} = context do
    config = config()
    assert config["routing"] == %{"strategy" => strategy, "cooldown" => 30}
    assert config["requests"] == %{"max-retries" => 4}
    assert config["upstream"] == %{"timeout" => 60}
    assert config["oauth"]["custom"] == "kept"
    assert config["observability"]["custom"] == "kept"
    assert config["observability"]["logs"]["user-detail"] == true
    assert config["observability"]["logs"]["logging-to-file"] == true
    context
  end

  # --- the page ------------------------------------------------------------------------

  step "the page refreshes {int} times", %{args: [n]} = context do
    Enum.reduce(1..n, context, fn _, context -> refresh(context) end)
  end

  step("the page refreshes", context, do: refresh(context))

  step "the user signs in to {string} from the page", %{args: [provider]} = context do
    {reply, context} = call!(context, "signIn", %{"provider" => provider})
    Map.put(context, :sign_in, reply)
  end

  step "the user signs in to {string} for credential {string} at auth index {int}",
       %{args: [provider, name, index]} = context do
    {reply, context} =
      call!(context, "signIn", %{"provider" => provider, "name" => name, "authIndex" => index})

    Map.put(context, :sign_in, reply)
  end

  step "the fake CLIProxyAPI offers a {string} OAuth provider {string} named {string}",
       %{args: [flow, id, label]} = context do
    Fake.update(context.fake, fn fake ->
      plugin = %{"oauthProviders" => [%{"id" => id, "label" => label, "flow" => flow}]}

      %{
        fake
        | plugins: fake.plugins ++ [plugin],
          device_providers:
            if(flow == "device",
              do: MapSet.put(fake.device_providers, id),
              else: fake.device_providers
            )
      }
    end)

    context
  end

  step "the page offers the OAuth provider {string} named {string} with a {string} flow",
       %{args: [id, label, flow]} = context do
    assert %{"id" => ^id, "label" => ^label, "flow" => ^flow} =
             Enum.find(status(context)["oauthProviders"], &(&1["id"] == id))

    context
  end

  step "the page gives a device sign-in for {string} with the code {string}",
       %{args: [provider, code]} = context do
    assert %{
             "provider" => ^provider,
             "flow" => "device",
             "userCode" => ^code,
             "expiresIn" => 900,
             "status" => "wait"
           } = context.sign_in

    assert view(context)["signIn"]["state"] == context.sign_in["state"]
    context
  end

  step "the provider approves the device sign-in", context do
    Fake.approve(context.fake, context.sign_in["state"])
    context
  end

  step "the proxy was asked to start sign-in for credential {string} at auth index {int}",
       %{args: [name, index]} = context do
    assert Enum.any?(Fake.requests(context.fake), fn request ->
             request["method"] == "GET" and request["path"] =~ "/oauth/auth-url" and
               request["query"]["name"] == name and
               request["query"]["auth_index"] == to_string(index)
           end)

    context
  end

  step "the user tries to sign in to {string} from the page", %{args: [provider]} = context do
    {reply, context} = call(context, "signIn", %{"provider" => provider})
    Map.put(context, :reply, reply)
  end

  step "the fake CLIProxyAPI hands out a localhost callback sign-in address", context do
    {:ok, sock} = :gen_tcp.listen(0, [{:ip, {127, 0, 0, 1}}, reuseaddr: true])
    {:ok, port} = :inet.port(sock)
    :gen_tcp.close(sock)

    redirect_uri = "http://localhost:#{port}/callback"
    key = "st-auto-#{port}"

    url =
      "https://example.invalid/oauth/claude?redirect_uri=#{URI.encode_www_form(redirect_uri)}&state=#{key}"

    Fake.update(context.fake, fn st ->
      %{
        st
        | oauth: Map.put(st.oauth, key, %{"status" => "wait", "provider" => "claude"}),
          next:
            Map.update(
              st.next,
              "GET /oauth/auth-url",
              [{200, %{"status" => "ok", "url" => url, "state" => key}}],
              &(&1 ++ [{200, %{"status" => "ok", "url" => url, "state" => key}}])
            )
      }
    end)

    Map.put(context, :callback_port, port)
  end

  step "the sign-in is listening for a localhost callback", context do
    assert context.sign_in["callbackListening"] == true
    assert view(context)["signIn"]["callbackListening"] == true
    context
  end

  step "the browser opens the localhost callback with code {string}", %{args: [code]} = context do
    port = context.callback_port
    key = state(context)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)

    request =
      "GET /callback?code=#{code}&state=#{key} HTTP/1.1\r\nHost: localhost:#{port}\r\nConnection: close\r\n\r\n"

    :ok = :gen_tcp.send(socket, request)
    response = recv_all_http(socket, <<>>)
    :gen_tcp.close(socket)
    Map.put(context, :callback_response, response)
  end

  step "the browser receives a signed-in confirmation page", context do
    assert context.callback_response =~ "HTTP/1.1 200 OK"
    assert context.callback_response =~ "Signed in"
    context
  end

  step "the localhost callback port is free again", context do
    await_port_free(context.callback_port, 50)
    context
  end

  step "the user pastes the address the browser ended on", context do
    finish(context, "http://localhost:54545/callback?code=abc&state=#{state(context)}")
  end

  step "the user pastes an address the provider ended with the error {string}",
       %{args: [error]} = context do
    finish(context, "http://localhost:1455/auth/callback?error=#{error}&state=#{state(context)}")
  end

  step "the user cancels the sign-in from the page", context do
    {_, context} = call!(context, "cancelSignIn")
    context
  end

  step "the user switches the account {string} off", %{args: [email]} = context do
    {_, context} =
      call!(context, "toggleAccount", %{
        "name" => account(context, email)["name"],
        "disabled" => true
      })

    context
  end

  step "the user removes the account {string}", %{args: [email]} = context do
    {_, context} = call!(context, "removeAccount", %{"name" => account(context, email)["name"]})
    context
  end

  step "the proxy has an unhealthy {string} account {string} at auth index {int}",
       %{args: [provider, email, index]} = context do
    account = %{
      "id" => "#{provider}-#{email}.json",
      "name" => "#{provider}-#{email}.json",
      "provider" => provider,
      "email" => email,
      "label" => "Work account",
      "account" => "team",
      "status" => "error",
      "status_message" => "Cooling down",
      "disabled" => false,
      "unavailable" => true,
      "auth_index" => index,
      "priority" => 3,
      "weight" => 2,
      "note" => "Secondary pool",
      "success" => 9,
      "failed" => 3,
      "recent_requests" => 12,
      "next_retry_after" => 60,
      "requires_sign_in" => true,
      "inference_verified" => false,
      "quota" => %{"label" => "Team quota", "used" => 12, "api_key" => "quota-secret"}
    }

    Fake.update(context.fake, &%{&1 | credentials: &1.credentials ++ [account]})
    refresh(context)
  end

  step "the user verifies the account {string}", %{args: [email]} = context do
    current = account(context, email)

    {_, context} =
      call!(context, "verifyAccount", %{
        "name" => current["name"],
        "authIndex" => current["authIndex"]
      })

    context
  end

  step "the user refreshes the account {string}", %{args: [email]} = context do
    current = account(context, email)

    {_, context} =
      call!(context, "refreshAccount", %{
        "name" => current["name"],
        "authIndex" => current["authIndex"]
      })

    context
  end

  step "the user resets the cooldown for the account {string}", %{args: [email]} = context do
    current = account(context, email)
    {_, context} = call!(context, "resetCooldown", %{"authIndex" => current["authIndex"]})
    context
  end

  step "the account {string} is verified", %{args: [email]} = context do
    assert %{"inferenceVerified" => true, "statusMessage" => "Inference verified"} =
             account(context, email)

    context
  end

  step "the account {string} is healthy again", %{args: [email]} = context do
    assert %{
             "requiresSignIn" => false,
             "unavailable" => false,
             "nextRetryAfter" => 0,
             "status" => "active"
           } = account(context, email)

    context
  end

  step "the page shows rich account health without credentials", context do
    current = account(context, "user@example.com")

    assert %{
             "label" => "Work account",
             "account" => "team",
             "priority" => 3,
             "weight" => 2,
             "note" => "Secondary pool",
             "success" => 9,
             "failed" => 3,
             "recentRequests" => 12,
             "quota" => %{"label" => "Team quota", "used" => 12}
           } = current

    refute JSON.encode!(view(context)) =~ "quota-secret"
    context
  end

  step "the user adds the {string} API key {string} with the base URL {string}",
       %{args: [provider, key, base]} = context do
    {_, context} =
      call!(context, "addKey", %{"provider" => provider, "apiKey" => key, "baseUrl" => base})

    context
  end

  step "the user adds an {string} key {string} in group {string} with priority {int} and model {string} aliased {string}",
       %{args: [provider, key, group, priority, model, nick]} = context do
    {_, context} =
      call!(context, "addKey", %{
        "provider" => provider,
        "apiKey" => key,
        "groupName" => group,
        "priority" => priority,
        "models" => [%{"name" => model, "alias" => nick}]
      })

    context
  end

  step "the page shows the {string} key group {string} with priority {int} and model {string} aliased {string}",
       %{args: [provider, group, priority, model, nick]} = context do
    assert [
             %{
               "provider" => ^provider,
               "groupName" => ^group,
               "priority" => ^priority,
               "models" => [%{"name" => ^model, "alias" => ^nick}],
               "masked" => "sk-g…mnop",
               "disabled" => false
             }
           ] = view(context)["keys"]

    context
  end

  step "the user adds the {string} API key {string}", %{args: [provider, key]} = context do
    {reply, context} = call(context, "addKey", %{"provider" => provider, "apiKey" => key})
    Map.put(context, :reply, reply)
  end

  step "the user removes the {string} key {string}", %{args: [provider, masked]} = context do
    key = Enum.find(view(context)["keys"], &(&1["provider"] == provider and masked in &1["keys"]))
    assert key

    {_, context} =
      call!(context, "removeKey", %{"provider" => provider, "id" => key["id"]})

    context
  end

  step "the user clears the log", context do
    {_, context} = call!(context, "clearLogs")
    context
  end

  step "the user adds {string} back from the page", %{args: [label]} = context do
    name = Enum.find(status(context)["instances"], &(&1["label"] == label))["name"]
    {_, context} = call!(context, "addInstance", %{"name" => name})
    context
  end

  step "the user adds standalone provider {string}", %{args: [name]} = context do
    {_, context} = call!(context, "addInstance", %{"name" => name})
    context
  end

  step "the standalone OpenCode provider uses the proxy with the plugin's client key", context do
    assert instance("plugin_cliproxyapi_opencode")["driver"] == "opencode"

    assert HalC2.Settings.instance_env("plugin_cliproxyapi_opencode") == %{
             "OPENAI_BASE_URL" => status(context)["address"] <> "/v1",
             "OPENAI_API_KEY" => client_key(),
             "ANTHROPIC_BASE_URL" => status(context)["address"],
             "ANTHROPIC_AUTH_TOKEN" => client_key(),
             "ANTHROPIC_API_KEY" => "",
             "GEMINI_API_KEY" => client_key(),
             "GOOGLE_GEMINI_BASE_URL" => status(context)["address"]
           }

    context
  end

  # --- local-provider takeover ----------------------------------------------------------

  step "the local providers are installed:", %{datatable: table} = context do
    providers = maps(table)
    context = Map.put(context, :local_providers, providers)

    context =
      if Enum.any?(providers, &(&1["driver"] == "acpRegistry")),
        do: acp_registry(context),
        else: context

    write(context, fn settings ->
      Enum.reduce(providers, settings, fn provider, settings ->
        config = %{"binaryPath" => @binary}

        config =
          if provider["agent"] == "",
            do: config,
            else: Map.merge(config, %{"agentId" => provider["agent"], "commandPath" => @binary})

        config =
          if provider["name"] == "claude",
            do: Map.put(config, "homePath", "/home/user/.claude"),
            else: config

        put_in(settings, [Access.key("providerInstances", %{}), provider["instance"]], %{
          "driver" => provider["driver"],
          "displayName" => provider["name"],
          "enabled" => true,
          "config" => config
        })
      end)
    end)
  end

  step "the user enables local provider takeover", context do
    {_, context} = call!(context, "setTakeOver", %{"enabled" => true})
    context
  end

  step "the user enables local provider takeover only for {string}",
       %{args: [providers]} = context do
    providers = providers |> String.split(",") |> Enum.map(&String.trim/1)

    {_, context} =
      call!(context, "setTakeOver", %{"enabled" => true, "providers" => providers})

    context
  end

  step "the user disables local provider takeover", context do
    {_, context} = call!(context, "setTakeOver", %{"enabled" => false})
    context
  end

  step "the page shows local provider {string} as {string} on {string}",
       %{args: [name, state, instance]} = context do
    assert %{
             "name" => ^name,
             "state" => ^state,
             "status" => ^state,
             "instanceId" => ^instance,
             "localInstanceId" => ^instance
           } = Enum.find(status(context)["instances"], &(&1["name"] == name))

    context
  end

  step "the local provider routes point at the proxy without duplicates", context do
    {:ok, %{"routes" => routes}} = HalC2.Plugins.Host.provider_routes(@id, "list", %{})
    expected = Enum.map(context.local_providers, & &1["instance"])
    {:ok, %{"targets" => targets}} = HalC2.Plugins.Host.provider_routes(@id, "targets", %{})

    readiness = HalC2.Acp.Catalog.readiness(instance("gemini-local")["config"] || %{})

    assert routes |> Map.keys() |> Enum.sort() == Enum.sort(expected),
           inspect(
             %{targets: targets, status: status(context)["instances"], readiness: readiness},
             pretty: true
           )

    refute Enum.any?(Map.keys(routes), &String.starts_with?(&1, "plugin_"))

    for provider <- context.local_providers do
      route = Map.fetch!(routes, provider["instance"])
      assert route["proxyBase"] == status(context)["address"]
      assert route["label"] == "CLIProxyAPI"
      assert_route(provider, route, status(context)["address"], client_key())
    end

    context
  end

  step "no local providers are routed through the plugin", context do
    assert {:ok, %{"routes" => %{}}} = HalC2.Plugins.Host.provider_routes(@id, "list", %{})
    context
  end

  step "the local provider {string} has no plugin route", %{args: [instance]} = context do
    {:ok, %{"routes" => routes}} = HalC2.Plugins.Host.provider_routes(@id, "list", %{})
    refute Map.has_key?(routes, instance)
    context
  end

  step "the local Claude account files stay where the user keeps them", context do
    assert get_in(instance("claudeAgent"), ["config", "homePath"]) == "/home/user/.claude"
    {:ok, %{"routes" => routes}} = HalC2.Plugins.Host.provider_routes(@id, "list", %{})
    route = Map.fetch!(routes, "claudeAgent")
    refute Map.has_key?(route, "homePath")
    refute Map.has_key?(route, "config")
    context
  end

  # --- the models the proxy serves -------------------------------------------------------

  step "the fake CLIProxyAPI serves the models {string}", %{args: [ids]} = context do
    Fake.update(context.fake, &%{&1 | models: String.split(ids, ", ")})
    context
  end

  step "the fake CLIProxyAPI refuses agents saying {string}", %{args: [message]} = context do
    Fake.update(context.fake, &%{&1 | refuse_agents: message})
    context
  end

  step "a new account {string} on the fake CLIProxyAPI brings the model {string}",
       %{args: [email, model]} = context do
    account = %{"id" => email, "name" => email, "provider" => "claude", "email" => email}

    Fake.update(
      context.fake,
      &%{&1 | credentials: &1.credentials ++ [account], models: &1.models ++ [model]}
    )

    context
  end

  # The timer is an hour, so its message is sent here; the call after it answers once the
  # drain has ended.
  step "the CLIProxyAPI plugin's timer comes round {int} times", %{args: [n]} = context do
    for _ <- 1..n do
      send(server(), {:drain, :sys.get_state(server()).drain})
      status(context)
    end

    context
  end

  step "the proxy was asked for its models {int} times", %{args: [n]} = context do
    asked = Enum.filter(Fake.requests(context.fake), &(&1["path"] == "/v1/models"))
    assert length(asked) == n
    assert Enum.all?(asked, &(&1["authorization"] == "Bearer " <> client_key()))
    context
  end

  step "the user refreshes the models of {string}", %{args: [id]} = context do
    {_, context} =
      World.call!(context, "server.refreshProviders", %{
        "instanceId" => id,
        "refreshModels" => true
      })

    context
  end

  step "the user sets {string} to {string} on {string}", %{args: [name, value, id]} = context do
    write(context, fn settings ->
      update_in(settings, ["providerInstances", id, "environment"], fn environment ->
        (environment || []) ++ [%{"name" => name, "value" => value, "sensitive" => false}]
      end)
    end)
  end

  # The CLI is asked for its models beside the plugin's own work, so the list is waited
  # for as a client has it: in the config the MC pushes, and in its changes.
  step "the model picker of {string} comes to list:", %{args: [id], datatable: table} = context do
    rows = maps(table)
    sub = System.unique_integer([:positive])
    shape = %{"type" => "config", "mc" => Atom.to_string(node())}
    client = context |> World.client("pickers") |> Mc.sub(sub, shape)

    listed? = fn
      %{"id" => ^sub, "t" => "config", "config" => config} ->
        lists?(config["providers"], id, rows)

      %{"id" => ^sub, "t" => "config.providers", "providers" => list} ->
        lists?(list, id, rows)

      _ ->
        false
    end

    {_, client} =
      try do
        Mc.await(client, listed?, 15_000)
      rescue
        error in RuntimeError ->
          reraise ExUnit.AssertionError,
                  [
                    message:
                      "#{error.message}; the picker lists:\n#{inspect(entry(id)["models"], pretty: true)}"
                  ],
                  __STACKTRACE__
      end

    World.put_client(context, "pickers", client)
  end

  step "the model picker of {string} lists {string}", %{args: [id, slug]} = context do
    assert slug in picker(id)
    context
  end

  step "the model picker of {string} does not list {string}", %{args: [id, slug]} = context do
    refute slug in picker(id)
    context
  end

  step "the agent of {string} runs {string} as {string}",
       %{args: [id, family, model]} = context do
    env = HalC2.Settings.instance_env(id)
    assert env["ANTHROPIC_DEFAULT_#{String.upcase(family)}_MODEL"] == model
    context
  end

  step "the agent of {string} runs its own models", %{args: [id]} = context do
    env = HalC2.Settings.instance_env(id)
    refute Enum.any?(Map.keys(env), &String.starts_with?(&1, "ANTHROPIC_DEFAULT_"))
    context
  end

  # --- Settings → Providers --------------------------------------------------------------

  step "the user renamed {string} to {string}", %{args: [id, label]} = context do
    write(context, &put_in(&1, ["providerInstances", id, "displayName"], label))
  end

  step "the user has a Codex instance of their own as {string} named {string}",
       %{args: [id, label]} = context do
    write(context, fn settings ->
      Map.update(
        settings,
        "providerInstances",
        %{id => %{"driver" => "codex", "displayName" => label}},
        &Map.put(&1, id, %{"driver" => "codex", "displayName" => label})
      )
    end)
  end

  step "the user deletes {string} in Settings › Providers", %{args: [id]} = context do
    write(context, &Map.update!(&1, "providerInstances", fn all -> Map.delete(all, id) end))
  end

  # --- checks ----------------------------------------------------------------------------

  step "the proxy runs with the config in the plugin's data folder", context do
    assert [run] = runs()
    assert run.args == ["-config", Path.join(dir(), "config.yaml")]
    assert status(context)["pid"] == run.pid
    context
  end

  step "the config listens on 127.0.0.1 at the plugin's port, with remote management off",
       context do
    config = config()
    assert config["server"] == %{"host" => "127.0.0.1", "port" => context.fake.port}
    assert config["management"]["allow-remote"] == false
    assert config["access"]["api-keys"] == [client_key()]
    context
  end

  step "the config keeps the proxy's accounts in the plugin's data folder", context do
    assert config()["oauth"]["auth-dir"] == Path.join(dir(), "auths")
    assert File.dir?(Path.join(dir(), "auths"))
    context
  end

  step "the management key and the client key are files only the user can read", context do
    for file <- ["management.key", "client.key", "config.yaml"] do
      %File.Stat{mode: mode} = File.stat!(Path.join(dir(), file))
      assert Bitwise.band(mode, 0o777) == 0o600, "#{file} is #{Integer.to_string(mode, 8)}"
    end

    context
  end

  step "the proxy was given the management key and the data folder", context do
    assert [run] = runs()
    assert run.env == %{"MANAGEMENT_PASSWORD" => "set", "WRITABLE_PATH" => dir()}
    management = File.read!(Path.join(dir(), "management.key"))

    requests =
      Enum.filter(Fake.requests(context.fake), &String.starts_with?(&1["path"], "/v8/"))

    assert requests != []
    assert Enum.all?(requests, &(&1["authorization"] == "Bearer " <> management))

    context
  end

  step "the page shows the proxy {string}", %{args: [state]} = context do
    await_status(context, &(&1["state"] == state))
  end

  step "the page shows the proxy {string} saying {string}", %{args: [state, text]} = context do
    await_status(context, &(&1["state"] == state and (&1["message"] || "") =~ text))
  end

  step "the proxy runs again as a new process", context do
    old = context.pid
    context = await_status(context, &(is_integer(&1["pid"]) and &1["pid"] != old))
    assert alive?(status(context)["pid"])
    refute alive?(old)
    context
  end

  step "the proxy's process has ended", context do
    [run] = runs()
    refute alive?(run.pid)
    context
  end

  step "no proxy has run", context do
    assert runs() == []
    context
  end

  step "the proxy runs from {string} in the plugin's data folder", %{args: [path]} = context do
    context = await_status(context, &(&1["state"] == "running"))
    binary = Path.join(dir(), path)
    assert status(context)["binary"] == binary
    assert Bitwise.band(File.stat!(binary).mode, 0o111) != 0
    refute File.exists?(Path.join(dir(), "download"))
    context
  end

  step "nothing is installed in the plugin's data folder", context do
    refute File.exists?(Path.join(dir(), "bin"))
    refute File.exists?(Path.join(dir(), "download"))
    context
  end

  step "the page offers CLIProxyAPI {string} as an update", %{args: [version]} = context do
    assert status(context)["latest"] == version
    context
  end

  step "the page shows the proxy running CLIProxyAPI 8.1.35, the tested release", context do
    assert %{
             "state" => "running",
             "version" => @version,
             "pinned" => @version,
             "source" => "download",
             "update" => nil
           } = status(context)

    context
  end

  step "the page shows the proxy running CLIProxyAPI 8.2.0, not the tested 8.1.35", context do
    assert %{
             "state" => "running",
             "version" => "8.2.0",
             "pinned" => @version,
             "source" => "download",
             "update" => nil
           } = status(context)

    context
  end

  # The binary is the user's, so the page names no version for it: only the pinned one.
  step "the page shows the proxy running the binary it was set to, downloading nothing",
       context do
    assert %{"state" => "running", "version" => nil, "pinned" => @version, "source" => "setting"} =
             status(context)

    refute Enum.any?(Fake.requests(context.fake), &String.starts_with?(&1["path"], "/releases"))
    context
  end

  step "the proxy lets agents in with the plugin's client key", context do
    assert Fake.get(context.fake).access == [client_key()]
    context
  end

  step "the proxy lets agents in with {string} and the plugin's client key",
       %{args: [key]} = context do
    assert Fake.get(context.fake).access == [key, client_key()]
    context
  end

  step "the proxy lets agents in only with {string}", %{args: [key]} = context do
    assert Fake.get(context.fake).access == [key]
    context
  end

  step "the proxy was asked nothing after {string}", %{args: [request]} = context do
    last = Fake.requests(context.fake) |> List.last()

    assert last["method"] <> " " <> String.replace_prefix(last["path"], "/v8/management", "") ==
             request

    context
  end

  step "the proxy holds only the {string} key {string}", %{args: [provider, key]} = context do
    assert [%{"keys" => [%{"api-key" => ^key}]}] = Fake.get(context.fake).keys[provider]
    context
  end

  step "the proxy starts with the {string} key {string}", %{args: [provider, key]} = context do
    assert [%{"keys" => [%{"api-key" => ^key}]}] = config()["api-keys"][provider]
    context
  end

  # Its management calls only: the model list is an agent's call, made with the client key.
  step "the proxy was asked with the management key {string}", %{args: [key]} = context do
    {management, others} =
      Enum.split_with(Fake.requests(context.fake), &String.starts_with?(&1["path"], "/v8/"))

    assert management != []
    assert Enum.all?(management, &(&1["authorization"] == "Bearer " <> key))
    refute Enum.any?(others, &(&1["authorization"] == "Bearer " <> key))
    context
  end

  step "the proxy was refused once", context do
    assert [_] =
             Enum.filter(Fake.requests(context.fake), &String.starts_with?(&1["path"], "/v8/"))

    context
  end

  step "the fake CLIProxyAPI was asked nothing", context do
    assert Fake.requests(context.fake) == []
    context
  end

  step "the page gives the proxy's sign-in address for {string}", %{args: [provider]} = context do
    assert context.sign_in["url"] =~ "/oauth/#{provider}?state="
    assert view(context)["signIn"]["status"] == "wait"
    context
  end

  # The proxy's own callback page (`is_webui`) answers only on its machine; the
  # address pasted back works from any client.
  step "the sign-in is one the user finishes by pasting the address", context do
    [start] = Enum.filter(Fake.requests(context.fake), &(&1["path"] =~ "/oauth/auth-url"))
    refute Map.has_key?(start["query"], "is_webui")
    context
  end

  step "the page lists the {string} account {string}", %{args: [provider, email]} = context do
    assert %{"provider" => ^provider, "disabled" => false} = account(context, email)
    context
  end

  step "the page lists the account {string} as off", %{args: [email]} = context do
    assert %{"disabled" => true} = account(context, email)
    context
  end

  step "the page lists no accounts", context do
    assert view(context)["accounts"] == []
    context
  end

  step "no sign-in is waiting", context do
    assert view(context)["signIn"] == nil
    context
  end

  step "the sign-in failed saying {string}", %{args: [text]} = context do
    assert %{"status" => "error", "error" => error} = view(context)["signIn"]
    assert error =~ text
    context
  end

  step "the proxy was told to forget the sign-in", context do
    state = context.sign_in["url"] |> URI.parse() |> Map.get(:query) |> URI.decode_query()

    assert Enum.any?(
             Fake.requests(context.fake),
             &(&1["method"] == "DELETE" and &1["path"] =~ "/oauth/session" and
                 &1["query"]["state"] == state["state"])
           )

    context
  end

  step "the page shows today's usage:", %{datatable: table} = context do
    today = Date.utc_today() |> Date.to_iso8601()

    shown =
      for row <- view(context)["usage"], row["day"] == today do
        %{
          "account" => row["account"],
          "model" => row["model"],
          "requests" => to_string(row["requests"]),
          "failed" => to_string(row["failed"]),
          "input" => to_string(row["inputTokens"]),
          "output" => to_string(row["outputTokens"])
        }
      end

    assert Enum.sort(shown) == Enum.sort(maps(table))
    context
  end

  step "the page shows no usage, saying {string}", %{args: [text]} = context do
    view = view(context)
    assert view["usage"] == []
    assert view["usageNote"] =~ text
    context
  end

  step "the page shows the {string} key {string} with the base URL {string}",
       %{args: [provider, masked, base]} = context do
    assert [%{"provider" => ^provider, "keys" => [^masked], "baseUrl" => ^base}] =
             view(context)["keys"]

    context
  end

  step "the page never shows the key {string}", %{args: [key]} = context do
    refute JSON.encode!(view(context)) =~ key
    refute JSON.encode!(status(context)) =~ key
    context
  end

  step "the page shows no upstream keys", context do
    assert view(context)["keys"] == []
    context
  end

  step "the page's call fails saying {string}", %{args: [text]} = context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ text
    context
  end

  step "the page shows the log line {string}", %{args: [line]} = context do
    assert line in view(context)["logs"]
    context
  end

  step "the page shows no log lines", context do
    assert view(context)["logs"] == []
    context
  end

  # The page shows the proxy's own last lines while the management log is empty. The
  # version line reaches the plugin only at a drain, and the timer is an hour, so the
  # step drains on purpose: the trace says when the line is in the proxy supervisor's
  # hands, and the `refresh` after it answers once that drain has read it. A line
  # already there is read by the first drain.
  step "the page shows the proxy's own output in place of the log", context do
    line = "CLIProxyAPI Version: 8.1.35 (fake)"
    proxy = Process.whereis(HalC2Plugins.CliProxyApi.Proxy)
    :erlang.trace(proxy, true, [:receive])

    context =
      try do
        {view, context} = call!(context, "refresh")

        if line in (view["status"]["output"] || []) do
          context
        else
          assert_receive {:trace, ^proxy, :receive, {_, {:data, {:eol, ^line}}}}, 5_000
          {_view, context} = call!(context, "refresh")
          context
        end
      after
        :erlang.trace(proxy, false, [:receive])
      end

    view = view(context)
    assert line in (view["status"]["output"] || [])
    assert view["logs"] == []
    context
  end

  step "Settings › Providers has {string} named {string}", %{args: [id, label]} = context do
    assert %{"displayName" => ^label} = instance(id)
    context
  end

  step "Settings › Providers has no {string}", %{args: [id]} = context do
    refute instance(id)
    context
  end

  step "the agent of {string} is sent to the proxy with the plugin's client key and no API key",
       %{args: [id]} = context do
    env = HalC2.Settings.instance_env(id)
    assert instance(id)["driver"] == "claudeAgent"
    assert env["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:#{context.fake.port}"
    assert env["ANTHROPIC_AUTH_TOKEN"] == client_key()
    assert env["ANTHROPIC_API_KEY"] == ""
    context
  end

  step "the agent of {string} keeps its Claude home in the plugin's data folder",
       %{args: [id]} = context do
    assert HalC2.Settings.instance_setting(id, "homePath") == Path.join(dir(), "claude")
    context
  end

  step "the agent of {string} uses the proxy as its model provider, with the plugin's client key",
       %{args: [id]} = context do
    assert instance(id)["driver"] == "codex"
    args = HalC2.Settings.instance_setting(id, "launchArgs")
    assert args =~ "-c model_provider=cliproxyapi"
    assert args =~ "model_providers.cliproxyapi.base_url=http://127.0.0.1:#{context.fake.port}/v1"
    assert args =~ "model_providers.cliproxyapi.env_key=CLIPROXYAPI_API_KEY"
    assert HalC2.Settings.instance_env(id)["CLIPROXYAPI_API_KEY"] == client_key()
    context
  end

  step "the agent of {string} is sent to {string}", %{args: [id, url]} = context do
    case instance(id)["driver"] do
      "claudeAgent" ->
        assert HalC2.Settings.instance_env(id)["ANTHROPIC_BASE_URL"] == url

      "codex" ->
        assert HalC2.Settings.instance_setting(id, "launchArgs") =~
                 "model_providers.cliproxyapi.base_url=#{url} "
    end

    context
  end

  step "the page shows {string} as removed", %{args: [label]} = context do
    await_status(context, fn status ->
      Enum.any?(status["instances"], &(&1["label"] == label and &1["state"] == "dismissed"))
    end)
  end

  step "the page shows {string} as not added, saying {string}",
       %{args: [label, text]} = context do
    await_status(context, fn status ->
      Enum.any?(
        status["instances"],
        &(&1["label"] == label and &1["state"] in ["taken", "withheld"] and
            &1["message"] =~ text)
      )
    end)
  end

  step "the page shows {string} as not removed, saying {string}",
       %{args: [label, text]} = context do
    await_status(context, fn status ->
      Enum.any?(
        status["instances"],
        &(&1["label"] == label and &1["state"] == "remove_failed" and
            &1["message"] =~ text)
      )
    end)
  end

  # --- helpers ---------------------------------------------------------------------------

  defp lists?(providers, id, rows) do
    models = Enum.find(providers, %{}, &(&1["instanceId"] == id))["models"] || []

    Enum.all?(rows, fn row ->
      Enum.any?(models, fn model ->
        model["slug"] == row["model"] and model["name"] == row["name"] and
          (model["resolvedModel"] || "") == row["runs"] and
          model["isLegacy"] == (row["older"] == "yes")
      end)
    end)
  end

  defp picker(id) do
    for model <- entry(id)["models"], do: model["slug"]
  end

  defp entry(id) do
    entry = Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == id))
    assert entry, "#{id} is not a provider"
    entry
  end

  defp acp_registry(context) do
    served = Mc.tmp_dir(context.mc, "cliproxyapi-registry")

    File.write!(
      Path.join(served, "registry.json"),
      JSON.encode!(%{
        "version" => "1.0.0",
        "agents" => [
          %{
            "id" => "gemini-cli",
            "name" => "Gemini CLI",
            "version" => "1.2.3",
            "description" => "Gemini test agent",
            "authors" => ["Tests"],
            "distribution" => %{"npx" => %{"package" => "gemini-cli@1.2.3"}}
          }
        ]
      })
    )

    server =
      Mc.ensure(
        Supervisor.child_spec(
          {Bandit, plug: {Plug.Static, at: "/", from: served}, port: 0, ip: :loopback},
          id: :cliproxyapi_acp_registry
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    World.put_app_env(:acp_registry_url, "http://127.0.0.1:#{port}/registry.json")
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Acp.Catalog, :index}) end)
    context
  end

  defp assert_route(%{"name" => "claude"}, route, base, key) do
    assert route["env"] == %{
             "ANTHROPIC_BASE_URL" => base,
             "ANTHROPIC_AUTH_TOKEN" => key,
             "ANTHROPIC_API_KEY" => ""
           }

    assert route["prependLaunchArgs"] == []
  end

  defp assert_route(%{"name" => "codex"}, route, base, key) do
    assert route["env"] == %{"CLIPROXYAPI_API_KEY" => key}

    assert route["prependLaunchArgs"] == [
             "-c",
             "model_provider=cliproxyapi",
             "-c",
             "model_providers.cliproxyapi.name=CLIProxyAPI",
             "-c",
             "model_providers.cliproxyapi.base_url=#{base}/v1",
             "-c",
             "model_providers.cliproxyapi.env_key=CLIPROXYAPI_API_KEY",
             "-c",
             "model_providers.cliproxyapi.wire_api=responses"
           ]
  end

  defp assert_route(%{"name" => name}, route, base, key) when name in ["opencode", "pi"] do
    assert route["env"] == %{
             "OPENAI_BASE_URL" => "#{base}/v1",
             "OPENAI_API_KEY" => key,
             "ANTHROPIC_BASE_URL" => base,
             "ANTHROPIC_AUTH_TOKEN" => key,
             "ANTHROPIC_API_KEY" => "",
             "GEMINI_API_KEY" => key,
             "GOOGLE_GEMINI_BASE_URL" => base
           }
  end

  defp assert_route(%{"name" => "gemini"}, route, base, key) do
    assert route["env"] == %{"GOOGLE_GEMINI_BASE_URL" => base, "GEMINI_API_KEY" => key}
  end

  defp run_settings(context, binary),
    do: %{"mode" => "run", "binaryPath" => binary, "port" => context.fake.port}

  defp save(context, patch) do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => @id, "settings" => patch})

    context
  end

  defp turn_on(context) do
    {_, context} =
      World.call!(context, "plugins.enable", %{
        "id" => @id,
        "acceptPermissions" => ["providers:configure"]
      })

    assert %{"status" => "running"} = Fixtures.entry(@id)
    # The plugin applies its settings before it answers a call.
    status(context)
    watch(context)
  end

  defp turn_off(context) do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    context
  end

  defp server, do: Process.whereis(HalC2Plugins.CliProxyApi)

  # Makes the running fake fail (USR1); the pid the plugin reports is the fake this
  # scenario started.
  defp fail_now(context) do
    pid = status(context)["pid"]
    assert is_integer(pid)
    {_, 0} = System.cmd("kill", ["-USR1", to_string(pid)])
    Map.put(context, :pid, pid)
  end

  # The port the plugin picked, in its data folder.
  defp picked,
    do: Path.join(dir(), "port") |> File.read!() |> String.trim() |> String.to_integer()

  defp answer(context, request, reply) do
    Fake.update(context.fake, fn fake ->
      %{fake | next: Map.update(fake.next, request, [reply], &(&1 ++ [reply]))}
    end)

    context
  end

  defp call(context, method, input) do
    World.call(context, "plugins.call", %{"id" => @id, "method" => method, "input" => input})
  end

  defp call!(context, method, input \\ %{}) do
    World.call!(context, "plugins.call", %{"id" => @id, "method" => method, "input" => input})
  end

  # The plugin's source in a usage summary, and its buckets.
  defp proxy_usage(usage) do
    assert [source] =
             Enum.filter(usage["sources"], &(&1["fingerprint"]["provider"] == "cliproxyapi"))

    {source, Enum.filter(usage["buckets"], &(&1["provider"] == "cliproxyapi"))}
  end

  defp view(context) do
    {view, _} = call!(context, "status")
    view
  end

  defp status(context), do: view(context)["status"]

  defp refresh(context) do
    {_, context} = call!(context, "refresh")
    context
  end

  defp finish(context, address) do
    {_, context} = call!(context, "finishSignIn", %{"address" => address})
    context
  end

  defp state(context) do
    context.sign_in["url"]
    |> URI.parse()
    |> Map.get(:query)
    |> URI.decode_query()
    |> Map.get("state")
  end

  defp account(context, email) do
    Enum.find(view(context)["accounts"], &(&1["email"] == email))
  end

  # The archive under every name a unix machine could ask for, so the scenario needs
  # nothing of the plugin's to know which one this machine is.
  defp release(context, checksum, version) do
    archive = Path.join(context.mc.home, "cli-proxy-api.tar.gz")

    :ok =
      :erl_tar.create(to_charlist(archive), [{~c"cli-proxy-api", File.read!(@binary)}], [
        :compressed
      ])

    bytes = File.read!(archive)
    signed = if checksum == :match, do: bytes, else: "something else"
    hex = :crypto.hash(:sha256, signed) |> Base.encode16(case: :lower)

    names =
      for os <- ~w(linux darwin freebsd),
          arch <- ~w(amd64 aarch64 aarch64_no-plugin),
          do: "CLIProxyAPI_#{version}_#{os}_#{arch}.tar.gz"

    sums = Enum.map_join(names, fn name -> "#{hex}  #{name}\n" end)

    files =
      Map.new(names, &{"v#{version}/#{&1}", bytes})
      |> Map.put("v#{version}/checksums.txt", sums)

    Fake.update(context.fake, &%{&1 | release: Map.merge(&1.release, files)})
    context
  end

  # The page's update: it answers at once, and the proxy runs `version` once it is
  # downloaded and checked, or the update says why it was not.
  defp use_release(context, version) do
    context = Map.put(context, :pid, status(context)["pid"])
    {_, context} = call!(context, "useRelease", %{"version" => version})

    await_status(
      context,
      &((&1["version"] == version and &1["state"] == "running" and &1["update"] == nil) or
          match?(%{"state" => "failed"}, &1["update"]))
    )
  end

  defp maps(table) do
    [header | rows] = table.raw
    Enum.map(rows, &Map.new(Enum.zip(header, &1)))
  end

  defp dir, do: HalC2.Plugins.Host.data_dir(@id)

  defp config, do: Path.join(dir(), "config.yaml") |> File.read!() |> JSON.decode!()

  defp client_key, do: Path.join(dir(), "client.key") |> File.read!() |> String.trim()

  # What the fake binary noted of each run: its pid, its arguments and its environment.
  defp runs do
    case File.read(Path.join(dir(), "fake-runs.log")) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true) do
          [pid, flag, path, password, writable] = String.split(line, " ")
          [_, password] = String.split(password, "=", parts: 2)
          [_, writable] = String.split(writable, "=", parts: 2)

          %{
            pid: String.to_integer(pid),
            args: [flag, path],
            env: %{"MANAGEMENT_PASSWORD" => password, "WRITABLE_PATH" => writable}
          }
        end

      {:error, :enoent} ->
        []
    end
  end

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp instance(id), do: (HalC2.Settings.settings()["providerInstances"] || %{})[id]

  # As a client saves settings: the document it read, changed, with that version.
  defp write(context, fun) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings", %{})

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => fun.(settings),
        "version" => version
      })

    context
  end

  defp watch(context) do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => @id,
      "topic" => "status"
    }

    client = context |> World.client("cliproxyapi") |> Mc.sub(sub, shape)
    context |> World.put_client("cliproxyapi", client) |> Map.put(:watched, sub)
  end

  # The status as the page has it: now, or once the `status` topic says so.
  defp await_status(context, fun) do
    if fun.(status(context)) do
      context
    else
      {_, client} =
        Mc.await(
          World.client(context, "cliproxyapi"),
          &(&1["t"] == "plugin" and &1["id"] == context.watched and !!fun.(&1["value"])),
          15_000
        )

      World.put_client(context, "cliproxyapi", client)
    end
  end

  defp recv_all_http(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> recv_all_http(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  defp await_port_free(port, tries) do
    case :gen_tcp.listen(port, [{:ip, {127, 0, 0, 1}}, reuseaddr: true]) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :ok

      {:error, :eaddrinuse} when tries > 0 ->
        Process.sleep(20)
        await_port_free(port, tries - 1)

      other ->
        flunk("expected localhost callback port #{port} to be released, got: #{inspect(other)}")
    end
  end
end
