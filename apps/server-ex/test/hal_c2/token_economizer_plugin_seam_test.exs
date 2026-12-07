# SPDX-License-Identifier: Apache-2.0

for file <-
      ~w(loop_guard_state loop_guard_rules loop_guard_shell_edits loop_guard_turn loop_guard_envelope loop_guard_judge micro_skills_lifecycle micro_skills_observe micro_skills_envfacts micro_skills_distiller micro_skills_history tool_prune_evidence token_economizer),
    do: Code.require_file("../../../../plugins/token-economizer/mc/#{file}.ex", __DIR__)

defmodule HalC2.TokenEconomizerPluginSeamTest do
  @moduledoc """
  What the TokenEconomizer plugin publishes of its micro-skills
  (`plugins/token-economizer/mc`), the plugin process's state driven call by call.
  Not async: each test stands in for the plugin host by registering itself as
  `HalC2.Plugins`, where every concurrent test asking whether a plugin runs
  (`HalC2.PullRequests.host_plugin_on?/1`) would reach it.
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.TokenEconomizer
  alias HalC2Plugins.TokenEconomizer.MicroSkills.EnvFacts

  setup do
    on_exit(fn -> File.rm(TokenEconomizer.micro_skills_path("seam")) end)
  end

  defp observe(state, event) do
    {:reply, :ok, state} = TokenEconomizer.handle_call({:observe, event}, nil, state)
    state
  end

  defp started(thread, extra) do
    Map.merge(
      %{
        "type" => "turn.started",
        "threadId" => thread,
        "runId" => "run-" <> thread,
        "projectId" => "p",
        "provider" => "claudeAgent"
      },
      extra
    )
  end

  defp settings(state, settings) do
    {:reply, :ok, state} = TokenEconomizer.handle_call({:settings, settings}, nil, state)
    state
  end

  @pytest "form_repair:run_tests:pytest"

  # A fact the project has learned: the bare `pytest` is missing here, and
  # `python -m pytest` works.
  defp learned(state) do
    skills =
      EnvFacts.add_candidate(EnvFacts.new(), %{
        id: @pytest,
        family: "form_repair",
        high: false,
        drift: false,
        params: %{
          "intent" => "run_tests",
          "a" => "pytest",
          "b_counts" => %{"python -m pytest" => 3},
          "error_counts" => %{}
        }
      })

    put_in(state.skills["seam"], skills)
  end

  # One turn of `thread` on `instance` that runs the tests the working way,
  # `calls` times.
  defp ran_tests(state, thread, instance, calls \\ 1) do
    run = "run-#{System.unique_integer([:positive])}"
    at = %{"threadId" => thread, "runId" => run}

    ran =
      Map.merge(at, %{
        "type" => "turn.item",
        "itemType" => "command_execution",
        "status" => "completed",
        "input" => "python -m pytest -q",
        "output" => "3 passed in 0.10s"
      })

    state =
      observe(
        state,
        started(thread, %{"runId" => run, "projectId" => "seam", "instanceId" => instance})
      )

    state = Enum.reduce(1..calls, state, fn _, state -> observe(state, ran) end)
    observe(state, Map.merge(at, %{"type" => "turn.finished", "status" => "completed"}))
  end

  test "a project's change publishes that project's entry alone, on its own topic" do
    project = "seam-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(TokenEconomizer.micro_skills_path(project)) end)

    {:ok, state} = TokenEconomizer.init(%{})
    state = state |> settings(%{"microSkills" => "envfacts"}) |> learned()
    state = put_in(state.skills[project], state.skills["seam"])

    # The test stands in for the plugin host, which publishes what it is cast.
    Process.register(self(), HalC2.Plugins)
    topic = "microSkills:#{project}"

    {:reply, {:ok, _view}, _state} =
      TokenEconomizer.handle_call(
        {:micro_skill_drop, %{"projectId" => project, "id" => @pytest}},
        nil,
        state
      )

    assert_receive {:"$gen_cast", {:publish, "token-economizer", ^topic, entry}}
    assert entry["projectId"] == project
    assert entry["dropped"] == [@pytest]
    refute_received {:"$gen_cast", {:publish, "token-economizer", "microSkills", _}}

    # First published since the plugin started, the project is named for a listing.
    assert_receive {:"$gen_cast",
                    {:publish, "token-economizer", "microSkillsProjects",
                     %{"projectId" => ^project, "held" => false}}}
  end

  test "a finished turn reads and publishes its own project alone" do
    other = "seam-other-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(TokenEconomizer.micro_skills_path(other)) end)
    path = TokenEconomizer.micro_skills_path(other)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(Map.put(EnvFacts.dump(EnvFacts.new()), "projectId", other))
    )

    # The test stands in for the plugin host, which publishes what it is cast.
    Process.register(self(), HalC2.Plugins)
    {:ok, state} = TokenEconomizer.init(%{})
    state = state |> settings(%{"microSkills" => "envfacts"}) |> ran_tests("t", "claude-work")

    # No other project's file was listed or read, and no other topic was sent.
    assert state.known_skills == nil
    assert Map.keys(state.skills) == ["seam"]
    assert micro_topics() == ["microSkills:seam"]

    # The whole listing, asked for, still finds the project saved on disk.
    {:reply, {:ok, view}, _state} =
      TokenEconomizer.handle_call({:micro_skills, nil}, nil, state)

    ids = Enum.map(view["projects"], & &1["projectId"])
    assert "seam" in ids and other in ids
  end

  defp micro_topics do
    receive do
      {:"$gen_cast", {:publish, "token-economizer", "microSkills:" <> _ = topic, _}} ->
        [topic | micro_topics()]

      {:"$gen_cast", {:publish, "token-economizer", _topic, _}} ->
        micro_topics()
    after
      0 -> []
    end
  end
end
