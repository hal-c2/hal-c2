defmodule HalC2.ManagedPolicy.ProvidersTest do
  # How a policy's limits shape provider instances. `prop/hal_c2/managed_policy_limits_prop_test.exs`
  # has the laws of laying them over the settings and taking them out again.
  use ExUnit.Case, async: false

  alias HalC2.ManagedPolicy
  alias HalC2.ManagedPolicy.Providers
  alias HalC2.Test.Policy

  @moduletag :tmp_dir

  # Each provider setting, by whether it decides how a provider is started. One that is in
  # neither list is new: judge it, and add it to `@users` in `HalC2.ManagedPolicy.Providers`
  # only if it can neither start another program nor give it other rules.
  @launch ~w(apiEndpoint binaryPath commandPath homePath launchArgs serverUrl shadowHomePath)
  @users ~w(agentId apiKey authMethod authMethodId autoCompactWindow customModels distribution
            enabled gcpLocation gcpProject idleCompaction serverPassword setupMode)

  setup %{tmp_dir: tmp} do
    Application.put_env(:hal_c2, :home, tmp)
    :ok
  end

  test "every provider the MC ships can be allowed and pinned, and none is missing", context do
    shipped = for m <- HalC2.Plugins.Bundled.modules(), p = m.manifest()[:provider], do: p.driver
    assert Enum.sort(Providers.drivers()) == Enum.sort(Enum.map(shipped, &to_string/1))
    assert "codex" in Providers.drivers() and "acpRegistry" in Providers.drivers()

    pins = Map.new(Providers.drivers(), &{&1, %{"locked" => true}})
    under(context, providers: %{"allowedDrivers" => Providers.drivers(), "instances" => pins})
    for driver <- Providers.drivers(), do: assert(Providers.refusal(driver) == nil)
  end

  test "under a cap every setting that starts a provider is the policy's", context do
    under(context, max: "auto")

    for driver <- Providers.drivers(),
        %{"key" => key} <- HalC2.Plugins.instance_settings(driver) do
      assert key in @launch or key in @users, "is #{driver}'s #{key} a launch setting?"
      assert Providers.locks?(driver, key) == key in @launch, "#{driver}'s #{key}"
    end
  end

  test "under a cap no provider keeps the user's launch settings or variables", context do
    user = fn driver ->
      config =
        Map.new(HalC2.Plugins.instance_settings(driver), &{&1["key"], "user-#{&1["key"]}"})

      %{
        "driver" => driver,
        "config" => config,
        "environment" => [%{"name" => "MINE", "value" => "1", "sensitive" => false}]
      }
    end

    instances = Map.new(Providers.drivers(), &{"my-" <> &1, user.(&1)})
    shared = Map.new(Providers.drivers(), &{&1, user.(&1)["config"]})
    settings = %{"providers" => shared, "providerInstances" => instances}

    laid = Providers.overlay(settings, under(context, max: "full-access"))

    for {_id, entry} <- laid["providerInstances"] do
      assert entry["environment"] == []
      assert Enum.all?(Map.keys(entry["config"]), &(&1 in @users))
    end

    for {_driver, config} <- laid["providers"],
        do: assert(Enum.all?(Map.keys(config), &(&1 in @users)))
  end

  test "a locked pin is over every instance, the built-in one and a second one", context do
    gateway = %{"name" => "ANTHROPIC_BASE_URL", "value" => "https://llm.acme.example"}

    limits =
      under(context,
        providers: %{
          "instances" => %{
            "claudeAgent" => %{
              "locked" => true,
              "binaryPath" => " /opt/claude ",
              "environment" => [gateway]
            }
          }
        }
      )

    own = [%{"name" => "ANTHROPIC_BASE_URL", "value" => "https://mine"}, row("KEEP", "1")]

    laid =
      Providers.overlay(
        %{
          "providerInstances" => %{
            "work" => %{
              "driver" => "claudeAgent",
              "environment" => own,
              "config" => %{"binaryPath" => "/mine", "launchArgs" => "--x"}
            },
            "codex" => %{"driver" => "codex", "environment" => own}
          }
        },
        limits
      )["providerInstances"]

    assert laid["work"]["config"] == %{"binaryPath" => "/opt/claude", "launchArgs" => "--x"}
    pinned = Map.put(gateway, "sensitive", false)
    assert laid["work"]["environment"] == [row("KEEP", "1"), pinned]
    assert %{"driver" => "claudeAgent", "environment" => [^pinned]} = laid["claudeAgent"]
    # Another provider is the user's own.
    assert laid["codex"]["environment"] == own
    assert Providers.held_variables("claudeAgent") == %{gateway["name"] => gateway["value"]}
    assert Providers.held_variables("codex") == %{}
  end

  test "an unlocked pin fills only what the user left empty", context do
    limits =
      under(context,
        providers: %{
          "instances" => %{
            "codex" => %{
              "locked" => false,
              "binaryPath" => "/opt/codex",
              "launchArgs" => "-c a=1",
              "environment" => for(name <- ~w(A B), do: %{"name" => name, "value" => "policy"})
            }
          }
        }
      )

    refute Providers.locks?("codex", "binaryPath")
    refute Providers.held?("codex")

    laid =
      Providers.overlay(
        %{
          "providers" => %{"codex" => %{"launchArgs" => "--mine"}},
          "providerInstances" => %{"codex" => %{"environment" => [row("A", "mine")]}}
        },
        limits
      )

    assert laid["providerInstances"]["codex"]["config"] == %{"binaryPath" => "/opt/codex"}

    assert laid["providerInstances"]["codex"]["environment"] ==
             [row("A", "mine"), row("B", "policy")]
  end

  test "what goes around a locked pin is the policy's too", context do
    pins =
      Map.new(~w(codex claudeAgent cursor opencode), &{&1, %{"locked" => true}})
      |> put_in(["claudeAgent", "environment"], [
        %{"name" => "CLAUDE_CONFIG_DIR", "value" => "/p"}
      ])

    under(context, providers: %{"instances" => pins})

    for {driver, field} <- [
          {"codex", "setupMode"},
          {"cursor", "apiEndpoint"},
          {"opencode", "serverUrl"},
          {"claudeAgent", "homePath"}
        ],
        do: assert(Providers.locks?(driver, field), "#{driver}'s #{field}")

    refute Providers.locks?("codex", "homePath")
  end

  describe "a client's save" do
    setup context do
      limits =
        under(context,
          max: "auto",
          providers: %{
            "allowedDrivers" => ["codex", "claudeAgent"],
            "instances" => %{"codex" => %{"locked" => true, "binaryPath" => "/opt/codex"}}
          }
        )

      stored = %{
        "providerInstances" => %{
          "work" => %{
            "driver" => "codex",
            "config" => %{"binaryPath" => "/mine", "customModels" => ["m"]},
            "environment" => [row("MINE", "1")]
          },
          "cursor" => %{"driver" => "cursor", "enabled" => true}
        }
      }

      %{limits: limits, stored: stored, read: Providers.overlay(stored, limits)}
    end

    test "of what it read keeps the user's own", %{limits: limits, stored: stored, read: read} do
      assert read["providerInstances"]["work"]["config"]["binaryPath"] == "/opt/codex"
      assert Providers.written(read, stored, limits) == {:ok, stored}

      changed = put_in(read, ["providerInstances", "work", "config", "customModels"], ["n"])
      expected = put_in(stored, ["providerInstances", "work", "config", "customModels"], ["n"])
      assert Providers.written(changed, stored, limits) == {:ok, expected}
    end

    test "of what the policy owns is refused by its path",
         %{limits: limits, stored: stored, read: read} do
      work = ["providerInstances", "work"]

      for {changed, path} <- [
            {put_in(read, work ++ ["config", "binaryPath"], "/other"),
             "providerInstances.work.config.binaryPath"},
            {put_in(read, work ++ ["config", "launchArgs"], "--yolo"),
             "providerInstances.work.config.launchArgs"},
            {put_in(read, work ++ ["environment"], [row("X", "1")]),
             "providerInstances.work.environment"},
            {Map.put(read, "providers", %{"codex" => %{"homePath" => "/x"}}),
             "providers.codex.homePath"}
          ],
          do: assert({:error, ^path, nil} = Providers.written(changed, stored, limits))
    end

    test "cannot turn on a provider the policy leaves out, and can turn one off",
         %{limits: limits, stored: stored, read: read} do
      message = "Acme's policy does not allow the Cursor provider."
      added = put_in(read, ["providerInstances", "mine"], %{"driver" => "cursor"})

      assert Providers.written(added, stored, limits) ==
               {:error, "providerInstances.mine", message}

      off = put_in(read, ["providerInstances", "cursor", "enabled"], false)
      assert {:ok, stored} = Providers.written(off, stored, limits)
      assert stored["providerInstances"]["cursor"]["enabled"] == false

      assert {:error, "providerInstances.cursor", ^message} =
               Providers.written(read, stored, limits)

      project =
        Map.put(off, "projectSettingsOverrides", %{
          "p" => %{"providerInstances" => %{"cursor" => %{"enabled" => true}}}
        })

      assert {:error, "projectSettingsOverrides.p.providerInstances.cursor", ^message} =
               Providers.written(project, stored, limits)

      # One a project had on already is not being turned on, whatever else the entry says.
      override = ["projectSettingsOverrides", "p", "providerInstances", "cursor"]
      had = put_in(project, override, %{"enabled" => true, "displayName" => "Mine"})
      assert {:ok, _} = Providers.written(had, had, limits)

      assert {:ok, _} =
               Providers.written(put_in(had, override ++ ["displayName"], "Ours"), had, limits)

      off = put_in(had, override ++ ["enabled"], false)

      assert {:error, "projectSettingsOverrides.p.providerInstances.cursor", ^message} =
               Providers.written(had, off, limits)
    end
  end

  defp under(%{tmp_dir: tmp}, limits) do
    limits =
      %{"maxRuntimeMode" => limits[:max], "providers" => limits[:providers]}
      |> Map.reject(fn {_key, value} -> value == nil end)

    Policy.deploy(tmp, Policy.document(%{}, %{"limits" => limits}))
    assert ManagedPolicy.load() == :ok
    ManagedPolicy.Limits.current()
  end

  defp row(name, value), do: %{"name" => name, "value" => value, "sensitive" => false}
end
