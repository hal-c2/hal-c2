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
end
