defmodule HalC2.ClaudeProviderTest do
  # Claude's models: what the installed Claude Code lists in its `initialize` reply, and
  # the model manifest when it cannot say.
  use ExUnit.Case, async: false

  alias HalC2.Claude.Provider
  import HalC2.Test.Shell, only: [sh: 1]

  @moduletag :tmp_dir
  @fake_claude Path.expand("../support/fake_claude.py", __DIR__)

  # Rows shaped as Claude Code 2.1.293 lists them: a `default` row naming the model it
  # resolves to, aliases (`opus`, `sonnet`) with their canonical ids, an id carrying its
  # context window, and an older model without effort levels.
  @reported [
    %{
      "value" => "default",
      "resolvedModel" => "claude-opus-5-5",
      "displayName" => "Default (recommended)",
      "description" => "Opus 5.5 · Best for everyday, complex tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsFastMode" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "opus",
      "resolvedModel" => "claude-opus-5-5",
      "displayName" => "Opus 5.5",
      "description" => "For complex work and everyday tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsFastMode" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "claude-fable-5-1[1m]",
      "resolvedModel" => "claude-fable-5-1[1m]",
      "displayName" => "Fable 5.1",
      "description" => "For your toughest challenges",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "sonnet",
      "resolvedModel" => "claude-sonnet-5-5",
      "displayName" => "Sonnet 5.5",
      "description" => "Most efficient for simpler tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "claude-haiku-4-5-20251001",
      "resolvedModel" => "claude-haiku-4-5-20251001",
      "displayName" => "Haiku 4.5",
      "description" => "Fastest for quick answers"
    },
    %{
      "value" => "claude-nova-1",
      "resolvedModel" => "claude-nova-1",
      "displayName" => "Nova 1",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max)
    }
  ]

  setup %{tmp_dir: dir} do
    # A `claude` on its own path, so its version reads as the fake's.
    claude = Path.join(dir, "claude")
    File.write!(claude, "#!/bin/sh\nexec python3 -u #{@fake_claude} \"$@\"\n")
    File.chmod!(claude, 0o755)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :claude_command, [claude])
    # A Claude behind a proxy (the caller's own ANTHROPIC_BASE_URL) also lists the
    # manifest's models; these tests are about the directly signed-in CLI.
    base_url = System.get_env("ANTHROPIC_BASE_URL")
    System.delete_env("ANTHROPIC_BASE_URL")
    reset()

    on_exit(fn ->
      if base_url, do: System.put_env("ANTHROPIC_BASE_URL", base_url)
      Application.delete_env(:hal_c2, :claude_command)
      System.delete_env("FAKE_CLAUDE_MODELS")
      reset()
    end)

    start_supervised!(HalC2.Settings)
    :ok
  end

  defp reset do
    :persistent_term.erase({Provider, :models})
    :persistent_term.erase({Provider, :version})
    # Forgetting the sign-in reads revokes any an earlier test left in flight,
    # whose landing would otherwise tell this test's watchers the list changed.
    :ets.delete_all_objects(Provider.auth_table())
  end

  defp reports(models), do: System.put_env("FAKE_CLAUDE_MODELS", JSON.encode!(models))

  defp models, do: Provider.entry()["models"]

  test "slug/2 is the name a model Claude reports by its full id is listed under" do
    assert Provider.slug("claude-haiku-4-5-20251001") == "claude-haiku-4-5"
    assert Provider.slug("claude-opus-4-6") == "claude-opus-4-6"
    assert Provider.slug("claude-unlisted-1") == "claude-unlisted-1"
  end

  defp model(slug), do: Enum.find(models(), &(&1["slug"] == slug))

  defp option_ids(model, id) do
    descriptor = Enum.find(model["capabilities"]["optionDescriptors"], &(&1["id"] == id))
    descriptor && Enum.map(descriptor["options"] || [], & &1["id"])
  end

  defp descriptor_ids(model),
    do: Enum.map(model["capabilities"]["optionDescriptors"], & &1["id"])

  test "the models are the ones Claude Code lists, with its default marked" do
    reports(@reported)
    :ok = Provider.load()

    assert [
             %{"slug" => "opus", "name" => "Opus 5.5", "isDefault" => true},
             %{"slug" => "claude-fable-5-1[1m]", "name" => "Fable 5.1", "isDefault" => false},
             %{"slug" => "sonnet", "name" => "Sonnet 5.5", "isDefault" => false},
             %{"slug" => "claude-haiku-4-5-20251001", "name" => "Haiku 4.5"},
             %{"slug" => "claude-nova-1", "name" => "Nova 1"}
           ] = models()

    # A thread saved under the canonical id, or on the CLI's default, finds the alias row.
    assert model("opus")["aliases"] == ["claude-opus-5-5", "default"]
    assert model("sonnet")["aliases"] == ["claude-sonnet-5-5"]
    assert model("claude-fable-5-1[1m]")["aliases"] == []
    assert Enum.all?(models(), &(&1["isCustom"] == false and &1["isLegacy"] == false))
  end

  test "a model picked by an alias names the model the CLI runs for it" do
    reports(@reported)
    :ok = Provider.load()

    assert model("opus")["resolvedModel"] == "claude-opus-5-5"
    assert model("sonnet")["resolvedModel"] == "claude-sonnet-5-5"
    # An id that is already the model's own says nothing more.
    refute Map.has_key?(model("claude-fable-5-1[1m]"), "resolvedModel")
    refute Map.has_key?(model("claude-haiku-4-5-20251001"), "resolvedModel")
  end

  test "a listed model the manifest knows keeps the manifest's extra options" do
    reports(@reported)
    :ok = Provider.load()

    # The CLI's levels, then what the manifest runs otherwise.
    assert option_ids(model("opus"), "effort") == ~w(low medium high xhigh max ultrathink)

    # `opus` resolves to Opus 5.5, which runs a fixed 1M window: no context window choice.
    assert descriptor_ids(model("opus")) == ~w(effort fastMode ultracode)

    # An id that names its context window offers no other.
    assert descriptor_ids(model("claude-fable-5-1[1m]")) == ~w(effort ultracode)

    # The manifest has no effort for Haiku 4.5, nor does the CLI; thinking stays.
    assert descriptor_ids(model("claude-haiku-4-5-20251001")) == ~w(thinking)
  end

  test "a listed model the manifest does not know offers only what Claude Code reports" do
    reports(@reported)
    :ok = Provider.load()

    assert %{"optionDescriptors" => [effort]} = model("claude-nova-1")["capabilities"]
    assert effort["options"] |> Enum.map(& &1["id"]) == ~w(low medium high xhigh max)
    refute Map.has_key?(effort, "promptInjectedValues")
  end

  test "a listed `sonnet` that runs Sonnet 5.5 is the only Sonnet 5.5 row" do
    # New enough that the manifest, where it fills in, lists Sonnet 5.5 too.
    on_exit(fn -> System.delete_env("FAKE_CLAUDE_VERSION") end)
    System.put_env("FAKE_CLAUDE_VERSION", "2.1.284")
    reports(@reported)

    # Signed in directly, and behind another endpoint, where the manifest fills in.
    for url <- [nil, "http://127.0.0.1:8317"] do
      if url,
        do: System.put_env("ANTHROPIC_BASE_URL", url),
        else: System.delete_env("ANTHROPIC_BASE_URL")

      reset()
      :ok = Provider.load()

      assert [%{"slug" => "sonnet", "name" => "Sonnet 5.5"} = sonnet] =
               Enum.filter(models(), fn model ->
                 "claude-sonnet-5-5" in [model["slug"] | model["aliases"]]
               end)

      # The CLI's levels and no fast mode, with what the manifest runs otherwise.
      assert descriptor_ids(sonnet) == ~w(effort ultracode)
      assert option_ids(sonnet, "effort") == ~w(low medium high xhigh max ultrathink)
    end

    System.delete_env("ANTHROPIC_BASE_URL")
  end

  test "a CLI that lists no models offers Sonnet 5.5 from 2.1.284, and refuses it before" do
    on_exit(fn -> System.delete_env("FAKE_CLAUDE_VERSION") end)

    System.put_env("FAKE_CLAUDE_VERSION", "2.1.283")
    :ok = Provider.load()
    refute model("claude-sonnet-5-5")

    assert Provider.too_old("claude-sonnet-5-5") ==
             "Claude Code v2.1.283 is too old for Claude Sonnet 5.5. " <>
               "Upgrade to v2.1.284 or newer to access it."

    reset()
    System.put_env("FAKE_CLAUDE_VERSION", "2.1.284")
    :ok = Provider.load()
    assert model("claude-sonnet-5-5")
    assert Provider.too_old("claude-sonnet-5-5") == nil

    # Its own options, and a fixed 1M window.
    assert %{model: "claude-sonnet-5-5[1m]", effort: "medium", context_window: 1_000_000} =
             Provider.launch("claude-sonnet-5-5", %{})

    assert Provider.launch("sonnet-5.5", %{}).model == "claude-sonnet-5-5[1m]"
  end

  test "a listed model runs under the name it was picked by, with its entry's options" do
    reports(@reported)
    :ok = Provider.load()

    # A Claude 5 alias keeps its name, with the 1M suffix its fixed window runs under.
    assert %{model: "opus[1m]", effort: "xhigh", settings: %{"ultracode" => true}} =
             Provider.launch("opus", %{"effort" => "ultracode"})

    # Ultracode is a switch beside the effort, and off is said too (upstream #27034).
    for on <- [true, false] do
      assert %{effort: "high", settings: %{"ultracode" => ^on}} =
               Provider.launch("opus", %{"effort" => "high", "ultracode" => on})
    end

    assert %{effort: "xhigh", settings: %{"ultracode" => false}} =
             Provider.launch("opus", %{"effort" => "ultracode", "ultracode" => false})

    refute Map.has_key?(Provider.launch("opus", %{"effort" => "high"}).settings, "ultracode")

    assert %{model: "opus[1m]", context_window: 1_000_000} =
             Provider.launch("opus", %{"contextWindow" => "200k"})

    assert %{model: "claude-opus-5-5[1m]", effort: nil, prompt_effort: "ultrathink"} =
             Provider.launch("claude-opus-5-5", %{
               "effort" => "ultrathink",
               "contextWindow" => "200k"
             })

    assert %{model: "claude-fable-5-1[1m]", effort: "high"} =
             Provider.launch("claude-fable-5-1[1m]", %{"effort" => "high"})

    # The manifest gates Opus 5.5 on a newer Claude Code than the fake's 2.1.0, but
    # this CLI listed it, so it runs it.
    assert Provider.too_old("claude-opus-5-5") == nil
    assert Provider.too_old("opus") == nil
  end

  test "until Claude Code lists its models, and when it cannot, the manifest stands" do
    manifest = Enum.map(models(), & &1["slug"])
    assert "claude-sonnet-5" in manifest
    # Gated on a newer CLI than the fake's 2.1.0.
    refute "claude-opus-5-5" in manifest
    assert Provider.too_old("claude-opus-5-5") =~ "Claude Code v2.1.0 is too old"

    # A CLI that answers without models (one too old to list them).
    :ok = Provider.load()
    assert Enum.map(models(), & &1["slug"]) == manifest

    reports(@reported)
    :ok = Provider.load()
    assert model("opus")

    # Updated to a version that stops listing them, it goes back to the manifest.
    System.delete_env("FAKE_CLAUDE_MODELS")
    :ok = Provider.load()
    assert Enum.map(models(), & &1["slug"]) == manifest
  end

  test "without Claude Code's list, a short name runs the newest of its family the CLI can" do
    on_exit(fn -> System.delete_env("FAKE_CLAUDE_VERSION") end)

    for {version, runs} <- [
          {"2.1.354", ~w(claude-opus-5-6 claude-sonnet-5-6 claude-fable-5-2 claude-haiku-5-5)},
          {"2.1.353", ~w(claude-opus-5-5 claude-sonnet-5-5 claude-fable-5-2 claude-haiku-5-5)},
          # What these versions ran before the short names moved on from 5.
          {"2.1.257", ~w(claude-opus-5 claude-sonnet-5 claude-fable-5-1 claude-haiku-4-5)}
        ] do
      reset()
      System.put_env("FAKE_CLAUDE_VERSION", version)
      names = ~w(opus sonnet fable haiku)

      for {name, slug} <- Enum.zip(names, runs) do
        assert Provider.launch(name, %{}).model |> String.replace("[1m]", "") == slug
        assert Provider.too_old(name) == nil
        assert name in model(slug)["aliases"]
      end

      # Each short name is one model's, and a new thread has a default to start on.
      aliases = Enum.flat_map(models(), & &1["aliases"])
      assert Enum.sort(aliases -- (aliases -- names)) == Enum.sort(names)
      assert [%{"slug" => slug}] = Enum.filter(models(), & &1["isDefault"])
      assert slug == hd(runs)
    end

    # A model named in full is still refused, not swapped for an older one.
    assert Provider.too_old("claude-opus-5-6") =~ "too old for Claude Opus 5.6"
    assert Provider.launch("claude-opus-5-6", %{}).model == "claude-opus-5-6[1m]"
  end

  describe "the model of a thread that names none" do
    setup do
      on_exit(fn -> System.delete_env("FAKE_CLAUDE_VERSION") end)
    end

    # The list marks the same model, so a new thread and an import start alike.
    defp default_on(version) do
      reset()
      System.put_env("FAKE_CLAUDE_VERSION", version)
      slug = Provider.default_model("claudeAgent")
      assert [^slug] = for(%{"isDefault" => true} = m <- models(), do: m["slug"])
      slug
    end

    test "is the catalog's default, or an older one the CLI can run" do
      assert default_on("2.1.354") == "claude-opus-5-6"
      assert default_on("2.1.353") == "claude-opus-5-5"
      assert default_on("2.1.100") == "claude-opus-4-6"
    end

    test "is one the CLI can run when it is too old for all of the default's family" do
      only_new = &(&1["slug"] =~ "opus" and &1["slug"] != "claude-opus-5-6")
      manifest(&update_in(&1, ["models"], fn models -> Enum.reject(models, only_new) end))
      assert default_on("2.1.293") == "claude-fable-5-1"
      assert default_on("2.1.100") == "claude-sonnet-5"
    end

    test "is the first one the CLI can run when the catalog names no default" do
      manifest(&Map.delete(&1, "defaults"))
      assert default_on("2.1.354") == "claude-opus-5-6"
      assert default_on("2.1.330") == "claude-opus-5-5"
    end

    test "is this release's when the fetched manifest leaves Claude out" do
      without =
        update_in(HalC2.ModelManifest.bundled()["providers"], &Map.delete(&1, "claudeAgent"))

      HalC2.PersistentTerm.put({HalC2.ModelManifest, :manifest}, without)
      on_exit(&HalC2.ModelManifest.forget/0)
      assert default_on("2.1.353") == "claude-opus-5-5"
    end

    test "is a short name Claude Code knows when there is no catalog at all" do
      manifest(fn _claude -> nil end)
      assert models() == []
      assert Provider.default_model("claudeAgent") == "opus"
      assert Provider.launch("opus", %{}).model == "opus"
    end

    defp manifest(fun) do
      bundled = update_in(HalC2.ModelManifest.bundled(), ["providers", "claudeAgent"], fun)
      HalC2.Test.Mc.World.put_app_env(:model_manifest_bundled, bundled)
      HalC2.ModelManifest.forget()
      on_exit(&HalC2.ModelManifest.forget/0)
    end
  end

  test "behind a custom endpoint, a short name hides only the model Claude Code runs for it" do
    System.put_env("ANTHROPIC_BASE_URL", "http://127.0.0.1:8317")
    System.put_env("FAKE_CLAUDE_VERSION", "2.1.354")

    on_exit(fn ->
      System.delete_env("ANTHROPIC_BASE_URL")
      System.delete_env("FAKE_CLAUDE_VERSION")
    end)

    for {resolved, hidden, shown} <- [
          {"claude-opus-5-5", "claude-opus-5-5", "claude-opus-5-6"},
          {"claude-opus-5-5-20261107", "claude-opus-5-5", "claude-opus-5-6"},
          {"claude-opus-5-6[1m]", "claude-opus-5-6", "claude-opus-5-5"},
          {"my-opus", "my-opus", "claude-opus-5-6"}
        ] do
      reports([%{"value" => "opus", "displayName" => "Opus", "resolvedModel" => resolved}])
      :ok = Provider.load()
      refute model(hidden)
      assert model(shown)
      # The short name stays the listed row's.
      assert [%{"slug" => "opus"}] =
               Enum.filter(models(), &("opus" in [&1["slug"] | &1["aliases"]]))
    end
  end

  test "a read that fails keeps the list read before", %{tmp_dir: dir} do
    reports(@reported)
    :ok = Provider.load()
    assert model("opus")

    # The same `claude`, now crashing at start. The earlier load may still be
    # executing the old script, which Linux won't let us open for writing
    # (ETXTBSY), so swap a new file in by rename; the running one keeps its inode.
    claude = Path.join(dir, "claude")
    File.write!(claude <> ".new", "#!/bin/sh\nexit 1\n")
    File.chmod!(claude <> ".new", 0o755)
    File.rename!(claude <> ".new", claude)
    :ok = Provider.load()
    assert model("opus")
  end

  test "a CLI that does not start keeps the manifest" do
    Application.put_env(:hal_c2, :claude_command, ["false"])
    reports(@reported)
    :ok = Provider.load()
    assert Enum.any?(models(), &(&1["slug"] == "claude-sonnet-5"))
  end

  test "clients are told when the list changes, and only then" do
    # Other providers' reads (an ACP read an earlier test started, say) tell the
    # same watchers, so the watch only proves the notice reaches clients. Which
    # notices a load sent is told by tracing the process it runs in: `load/1`
    # announces from its caller.
    notify = {HalC2.Settings, :notify_providers, 0}
    HalC2.Test.CallTrace.calls(notify, [[]])

    HalC2.Settings.watch(self())
    reports(@reported)

    assert traced_load() == 1
    # Provider changes are sent after a 200 ms burst window.
    assert_receive {:hal_c2_providers_changed, _}, 5_000

    assert traced_load() == 0
  end

  # Whoever read Claude meanwhile was told it is not checked yet, and reads again.
  test "clients are told when Claude's first check is over, and only then" do
    HalC2.Test.CallTrace.calls({HalC2.Settings, :notify_providers, 0}, [[]])

    assert {%{"installed" => true}, 1} = traced(&Provider.entry/0)
    assert {%{"installed" => true}, 0} = traced(&Provider.entry/0)
  end

  defp traced_load do
    {:ok, notices} = traced(&Provider.load/0)
    notices
  end

  # Runs `fun` in a traced process: what it returned, and how many provider notices it sent.
  defp traced(fun) do
    task = Task.async(fn -> receive(do: (:go -> fun.())) end)
    send(task.pid, :go)
    result = Task.await(task, :infinity)
    HalC2.Test.CallTrace.delivered(task.pid)
    {result, count_notices(task.pid, 0)}
  end

  defp count_notices(pid, n) do
    receive do
      {:trace, ^pid, :call, {HalC2.Settings, :notify_providers, []}} -> count_notices(pid, n + 1)
    after
      0 -> n
    end
  end

  # A system variable set for one test, put back when it ends.
  defp with_env(key, value) do
    old = System.get_env(key)
    if value, do: System.put_env(key, value), else: System.delete_env(key)

    on_exit(fn ->
      if old, do: System.put_env(key, old), else: System.delete_env(key)
    end)
  end

  test "a nested value in Claude's settings env breaks no read of it", %{tmp_dir: dir} do
    config = Path.join(dir, "claude-config")
    File.mkdir_p!(config)

    File.write!(
      Path.join(config, "settings.json"),
      ~s({"env": {"ANTHROPIC_API_KEY": {"nested": 1}, "ANTHROPIC_AUTH_TOKEN": "tok", ) <>
        ~s("CLAUDE_CODE_ENTRYPOINT": {"also": "nested"}, "OTHER": [1, 2]}})
    )

    with_env("CLAUDE_CONFIG_DIR", config)
    with_env("ANTHROPIC_API_KEY", nil)

    assert Provider.effective_env()["ANTHROPIC_AUTH_TOKEN"] == "tok"
    refute Map.has_key?(Provider.effective_env(), "ANTHROPIC_API_KEY")
    assert Provider.entrypoint() == "hal-c2"
  end

  # Upstream #22841.
  test "the subagents' prompt cache lifetime comes from the highest place that sets one", %{
    tmp_dir: dir
  } do
    home = Path.join(dir, "claude-config")
    cwd = Path.join(dir, "shop")
    for path <- [home, Path.join(cwd, ".claude")], do: File.mkdir_p!(path)
    with_env("CLAUDE_CONFIG_DIR", home)
    for name <- ["", "SUBAGENT_"], do: with_env("CLAUDE_CODE_#{name}PROMPT_CACHE_TTL", nil)

    ttl = &Provider.subagent_cache_ttl("claudeAgent", &1)

    set = fn file, value ->
      File.write!(file, JSON.encode!(%{"subagentPromptCacheTtl" => value}))
    end

    assert ttl.(cwd) == nil
    set.(Path.join(home, "settings.json"), "5m")
    assert ttl.(cwd) == "5m"
    set.(Path.join(cwd, ".claude/settings.json"), "1h")
    assert ttl.(cwd) == "1h"
    # A project whose settings Claude does not read.
    assert ttl.(nil) == "5m"

    # Claude takes only the two lifetimes it knows, and a settings file has a size limit.
    set.(Path.join(cwd, ".claude/settings.json"), "2h")
    assert ttl.(cwd) == "5m"

    File.write!(
      Path.join(cwd, ".claude/settings.json"),
      JSON.encode!(%{
        "subagentPromptCacheTtl" => "1h",
        "note" => String.duplicate("x", 1_048_576)
      })
    )

    assert ttl.(cwd) == "5m"

    File.write!(Path.join(cwd, ".claude/settings.json"), <<"{", 255, "}">>)
    assert ttl.(cwd) == "5m"

    with_env("CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL", "1h")
    assert ttl.(cwd) == "1h"
    # The conversations' own lifetime then holds for a child too.
    with_env("CLAUDE_CODE_PROMPT_CACHE_TTL", "5m")
    assert ttl.(cwd) == nil
  end

  # Upstream #29220, #36417.
  test "the meter's compaction point follows Claude's own settings, highest first", %{
    tmp_dir: dir
  } do
    home = Path.join(dir, "claude-config")
    cwd = Path.join(dir, "shop")
    for path <- [home, Path.join(cwd, ".claude")], do: File.mkdir_p!(path)
    with_env("CLAUDE_CONFIG_DIR", home)
    for name <- ["DISABLE_COMPACT", "DISABLE_AUTO_COMPACT"], do: with_env(name, nil)

    user = &File.write!(Path.join(home, "settings.json"), JSON.encode!(&1))
    project = &File.write!(Path.join(cwd, ".claude/settings.json"), JSON.encode!(&1))
    launch = &%{model: "claude-opus-5-5", effort: nil, settings: &1}
    own = &Provider.own_compaction(launch.(&2), "claudeAgent", &1)

    at = fn settings ->
      Provider.compacts_at(launch.(settings), 1_000_000, own.(cwd, settings))
    end

    assert own.(cwd, %{}) == nil
    assert at.(%{}) == nil

    user.(%{"autoCompactWindow" => 400_000})
    assert at.(%{}) == 367_000
    project.(%{"autoCompactWindow" => 500_000})
    assert at.(%{}) == 467_000
    # A project whose settings Claude does not read.
    assert own.(nil, %{}) == 400_000
    # One Claude does not take leaves the next.
    project.(%{"autoCompactWindow" => 50_000})
    assert at.(%{}) == 367_000
    # What it is launched with counts above the files, and a variable above every setting.
    assert at.(%{"autoCompactWindow" => 600_000}) == 567_000
    variable = %{"env" => %{"CLAUDE_CODE_AUTO_COMPACT_WINDOW" => "700000"}}
    assert at.(Map.put(variable, "autoCompactWindow", 600_000)) == 667_000

    # Turned off, there is no point to mark, whatever the window.
    user.(%{"autoCompactEnabled" => false, "autoCompactWindow" => 400_000})
    assert own.(cwd, %{}) == :off
    assert at.(variable) == nil
    project.(%{"autoCompactEnabled" => true})
    assert at.(%{}) == 367_000

    user.(%{"env" => %{"DISABLE_AUTO_COMPACT" => "1"}, "autoCompactWindow" => 400_000})
    assert own.(cwd, %{}) == :off
    project.(%{"env" => %{"DISABLE_AUTO_COMPACT" => "0"}})
    assert at.(%{}) == 367_000

    with_env("DISABLE_COMPACT", "true")
    assert own.(cwd, %{}) == :off
  end

  # A checkout's links could otherwise have the MC read any file of the user's.
  test "a project's settings count only from inside the project", %{tmp_dir: dir} do
    home = Path.join(dir, "claude-config")
    outside = Path.join(dir, "outside")
    shop = Path.join(dir, "shop")
    for path <- [home, outside, shop, Path.join(shop, ".git")], do: File.mkdir_p!(path)
    with_env("CLAUDE_CONFIG_DIR", home)
    for name <- ["", "SUBAGENT_"], do: with_env("CLAUDE_CODE_#{name}PROMPT_CACHE_TTL", nil)

    ttl = &Provider.subagent_cache_ttl("claudeAgent", &1)
    settings = JSON.encode!(%{"subagentPromptCacheTtl" => "1h"})
    File.write!(Path.join(outside, "settings.json"), settings)

    # The folder is a link out of the project, then only the file is.
    File.ln_s!(outside, Path.join(shop, ".claude"))
    assert ttl.(shop) == nil
    File.rm!(Path.join(shop, ".claude"))
    File.mkdir_p!(Path.join(shop, ".claude"))
    link = Path.join(shop, ".claude/settings.json")
    File.ln_s!(Path.join(outside, "settings.json"), link)
    assert ttl.(shop) == nil

    # A package may share the repository's.
    File.rm!(link)
    File.write!(link, settings)
    package = Path.join(shop, "packages/cart")
    File.mkdir_p!(package)
    File.ln_s!("../../.claude", Path.join(package, ".claude"))
    assert ttl.(package) == "1h"

    # The user's own may be anywhere.
    File.rm!(link)
    File.ln_s!(Path.join(outside, "settings.json"), Path.join(home, "settings.json"))
    assert ttl.(shop) == "1h"
  end

  # Upstream #32951: where the MC looks, which a relative folder alone does not say.
  test "the sign-in hint of an instance names its folder in full" do
    for name <- ["API_KEY", "AUTH_TOKEN"], do: with_env("ANTHROPIC_#{name}", nil)
    with_env("FAKE_CLAUDE_AUTH_STATUS", ~s({"loggedIn":false,"authMethod":"none"}))
    on_exit(fn -> HalC2.Settings.update(&Map.delete(&1, "providerInstances")) end)

    instance = &%{"driver" => "claudeAgent", "enabled" => true, "config" => %{"homePath" => &1}}

    {:ok, _} =
      HalC2.Settings.update(
        &Map.put(&1, "providerInstances", %{
          "claude-near" => instance.("work/claude"),
          "claude-home" => instance.("~/claude-work")
        })
      )

    HalC2.Settings.watch(self())

    assert sign_in_hint("claude-near") =~
             "CLAUDE_CONFIG_DIR set to #{Path.expand("work/claude")},"

    assert sign_in_hint("claude-home") =~ "CLAUDE_CONFIG_DIR set to ~/claude-work,"
  end

  # The sign-in is read beside the list, which changes once it is known.
  defp sign_in_hint(id) do
    case Provider.entry(id) do
      %{"auth" => %{"status" => "unauthenticated"}, "message" => message} ->
        message

      _ ->
        assert_receive {:hal_c2_providers_changed, _}, HalC2.Test.Wait.ms()
        sign_in_hint(id)
    end
  end

  test "a custom endpoint is named by its host, Anthropic's own is none" do
    for {url, host} <- [
          {"https://gateway.test:8443/v1", "gateway.test"},
          {"http://localhost:4000", "localhost"},
          {"https://api.anthropic.com", nil},
          {"not an address", nil},
          {"ftp://gateway.test", nil},
          {nil, nil}
        ] do
      with_env("ANTHROPIC_BASE_URL", url)
      assert Provider.custom_endpoint_host("claudeAgent") == host
    end
  end

  # A missing one too: the start check looks past `env` (hal-c2/hal-c2#2887).
  test "Claude runs through env -u when the MC was started inside a Claude Code session", %{
    tmp_dir: dir
  } do
    with_env("CLAUDECODE", "1")
    with_env("CLAUDE_CODE_SESSION_ID", nil)
    with_env("CLAUDE_CODE_TOOL_USE_ID", nil)
    with_env("CLAUDE_CODE_CHILD_SESSION", nil)
    missing = Path.join(dir, "no-such-claude")

    assert Provider.scrubbed_command([missing, "--version"]) ==
             ["env", "-u", "CLAUDECODE", missing, "--version"]

    assert Provider.scrubbed_command(["python3", "-u", "x"]) == [
             "env",
             "-u",
             "CLAUDECODE",
             "python3",
             "-u",
             "x"
           ]
  end

  test "a sign-in read forgotten while in flight cannot land its stale answer" do
    key = {"claudeAgent", "/fake/claude", 42}
    on_exit(fn -> Provider.forget_auth(["claudeAgent"]) end)

    # A read starts, is forgotten (a refresh by hand), then lands signed out:
    # its answer is refused and no in-flight token is left behind.
    assert Provider.auth_claim(key, 1)
    refute Provider.auth_claim(key, 2)
    Provider.forget_auth(["claudeAgent"])
    refute Provider.auth_land(key, 1, :signed_out, 100)
    assert Provider.auth_lookup(key) == nil

    # The next read claims and lands normally.
    assert Provider.auth_claim(key, 2)
    assert Provider.auth_land(key, 2, :signed_in, 200)
    assert Provider.auth_lookup(key) == {:signed_in, 200}
    assert Provider.auth_claim(key, 3)
  end

  test "a claude that vanishes before its sign-in read does not strand it", %{tmp_dir: dir} do
    # The binary is gone by the time the read spawns it. Driven synchronously
    # (land_auth_read is what the background task runs): the read lands
    # :unreadable, so the claim is free again.
    path = Path.join(dir, "no-such-claude")
    key = {"claudeAgent", path, 7}
    on_exit(fn -> Provider.forget_auth(["claudeAgent"]) end)

    assert Provider.auth_claim(key, 1)
    Provider.land_auth_read(key, "claudeAgent", path, 1)
    assert {:unreadable, _at} = Provider.auth_lookup(key)
    assert Provider.auth_claim(key, 2)
  end

  test "a check that ignores SIGTERM is ended at its deadline, and the entry says so",
       %{tmp_dir: dir} do
    [path, pids] = for name <- ["stuck-claude", "pids"], do: Path.join(dir, name)
    File.write!(pids, "")
    on_exit(fn -> File.rm(pids) end)

    File.write!(path, """
    #!/bin/sh
    trap '' TERM
    echo $$ >> '#{pids}'
    while [ -e '#{pids}' ]; do sleep 0.1; done
    """)

    File.chmod!(path, 0o755)

    for deadline <- [:claude_health_timeout_ms, :claude_probe_timeout_ms],
        do: HalC2.Test.Env.put_app(deadline, 500)

    key = {"claudeAgent", path, 11}
    on_exit(fn -> Provider.forget_auth(["claudeAgent"]) end)
    assert Provider.auth_claim(key, 1)
    Provider.land_auth_read(key, "claudeAgent", path, 1)
    assert {:timed_out, _at} = Provider.auth_lookup(key)

    Application.put_env(:hal_c2, :claude_command, [path])
    :ok = Provider.load()

    assert %{
             "status" => "error",
             "message" =>
               "Claude Agent CLI is installed but failed to run. Timed out while running command."
           } = Provider.entry()

    # The sign-in read, the models' and the version check.
    started = pids |> File.read!() |> String.split()
    assert length(started) >= 3

    for pid <- started,
        do: assert({_, 1} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
  end

  test "a relative --add-dir without a session folder offers no skills", %{tmp_dir: dir} do
    skill = Path.join([dir, "tools", ".claude", "skills", "leaked"])
    File.mkdir_p!(skill)
    File.write!(Path.join(skill, "SKILL.md"), "---\ndescription: Leaked\n---\nDo it.\n")
    config = Path.join(dir, "config")
    File.mkdir_p!(config)

    HalC2.Settings.update(fn settings ->
      put_in(settings, [Access.key("providers", %{}), "claudeAgent"], %{
        "launchArgs" => "--add-dir tools"
      })
    end)

    names = fn cwd ->
      "claudeAgent"
      |> HalC2.Claude.Skills.discover(cwd, config)
      |> Enum.map(& &1["name"])
    end

    File.cd!(dir, fn ->
      refute "leaked" in names.(nil)
      assert "leaked" in names.(dir)
    end)
  end

  test "cli_models falls back to manifest effort and fastMode on custom endpoints without overriding explicit false" do
    minimal = [
      %{
        "value" => "opus",
        "displayName" => "Opus",
        "resolvedModel" => "claude-opus-4-6"
      },
      %{
        "value" => "sonnet",
        "displayName" => "Sonnet",
        "resolvedModel" => "claude-sonnet-4-6",
        "supportedEffortLevels" => [],
        "supportsFastMode" => false
      },
      %{
        "value" => "no-effort",
        "displayName" => "No Effort",
        "resolvedModel" => "claude-opus-4-6",
        "supportsEffort" => false,
        "supportsFastMode" => false
      }
    ]

    models = Provider.cli_models(minimal, custom_endpoint?: true)
    by_slug = Map.new(models, &{&1["slug"], &1})

    opus_ids = Enum.map(by_slug["opus"]["capabilities"]["optionDescriptors"], & &1["id"])
    assert "effort" in opus_ids
    assert "fastMode" in opus_ids

    sonnet_ids = Enum.map(by_slug["sonnet"]["capabilities"]["optionDescriptors"], & &1["id"])
    assert "effort" in sonnet_ids
    refute "fastMode" in sonnet_ids

    no_effort_ids =
      Enum.map(by_slug["no-effort"]["capabilities"]["optionDescriptors"], & &1["id"])

    refute "effort" in no_effort_ids
    refute "fastMode" in no_effort_ids
  end

  test "behind a plugin's proxy, the models it serves stand in for the manifest's" do
    start_supervised!(HalC2.Plugins.ProviderRoutes)
    :ok = HalC2.Plugins.ProviderRoutes.mark_active("proxy")

    row = fn slug, name, legacy? -> %{"slug" => slug, "name" => name, "isLegacy" => legacy?} end

    served = [
      row.("claude-opus-5-6", "Claude Opus 5.6", false),
      row.("claude-opus-5-5-high", "Claude Opus 5.5 (High)", true)
    ]

    {:ok, _} =
      HalC2.Plugins.ProviderRoutes.put_models("proxy", %{
        "claudeAgent" => %{
          "models" => served,
          "env" => %{
            "ANTHROPIC_DEFAULT_OPUS_MODEL" => "claude-opus-5-6",
            "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME" => "Opus 5.6"
          }
        }
      })

    # Until the CLI answers, and when it cannot say, they are the list.
    assert [
             %{"slug" => "claude-opus-5-6", "isDefault" => true},
             %{"slug" => "claude-opus-5-5-high", "isDefault" => false, "isLegacy" => true}
           ] = models()

    reports(@reported)
    :ok = Provider.load()

    # The CLI's rows, with "opus" the proxy's newest and its default (`[1m]`) the same
    # model, then only what they do not name already.
    assert Enum.map(models(), & &1["slug"]) == [
             "opus",
             "claude-fable-5-1[1m]",
             "sonnet",
             "claude-haiku-4-5-20251001",
             "claude-nova-1",
             "claude-opus-5-5-high"
           ]

    assert %{"name" => "Opus 5.6", "resolvedModel" => "claude-opus-5-6", "isDefault" => true} =
             model("opus")

    assert "effort" in descriptor_ids(model("claude-opus-5-5-high"))
  end

  test "a date hides only the model the catalog knows it for" do
    start_supervised!(HalC2.Plugins.ProviderRoutes)
    :ok = HalC2.Plugins.ProviderRoutes.mark_active("proxy")
    served = for slug <- ~w(relay-1 claude-opus-4-6), do: %{"slug" => slug, "name" => slug}

    {:ok, _} =
      HalC2.Plugins.ProviderRoutes.put_models("proxy", %{
        "claudeAgent" => %{"models" => served, "env" => %{}}
      })

    for {resolved, shown} <- [
          {"relay-1-20261228", ~w(relay relay-1 claude-opus-4-6)},
          {"relay-1", ~w(relay claude-opus-4-6)},
          {"claude-opus-4-6-20261228", ~w(relay relay-1)}
        ] do
      reports([%{"value" => "relay", "displayName" => "Relay", "resolvedModel" => resolved}])
      :ok = Provider.load()
      assert Enum.map(models(), & &1["slug"]) == shown
    end
  end

  test "custom-endpoint instance merges missing manifest models and keeps effort/fastMode launch parity",
       %{tmp_dir: dir} do
    # Wrap the repo's fake_claude.py in an executable script so `binaryPath` can run it directly
    wrapper = Path.join(dir, "fake-claude-proxy")
    File.write!(wrapper, "#!/bin/sh\nexec python3 \"#{@fake_claude}\" \"$@\"\n")
    File.chmod!(wrapper, 0o755)

    reports([
      %{"value" => "default", "displayName" => "Default", "resolvedModel" => "claude-opus-4-6"},
      %{"value" => "sonnet", "displayName" => "Sonnet", "resolvedModel" => "claude-sonnet-4-6"}
    ])

    on_exit(fn ->
      HalC2.Settings.update(&Map.delete(&1, "providerInstances"))
    end)

    assert {:ok, _} =
             HalC2.Settings.update(fn settings ->
               Map.put(settings, "providerInstances", %{
                 "claude-proxy" => %{
                   "driver" => "claudeAgent",
                   "displayName" => "Claude Proxy",
                   "enabled" => true,
                   "environment" => [
                     %{"name" => "ANTHROPIC_BASE_URL", "value" => "http://127.0.0.1:8317"},
                     %{"name" => "ANTHROPIC_AUTH_TOKEN", "value" => "tok"}
                   ],
                   "config" => %{
                     "binaryPath" => wrapper
                   }
                 }
               })
             end)

    assert :ok = Provider.load("claude-proxy")

    entry = Provider.entry("claude-proxy")
    slugs = Enum.map(entry["models"], & &1["slug"])

    # CLI-reported models stay first, and missing manifest models are appended
    assert Enum.take(slugs, 2) == ["default", "sonnet"]
    assert length(slugs) > 2
    assert Enum.count(entry["models"], &(&1["isDefault"] == true)) == 1

    # CLI-reported default (claude-opus-4-6) gets effort + fastMode fallback
    default_model = Enum.find(entry["models"], &(&1["slug"] == "default"))
    default_ids = Enum.map(default_model["capabilities"]["optionDescriptors"], & &1["id"])
    assert "effort" in default_ids
    assert "fastMode" in default_ids

    # launch/3 and offers_option?/3 match the capabilities exposed on the custom endpoint
    assert Provider.offers_option?("default", "effort", "claude-proxy")
    assert Provider.offers_option?("default", "fastMode", "claude-proxy")

    launched =
      Provider.launch("default", %{"effort" => "high", "fastMode" => true}, "claude-proxy")

    assert launched.effort == "high"
    assert launched.settings["fastMode"] == true

    # Custom model capabilities helper matches exact and prefix slugs
    caps = Provider.custom_model_capabilities("claude-opus-4-6-proxy")
    assert is_map(caps)
    assert Enum.any?(caps["optionDescriptors"], &(&1["id"] == "effort"))

    # launch/3 on a custom prefix-matched Claude slug preserves the custom model name
    # while forwarding manifest capabilities (fastMode, thinking, contextWindow, effort)
    custom_launch =
      Provider.launch(
        "claude-opus-4-6-proxy",
        %{
          "effort" => "max",
          "fastMode" => true,
          "contextWindow" => "1m"
        },
        "claude-proxy"
      )

    assert custom_launch.model == "claude-opus-4-6-proxy[1m]"
    assert custom_launch.effort == "max"
    assert custom_launch.settings["fastMode"] == true
    assert custom_launch.context_window == 1_000_000

    # Legacy thinking-toggle custom slug forwards alwaysThinkingEnabled
    thinking_launch =
      Provider.launch("claude-haiku-4-5-proxy", %{"thinking" => true}, "claude-proxy")

    assert thinking_launch.model == "claude-haiku-4-5-proxy"
    assert thinking_launch.settings["alwaysThinkingEnabled"] == true
  end

  # A gateway in Claude's settings file, whose models Claude Code asks for behind its
  # answer. The FIFO reads "saved" once it has them and ends with that Claude's process.
  defp behind_gateway(dir, env, rows) do
    File.write!(Path.join(dir, "settings.json"), JSON.encode!(%{"env" => env}))
    fifo = Path.join(dir, "gateway")
    {_, 0} = System.cmd("mkfifo", [fifo])
    HalC2.Test.Env.put_system("CLAUDE_CONFIG_DIR", dir)
    HalC2.Test.Env.put_system("FAKE_CLAUDE_GATEWAY_MODELS", JSON.encode!(rows))
    HalC2.Test.Env.put_system("FAKE_CLAUDE_GATEWAY_FIFO", fifo)
    Task.async(fn -> System.cmd("timeout", ["20", "cat", fifo]) end)
  end

  @gateway %{
    "ANTHROPIC_BASE_URL" => "https://gateway.test",
    "ANTHROPIC_AUTH_TOKEN" => "[REDACTED]",
    "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY" => 1,
    "CLAUDE_CODE_GATEWAY_MODEL_DISCOVERY_TIMEOUT_MS" => "2000"
  }
  @relay %{
    "value" => "claude-relay-1",
    "displayName" => "Relay 1",
    "supportsEffort" => true,
    "supportedEffortLevels" => ~w(low high),
    "supportsFastMode" => true
  }

  test "a check leaves Claude Code the time to ask its gateway for models, and no more",
       %{tmp_dir: dir} do
    reports([
      %{"value" => "default", "displayName" => "Default", "resolvedModel" => "claude-opus-5-5"}
    ])

    gateway = behind_gateway(dir, @gateway, [@relay])

    :ok = Provider.load()
    assert model("claude-relay-1") == nil
    # The whole of it: the process ended by itself, with nothing reading it again.
    assert {"saved", 0} = Task.await(gateway, HalC2.Test.Wait.ms() + 20_000)

    :ok = Provider.load()

    assert %{"name" => "Relay 1", "isCustom" => false, "isDefault" => false} =
             model("claude-relay-1")

    assert descriptor_ids(model("claude-relay-1")) == ["effort"]
    assert option_ids(model("claude-relay-1"), "effort") == ~w(default low high)

    # Its default asks Claude Code for none, and so does no choice at all.
    for {picked, sent} <- [
          {%{}, nil},
          {%{"effort" => "default"}, nil},
          {%{"effort" => "high"}, "high"}
        ],
        do: assert(Provider.launch("claude-relay-1", picked).effort == sent)
  end

  test "behind a gateway, the CLI's default pointer is the model it points at", %{tmp_dir: dir} do
    default = &%{"value" => "default", "displayName" => "Default", "resolvedModel" => &1}
    behind_gateway(dir, @gateway, [])
    # One the manifest's default runs on.
    HalC2.Test.Env.put_system("FAKE_CLAUDE_VERSION", "2.1.400")

    for {resolved, slug, run} <- [
          {"claude-opus-4-6[1m]", "claude-opus-4-6", "claude-opus-4-6[1m]"},
          {"claude-relay-1", "claude-relay-1", "default"},
          {"acme-opus", "acme-opus", "default"}
        ] do
      reports([default.(resolved), @relay])
      :ok = Provider.load()

      assert model("default") == nil
      assert [%{"slug" => ^slug, "aliases" => aliases}] = Enum.filter(models(), & &1["isDefault"])
      # A thread saved on the pointer still finds a model, and still starts on it.
      assert "default" in aliases
      assert Provider.launch("default", %{}).model == run
    end

    # A pointer that names no model leaves the manifest's default.
    reports([%{"value" => "default"}, @relay])
    :ok = Provider.load()
    assert model("default") == nil
    assert [%{"slug" => "claude-" <> _}] = Enum.filter(models(), & &1["isDefault"])
  end

  test "a gateway Claude Code asks for no models lists the CLI's rows as they are", %{
    tmp_dir: dir
  } do
    reports([%{"value" => "default", "resolvedModel" => "claude-opus-5-5"}, @relay])
    behind_gateway(dir, @gateway, [])

    for changed <- [
          %{"CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY" => false},
          %{"CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY" => "0"},
          %{"CLAUDE_CODE_USE_VERTEX" => "1"},
          %{"ANTHROPIC_BASE_URL" => "https://api.anthropic.com"}
        ] do
      env = Map.merge(@gateway, changed)
      File.write!(Path.join(dir, "settings.json"), JSON.encode!(%{"env" => env}))
      :ok = Provider.load()
      assert model("default"), inspect(Map.keys(changed))
      assert option_ids(model("claude-relay-1"), "effort") == ~w(low high)
    end
  end

  # The account's own config directory is set by the dispatcher, so asked of the CLI
  # behind it, the sign-in would be the default account's.
  test "the sign-in is read through the Omarchy dispatcher, as its account", %{tmp_dir: dir} do
    dispatcher = Path.join(dir, "omarchy/agent-accounts/bin/claude")
    File.mkdir_p!(Path.dirname(dispatcher))
    target = Path.join(dir, "claude")

    File.write!(dispatcher, """
    #!/bin/sh
    export FAKE_CLAUDE_AUTH_STATUS='{"loggedIn": false}'
    exec '#{target}' "$@"
    """)

    File.chmod!(dispatcher, 0o755)
    on_path([Path.dirname(dispatcher), dir])
    assert HalC2.ProviderCli.target("claudeAgent", dispatcher) == target

    key = {"claudeAgent", target, 7}
    on_exit(fn -> Provider.forget_auth(["claudeAgent"]) end)
    assert Provider.auth_claim(key, 1)
    Provider.land_auth_read(key, "claudeAgent", target, 1)
    assert {:signed_out, _at} = Provider.auth_lookup(key)
  end

  test "a sign-in read of a copy passed over since still asks that copy, as the dispatcher's account",
       %{tmp_dir: dir} do
    dispatcher = HalC2.Test.Dispatcher.write(dir, "claude", "export ACCOUNT=work")
    [first, second] = for name <- ["first", "second"], do: Path.join([dir, name, "claude"])

    script(first, """
    [ "$1" = --version ] && { echo "2.1.0 (Claude Code)"; exit 0; }
    [ "$ACCOUNT" = work ] && echo '{"loggedIn": false}'
    """)

    script(second, """
    [ "$1" = --version ] && { echo "2.1.0 (Claude Code)"; exit 0; }
    echo '{"loggedIn": true}'
    """)

    on_path([Path.dirname(dispatcher), Path.dirname(first), Path.dirname(second)])
    key = {"claudeAgent", first, 7}
    on_exit(fn -> Provider.forget_auth(["claudeAgent"]) end)
    assert Provider.auth_claim(key, 1)

    died = {:shutdown, {:exited, 1, "Error: Cannot find module"}}
    started = HalC2.ProviderCli.starting("claudeAgent", [dispatcher])
    assert started.cli == first
    assert HalC2.ProviderCli.failover(started, died) == :next

    Provider.land_auth_read(key, "claudeAgent", first, 1)
    assert {:signed_out, _at} = Provider.auth_lookup(key)
  end

  test "models read from the next copy, after the first died, are listed", %{tmp_dir: dir} do
    first = Path.join(dir, "first/claude")
    File.mkdir_p!(Path.dirname(first))

    File.write!(first, """
    #!/bin/sh
    [ "$1" = --version ] && { echo "2.1.0 (Claude Code)"; exit 0; }
    echo "Error: Cannot find module" >&2
    exit 1
    """)

    File.chmod!(first, 0o755)
    on_path([Path.dirname(first), dir])
    reports(@reported)
    HalC2.Test.Env.put_system("FAKE_CLAUDE_COMMANDS", ~s(["demo"]))

    Provider.load()
    assert HalC2.ProviderCli.failure(first) =~ "Cannot find module"
    assert model("claude-fable-5-1[1m]")["name"] == "Fable 5.1"
    # The slash commands come from the same answer, kept apart from the models.
    assert "demo" in for(command <- Provider.entry()["slashCommands"], do: command["name"])
  end

  @bedrock [
    %{"value" => "default", "resolvedModel" => "global.anthropic.claude-opus-5-5"},
    %{"value" => "opus", "resolvedModel" => "global.anthropic.claude-opus-5-5"},
    %{"value" => "sonnet", "resolvedModel" => "claude-sonnet-4-6@20251117"},
    %{
      "value" => "us.anthropic.claude-opus-4-6-v1[1m]",
      "resolvedModel" => "us.anthropic.claude-opus-4-6-v1[1m]"
    },
    %{"value" => "haiku", "resolvedModel" => "us.anthropic.claude-haiku-4-5-20251001-v1:0"}
  ]

  test "a catalog model Bedrock or Vertex serves under its own id runs by the listed name" do
    reports(@bedrock)
    :ok = Provider.load()

    for {picked, options, name} <- [
          {"claude-haiku-4-5", %{}, "haiku"},
          {"haiku-4.5", %{}, "haiku"},
          {"claude-opus-5-5", %{}, "opus"},
          {"claude-sonnet-4-6", %{}, "sonnet"},
          {"claude-sonnet-4-6[1m]", %{}, "sonnet[1m]"},
          {"claude-opus-4-6", %{"contextWindow" => "1m"}, "us.anthropic.claude-opus-4-6-v1[1m]"},
          {"claude-opus-4-6", %{"contextWindow" => "200k"}, "us.anthropic.claude-opus-4-6-v1"},
          # Not in the list, so there is no other name for it.
          {"claude-opus-4-8", %{}, "claude-opus-4-8"},
          {"claude-opus-4-8-custom", %{}, "claude-opus-4-8-custom"}
        ],
        do: assert({picked, Provider.launch(picked, options).model} == {picked, name})

    # The writer of titles and commits, which takes no context window.
    assert Provider.cli_name("claude-haiku-4-5") == "haiku"
    assert Provider.launch("claude-opus-5-5", %{}).context_window == 1_000_000
  end

  test "Anthropic's own ids stay as they are, even where an alias names the model" do
    reports(@reported)
    :ok = Provider.load()
    assert Provider.cli_name("claude-opus-5-5") == "claude-opus-5-5"
    assert Provider.cli_name("claude-haiku-4-5") == "claude-haiku-4-5"
    assert Provider.cli_name("opus") == "opus"
  end

  defp custom_models(models, env \\ []) do
    HalC2.Settings.update(
      &Map.put(&1, "providerInstances", %{
        "claudeAgent" => %{
          "driver" => "claudeAgent",
          "config" => %{"customModels" => models},
          "environment" => for({name, value} <- env, do: %{"name" => name, "value" => value})
        }
      })
    )
  end

  # Upstream #28024.
  test "a model nobody lists gets the thinking the user chose, and none unless they did" do
    custom_models(["my-model"])

    for on? <- [true, false] do
      launch = Provider.launch("my-model", %{"thinking" => on?})
      assert launch.settings == %{"alwaysThinkingEnabled" => on?}
    end

    assert Provider.launch("my-model", %{"thinking" => "yes"}).settings == %{}
  end

  test "a custom model named like an alias of Claude Code's is sent as it is" do
    for {name, variable} <- [
          {"opus", "ANTHROPIC_DEFAULT_OPUS_MODEL"},
          {"sonnet", "ANTHROPIC_DEFAULT_SONNET_MODEL"},
          {"haiku", "ANTHROPIC_DEFAULT_HAIKU_MODEL"},
          {"fable", "ANTHROPIC_DEFAULT_FABLE_MODEL"}
        ] do
      custom_models([%{"slug" => name, "name" => "Ours"}])
      launch = Provider.launch(name, %{"effort" => "high"})
      assert launch.model == name
      assert launch.effort == "high"
      assert launch.settings == %{"env" => %{variable => name}}
      refute Provider.known?(name)
      assert Provider.too_old(name) == nil
    end

    # Without the custom model, the alias is the catalog's.
    custom_models(["my-model"])
    assert %{model: "claude-" <> _, settings: settings} = Provider.launch("opus", %{})
    refute Map.has_key?(settings, "env")
    assert Provider.launch("my-model", %{}).settings == %{}
  end

  test "a custom model named like a row Claude Code lists wins only on the user's endpoint" do
    reports(@reported)
    :ok = Provider.load()
    custom_models(["opus"])
    # Signed in to Anthropic, `opus` can only be Claude's.
    refute Provider.custom_alias?("opus")
    assert Provider.launch("opus", %{}).model == "opus[1m]"

    custom_models([%{"slug" => "opus", "name" => "Ours"}], [
      {"ANTHROPIC_BASE_URL", "https://gateway.example.test"}
    ])

    :ok = Provider.load()
    assert Provider.launch("opus", %{}).model == "opus"

    # The picker shows what it runs.
    %{"models" => models} =
      Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "claudeAgent"))

    assert [%{"name" => "Ours", "isCustom" => true} = row] =
             Enum.filter(models, &(&1["slug"] == "opus"))

    refute Map.has_key?(row, "resolvedModel")
  end

  # Upstream #19320: the MC may have started in the home folder, where some wrappers refuse.
  test "Claude is checked in the MC's state folder, once there is one", %{tmp_dir: dir} do
    state = HalC2.Paths.state_dir()
    File.rm_rf!(state)
    assert Provider.check_dir() == []
    File.mkdir_p!(state)
    assert Provider.check_dir() == [cd: state]

    runs = Path.join(dir, "runs")
    claude = Path.join(dir, "wrapper")
    script(claude, "ls -di . >> #{sh(runs)}\nexec python3 -u #{sh(@fake_claude)} \"$@\"\n")
    Application.put_env(:hal_c2, :claude_command, [claude])
    :ok = Provider.load()
    %File.Stat{inode: inode} = File.stat!(state)
    folders = runs |> File.read!() |> String.split("\n", trim: true) |> Enum.uniq()
    assert folders == ["#{inode} ."]
  end

  # PR #4250 review: a relative one was looked for in the state folder.
  test "a check in the state folder finds the config directory the MC reads", %{tmp_dir: dir} do
    File.mkdir_p!(HalC2.Paths.state_dir())
    [inherited, own, home] = for name <- ~w(inherited own home), do: Path.join(dir, name)
    relative = &Path.relative_to(&1, File.cwd!())
    log = Path.join(dir, "runs")
    claude = Path.join(dir, "wrapper")

    script(claude, """
    printf '%s %s\\n' "$CLAUDE_CONFIG_DIR" "$*" >> #{sh(log)}
    exec python3 -u #{sh(@fake_claude)} "$@"
    """)

    HalC2.Test.Env.put_app(:claude_command, [claude])
    with_env("CLAUDE_CONFIG_DIR", relative.(inherited))
    variable = %{"environment" => [%{"name" => "CLAUDE_CONFIG_DIR", "value" => relative.(own)}]}
    setting = Map.put(variable, "config", %{"homePath" => home})

    for {entry, folder} <- [{%{}, inherited}, {variable, own}, {setting, home}] do
      {:ok, _} =
        HalC2.Settings.update(
          &Map.put(&1, "providerInstances", %{
            "claudeAgent" => Map.put(entry, "driver", "claudeAgent")
          })
        )

      File.rm(log)
      Provider.forget_auth(["claudeAgent"])
      :ok = Provider.load()
      HalC2.Environment.providers()
      HalC2.ProviderUsageLimits.Claude.probe("now", "claudeAgent")

      # What the version check answers depends on no config directory.
      runs =
        for run <- log |> File.read!() |> String.split("\n", trim: true),
            [ran_with, args] = String.split(run, " ", parts: 2),
            args != "--version",
            do: {ran_with, args |> String.split() |> hd()}

      assert runs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == [folder]
      # The sign-in, the capabilities and the limits.
      assert Enum.frequencies_by(runs, &elem(&1, 1)) == %{"auth" => 1, "--settings" => 2}
    end
  end

  # Upstream #18706.
  test "only an administrator's MCP servers on this machine leave the strict flag out",
       %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:claude_managed_settings_path, Path.join(dir, "managed-settings.json"))
    strict = ["--strict-mcp-config"]
    assert Provider.strict_mcp() == strict

    File.write!(Path.join(dir, "managed-mcp.json"), ~s({"mcpServers":{}}))
    assert Provider.strict_mcp() == []
    assert Provider.strict_mcp(%{tier: "os"}) == []
    # A microVM has none of this machine's files.
    assert Provider.strict_mcp(%{tier: "microvm"}) == strict
  end

  defp script(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  # `claude` by name, found in `dirs` first.
  defp on_path(dirs) do
    HalC2.Test.Env.put_app(:claude_command, ["claude"])
    HalC2.Test.Env.put_system("PATH", Enum.join(dirs ++ [System.get_env("PATH")], ":"))
    HalC2.ProviderCli.forget()
  end
end
