defmodule HalC2.ProviderUpdateEndsTest do
  # How a provider update ends when nothing ends it well, and that nothing waits for ever
  # on one (`prop/hal_c2/provider_updates_prop_test.exs` has the orders of it all).
  use ExUnit.Case, async: false

  alias HalC2.ProviderUpdates
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  @state {ProviderUpdates, "codex", :state}
  @npm_error "Update command exited with code 1: npm error"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))

    context = context |> World.agents() |> World.providers()
    World.put_app_env(:provider_compatibility, [])
    World.put_app_env(:provider_update_checks, false)
    # What an earlier test was offered would have every update here refused before its npm runs.
    forget()
    latest = {"9.9.9", System.monotonic_time(:millisecond)}
    :persistent_term.put({ProviderUpdates, "codex"}, latest)

    on_exit(&forget/0)

    test = self()
    handler = {__MODULE__, make_ref()}
    events = for event <- [:state, :wait], do: [:hal_c2, :provider_updates, event]

    :ok =
      :telemetry.attach_many(
        handler,
        events,
        fn [_, _, event], _, metadata, _ -> send(test, {event, metadata}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, context: context}
  end

  defp forget do
    for key <- [{ProviderUpdates, "codex"}, @state, {ProviderUpdates, "codex", :offered}],
        do: :persistent_term.erase(key)
  end

  # A global npm install of Codex 0.1.0 whose npm runs `script`.
  defp npm_codex(dir, script) do
    exe = Path.join(dir, "npm/lib/node_modules/@openai/codex/bin/codex")
    npm = Path.join(dir, "npm/bin/npm")
    version = Path.join(dir, "codex.version")
    File.write!(version, "0.1.0")

    for {path, body} <- [
          {exe,
           """
           if [ "$1" = --version ]; then v=$(cat '#{version}') && echo "codex-cli $v"
           else exec python3 -u '#{Path.expand("../support/fake_codex.py", __DIR__)}' "$@"; fi
           """},
          {npm, script}
        ] do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "#!/bin/sh\n" <> body <> "\n")
      File.chmod!(path, 0o755)
    end

    World.put_app_env(:codex_command, [exe])
    version
  end

  defp shown, do: ProviderUpdates.put_state(%{"driver" => "codex"})["updateState"]

  # What a fake CLI wrote to `fifo`, run by a call whose answer comes as `{ref, answer}`: a
  # call that answers first never ran it, and its answer says why.
  defp written(fifo, ref) do
    reader = Task.async(fn -> System.cmd("timeout", ["30", "cat", fifo]) end)
    read = reader.ref

    receive do
      {^read, {text, 0}} ->
        Process.demonitor(read, [:flush])
        text

      {^read, {_, status}} ->
        flunk("reading #{fifo} ended with #{status}; the update is #{inspect(shown())}")

      {^ref, answer} ->
        Task.shutdown(reader, :brutal_kill)
        flunk("answered before anything wrote to #{fifo}: #{inspect(answer)}")
    after
      35_000 -> flunk("nothing read #{fifo}; the update is #{inspect(shown())}")
    end
  end

  test "an update whose process dies ends as failed and lets go what waited for it",
       %{tmp_dir: dir} do
    up = Path.join(dir, "up")
    {_, 0} = System.cmd("mkfifo", [up])
    npm_codex(dir, "echo up > '#{up}'\nexec sleep 60")
    update = Task.async(fn -> ProviderUpdates.update(%{"provider" => "codex"}) end)
    assert written(up, update.ref) == "up\n"
    wait = Task.async(fn -> ProviderUpdates.await("codex") end)
    assert_receive {:wait, %{instance: "codex"}}, 5_000

    Process.exit(:persistent_term.get(@state).owner, :kill)
    assert {:error, %{"reason" => "Update stopped before it finished."}} = Task.await(update)
    assert Task.await(wait) == :ok

    assert %{
             "status" => "failed",
             "message" => "Update stopped before it finished.",
             "startedAt" => <<_::binary>>,
             "finishedAt" => <<_::binary>>
           } = shown()
  end

  test "a start stops waiting five minutes after an update should have been killed" do
    World.put_app_env(:provider_update_minute, 1)
    stuck = spawn_link(fn -> Process.sleep(:infinity) end)
    until = System.monotonic_time(:millisecond) + 35
    :persistent_term.put(@state, %{:owner => stuck, :until => until, "status" => "running"})
    assert ProviderUpdates.await("codex") == :ok
    assert_received {:wait, %{instance: "codex"}}
    assert Process.alive?(stuck)
  end

  test "a refresh keeps a failure until the provider is known to be current",
       %{tmp_dir: dir} do
    version = npm_codex(dir, "echo 'npm error' >&2\nexit 1")
    assert {:error, %{"reason" => @npm_error}} = ProviderUpdates.update(%{"provider" => "codex"})

    refreshed = fn ->
      ProviderUpdates.reread_versions(["codex"])
      ProviderUpdates.retire_ended(["codex"])
      shown()["status"]
    end

    assert refreshed.() == "failed"
    # A CLI that cannot say its version.
    File.rm!(version)
    assert refreshed.() == "failed"
    File.write!(version, "9.9.9")
    # Of another provider it says nothing.
    ProviderUpdates.retire_ended(["claudeAgent"])
    assert shown()["status"] == "failed"
    assert refreshed.() == nil
  end

  # Regression: only the request watched the update's process, so once its client had gone
  # nothing ended the state of one that died.
  test "an update whose process dies after its client went away still ends as failed",
       %{tmp_dir: dir} do
    up = Path.join(dir, "up")
    {_, 0} = System.cmd("mkfifo", [up])
    npm_codex(dir, "echo up > '#{up}'\nexec sleep 60")
    {test, ref} = {self(), make_ref()}
    client = spawn(fn -> send(test, {ref, ProviderUpdates.update(%{"provider" => "codex"})}) end)
    assert written(up, ref) == "up\n"
    gone = Process.monitor(client)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^gone, :process, _, :killed}
    :ok = HalC2.Settings.watch(self())

    Process.exit(:persistent_term.get(@state).owner, :kill)
    assert_receive {:state, %{instance: "codex", status: "failed"}}, 5_000
    assert %{"message" => "Update stopped before it finished."} = shown()
    # Open clients are told.
    assert_receive {:hal_c2_providers_changed, _}, 5_000
    refute ProviderUpdates.running?("codex")
  end

  # An MC that stops leaves its update's process and what watches it no time to say so.
  test "an update the MC stopped in the middle of is failed when it starts again, and not run again",
       %{tmp_dir: dir} do
    [up, runs] = for name <- ~w(up runs), do: Path.join(dir, name)
    {_, 0} = System.cmd("mkfifo", [up])
    npm_codex(dir, "echo run >> '#{runs}'\necho up > '#{up}'\nexec sleep 60")
    update = Task.async(fn -> ProviderUpdates.update(%{"provider" => "codex"}) end)
    assert written(up, update.ref) == "up\n"
    %{"startedAt" => started} = shown()

    # One this MC runs is not taken for one the MC before it left.
    assert ProviderUpdates.start_cut_off() == :ignore
    assert %{"status" => "running"} = shown()

    owner = :persistent_term.get(@state).owner
    {:parent, observer} = Process.info(owner, :parent)

    for pid <- [observer, owner] do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end

    assert {:error, _} = Task.await(update)
    assert shown()["status"] == "running"
    :persistent_term.erase(@state)
    assert ProviderUpdates.start_cut_off() == :ignore

    assert %{
             "status" => "failed",
             "message" => "Update stopped before it finished.",
             "startedAt" => ^started,
             "finishedAt" => <<_::binary>>
           } = shown()

    refute ProviderUpdates.running?("codex")
    assert File.read!(runs) == "run\n"

    # It is said once: the MC after that knows of no update.
    :persistent_term.erase(@state)
    ProviderUpdates.start_cut_off()
    assert shown() == nil
  end

  test "an update that ended is not taken for a cut off one, nor is a file that names none",
       %{tmp_dir: dir} do
    npm_codex(dir, "echo 'npm error' >&2\nexit 1")
    assert {:error, %{"reason" => @npm_error}} = ProviderUpdates.update(%{"provider" => "codex"})
    :persistent_term.erase(@state)
    kept = Path.join(HalC2.Paths.state_dir(), "provider-updates")
    File.write!(Path.join(kept, "half-written.json"), "{")
    ProviderUpdates.start_cut_off()
    assert shown() == nil
    assert File.ls!(kept) == []
  end

  # Regression: the refresh looked at the state's status again, not at whose it was.
  test "a refresh keeps how an update ended that ran while it read the providers",
       %{tmp_dir: dir} do
    version = npm_codex(dir, "echo 'npm error' >&2\nexit 1")
    [asked, answer, held] = for name <- ~w(asked answer held), do: Path.join(dir, name)
    {_, 0} = System.cmd("mkfifo", [asked, answer])
    [exe] = Application.get_env(:hal_c2, :codex_command)

    # The one read that finds `held` waits to be told the version it answers.
    File.write!(exe, """
    #!/bin/sh
    if rm '#{held}' 2>/dev/null; then echo asked > '#{asked}'; read v < '#{answer}'
    else v=$(cat '#{version}'); fi
    echo "codex-cli $v"
    """)

    assert {:error, %{"reason" => @npm_error}} = ProviderUpdates.update(%{"provider" => "codex"})
    first = :persistent_term.get(@state)
    ProviderUpdates.reread_versions(["codex"])
    File.write!(held, "")
    refresh = Task.async(fn -> ProviderUpdates.retire_ended(["codex"]) end)
    assert written(asked, refresh.ref) == "asked\n"

    assert {:error, %{"reason" => @npm_error}} = ProviderUpdates.update(%{"provider" => "codex"})
    second = :persistent_term.get(@state)
    assert second != first
    {_, 0} = System.cmd("timeout", ["30", "sh", "-c", "echo 9.9.9 > '#{answer}'"])
    assert Task.await(refresh) == :ok
    assert :persistent_term.get(@state, nil) == second
  end

  # Regression: it read only the built-in Codex, Claude's and the ACP agents' instances.
  test "refreshing every provider reads an added Codex too and drops its old notice",
       %{tmp_dir: dir, context: context} do
    npm_codex(dir, "exit 1")
    work = Path.join(dir, "codex-work")
    version = Path.join(dir, "work.version")
    File.write!(version, "0.1.0")
    File.write!(work, "#!/bin/sh\necho \"codex-cli $(cat '#{version}')\"\n")
    File.chmod!(work, 0o755)

    World.update_settings(context, %{
      "providerInstances" => %{
        "work" => %{"driver" => "codex", "config" => %{"binaryPath" => work}}
      }
    })

    state = {ProviderUpdates, "work", :state}
    on_exit(fn -> :persistent_term.erase(state) end)
    :persistent_term.put(state, %{"status" => "failed", "message" => "npm error"})
    entry = fn -> Enum.find(HalC2.Environment.providers(), &(&1["instanceId"] == "work")) end
    assert %{"version" => "0.1.0", "updateState" => %{"status" => "failed"}} = entry.()

    File.write!(version, "9.9.9")
    {:ok, _} = HalC2.Environment.refresh_providers(%{})
    assert %{"version" => "9.9.9"} = refreshed = entry.()
    refute Map.has_key?(refreshed, "updateState")
  end

  test "an update has every account on the new CLI read its models, and only those",
       %{tmp_dir: dir, context: context} do
    updated = fake_npm_update(dir)
    other = Path.join(dir, "codex-other")
    File.cp!(hd(Application.get_env(:hal_c2, :codex_command)), other)

    World.update_settings(context, %{
      "providerInstances" => %{
        "work" => %{"driver" => "codex", "config" => %{"homePath" => Path.join(dir, "work")}},
        "off" => %{"driver" => "codex", "enabled" => false},
        "other" => %{"driver" => "codex", "config" => %{"binaryPath" => other}}
      }
    })

    assert {:ok, _} = ProviderUpdates.update(%{"provider" => "codex"})
    assert %{"status" => "succeeded"} = shown()
    assert File.read!(updated) == "9.9.9"
    for id <- ["codex", "work"], do: assert(HalC2.Codex.Provider.models_read?(id))
    for id <- ["off", "other"], do: refute(HalC2.Codex.Provider.models_read?(id))
  end

  test "an update whose new CLI does not list its models is not reported as done",
       %{tmp_dir: dir} do
    fake_npm_update(dir)
    World.put_os_env("FAKE_CODEX_PROBE_ERROR", "broken")
    assert {:ok, _} = ProviderUpdates.update(%{"provider" => "codex"})
    assert %{"status" => "unchanged", "message" => message} = shown()
    assert message =~ "could not verify the new version"
  end

  defp fake_npm_update(dir) do
    version = Path.join(dir, "codex.version")
    npm_codex(dir, "printf 9.9.9 > '#{version}'")
    HalC2.Test.Mc.World.reset_provider_caches()
    version
  end
end
