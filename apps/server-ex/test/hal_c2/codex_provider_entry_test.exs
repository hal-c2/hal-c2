defmodule HalC2.CodexProviderEntryTest do
  # Each Codex instance is on its own account, so its entry lists its own models.
  use ExUnit.Case, async: false

  alias HalC2.Codex.Provider
  alias HalC2.Settings

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!(Settings)

    on_exit(fn ->
      Provider.record_models("codex", nil)
      Provider.record_models("codex-work", nil)

      if previous == nil,
        do: Application.delete_env(:hal_c2, :home),
        else: Application.put_env(:hal_c2, :home, previous)
    end)

    codex = Path.join(dir, "codex")
    File.write!(codex, "#!/bin/sh\necho 'codex-cli 0.130.0'\n")
    File.chmod!(codex, 0o755)

    {_, version} = Settings.get()

    {:ok, _} =
      Settings.put(
        %{
          "providers" => %{"codex" => %{"binaryPath" => codex}},
          "providerInstances" => %{
            "codex-work" => %{"driver" => "codex", "config" => %{"binaryPath" => codex}}
          }
        },
        version
      )

    :ok
  end

  defp list(slug), do: [%{"slug" => slug, "name" => slug, "isDefault" => true}]
  defp slugs(id), do: for(m <- Provider.entry(id)["models"], do: m["slug"])

  # Regression: every instance's entry listed the built-in instance's models, so an
  # account's own tiers never reached the clients.
  test "an instance's entry lists the models its own check read" do
    Provider.record_models("codex", list("gpt-builtin"))
    Provider.record_models("codex-work", list("gpt-work"))

    assert slugs("codex") == ["gpt-builtin"]
    assert slugs("codex-work") == ["gpt-work"]
  end

  test "an instance not checked yet lists the built-in instance's models" do
    Provider.record_models("codex", list("gpt-builtin"))
    assert slugs("codex-work") == ["gpt-builtin"]
  end

  test "one turned off is listed without its binary being looked for or run", %{tmp_dir: dir} do
    ran = Path.join(dir, "ran")
    codex = Path.join(dir, "codex-off")
    File.write!(codex, "#!/bin/sh\necho \"$@\" >> '#{ran}'\necho 'codex-cli 0.130.0'\n")
    File.chmod!(codex, 0o755)
    off = %{"driver" => "codex", "enabled" => false, "config" => %{"binaryPath" => codex}}
    {settings, version} = Settings.get()

    {:ok, version} =
      Settings.put(put_in(settings["providerInstances"]["codex-off"], off), version)

    HalC2.ProviderUpdates.reread_versions(["codex-off"])
    Provider.load("codex-off")
    entry = Provider.entry("codex-off")
    assert %{"enabled" => false, "status" => "disabled", "version" => nil} = entry
    refute Map.has_key?(entry, "versionAdvisory")
    refute File.exists?(ran)

    # Nor does it say that nothing is there.
    File.rm!(codex)
    assert %{"status" => "disabled"} = Provider.entry("codex-off")

    # On, both are said again, and it is due a check.
    on = put_in(settings["providerInstances"]["codex-off"], %{off | "enabled" => true})
    {:ok, _} = Settings.put(on, version)
    assert %{"status" => "error", "installed" => false} = Provider.entry("codex-off")
    assert "codex-off" in Provider.outdated()
  end

  test "a periodic check's first failure over a ready Codex is held back, its next shown", %{
    tmp_dir: dir
  } do
    fake = Path.expand("../support/fake_codex.py", __DIR__)
    File.write!(Path.join(dir, "codex"), "#!/bin/sh\nexec python3 -u '#{fake}' \"$@\"\n")
    {settings, version} = Settings.get()
    home = Path.join(dir, "codex-home")
    {:ok, _} = Settings.put(put_in(settings, ["providers", "codex", "homePath"], home), version)

    on_exit(fn ->
      System.delete_env("FAKE_CODEX_PROBE_ERROR")
      Provider.record_check("codex", nil)
    end)

    # Never checked: nothing to keep, so the failure is shown at once. Another test's
    # check may still be on record.
    Provider.record_check("codex", nil)
    System.put_env("FAKE_CODEX_PROBE_ERROR", "app-server is busy")
    assert Provider.periodic_check(["codex"]) == []
    assert Provider.check_state("codex") == :failed

    System.delete_env("FAKE_CODEX_PROBE_ERROR")
    assert Provider.periodic_check(["codex"]) == []
    assert Provider.check_state("codex") == :ok

    System.put_env("FAKE_CODEX_PROBE_ERROR", "app-server is busy")
    assert Provider.periodic_check(["codex"]) == ["codex"]
    assert Provider.check_state("codex") == :ok

    assert Provider.periodic_check(["codex"]) == []
    assert Provider.check_state("codex") == :failed

    # A refresh by hand that finds it ready ends what a failure before it began: the next
    # periodic check's is a first one again.
    System.delete_env("FAKE_CODEX_PROBE_ERROR")
    :ok = Provider.load("codex")
    System.put_env("FAKE_CODEX_PROBE_ERROR", "app-server is busy")
    assert Provider.periodic_check(["codex"]) == ["codex"]
    System.delete_env("FAKE_CODEX_PROBE_ERROR")
    :ok = Provider.load("codex")
    System.put_env("FAKE_CODEX_PROBE_ERROR", "app-server is busy")
    assert Provider.periodic_check(["codex"]) == ["codex"]
    assert Provider.check_state("codex") == :ok

    # A refresh by hand holds nothing back.
    :ok = Provider.load("codex")
    assert Provider.check_state("codex") == :failed
  end

  test "a model Codex offers an upgrade from is listed as legacy" do
    Provider.record_models("codex", [
      %{"slug" => "gpt-new", "name" => "new", "isDefault" => true},
      %{"slug" => "gpt-old", "name" => "old", "isLegacy" => true}
    ])

    legacy = for m <- Provider.entry("codex")["models"], do: {m["slug"], m["isLegacy"]}
    assert legacy == [{"gpt-new", false}, {"gpt-old", true}]
  end

  test "a manifest's current family is not legacy, and its default is the default" do
    manifest =
      HalC2.ModelManifest.bundled()
      |> put_in(["currentModels", "codex"], ["gpt-6-astra"])
      |> put_in(["providers", "codex"], %{
        "defaults" => %{"chat" => "gpt-6-astra"},
        "profiles" => %{},
        "models" => [%{"slug" => "gpt-6-astra", "name" => "Astra", "status" => "current"}]
      })

    previous = Application.get_env(:hal_c2, :model_manifest_bundled)
    Application.put_env(:hal_c2, :model_manifest_bundled, manifest)
    HalC2.ModelManifest.forget()

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :model_manifest_bundled, previous),
        else: Application.delete_env(:hal_c2, :model_manifest_bundled)

      HalC2.ModelManifest.forget()
    end)

    Provider.record_models("codex", [
      %{"slug" => "gpt-5.4", "name" => "5.4", "isDefault" => true},
      %{"slug" => "openai.gpt-6-astra-2026-09-01", "name" => "Astra", "isLegacy" => true}
    ])

    models = Provider.entry("codex")["models"]

    assert for(m <- models, do: {m["slug"], m["isDefault"], m["isLegacy"], m["aliases"]}) == [
             {"gpt-5.4", false, false, []},
             {"openai.gpt-6-astra-2026-09-01", true, false, ["5.4", "gpt-5-codex"]}
           ]
  end
end
