defmodule HalC2.TrustLookupTest do
  # Regression (#1965): a workspace-trust lookup that fails mid-session is no change
  # of trust. A live session keeps the trust it launched with instead of starting
  # again without its repository configuration, and again with it once the store
  # reads; a session that starts while trust cannot be read still starts untrusted.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop", %{"trusted" => true})
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    {:ok, context: context}
  end

  test "a live trusted Claude session keeps running when its trust cannot be read", %{
    context: context
  } do
    context = World.run_turns(context, @thread, "claudeAgent", ["hello"])
    assert [first] = launches(context)
    refute deferred?(first)

    unreadable()
    context |> another_turn("again") |> another_turn("and again")

    assert [^first] = launches(context)
  end

  test "a Claude session that starts while trust cannot be read starts untrusted", %{
    context: context
  } do
    unreadable()
    context = World.run_turns(context, @thread, "claudeAgent", ["hello"])
    assert [argv] = launches(context)
    assert deferred?(argv)
  end

  defp another_turn(context, text) do
    count = length(World.runs(context, @thread))
    context = World.post_message(context, @thread, text)

    World.await_value(context, @thread, fn state ->
      length(HalC2.StreamState.list(state, "run")) > count
    end)

    World.await_idle(context, @thread)
    context
  end

  # Trust is read from a store that is not running (`HalC2.Projects.trust/1`).
  defp unreadable, do: World.put_app_env(:trust_store, :"unreadable-trust-store")

  defp launches(context),
    do: for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)

  defp deferred?(argv),
    do: ["--setting-sources", "user"] in Enum.chunk_every(argv, 2, 1, :discard)
end
