defmodule HalC2.ManagedPolicyTest do
  # The policy an organization puts on the MC's machine: what is read, what is refused, and
  # what the settings are under it (`features/settings/managed-policy.feature`).
  use ExUnit.Case, async: false

  alias HalC2.{ManagedPolicy, Rpc, Settings}
  alias HalC2.Test.Policy

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    Application.put_env(:hal_c2, :home, tmp)
    :ok
  end

  describe "load/0" do
    test "a machine without a policy has none" do
      assert ManagedPolicy.load() == :ok
      assert ManagedPolicy.current() == nil
      assert ManagedPolicy.summary() == nil
    end

    test "a policy says who set it and what it locks", %{tmp_dir: tmp} do
      load!(
        tmp,
        %{"defaultAutoPull" => {true, false}, "nativeSubagents" => {"provider", true}},
        %{
          "organization" => " Acme ",
          "supportUrl" => "https://help.acme.example"
        }
      )

      assert ManagedPolicy.summary() == %{
               "organization" => "Acme",
               "supportUrl" => "https://help.acme.example",
               "lockedSettings" => ["nativeSubagents"]
             }
    end

    test "a policy that only names the organization is one", %{tmp_dir: tmp} do
      Policy.deploy(tmp, ~s({"schemaVersion": 1, "organization": "Acme"}))
      assert ManagedPolicy.load() == :ok
      assert ManagedPolicy.summary() == %{"organization" => "Acme", "lockedSettings" => []}
    end

    test "one deployed through the system is read the same" do
      Policy.deploy_natively(Policy.document(%{"defaultAutoPull" => {true, true}}))
      assert ManagedPolicy.load() == :ok
      assert ManagedPolicy.summary()["lockedSettings"] == ["defaultAutoPull"]
    end

    test "every mistake is refused by the name of what is wrong", %{tmp_dir: tmp} do
      settings = &Policy.document(%{}, %{"settings" => &1})
      fields = &Policy.document(%{}, &1)

      for {policy, reason} <- [
            {"", "it is not valid JSON"},
            {~s({"schemaVersion": 1,}), "it is not valid JSON (at byte"},
            {"[]", "it must be a JSON object"},
            {fields.(%{"limits" => %{}}), "limits is not a key"},
            {fields.(%{"schemaVersion" => 2}), "schemaVersion must be 1"},
            {fields.(%{"organization" => " "}), "organization must be a name"},
            {fields.(%{"supportUrl" => nil}), "supportUrl must be an address"},
            {fields.(%{"settings" => nil}), "settings must be an object"},
            {settings.(%{"theme" => %{}}), "settings.theme is not a setting"},
            {settings.(%{"defaultAutoPull" => true}),
             "settings.defaultAutoPull must be an object"},
            {settings.(%{"defaultAutoPull" => %{"value" => true}}),
             "settings.defaultAutoPull.locked must be true or false"},
            {settings.(%{"defaultAutoPull" => %{"locked" => true}}),
             "settings.defaultAutoPull.value must be true or false"},
            {settings.(%{
               "defaultAutoPull" => %{"value" => true, "locked" => true, "for" => "x"}
             }), "for is not a key this version of HAL-C2 knows in settings.defaultAutoPull"},
            # An empty value is none, though null is one some settings take.
            {settings.(%{"sidebarAutoSettleAfterDays" => %{"locked" => true}}),
             "settings.sidebarAutoSettleAfterDays.value must be a number of days from 1 to 90"}
          ] do
        path = Policy.deploy(tmp, policy)
        assert {:error, message} = ManagedPolicy.load()
        assert message =~ "the managed policy at #{path}: #{reason}"
        assert ManagedPolicy.current() == nil
      end
    end

    test "a policy anyone but root could have written is refused", %{tmp_dir: tmp} do
      path = Policy.deploy(tmp, Policy.document(%{}))
      folder = Path.dirname(path)

      for {changed, mode, reason} <- [
            {path, 0o664, "can write to the file (chmod go-w #{path})"},
            {path, 0o646, "can write to the file"},
            {folder, 0o775, "can write to its folder (chmod go-w #{folder})"}
          ] do
        %{mode: before} = File.stat!(changed)
        File.chmod!(changed, mode)
        assert {:error, message} = ManagedPolicy.load()
        assert message =~ reason
        File.chmod!(changed, before)
      end

      assert ManagedPolicy.load() == :ok

      Application.put_env(:hal_c2, :managed_policy_owner, File.stat!(path).uid + 1)
      assert {:error, message} = ManagedPolicy.load()
      assert message =~ "the file must belong to root (chown root #{path})"
    end

    test "a policy that is there and cannot be read is not no policy", %{tmp_dir: tmp} do
      path = Policy.deploy(tmp, String.duplicate(" ", 1_000_001))
      assert {:error, message} = ManagedPolicy.load()
      assert message =~ "larger than 1000000 bytes"

      File.rm!(path)
      File.mkdir!(path)
      File.chmod!(path, 0o755)
      assert {:error, message} = ManagedPolicy.load()
      assert message =~ "it is not a file"

      Application.put_env(:hal_c2, :managed_policy_native, {:error, "the store", "it is locked"})
      File.rmdir!(path)
      assert {:error, message} = ManagedPolicy.load()
      assert message =~ "the managed policy at the store: it is locked"
    end

    test "two policies are refused, by both their places", %{tmp_dir: tmp} do
      path = Policy.deploy(tmp, Policy.document(%{}))
      Policy.deploy_natively(Policy.document(%{}))
      assert {:error, message} = ManagedPolicy.load()
      assert message =~ "the test's own store" and message =~ path
    end
  end

  test "each system has one place for the file, whatever its environment says" do
    assert ManagedPolicy.path({:unix, :linux}) == "/etc/hal-c2/policy.json"

    assert ManagedPolicy.path({:unix, :darwin}) ==
             "/Library/Application Support/HAL-C2/policy.json"

    assert ManagedPolicy.path({:win32, :nt}) == "C:/Program Files/HAL-C2/policy.json"
  end

  test "a configuration profile's own keys are not the policy's" do
    policy = Policy.document(%{"defaultAutoPull" => {true, true}})
    around = %{"PayloadUUID" => "1", "_manualProfile" => true}
    wrapped = %{"Forced" => [%{"mcx_preference_settings" => Map.merge(policy, around)}]}

    for settings <- [policy, Map.merge(policy, around), Map.merge(wrapped, around)] do
      assert {:ok, "p", json} = ManagedPolicy.Native.profile("p", {:ok, settings})
      assert JSON.decode!(json) == policy
    end

    assert {:error, "p", _} = ManagedPolicy.Native.profile("p", {:ok, []})
    assert {:error, "p", _} = ManagedPolicy.Native.profile("p", JSON.decode("{"))
  end

  describe "the settings under a policy" do
    setup do
      start_supervised!(Settings)
      :ok
    end

    test "what the user chose comes back with the policy gone, a project's too", %{tmp_dir: tmp} do
      own = %{
        "defaultRuntimeMode" => "full-access",
        "projectSettingsOverrides" => %{
          "p" => %{"defaultRuntimeMode" => "auto", "defaultAutoPull" => true},
          "q" => %{"defaultRuntimeMode" => "auto"}
        }
      }

      {:ok, _} = Settings.update(fn _ -> own end)
      restart_under(tmp, %{"defaultRuntimeMode" => {"approval-required", true}})

      assert read() == %{
               "defaultRuntimeMode" => "approval-required",
               "projectSettingsOverrides" => %{"p" => %{"defaultAutoPull" => true}, "q" => %{}}
             }

      # A client saves the whole of what it read, less the entry it saw empty.
      assert {:ok, _} =
               save(fn settings ->
                 settings
                 |> Map.put("defaultAutoPull", true)
                 |> Map.update!("projectSettingsOverrides", &Map.delete(&1, "q"))
               end)

      assert on_disk() == Map.put(own, "defaultAutoPull", true)

      Policy.remove()
      restart()
      assert read() == Map.put(own, "defaultAutoPull", true)
    end

    test "a refusal names the setting and who locks it, and changes nothing", %{tmp_dir: tmp} do
      restart_under(tmp, %{"defaultRuntimeMode" => {"approval-required", true}})
      {before, version} = Settings.get()

      for edit <- [
            &Map.put(&1, "defaultRuntimeMode", "auto"),
            # To the same value is an override all the same, and would outlive the policy.
            &Map.put(&1, "projectSettingsOverrides", %{
              "p" => %{"defaultRuntimeMode" => "approval-required"}
            })
          ] do
        assert {:error,
                %{
                  "_tag" => "ServerSettingsError",
                  "operation" => "write-managed-setting",
                  "managedSetting" => "defaultRuntimeMode",
                  "managedBy" => "Acme",
                  "message" => "defaultRuntimeMode is managed by Acme and cannot be changed."
                }} = save(&(&1 |> Map.put("defaultAutoPull", true) |> edit.()))
      end

      assert Settings.get() == {before, version}
    end

    test "an older client that drops a locked setting it does not know can save", %{tmp_dir: tmp} do
      restart_under(tmp, %{"nativeSubagents" => {"provider", true}})

      assert {:ok, _} =
               save(&(&1 |> Map.delete("nativeSubagents") |> Map.put("defaultAutoPull", true)))

      assert read() == %{"nativeSubagents" => "provider", "defaultAutoPull" => true}
      assert on_disk() == %{"defaultAutoPull" => true}
    end

    test "a default saved along with something else is not the user's choice", %{tmp_dir: tmp} do
      restart_under(tmp, %{"defaultRuntimeMode" => {"auto", false}})
      assert {:ok, _} = save(&Map.put(&1, "defaultAutoPull", true))
      assert on_disk() == %{"defaultAutoPull" => true}

      restart_under(tmp, %{"defaultRuntimeMode" => {"approval-required", false}})
      assert Settings.settings()["defaultRuntimeMode"] == "approval-required"

      assert {:ok, _} = save(&Map.put(&1, "defaultRuntimeMode", "full-access"))
      assert on_disk()["defaultRuntimeMode"] == "full-access"
    end

    test "a locked text is the same to a client that trims it", %{tmp_dir: tmp} do
      restart_under(tmp, %{"threadTitleInstructions" => {" Be brief. ", true}})
      assert Settings.settings()["threadTitleInstructions"] == "Be brief."
      assert {:ok, _} = save(&Map.put(&1, "defaultAutoPull", true))
    end

    test "clients are told of the policy, and of none without one", %{tmp_dir: tmp} do
      assert {:ok, document} = Rpc.handle("hal-c2.readSettings", %{})
      refute Map.has_key?(document, "managedPolicy")

      restart_under(tmp, %{"defaultAutoPull" => {false, true}})

      assert {:ok, %{"managedPolicy" => policy}} = Rpc.handle("hal-c2.readSettings", %{})
      assert policy == %{"organization" => "Acme", "lockedSettings" => ["defaultAutoPull"]}
    end

    # So an MC updated in place from a release without policies has none until then.
    test "a policy deployed while the MC runs is read when it next starts", %{tmp_dir: tmp} do
      Policy.deploy(tmp, Policy.document(%{"defaultAutoPull" => {true, true}}))
      assert {:ok, _} = save(&Map.put(&1, "defaultAutoPull", false))
      assert read() == %{"defaultAutoPull" => false}

      restart()
      assert read() == %{"defaultAutoPull" => true}
      assert on_disk() == %{"defaultAutoPull" => false}
    end
  end

  defp load!(tmp, settings, fields) do
    Policy.deploy(tmp, Policy.document(settings, fields))
    assert ManagedPolicy.load() == :ok
  end

  defp restart_under(tmp, settings) do
    Policy.deploy(tmp, Policy.document(settings))
    restart()
  end

  # As the MC does it: the policy first, then the settings.
  defp restart do
    :ok = stop_supervised(Settings)
    assert ManagedPolicy.load() == :ok
    start_supervised!(Settings)
  end

  # What a client does: it writes back the whole document it read.
  defp save(edit) do
    {:ok, %{"settings" => settings, "version" => version}} =
      Rpc.handle("hal-c2.readSettings", %{})

    Rpc.handle("hal-c2.writeSettings", %{"settings" => edit.(settings), "version" => version})
  end

  defp read, do: chosen(Settings.settings())

  defp on_disk do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    path |> File.read!() |> JSON.decode!() |> chosen()
  end

  # Without the two the MC fills in on any client's save, policy or not.
  defp chosen(settings), do: Map.drop(settings, ~w(compactIdleThreads idleCompaction))
end
