defmodule HalC2.ClaudeLaunchWordsTest do
  # Upstream #25204: what follows a lone `--` in Claude's launch arguments is plain words,
  # so nothing there is read as a setting, by HAL-C2 no more than by Claude Code.
  use ExUnit.Case, async: false

  alias HalC2.Claude.Provider
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  test "the words after a lone -- are the plain ones" do
    assert Provider.split_words(~w(--effort low -- --effort high -- x)) ==
             {~w(--effort low), ~w(-- --effort high -- x)}

    assert Provider.split_words(~w(--effort low)) == {~w(--effort low), []}
    assert Provider.add_dirs(~w(--add-dir a -- --add-dir b)) == ["a"]
    assert Provider.add_dirs(~w(--add-dir a b -- c)) == ["a", "b"]
  end

  test "HAL-C2 takes no setting from the words after a lone --", %{tmp_dir: dir} do
    words = ~w(--permission-mode dontAsk --settings {"model":"other"}
      --append-system-prompt shout --thinking-display omitted)

    text = "--append-system-prompt whisper -- " <> Enum.map_join(words, " ", &"'#{&1}'")

    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.update_settings(%{"providers" => %{"claudeAgent" => %{"launchArgs" => text}}})

    World.reset_provider_caches()

    context =
      World.launch_on(context, "Build", "claudeAgent", "hello", %{
        "runtimeMode" => "approval-required"
      })

    World.await_runs(context, "Build", ["completed"])

    argv = List.last(for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)
    {options, given} = Enum.split_while(argv, &(&1 != "--"))
    assert given == ["--" | words]

    assert value(options, "--permission-mode") == "default"
    assert value(options, "--thinking-display") == "summarized"
    refute value(options, "--settings") =~ "other"
    assert value(options, "--append-system-prompt") =~ "whisper"
    refute value(options, "--append-system-prompt") =~ "shout"
  end

  defp value(argv, flag) do
    assert [value] = for([^flag, value] <- Enum.chunk_every(argv, 2, 1), do: value)
    value
  end
end
