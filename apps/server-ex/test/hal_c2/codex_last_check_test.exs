defmodule HalC2.CodexLastCheckTest do
  # What a restarted MC says of a Codex it has not checked yet (`HalC2.Codex.LastCheck`).
  use ExUnit.Case, async: false

  alias HalC2.Codex.LastCheck
  alias HalC2.Codex.Provider
  alias HalC2.Settings
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @unchecked "Codex provider status has not been checked in this session yet."

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    World.reset_provider_caches()

    on_exit(fn ->
      World.reset_provider_caches()

      if previous == nil,
        do: Application.delete_env(:hal_c2, :home),
        else: Application.put_env(:hal_c2, :home, previous)
    end)

    start_supervised!(Settings)
    World.put_app_env(:codex_version_retry_ms, 0)

    codex = Path.join(dir, "codex")
    says(codex, "echo 'codex-cli 0.142.0'")
    save("codex-work", %{"driver" => "codex", "config" => %{"binaryPath" => codex}})
    {:ok, codex: codex}
  end

  defp says(codex, script) do
    File.write!(codex, "#!/bin/sh\n#{script}\n")
    File.chmod!(codex, 0o755)
    World.reset_provider_caches()
  end

  defp save(id, instance) do
    {settings, version} = Settings.get()
    instances = Map.put(settings["providerInstances"] || %{}, id, instance)
    {:ok, _} = Settings.put(Map.put(settings, "providerInstances", instances), version)
  end

  defp passed(id, models \\ nil),
    do: LastCheck.keep(id, LastCheck.runs_with(id), "0.142.0", models)

  defp model(slug), do: %{"slug" => slug, "name" => slug, "isDefault" => true}
  defp listed, do: for(m <- Provider.entry("codex-work")["models"], do: m["slug"])

  defp files(dir), do: Path.wildcard(Path.join(dir, "**/codex-checks/*"))

  test "a kept check stands for an instance nobody has checked yet" do
    passed("codex-work")
    entry = Provider.entry("codex-work")
    assert %{"status" => "ready", "version" => "0.142.0", "message" => message} = entry
    assert message =~ "has not been checked in this session yet"
    assert entry["checkedAt"] == LastCheck.read("codex-work")["checkedAt"]
    # It is not a check of this session: what waits for one still does.
    assert Provider.check_state("codex-work") == :pending
  end

  test "a check of this session wins over a kept one" do
    passed("codex-work")
    Provider.record_check("codex-work", :ok)
    refute Provider.entry("codex-work")["message"]
  end

  test "a CLI that changed since is not taken for the one that passed", %{codex: codex} do
    passed("codex-work")
    says(codex, "echo 'codex-cli 0.143.0'")

    assert %{"status" => "warning", "version" => "0.143.0", "message" => @unchecked} =
             Provider.entry("codex-work")
  end

  test "the models a kept check listed stand until this session's check lists its own",
       %{codex: codex} do
    passed("codex-work", [model("gpt-kept")])
    # Its own, before what the built-in Codex lists.
    Provider.record_models("codex", [model("gpt-built-in")])
    on_exit(fn -> for id <- ["codex", "codex-work"], do: Provider.record_models(id, nil) end)
    assert listed() == ["gpt-kept"]

    Provider.record_models("codex-work", [model("gpt-now")])
    assert listed() == ["gpt-now"]

    Provider.record_models("codex-work", nil)
    says(codex, "echo 'codex-cli 0.143.0'")
    refute "gpt-kept" in listed()
  end

  test "a turn takes the options shown from a kept check, on the same terms",
       %{codex: codex, tmp_dir: dir} do
    started = Path.join(dir, "started")
    says(codex, "echo run >> #{started}\necho 'codex-cli 0.142.0'")
    Provider.record_models("codex", [model("gpt-kept")])
    on_exit(fn -> for id <- ["codex", "codex-work"], do: Provider.record_models(id, nil) end)
    passed("codex-work", [with_programs("gpt-kept")])

    # Asking starts no Codex, not even one whose version nothing has read yet.
    assert program("trusted") == "trusted"
    refute File.exists?(started)

    assert [%{"capabilities" => %{"optionDescriptors" => [_]}}] =
             Provider.entry("codex-work")["models"]

    assert program("trusted") == "trusted"
    assert program(nil) == "standard"
    assert program("gone") == "standard"
    assert Provider.default_option("codex-work", "gpt-kept", "cyberAccessProgram") == "standard"
    assert File.read!(started) == "run\n"

    # What this session's check lists is what counts.
    Provider.record_models("codex-work", [model("gpt-kept")])
    assert program("trusted") == nil
    Provider.record_models("codex-work", nil)

    # Another version of the CLI, then other settings.
    says(codex, "echo 'codex-cli 0.143.0'")
    Provider.record_models("codex", [model("gpt-kept")])
    Provider.entry("codex-work")
    assert program("trusted") == nil

    says(codex, "echo 'codex-cli 0.142.0'")
    Provider.record_models("codex", [model("gpt-kept")])
    Provider.entry("codex-work")
    assert program("trusted") == "trusted"
    config = %{"binaryPath" => codex, "homePath" => "/elsewhere"}
    save("codex-work", %{"driver" => "codex", "config" => config})
    assert program("trusted") == nil
  end

  defp program(picked), do: Provider.cyber_access_program("codex-work", "gpt-kept", picked)

  defp with_programs(slug) do
    options = [%{"id" => "standard", "isDefault" => true}, %{"id" => "trusted"}]
    programs = %{"id" => "cyberAccessProgram", "type" => "select", "options" => options}
    Map.put(model(slug), "capabilities", %{"optionDescriptors" => [programs]})
  end

  test "a CLI that does not say its version yet is listed with the last one", %{codex: codex} do
    passed("codex-work")
    says(codex, "exit 1")
    assert %{"status" => "ready", "version" => "0.142.0"} = Provider.entry("codex-work")
  end

  test "settings the check did not run with are not covered by it", %{codex: codex} do
    passed("codex-work")

    save("codex-work", %{
      "driver" => "codex",
      "config" => %{"binaryPath" => codex, "homePath" => "/elsewhere"}
    })

    assert LastCheck.read("codex-work") == nil
    assert Provider.entry("codex-work")["message"] == @unchecked
  end

  test "a failed check forgets the one that passed; one that only warned keeps it" do
    passed("codex-work")
    Provider.record_check("codex-work", %{"warning" => "Its models are slow to list."})
    assert LastCheck.read("codex-work")
    Provider.record_check("codex-work", %{"message" => "Signed out", "installed" => true})
    assert LastCheck.read("codex-work") == nil
  end

  test "the file is the user's alone and names no variable, path or account",
       %{codex: codex, tmp_dir: dir} do
    save("codex-work", %{
      "driver" => "codex",
      "displayName" => "someone@example.com",
      "config" => %{"binaryPath" => codex},
      "environment" => [
        %{"name" => "OPENAI_API_KEY", "value" => "sk-not-in-the-file", "sensitive" => true},
        %{"name" => "PLAIN", "value" => "plain-not-in-the-file"}
      ]
    })

    passed("codex-work")
    assert [file] = files(dir)
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    saved = file |> File.read!() |> JSON.decode!()
    assert saved |> Map.keys() |> Enum.sort() == ["checkedAt", "models", "runsWith", "version"]
    assert is_integer(saved["runsWith"])
  end

  test "a file that is damaged is not read", %{tmp_dir: dir} do
    passed("codex-work")
    assert [file] = files(dir)
    for text <- ["", "{", "[]", ~s({"runsWith":1})], do: damaged(file, text)
  end

  defp damaged(file, text) do
    File.write!(file, text)
    assert LastCheck.read("codex-work") == nil
  end

  test "checks of instances that are gone are cleared", %{tmp_dir: dir} do
    passed("codex-work")
    passed("codex-gone")
    LastCheck.forget_others(["codex", "codex-work"])
    assert [_] = files(dir)
    assert LastCheck.read("codex-work")
  end
end
