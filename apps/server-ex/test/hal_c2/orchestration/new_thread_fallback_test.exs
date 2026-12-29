defmodule HalC2.Orchestration.NewThreadFallbackTest do
  # Uses the MC-wide named Store, Shell and usage limits.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.NewThread
  alias HalC2.{Settings, Shell, Store}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  @default %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @fallback %{"instanceId" => "claudeAgent", "model" => "haiku"}
  @codex %{"instanceId" => "codex", "models" => [%{"slug" => "gpt-5.4"}]}
  @claude %{"instanceId" => "claudeAgent", "models" => [%{"slug" => "haiku"}]}
  @later "2099-01-01T00:00:00Z"

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    support = Path.expand("../../support", __DIR__)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))

    for {key, fake} <- [codex_command: "fake_codex.py", claude_command: "fake_claude.py"],
        do: Application.put_env(:hal_c2, key, ["python3", Path.join(support, fake)])

    World.reset_provider_caches()

    on_exit(fn ->
      Application.put_env(:hal_c2, :home, home)
      for key <- [:codex_command, :claude_command], do: Application.delete_env(:hal_c2, key)
      World.reset_provider_caches()
    end)

    start_supervised!(Settings)
    # Stands in for the usage service: the readings are the test's.
    :ets.new(HalC2.ProviderUsageLimits, [:named_table])
    put_settings(%{"defaultModelSelection" => @default, "fallbackModelSelection" => @fallback})
    :ok
  end

  defp put_settings(change) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.merge(settings, change), version)
  end

  defp reading(instance, percent, resets_at \\ @later) do
    window = %{"id" => "primary", "usedPercent" => percent, "resetsAt" => resets_at}
    :ets.insert(HalC2.ProviderUsageLimits, {instance, %{"windows" => [window]}})
  end

  defp model(project \\ nil, providers \\ [@codex, @claude]) do
    %{"modelSelection" => selection, "fallback" => replaced} =
      NewThread.defaults(project, providers)

    {selection, replaced}
  end

  test "the fallback takes the default's place only while the default is out of usage" do
    # Nothing is known of its usage.
    assert model() == {@default, nil}
    reading("codex", 99)
    assert model() == {@default, nil}

    reading("codex", 100)

    assert model() ==
             {@fallback, %{"defaultModelSelection" => @default, "resetsAt" => iso(@later)}}

    # Used up without saying until when.
    reading("codex", 100, nil)
    assert model() == {@fallback, %{"defaultModelSelection" => @default, "resetsAt" => nil}}

    # Its window reset, though nothing was read since.
    reading("codex", 100, "2020-01-01T00:00:00Z")
    assert model() == {@default, nil}
  end

  test "a fallback that cannot run is not used" do
    reading("codex", 100)

    for entry <- [
          %{"enabled" => false},
          %{"installed" => false},
          %{"status" => "error"},
          %{"auth" => %{"status" => "unauthenticated"}}
        ],
        do:
          assert(
            {entry, model(nil, [@codex, Map.merge(@claude, entry)])} == {entry, {@default, nil}}
          )

    # Not knowing whether it is signed in is not being signed out.
    assert {@fallback, _} =
             model(nil, [@codex, Map.put(@claude, "auth", %{"status" => "unknown"})])

    # Not listed, and no list yet.
    assert model(nil, [@codex]) == {@default, nil}
    assert model(nil, nil) == {@default, nil}

    reading("claudeAgent", 100)
    assert model() == {@default, nil}
  end

  test "a fallback of none, or naming an instance that is gone, changes nothing" do
    reading("codex", 100)

    for selection <- [nil, %{"instanceId" => "claude-gone", "model" => "haiku"}, %{}] do
      put_settings(%{"fallbackModelSelection" => selection})
      assert {selection, model()} == {selection, {@default, nil}}
    end
  end

  test "a project's own default falls back, but not to a provider off for the project" do
    own = %{"instanceId" => "codex", "model" => "gpt-5.5"}
    reading("codex", 100)
    put_settings(%{"projectSettingsOverrides" => %{"p1" => %{"defaultModelSelection" => own}}})
    assert {@fallback, %{"defaultModelSelection" => ^own}} = model(%{"id" => "p1"})
    assert {@fallback, %{"defaultModelSelection" => @default}} = model(%{"id" => "p2"})

    off = %{"providerInstances" => %{"claudeAgent" => %{"enabled" => false}}}
    put_settings(%{"projectSettingsOverrides" => %{"p1" => off}})
    assert model(%{"id" => "p1"}) == {@default, nil}
    assert {@fallback, _} = model(%{"id" => "p2"})
  end

  test "with no default set, the first provider's model falls back too" do
    put_settings(%{"defaultModelSelection" => nil})
    assert model() == {@default, nil}
    reading("codex", 100)
    assert {@fallback, %{"defaultModelSelection" => @default}} = model()
  end

  describe "with a sidebar" do
    setup %{tmp_dir: dir} do
      start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(Shell)
      :ok = Shell.subscribe(self())
      providers_known()
      :ok
    end

    # A provider list of the test's, in place of the one the shell reads on its own.
    defp providers_known(providers \\ [@codex, @claude]) do
      ref = make_ref()
      :sys.replace_state(Shell, &%{&1 | providers: nil, providers_read: ref})
      send(Shell, {:new_thread_providers, ref, providers})
      :ok = Shell.sync()
    end

    defp put_project(id) do
      Shell.put_row(id, {"project", %{"id" => id, "title" => id, "defaultModelSelection" => nil}})
      row(id)
    end

    defp row(id) do
      :ok = Shell.sync()
      {"project", row} = Shell.row(node(), id)
      Map.take(row, ["newThreadModelSelection", "newThreadFallback"])
    end

    test "a project's row says what the fallback replaced, and until when" do
      assert put_project("p1") == %{"newThreadModelSelection" => @default}

      reading("codex", 100)
      providers_known()

      assert row("p1") == %{
               "newThreadModelSelection" => @fallback,
               "newThreadFallback" => %{
                 "defaultModelSelection" => @default,
                 "resetsAt" => iso(@later)
               }
             }

      # The same again is no news.
      version = Shell.version()
      providers_known()
      assert Shell.version() == version

      # While the list is being read again, the row keeps the default, not the fallback,
      # as the model it was made with.
      put_settings(%{"defaultModelSelection" => nil})
      :sys.replace_state(Shell, &%{&1 | providers: nil, providers_read: make_ref()})
      put_settings(%{"defaultRuntimeMode" => "approval-required"})
      assert row("p1") == %{"newThreadModelSelection" => @default}

      put_settings(%{"defaultModelSelection" => @default})
      reading("codex", 20)
      providers_known()
      assert row("p1") == %{"newThreadModelSelection" => @default}
    end

    test "a row goes back to the default when the window resets, with no reading" do
      resets_at = DateTime.add(DateTime.utc_now(), 1_500, :millisecond)
      reading("codex", 100, DateTime.to_iso8601(resets_at))
      providers_known()
      assert %{"newThreadModelSelection" => @fallback} = put_project("p1")

      assert_receive {:hal_c2_shell,
                      {:rows, _,
                       [{"p1", {"project", %{"newThreadModelSelection" => @default} = row}}]}},
                     10_000

      refute Map.has_key?(row, "newThreadFallback")
      refute DateTime.before?(DateTime.utc_now(), resets_at)
      assert %{reset_timer: nil} = :sys.get_state(Shell)
    end

    test "one timer waits for the first reset, and none without a fallback" do
      sooner = "2098-01-01T00:00:00Z"
      timer = fn -> :sys.get_state(Shell)[:reset_timer] end
      assert timer.() == nil

      reading("codex", 100)
      providers_known()
      assert {first, due} = timer.()
      assert DateTime.to_iso8601(due) == iso(@later)

      providers_known()
      assert {^first, ^due} = timer.()

      reading("claudeAgent", 100, sooner)
      providers_known()
      assert {second, due} = timer.()
      assert DateTime.to_iso8601(due) == iso(sooner)
      assert :erlang.read_timer(first) == false
      # A day at most, as the machine may sleep meanwhile.
      assert :erlang.read_timer(second) <= :timer.hours(24) + 1

      put_settings(%{"fallbackModelSelection" => nil})
      :ok = Shell.sync()
      assert timer.() == nil
      assert :erlang.read_timer(second) == false
    end

    test "a shell upgraded in place from before the fallback has one from the next change on" do
      put_project("p1")
      reading("codex", 100)
      :ok = :sys.suspend(Shell)
      :sys.replace_state(Shell, &Map.delete(&1, :reset_timer))
      :ok = :sys.change_code(Shell, Shell, nil, nil)
      :ok = :sys.resume(Shell)

      providers_known()
      assert %{"newThreadModelSelection" => @fallback} = row("p1")
      assert {_, _} = :sys.get_state(Shell).reset_timer
    end

    # The row may lag: the create asks for itself.
    test "a create asks whether the default is out of usage itself, and never moves a chosen model" do
      :ok = Settings.watch(self())
      claude_checked()
      providers_known()
      put_project("p1")
      create = &NewThread.complete(Map.put(&1, "projectId", "p1"))["modelSelection"]
      assert create.(%{}) == @default

      reading("codex", 100)
      assert row("p1") == %{"newThreadModelSelection" => @default}
      assert create.(%{}) == @fallback
      assert create.(%{"modelSelection" => @default}) == @default

      providers_known()
      reading("codex", 20)
      assert %{"newThreadModelSelection" => @fallback} = row("p1")
      assert create.(%{}) == @default

      # No default set: the row's own default is what falls back, not its fallback.
      put_settings(%{"defaultModelSelection" => nil})
      reading("codex", 100)
      providers_known()
      assert create.(%{}) == @fallback
      reading("codex", 20)
      assert create.(%{}) == @default
    end
  end

  describe "an agent asked on a page" do
    setup %{tmp_dir: dir} do
      start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
      start_supervised!(HalC2.Streams)
      start_supervised!(Shell)
      :ok = Settings.watch(self())
      claude_checked()
      test = self()
      World.put_app_env(:page_agent_launch, &{:ok, send(test, {:launched, &1})})
      Shell.put_row("p1", {"project", %{"id" => "p1", "title" => "p1"}})
      :ok = Shell.sync()
      {:ok, space} = HalC2.Space.create("Research")
      {:ok, page} = HalC2.Space.create_page(space["id"], "Roadmap", nil)

      ask = fn choices ->
        choices = Map.put(choices, "projectId", "p1")
        {:ok, _} = HalC2.Space.PageAgent.ask(space["id"], page["id"], "tidy", choices)
        assert_receive {:launched, input}, 5_000
        {:ok, _} = HalC2.Space.stop_page_agent(space["id"], page["id"])
        input["modelSelection"]
      end

      %{ask: ask}
    end

    test "runs on the MC's default while the project's own model is hidden", %{ask: ask} do
      own = %{"id" => "p1", "title" => "p1", "defaultModelSelection" => @fallback}
      Shell.put_row("p1", {"project", own})
      :ok = Shell.sync()
      assert ask.(%{}) == @fallback

      %{"instanceId" => provider, "model" => model} = @fallback
      put_settings(%{"providerModelPreferences" => %{provider => %{"hiddenModels" => [model]}}})
      assert ask.(%{}) == @default
    end

    test "runs on the fallback in the default's place, but not in a chosen or used model's",
         %{ask: ask} do
      assert ask.(%{}) == @default
      reading("codex", 100)
      assert ask.(%{}) == @fallback
      assert ask.(%{"modelSelection" => @default}) == @default

      # With no default the first provider is what is left, which nobody chose either.
      put_settings(%{"defaultModelSelection" => nil})
      assert ask.(%{}) == @fallback

      # The model the user last worked with there is their choice.
      thread = %{"id" => "t1", "projectId" => "p1", "modelSelection" => @default}
      Shell.put_row("t1", {"thread", thread})
      :ok = Shell.sync()
      assert ask.(%{}) == @default
    end
  end

  # A create reads the provider list itself, whose first read only starts Claude's check.
  defp claude_checked do
    if Enum.any?(
         Settings.providers_for(nil),
         &(&1["instanceId"] == "claudeAgent" and &1["installed"])
       ) do
      :ok
    else
      assert_receive {:hal_c2_providers_changed, _}, 10_000
      claude_checked()
    end
  end

  defp iso(time) do
    {:ok, at, _} = DateTime.from_iso8601(time)
    DateTime.to_iso8601(at)
  end
end
