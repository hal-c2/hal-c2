defmodule HalC2.SecretResolverTest do
  # The resolver against `test/support/fake_op.sh` as `op`; see that script for its files.
  use ExUnit.Case, async: false

  alias HalC2.SecretResolver
  alias HalC2.Test.{FakeOp, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }

  setup %{tmp_dir: dir} do
    mc = Mc.start(dir)
    op = FakeOp.install(Path.join(dir, "op"))
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.SecretResolver)
    {:ok, mc: mc, op: op}
  end

  defp vault(op, pairs),
    do:
      File.write!(Path.join(op, "vault"), Enum.map_join(pairs, fn {k, v} -> "#{k}\t#{v}\n" end), [
        :append
      ])

  defp calls(op), do: FakeOp.calls(op)

  defp ref(reference, provider \\ "work"), do: %{"provider" => provider, "reference" => reference}

  defp save(variables, providers \\ %{"work" => @work}) do
    environment =
      for {name, ref} <- variables, do: %{"name" => name, "value" => "", "secret" => ref}

    :ok =
      World.merge_settings(%{
        "secretProviders" => providers,
        "providerInstances" => %{
          "claudeAgent" => %{"driver" => "claudeAgent", "environment" => environment}
        }
      })

    SecretResolver.await_idle()
  end

  test "a reference read once is not held, and says why when it cannot be read", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}])
    :ok = World.merge_settings(%{"secretProviders" => %{"work" => @work}})

    assert SecretResolver.read_once(ref("op://v/a/f")) == {:ok, "one"}
    assert [call] = calls(op)
    assert call =~ "read --account=team.1password.com"
    # Nothing of it is held: what it read is the caller's alone.
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown

    FakeOp.lock(op)
    assert {:error, message} = SecretResolver.read_once(ref("op://v/a/f"))
    assert message =~ ~s(secret provider "Work")
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown

    # A provider that is gone is read by nothing, and says so without calling `op`.
    FakeOp.unlock(op)
    before = length(calls(op))
    assert {:error, _} = SecretResolver.read_once(ref("op://v/a/f", "gone"))
    assert length(calls(op)) == before
  end

  test "an account's references are read in one call, values kept whole", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}, {"op://v/b/f", "two words"}])
    save([{"A", ref("op://v/a/f")}, {"B", ref("op://v/b/f")}])

    assert [call] = calls(op)
    assert call =~ "inject --account=team.1password.com"
    assert HalC2.Settings.instance_env("claudeAgent") == %{"A" => "one", "B" => "two words"}
  end

  test "a reference that cannot be read falls back to one read each", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}, {"B", ref("op://v/missing/f")}])

    assert [inject | reads] = calls(op)
    assert inject =~ "inject"
    assert length(reads) == 2
    assert SecretResolver.value(ref("op://v/a/f")) == "one"
    assert {:error, message} = SecretResolver.status(ref("op://v/missing/f"))
    assert message =~ ~s(secret provider "Work")
    # The variable that could not be read is left out, not set empty.
    assert HalC2.Settings.instance_env("claudeAgent") == %{"A" => "one"}
    assert {:error, _} = SecretResolver.instance_issue("claudeAgent")
  end

  test "a check reads fresh, and its failure keeps the value held", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}])
    assert SecretResolver.check(ref("op://v/a/f")) == {:ok, []}
    assert length(calls(op)) == 2

    File.touch!(Path.join(op, "locked"))
    assert {:error, message} = SecretResolver.check(ref("op://v/a/f"))
    assert message =~ "Unlock or fix it in Settings"
    assert SecretResolver.value(ref("op://v/a/f")) == "one"
  end

  test "a fresh read names only the instances whose values it changed", %{op: op} do
    vault(op, [{"op://v/a/f", "one"}, {"op://v/b/f", "two"}])

    :ok =
      World.merge_settings(%{
        "secretProviders" => %{"work" => @work},
        "providerInstances" => %{
          "claudeAgent" => %{
            "driver" => "claudeAgent",
            "environment" => [%{"name" => "A", "value" => "", "secret" => ref("op://v/a/f")}]
          },
          "codex" => %{
            "driver" => "codex",
            "environment" => [%{"name" => "B", "value" => "", "secret" => ref("op://v/b/f")}]
          }
        }
      })

    SecretResolver.await_idle()
    assert SecretResolver.reload() == []

    File.write!(Path.join(op, "vault"), "op://v/a/f\tone\nop://v/b/f\tnew\n")
    assert SecretResolver.reload(["claudeAgent"]) == []
    assert SecretResolver.check(ref("op://v/b/f")) == {:ok, ["codex"]}
    assert SecretResolver.check(ref("op://v/b/f")) == {:ok, []}

    File.write!(Path.join(op, "vault"), "op://v/a/f\tnew\nop://v/b/f\tnew\n")
    assert SecretResolver.reload() == ["claudeAgent"]

    # A read that fails changes nothing: the value that worked is kept.
    File.touch!(Path.join(op, "locked"))
    assert SecretResolver.reload() == []
  end

  test "a provider whose account changes is read anew; a dropped reference is forgotten", %{
    op: op
  } do
    vault(op, [{"op://v/a/f", "one"}])
    save([{"A", ref("op://v/a/f")}])
    assert length(calls(op)) == 1

    save([{"A", ref("op://v/a/f")}], %{"work" => put_in(@work, ["config", "account"], "other")})
    assert [_, call] = calls(op)
    assert call =~ "--account=other"

    save([])
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown
  end

  # Answers for `HalC2.UsageLimitSources`: hears each request to read the sources again.
  defmodule Sources do
    @moduledoc false
    use GenServer

    def start_link(test),
      do: GenServer.start_link(__MODULE__, test, name: HalC2.UsageLimitSources)

    @impl true
    def init(test), do: {:ok, test}
    @impl true
    def handle_cast(:refresh, test) do
      send(test, :sources_refreshed)
      {:noreply, test}
    end

    @impl true
    def handle_call(:sync, _from, test), do: {:reply, :ok, test}
  end

  test "a plugin's reference is read while the plugin is on, and changes the usage sources", %{
    op: op
  } do
    start_supervised!({Sources, self()})
    vault(op, [{"op://v/a/f", "one"}])

    :ok = World.merge_settings(%{"secretProviders" => %{"work" => @work}})

    plugin = fn enabled ->
      kept = %{"enabled" => enabled, "secretReferences" => %{"a" => ref("op://v/a/f")}}
      HalC2.Settings.update(&Map.put(&1, "plugins", %{"hubs" => kept}))
      SecretResolver.await_idle()
    end

    plugin.(false)
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown
    assert calls(op) == []

    plugin.(true)
    assert SecretResolver.value(ref("op://v/a/f")) == "one"
    assert_receive :sources_refreshed

    # Read again with the others when the user refreshes; no instance reads it.
    FakeOp.hold(op, "op://v/a/f", "two")
    assert SecretResolver.reload() == []
    assert SecretResolver.value(ref("op://v/a/f")) == "two"
    assert_receive :sources_refreshed

    assert SecretResolver.reload() == []
    SecretResolver.await_idle()
    refute_received :sources_refreshed
  end

  test "removing a secret provider reads the usage sources again when a plugin used it", %{
    op: op
  } do
    start_supervised!({Sources, self()})
    vault(op, [{"op://v/a/f", "one"}, {"op://v/b/f", "two"}])
    home = %{@work | "label" => "Home"}
    kept = %{"hubs" => %{"secretReferences" => %{"a" => ref("op://v/a/f")}}}

    update = fn changes ->
      {:ok, _} = HalC2.Settings.update(&Map.merge(&1, changes))
      SecretResolver.await_idle()
      # Answers after every request made before it.
      :ok = GenServer.call(HalC2.UsageLimitSources, :sync)
    end

    save([{"B", ref("op://v/b/f", "home")}], %{"work" => @work, "home" => home})
    update.(%{"plugins" => kept})
    assert_received :sources_refreshed

    # One only an instance reads from is nothing to the sources.
    update.(%{"secretProviders" => %{"work" => @work}})
    refute_received :sources_refreshed

    update.(%{"secretProviders" => %{}})
    assert get_in(HalC2.Settings.settings(), ["plugins", "hubs", "secretReferences"]) == %{}
    assert SecretResolver.status(ref("op://v/a/f")) == :unknown
    assert_received :sources_refreshed

    # A plugin that drops its own reference asks for itself.
    update.(%{"secretProviders" => %{"work" => @work}, "plugins" => kept})
    assert_received :sources_refreshed
    update.(%{"plugins" => %{"hubs" => %{"secretReferences" => %{}}}})
    refute_received :sources_refreshed
  end
end
