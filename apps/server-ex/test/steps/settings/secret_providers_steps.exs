defmodule HalC2.Steps.Settings.SecretProviders do
  @moduledoc """
  Settings → Connections → Secrets on the MC: secret providers kept in settings
  (`HalC2.SecretProviders`) and the references read through them
  (`HalC2.SecretResolver`), driven over `hal-c2.readSettings` and
  `hal-c2.writeSettings` as a client does.

  1Password is `test/support/fake_op.sh` on `PATH` as `op`, from the Background on, so
  no scenario reaches a real vault. Its directory (`context.op`) holds the vault, a log
  of every call, a `locked` marker and an optional `gate` FIFO each call waits on.
  Reads run in the background; `HalC2.SecretResolver.await_idle/0` is their drain.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.SecretResolver
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Terminal, World}

  @fake_op Path.expand("../../support/fake_op.sh", __DIR__)
  @fake_acp Path.expand("../../support/fake_acp.py", __DIR__)
  @claude "claudeAgent"

  # --- Background -------------------------------------------------------------------

  step "the user has opened the Connections settings", context do
    dir = Mc.tmp_dir(context.mc, "op")
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.cp!(@fake_op, Path.join(bin, "op"))
    File.chmod!(Path.join(bin, "op"), 0o755)
    File.touch!(Path.join(dir, "vault"))
    World.put_env("FAKE_OP_DIR", dir)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))

    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.SecretResolver)

    context
    |> Map.merge(%{op: dir, secret_providers: %{}})
    |> World.put_client(World.client(context))
  end

  # The default client holds the MC's own token, which may change everything.
  step("the user's session may manage this machine's access", context, do: context)

  # --- providers --------------------------------------------------------------------

  step "secret providers are turned on in this build", context do
    {config, context} = config(context)
    capabilities = config["environment"]["capabilities"]
    assert capabilities["secretProviderSettings"] == true
    assert capabilities["secretReferences"] == true
    context
  end

  step ~r/^the user adds a 1Password secret provider named "(?<label>[^"]+)" for the account "(?<account>[^"]+)"$/,
       %{args: [label, account]} = context do
    id = provider_id(label)

    {reply, context} =
      write(context, fn settings ->
        put_in(settings, [Access.key("secretProviders", %{}), id], one_password(label, account))
      end)

    assert {:ok, _} = reply
    put_in(context, [:secret_providers, label], id)
  end

  # Hiding the account until it is clicked is the client's; the MC hands it over so it can.
  step ~r/^Settings > Connections > Secrets lists "(?<label>[^"]+)" with its account hidden until clicked$/,
       %{args: [label]} = context do
    {settings, context} = read(context)

    assert %{"kind" => "one_password", "label" => ^label, "config" => %{"account" => _}} =
             settings["secretProviders"][provider_id(label)]

    context
  end

  step ~r/^the user can edit or remove "(?<label>[^"]+)"$/, %{args: [label]} = context do
    id = provider_id(label)

    {reply, context} =
      write(context, &put_in(&1, ["secretProviders", id, "label"], "#{label} vault"))

    assert {:ok, _} = reply
    assert HalC2.Settings.settings()["secretProviders"][id]["label"] == "#{label} vault"

    {reply, context} =
      write(context, &update_in(&1, ["secretProviders"], fn p -> Map.delete(p, id) end))

    assert {:ok, _} = reply
    refute Map.has_key?(HalC2.Settings.settings()["secretProviders"], id)
    context
  end

  step ~r/^the user's session on "(?<machine>[^"]+)" may not change its provider settings$/,
       %{args: [machine]} = context do
    :ok = World.merge_settings(%{"secretProviders" => %{"work" => one_password("Work")}})
    access = Mc.pair(~w(orchestration:read orchestration:operate review:write), machine)
    World.put_client(context, machine, Mc.connect_as(context.mc, access))
  end

  step ~r/^the user opens the Secrets settings for "(?<machine>[^"]+)"$/,
       %{args: [machine]} = context do
    Map.put(context, :session, machine)
  end

  step "the secret providers are listed without a way to add, edit or remove them", context do
    name = context.session
    {settings, context} = read(context, name)
    assert settings["secretProviders"]["work"]["label"] == "Work"
    before = HalC2.Settings.settings()["secretProviders"]

    changes = [
      add: &put_in(&1, ["secretProviders", "personal"], one_password("Personal")),
      edit: &put_in(&1, ["secretProviders", "work", "label"], "Renamed"),
      remove: &update_in(&1, ["secretProviders"], fn p -> Map.delete(p, "work") end)
    ]

    context =
      Enum.reduce(changes, context, fn {change, fun}, context ->
        {reply, context} = write(context, fun, name)
        assert {:error, _, _} = reply, "the session could #{change} a secret provider"
        context
      end)

    assert HalC2.Settings.settings()["secretProviders"] == before
    context
  end

  @refused %{
    "of a kind the MC does not know" =>
      {%{"kind" => "hashicorp_vault", "label" => "Vault", "config" => %{}},
       "of a kind this MC does not know"},
    ~s(of 1Password with the account "--help") =>
      {%{"kind" => "one_password", "label" => "Work", "config" => %{"account" => "--help"}},
       "must be a shorthand, sign-in address, or ID"},
    "of 1Password with no config" =>
      {%{"kind" => "one_password", "label" => "Work"}, "needs its 1Password account"}
  }

  step ~r/^a settings change saves a secret provider (?<entry>.+)$/, %{args: [entry]} = context do
    {provider, reason} = Map.fetch!(@refused, entry)
    before = HalC2.Settings.get()

    {reply, context} =
      write(context, &put_in(&1, [Access.key("secretProviders", %{}), "new"], provider))

    Map.merge(context, %{reply: reply, reason: reason, before: before})
  end

  step "the change is refused with the reason and nothing is saved", context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ context.reason
    assert HalC2.Settings.get() == context.before
    context
  end

  step "the settings file holds a secret provider of a kind this MC does not know", context do
    # Written past `validate/1`, as a newer MC would have saved it.
    :ok =
      World.merge_settings(%{
        "secretProviders" => %{
          "vault" => %{
            "kind" => "hashicorp_vault",
            "label" => "Vault",
            "config" => %{"address" => "https://vault.example.com", "token" => "s.hidden"}
          },
          "work" => one_password("Work")
        }
      })

    context
  end

  # "a client reads the settings" is the usage limit sources': `hal-c2.readSettings`,
  # its document in `context.settings`.

  step "it sees that provider without its config", context do
    {views, context} = views(context)

    for view <- views do
      assert %{"kind" => "hashicorp_vault", "label" => "Vault"} =
               vault = view["secretProviders"]["vault"]

      refute Map.has_key?(vault, "config")
    end

    context
  end

  step "a 1Password provider's config reaches the client", context do
    {views, context} = views(context)

    for view <- views,
        do:
          assert(
            view["secretProviders"]["work"]["config"] == %{"account" => "team.1password.com"}
          )

    context
  end

  # --- references -------------------------------------------------------------------

  step ~r/^the 1Password secret provider "(?<label>[^"]+)" is set up$/,
       %{args: [label]} = context do
    :ok =
      World.merge_settings(%{"secretProviders" => %{provider_id(label) => one_password(label)}})

    put_in(context, [:secret_providers, label], provider_id(label))
  end

  step ~r/^the user points the Claude instance's "(?<name>[^"]+)" at "(?<ref>[^"]+)" in "(?<label>[^"]+)"$/,
       %{args: [name, reference, label]} = context do
    # The instance held a value of its own for the variable before, as one moving to a
    # vault has.
    :ok =
      World.merge_settings(%{
        "providerInstances" => %{
          @claude => %{
            "driver" => @claude,
            "environment" => [%{"name" => name, "value" => "sk-stored", "sensitive" => true}]
          }
        }
      })

    assert HalC2.ProviderSecrets.value(@claude, name) == "sk-stored"
    vault(context, reference, "sk-from-1password")
    ref = %{"provider" => provider_id(label), "reference" => reference}

    {reply, context} =
      write(context, fn settings ->
        put_in(settings, ["providerInstances", @claude, "environment"], [
          %{"name" => name, "value" => "", "sensitive" => true, "secret" => ref}
        ])
      end)

    assert {:ok, _} = reply

    Map.merge(context, %{
      ref: ref,
      variable: name,
      value: "sk-from-1password",
      stored: fn settings ->
        Enum.find(settings["providerInstances"][@claude]["environment"], &(&1["name"] == name))
        |> Map.fetch!("secret")
      end
    })
  end

  @fields %{
    "Antigravity API key" => {"antigravity", "apiKey"},
    "OpenCode server password" => {"opencode", "serverPassword"}
  }

  step ~r/^the user points the (?<field>[A-Za-z ]+) at "(?<ref>[^"]+)" in "(?<label>[^"]+)"$/,
       %{args: [field, reference, label]} = context do
    {driver, key} = Map.fetch!(@fields, field)
    installed(driver)
    vault(context, reference, "#{driver}-from-1password")
    ref = %{"provider" => provider_id(label), "reference" => reference}

    {reply, context} =
      write(
        context,
        &put_in(&1, [Access.key("providers", %{}), Access.key(driver, %{}), key], ref)
      )

    assert {:ok, _} = reply

    Map.merge(context, %{
      ref: ref,
      field: {driver, key},
      value: "#{driver}-from-1password",
      stored: &get_in(&1, ["providers", driver, key])
    })
  end

  step ~r/^settings keep only "(?<label>[^"]+)" and the reference$/, %{args: [label]} = context do
    settings = HalC2.Settings.settings()

    assert context.stored.(settings) == %{
             "provider" => provider_id(label),
             "reference" => context.ref["reference"]
           }

    file = File.read!(Path.join(HalC2.Paths.config_dir(), "settings.json"))
    refute file =~ context.value
    context
  end

  step ~r/^a value stored earlier for "(?<name>[^"]+)" is removed$/, %{args: [name]} = context do
    assert HalC2.ProviderSecrets.value(@claude, name) == ""
    context
  end

  step "Claude runs with the value 1Password holds", context do
    SecretResolver.await_idle()
    assert HalC2.Settings.instance_env(@claude)[context.variable] == context.value
    context
  end

  step "the MC reads the value from 1Password when it needs it", context do
    SecretResolver.await_idle()

    case context.field do
      {"antigravity", "apiKey"} ->
        assert HalC2.Acp.Antigravity.config("antigravity")["apiKey"] == context.value

      {"opencode", "serverPassword"} ->
        stored = get_in(HalC2.Settings.settings(), ["providers", "opencode", "serverPassword"])

        assert HalC2.ProviderSecrets.server_password({:provider, "opencode"}, stored) ==
                 context.value
    end

    context
  end

  step ~r/^while the reference cannot be read the (?<owner>.+) shows as unavailable with the reason$/,
       context do
    {driver, _key} = context.field
    # An MC that starts with the vault locked has nothing held to fall back on.
    mc = Mc.restart(context.mc, fn -> lock(context) end)
    SecretResolver.await_idle()
    assert %{"availability" => "unavailable", "unavailableReason" => reason} = provider(driver)
    assert reason =~ ~s(Could not read the credential from the secret provider "Work")
    %{context | mc: mc, clients: %{}}
  end

  step ~r/^two provider variables point at references in the 1Password account "(?<account>[^"]+)"$/,
       %{args: [account]} = context do
    vault(context, "op://vault/claude/key", "sk-claude")
    vault(context, "op://vault/codex/key", "sk-codex")

    # One save, as Settings writes: both references are read together.
    :ok =
      World.merge_settings(%{
        "secretProviders" => %{"work" => one_password("Work", account)},
        "providerInstances" => %{
          @claude => instance(@claude, "ANTHROPIC_API_KEY", "op://vault/claude/key"),
          "codex" => instance("codex", "OPENAI_API_KEY", "op://vault/codex/key")
        }
      })

    context
  end

  step "the MC starts those provider instances", context do
    SecretResolver.await_idle()
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-claude"
    assert HalC2.Settings.instance_env("codex")["OPENAI_API_KEY"] == "sk-codex"
    context
  end

  step "it reads both references in one 1Password call", context do
    assert [call] = calls(context)
    assert call =~ "inject"
    assert call =~ "--account=team.1password.com"
    context
  end

  step "usage polling, reconnects and model lists never ask 1Password again", context do
    for _ <- 1..3 do
      HalC2.Settings.instance_env(@claude)
      HalC2.Settings.instance_env("codex")
      HalC2.Environment.providers()
    end

    # A client that reconnects reads the config, models and settings again.
    {_config, _} = config(%{context | clients: %{}})
    {_settings, _} = read(%{context | clients: %{}})
    :ok = World.merge_settings(%{"confirmThreadArchive" => true})
    SecretResolver.await_idle()
    assert length(calls(context)) == 1
    context
  end

  step "the Claude instance runs with a value read from 1Password", context do
    context = claude_reads(context, "sk-held")
    SecretResolver.await_idle()
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-held"
    context
  end

  step "the user refreshes the provider and 1Password cannot be read", context do
    lock(context)
    before = length(calls(context))
    context = refresh(context)
    assert length(calls(context)) > before, "the refresh did not read 1Password again"
    context
  end

  step "the Claude instance keeps running with its previous value", context do
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-held"
    assert SecretResolver.instance_issue(@claude) == nil
    context
  end

  step "1Password is locked when the MC starts", context do
    context = claude_reads(context, "sk-late")
    SecretResolver.await_idle()
    gate = Path.join(context.op, "gate")

    # 1Password waits for the user to unlock it: each call blocks on the gate.
    mc = Mc.restart(context.mc, fn -> {_, 0} = System.cmd("mkfifo", [gate]) end)
    Map.merge(context, %{mc: mc, clients: %{}, gate: gate})
  end

  step "the MC starts without waiting on it", context do
    # The restart returned while the read waits; the MC answers and probes meanwhile.
    {_config, context} = config(context)
    context = probe(context)
    assert SecretResolver.status(context.ref) == :reading
    context
  end

  step ~r/^the instances with references show as unavailable with "(?<reason>[^"]+)" until the read finishes$/,
       %{args: [reason]} = context do
    assert %{"availability" => "unavailable", "unavailableReason" => ^reason} = provider(@claude)
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", ~s(echo go > "$0"), context.gate])
    File.rm!(context.gate)
    SecretResolver.await_idle()
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-late"
    refute provider(@claude)["unavailableReason"] == reason
    context
  end

  step ~r/^the settings file holds "(?<name>[^"]+)" as a reference to "(?<label>[^"]+)" with (?<sensitive>.+)$/,
       %{args: [name, label, sensitive]} = context do
    ref = %{"provider" => provider_id(label), "reference" => "op://vault/item/field"}
    vault(context, ref["reference"], "sk-by-hand")

    variable =
      case sensitive do
        ~s("sensitive" set to false) ->
          %{"name" => name, "value" => "", "sensitive" => false, "secret" => ref}

        ~s(no "sensitive" key) ->
          %{"name" => name, "value" => "", "secret" => ref}
      end

    # Written by hand while the MC was stopped.
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")

    mc =
      Mc.restart(context.mc, fn ->
        document =
          case File.read(path) do
            {:ok, json} -> JSON.decode!(json)
            _ -> %{}
          end

        document
        |> Map.put("secretProviders", %{provider_id(label) => one_password(label)})
        |> Map.put("providerInstances", %{
          @claude => %{"driver" => @claude, "environment" => [variable]}
        })
        |> then(&File.write!(path, JSON.encode!(&1)))
      end)

    Map.merge(context, %{mc: mc, clients: %{}, ref: ref, variable: name})
  end

  step "the user opens the Claude instance in Settings", context do
    {%{"settings" => settings} = read, context} = World.call!(context, "hal-c2.readSettings")

    Map.put(context, :read, read)
    |> Map.put(:row, row(settings, context.variable))
  end

  step ~r/^"(?<name>[^"]+)" shows its reference in the secret source picker$/, context do
    assert %{"sensitive" => true, "secret" => ref} = context.row
    assert ref == context.ref
    context
  end

  step "saving that row keeps the reference", context do
    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => context.read["settings"],
        "version" => context.read["version"]
      })

    assert {:ok, _} = reply

    assert %{"secret" => ref, "sensitive" => true} =
             row(HalC2.Settings.settings(), context.variable)

    assert ref == context.ref
    SecretResolver.await_idle()
    assert HalC2.Settings.instance_env(@claude)[context.variable] == "sk-by-hand"
    context
  end

  step "the Claude instance is unavailable because 1Password is locked", context do
    lock(context)
    context = claude_reads(context, "sk-unlocked")
    SecretResolver.await_idle()
    context = probe(context)
    assert %{"availability" => "unavailable", "unavailableReason" => reason} = provider(@claude)
    assert reason =~ "Unlock or fix it in Settings"
    Map.put(context, :asked, length(calls(context)))
  end

  # "the user changes an unrelated setting" is the provider manifest's: a write of
  # `enableAssistantStreaming`, its reply in `context.reply`.
  step "1Password is not asked again", context do
    assert {:ok, _} = context.reply
    SecretResolver.await_idle()
    assert length(calls(context)) == context.asked
    context
  end

  step "the user unlocks 1Password and refreshes the provider in Settings", context do
    File.rm!(Path.join(context.op, "locked"))
    refresh(context)
  end

  step "the Claude instance reads its secret and becomes available", context do
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-unlocked"
    assert SecretResolver.instance_issue(@claude) == nil
    refute (provider(@claude)["unavailableReason"] || "") =~ "secret"
    context
  end

  step ~r/^"(?<name>[^"]+)" points at a reference in a secret provider$/,
       %{args: [name]} = context do
    # The MC was started with a value of its own, and the reference cannot be read.
    World.put_env(name, "sk-inherited")
    lock(context)
    context = claude_reads(context, "sk-unread", name)
    SecretResolver.await_idle()
    Map.put(context, :variable, name)
  end

  step "the user opens a terminal in the project", context do
    context = Terminal.ensure(context)
    {snapshot, context} = Terminal.open!(context, %{"providerInstanceId" => @claude})

    {_, context} =
      Terminal.attach!(context, "default", Map.take(context.terminal, ["threadId", "terminalId"]))

    Map.put(context, :snapshot, snapshot)
  end

  step ~r/^the terminal keeps the "(?<name>[^"]+)" it inherits instead of an empty one$/,
       %{args: [name]} = context do
    {output, context} = Terminal.run(context, "default", ~s(echo "<$#{name}>"))
    assert output =~ "<sk-inherited>"
    context
  end

  # --- refreshing and checking -----------------------------------------------------

  step ~r/^the reference behind "([^"]+)" now holds a new value$/,
       %{args: [name]} = context do
    context = rotated(context, name)
    # Nothing reads it until the user asks.
    assert HalC2.Settings.instance_env(@claude)[name] == "sk-before"
    context
  end

  step "the user refreshes the Claude provider in Settings", context do
    refresh(context)
  end

  step "the MC reads the references again", context do
    assert length(calls(context)) > context.asked, "the refresh did not read 1Password again"
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-after"
    context
  end

  step "only the instances whose values changed start again", context do
    assert_only_claude_restarted(context)

    # Codex's reference is read again too, and holds what it did: it keeps running.
    asked = length(calls(context))
    context = refresh(context, "codex")
    assert length(calls(context)) > asked
    assert Process.alive?(context.runtimes["Codex work"])
    context
  end

  # The idle session server holds the marks of sessions to stop once their turn ends.
  step "the Claude thread is in the middle of a turn", context do
    Mc.ensure(HalC2.Orchestration.IdleSessions)
    context = World.post_message(context, "Claude work", "wait for it")
    run = World.await_running(context, "Claude work")
    Map.put(context, :mid_turn, run["id"])
  end

  step "the thread's turn goes on in the session it started in", context do
    claude = context.runtimes["Claude work"]
    assert runtimes(context, "Claude work") == [claude]
    refute_received {:DOWN, _, :process, ^claude, _}

    assert %{"status" => "running"} =
             Enum.find(
               World.entities(context, "Claude work", "run"),
               &(&1["id"] == context.mid_turn)
             )

    assert [%{"status" => status}] = World.entities(context, "Claude work", "provider-session")
    refute status == "stopped"
    context
  end

  step "once that turn ends, its session stops so the thread's next turn starts with the new value",
       context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Claude work"),
        "runId" => context.mid_turn
      })

    assert_only_claude_restarted(context)

    assert [%{"stopReason" => "Its secrets changed."}] =
             World.entities(context, "Claude work", "provider-session")

    # The next message starts Claude again, with what Settings now holds.
    context = World.post_message(context, "Claude work", "hello")
    World.await_idle(context, "Claude work")
    assert [runtime] = runtimes(context, "Claude work")
    refute runtime == context.runtimes["Claude work"]
    context
  end

  # The fake Claude holds "hold the turn" open until the test lets it complete; a stop
  # would hold the queue behind it for the user instead.
  step "the Claude thread is in the middle of a turn with another message queued behind it",
       context do
    Mc.ensure(HalC2.Orchestration.IdleSessions)
    context = World.post_message(context, "Claude work", "hold the turn")
    run = World.await_running(context, "Claude work")

    context
    |> Map.put(:mid_turn, run["id"])
    |> World.queue_message("Claude work", "wait for the next one")
  end

  step "once that turn completes, the queued message starts Claude again with the new value",
       context do
    thread_id = World.thread_id(context, "Claude work")
    [queued] = context.queued
    claude = context.runtimes["Claude work"]

    World.open_gate(context, "turn-released")

    World.await_value(
      context,
      "Claude work",
      &match?(%{"status" => "running"}, HalC2.StreamState.get(&1, "run")[queued]),
      15_000
    )

    # The old session stopped before the queued turn started, not one turn late: that
    # turn runs in a new Claude, started with what Settings now holds.
    assert_receive {:DOWN, _, :process, ^claude, _}, 10_000
    assert [runtime] = runtimes(context, "Claude work")
    refute runtime == claude
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-after"
    assert [context.runtimes["Codex work"]] == runtimes(context, "Codex work")

    assert %{"status" => "completed"} =
             HalC2.StreamState.get(World.stream(context, "Claude work"), "run")[context.mid_turn]

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => thread_id,
        "runId" => queued
      })

    World.await_idle(context, "Claude work")
    context
  end

  step "the user has saved a secret reference for a provider in Settings", context do
    rotated(context, "ANTHROPIC_API_KEY")
  end

  step "the user checks that secret reference", context do
    {reply, context} = check(context)
    Map.put(context, :reply, reply)
  end

  step "the MC reads the secret fresh from its secret provider and reports whether it resolved or why it failed",
       context do
    assert {:ok, %{"_tag" => "Resolved"}} = context.reply
    assert length(calls(context)) == context.asked + 1

    # One it cannot read says why, and changes nothing.
    lock(context)
    {failed, context} = check(context)
    File.rm!(Path.join(context.op, "locked"))
    assert {:ok, %{"_tag" => "Failed", "detail" => detail}} = failed
    assert detail =~ ~s(secret provider "Work")
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-after"
    Map.put(context, :failed, failed)
  end

  step "the secret's raw value is never returned to the client", context do
    for reply <- [context.reply, context.failed],
        value <- ~w(sk-before sk-after sk-codex),
        do: refute(inspect(reply) =~ value)

    context
  end

  step "when resolution succeeds, only the provider instances using that secret are refreshed without restarting the MC",
       context do
    assert_only_claude_restarted(context)
    assert Process.whereis(HalC2.Settings) == context.settings
    assert provider(@claude)["availability"] != "unavailable"
    context
  end

  # A Claude thread and a Codex thread whose sessions run with values read from "Work",
  # after which the reference behind the Claude instance's `name` changed in 1Password.
  defp rotated(context, name) do
    vault(context, "op://vault/claude/key", "sk-before")
    vault(context, "op://vault/codex/key", "sk-codex")

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{"work" => one_password("Work")},
        "providerInstances" => %{
          @claude => instance(@claude, name, "op://vault/claude/key"),
          "codex" => instance("codex", "OPENAI_API_KEY", "op://vault/codex/key")
        }
      })

    SecretResolver.await_idle()

    context =
      context
      |> World.create_project("shop")
      |> World.fake_providers()
      |> World.run_turns("Claude work", @claude, ["hello"])
      |> World.run_turns("Codex work", "codex", ["hello"])

    runtimes =
      Map.new(["Claude work", "Codex work"], fn title ->
        [pid] = runtimes(context, title)
        Process.monitor(pid)
        {title, pid}
      end)

    rotate(context, "op://vault/claude/key", "sk-after")

    Map.merge(context, %{
      runtimes: runtimes,
      ref: %{"provider" => "work", "reference" => "op://vault/claude/key"},
      asked: length(calls(context)),
      settings: Process.whereis(HalC2.Settings)
    })
  end

  # The Claude thread's session stopped, so its next message starts Claude with the new
  # value; the Codex thread's runs on.
  defp assert_only_claude_restarted(context) do
    claude = context.runtimes["Claude work"]
    assert_receive {:DOWN, _, :process, ^claude, _}, 10_000
    Mc.settle_registry(HalC2.Claude.Registry)
    assert runtimes(context, "Claude work") == []
    assert [%{"status" => "stopped"}] = World.entities(context, "Claude work", "provider-session")
    assert HalC2.Settings.instance_env(@claude)["ANTHROPIC_API_KEY"] == "sk-after"

    assert [context.runtimes["Codex work"]] == runtimes(context, "Codex work")
    assert [%{"status" => status}] = World.entities(context, "Codex work", "provider-session")
    refute status == "stopped"
  end

  defp runtimes(context, title) do
    id = World.thread_id(context, title)

    for registry <- [HalC2.Claude.Registry, HalC2.Codex.Registry],
        {pid, _} <- Registry.lookup(registry, id),
        do: pid
  end

  defp check(context),
    do:
      World.call_keeping(
        context,
        "server.checkSecretSource",
        %{"source" => context.ref},
        "default",
        60_000
      )

  # --- helpers ----------------------------------------------------------------------

  defp provider_id(label), do: label |> String.downcase() |> String.replace(~r/[^a-z0-9_-]/, "-")

  defp one_password(label, account \\ "team.1password.com"),
    do: %{"kind" => "one_password", "label" => label, "config" => %{"account" => account}}

  defp instance(driver, name, reference) do
    ref = %{"provider" => "work", "reference" => reference}
    %{"driver" => driver, "environment" => [%{"name" => name, "value" => "", "secret" => ref}]}
  end

  # The Claude instance's `name` reads `op://vault/claude/key` in "Work", which holds `value`.
  defp claude_reads(context, value, name \\ "ANTHROPIC_API_KEY") do
    reference = "op://vault/claude/key"
    vault(context, reference, value)

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{"work" => one_password("Work")},
        "providerInstances" => %{@claude => instance(@claude, name, reference)}
      })

    Map.put(context, :ref, %{"provider" => "work", "reference" => reference})
  end

  defp vault(context, reference, value),
    do: File.write!(Path.join(context.op, "vault"), "#{reference}\t#{value}\n", [:append])

  # 1Password now holds `value` for `reference` in place of what it held.
  defp rotate(context, reference, value) do
    path = Path.join(context.op, "vault")

    kept =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, reference <> "\t"))

    File.write!(path, Enum.map_join(kept ++ ["#{reference}\t#{value}"], &(&1 <> "\n")))
  end

  defp lock(context), do: File.touch!(Path.join(context.op, "locked"))

  # OpenCode is listed only where its command is found (`HalC2.Acp`), so the scenario
  # brings its own rather than depending on one installed on the machine. It is off, so
  # nothing starts it. Antigravity is always listed.
  defp installed("opencode"),
    do:
      World.put_app_env(
        :acp_commands,
        Map.put(Application.get_env(:hal_c2, :acp_commands, %{}), "opencode", [
          "python3",
          "-u",
          @fake_acp
        ])
      )

  defp installed(_driver), do: :ok

  defp calls(context) do
    case File.read(Path.join(context.op, "calls.log")) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      _ -> []
    end
  end

  # Settings' refresh button: probes the instance with its secrets read again.
  # Probes the Claude instance with the fake CLIs, as the MC does once it runs, so it is
  # in the provider list; its secrets are not read again.
  defp probe(context) do
    context = World.fake_providers(context)

    {reply, context} =
      World.call_keeping(
        context,
        "server.refreshProviders",
        %{"instanceId" => @claude},
        "default",
        60_000
      )

    assert {:ok, _} = reply
    context
  end

  defp refresh(context, instance \\ @claude) do
    context = World.fake_providers(context)

    {reply, context} =
      World.call_keeping(
        context,
        "server.refreshProviders",
        %{"instanceId" => instance, "reloadSecrets" => true},
        "default",
        60_000
      )

    assert {:ok, _} = reply
    context
  end

  defp provider(instance),
    do: Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == instance))

  defp row(settings, name),
    do: Enum.find(settings["providerInstances"][@claude]["environment"], &(&1["name"] == name))

  # The MC's config as a client subscribes to it: `{config, context}`.
  defp config(context) do
    id = System.unique_integer([:positive])

    client =
      Mc.sub(World.client(context), id, %{"type" => "config", "mc" => Atom.to_string(node())})

    {frame, client} = Mc.await_config(client, id)
    {frame["config"], World.put_client(context, client)}
  end

  # The settings as each read a client makes gives them: `hal-c2.readSettings` (read by
  # the step before), `server.getSettings` and the config subscription.
  defp views(context) do
    {got, context} = World.call!(context, "server.getSettings")
    {config, context} = config(context)
    {[context.settings, got, config["settings"]], context}
  end

  # Reads the settings document as Settings does: `{settings, context}`.
  defp read(context, name \\ "default") do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings", %{}, name)
    {settings, context}
  end

  # Writes back the document Settings read with `fun` applied: `{reply, context}`.
  defp write(context, fun, name \\ "default") do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings", %{}, name)

    World.call(
      context,
      "hal-c2.writeSettings",
      %{"settings" => fun.(settings), "version" => version},
      name
    )
  end
end
