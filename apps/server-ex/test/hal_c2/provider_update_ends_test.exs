defmodule HalC2.ProviderUpdateEndsTest do
  # How a provider update ends when nothing ends it well, and that nothing waits for ever
  # on one (`prop/hal_c2/provider_updates_prop_test.exs` has the orders of it all).
  use ExUnit.Case, async: false

  alias HalC2.ProviderUpdates
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  @state {ProviderUpdates, "codex", :state}

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))

    context = context |> World.agents() |> World.providers()
    World.put_app_env(:provider_compatibility, [])
    World.put_app_env(:provider_update_checks, false)
    latest = {"9.9.9", System.monotonic_time(:millisecond)}
    :persistent_term.put({ProviderUpdates, "codex"}, latest)

    on_exit(fn ->
      for key <- [{ProviderUpdates, "codex"}, @state, {ProviderUpdates, "codex", :offered}],
          do: :persistent_term.erase(key)
    end)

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

  # A global npm install of Codex 0.1.0 whose npm runs `script`.
  defp npm_codex(dir, script) do
    exe = Path.join(dir, "npm/lib/node_modules/@openai/codex/bin/codex")
    npm = Path.join(dir, "npm/bin/npm")
    version = Path.join(dir, "codex.version")
    File.write!(version, "0.1.0")

    for {path, body} <- [
          {exe, "[ \"$1\" = --version ] && v=$(cat '#{version}') && echo \"codex-cli $v\""},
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

  test "an update whose process dies ends as failed and lets go what waited for it",
       %{tmp_dir: dir} do
    up = Path.join(dir, "up")
    {_, 0} = System.cmd("mkfifo", [up])
    npm_codex(dir, "echo up > '#{up}'\nexec sleep 60")
    update = Task.async(fn -> ProviderUpdates.update(%{"provider" => "codex"}) end)
    assert {"up\n", 0} = System.cmd("timeout", ["30", "cat", up])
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
    :persistent_term.put(@state, %{:owner => stuck, "status" => "running"})
    assert ProviderUpdates.await("codex") == :ok
    assert_received {:wait, %{instance: "codex"}}
    assert Process.alive?(stuck)
  end

  test "a refresh keeps a failure until the provider is known to be current",
       %{tmp_dir: dir} do
    version = npm_codex(dir, "echo 'npm error' >&2\nexit 1")
    assert {:error, _} = ProviderUpdates.update(%{"provider" => "codex"})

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
end
