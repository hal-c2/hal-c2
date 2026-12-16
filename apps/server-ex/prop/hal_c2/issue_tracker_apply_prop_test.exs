for file <- ~w(triage issue_tracker),
    do: Code.require_file("../../../../plugins/issue-tracker/mc/#{file}.ex", __DIR__)

defmodule HalC2.IssueTrackerApplyPropTest do
  @moduledoc """
  An apply's record in the issue tracker's server (`HalC2Plugins.IssueTracker`)
  under claims, recorded operations, settles and restarts. Every operation the
  apply records is on the run the moment the record returns, so a restart, which
  takes the claim with it, leaves the run proposed with all of them still done;
  and every claim counts, so the apply after a restart knows it is a retry and
  checks GitHub before posting a comment again (#2859). The comment check itself
  is end to end in `features/source-control/issue-tracker.feature`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2Plugins.IssueTracker

  @moduletag timeout: :infinity
  @manifest Path.expand("../../../../plugins/issue-tracker/plugin.json", __DIR__)
            |> File.read!()
            |> JSON.decode!()
  @settings Map.new(@manifest["settings"], &{&1["key"], &1["default"]})
  @tags ["labels:acme/api#7", "comment:acme/api#7", "comment:acme/api#8"]

  property "what an apply recorded survives a restart, and every claim is counted",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("issue_tracker_apply")
            HalC2.Prop.put_env(:bundled_plugins, [])
            HalC2.Prop.put_env(:bundled_packages, [])

            HalC2.Prop.start_services([
              HalC2.Settings,
              HalC2.Plugins,
              %{id: IssueTracker, start: {IssueTracker, :start_link, [@settings]}}
            ])

            {:ok, _} = GenServer.call(IssueTracker, {:started, proposed_run()})
            {history, state, result} = run_commands(__MODULE__, cmds)
            drop_holder()
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  def initial_state, do: %{status: "proposed", done: [], attempts: 0}

  def command(%{status: "applying"}) do
    frequency([
      {4, {:call, __MODULE__, :op_done, [elements(@tags)]}},
      {1, {:call, __MODULE__, :settle, [elements([:applied, :failed])]}},
      {1, {:call, __MODULE__, :claim, []}},
      {2, {:call, __MODULE__, :restart, []}}
    ])
  end

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :claim, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(%{status: status}, {:call, _, name, _}) when name in [:op_done, :settle],
    do: status == "applying"

  def precondition(_state, _call), do: true

  def next_state(%{status: "proposed"} = state, _result, {:call, _, :claim, []}),
    do: %{state | status: "applying", attempts: state.attempts + 1}

  def next_state(state, _result, {:call, _, :op_done, [tag]}),
    do: %{state | done: Enum.uniq(state.done ++ [tag])}

  def next_state(state, _result, {:call, _, :settle, [:applied]}),
    do: %{state | status: "applied"}

  def next_state(state, _result, {:call, _, :settle, [:failed]}),
    do: %{state | status: "proposed"}

  def next_state(%{status: "applying"} = state, _result, {:call, _, :restart, []}),
    do: %{state | status: "proposed"}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :claim, []} = call, {reply, run}) do
    claimed? = match?({:ok, %{"status" => "applying"}}, reply)
    claimed? == (state.status == "proposed") and matches?(next_state(state, nil, call), run)
  end

  def postcondition(state, call, run), do: matches?(next_state(state, nil, call), run)

  defp matches?(model, run) do
    run["status"] == model.status and run["done"] == model.done and
      (run["attempts"] || 0) == model.attempts
  end

  # A holder process claims and keeps the claim, as an apply would, until it
  # settles or is killed.
  def claim do
    test = self()

    holder =
      spawn(fn ->
        send(test, {:claimed, self(), GenServer.call(IssueTracker, {:claim_apply, "run-1"})})

        receive do
          {:settle, message} ->
            send(test, {:settled, self(), GenServer.call(IssueTracker, message)})
        end
      end)

    reply =
      receive do
        {:claimed, ^holder, reply} -> reply
      end

    if match?({:ok, _}, reply), do: Process.put(:holder, holder)
    {reply, read()}
  end

  def op_done(tag) do
    :ok = GenServer.call(IssueTracker, {:op_done, "run-1", tag})
    read()
  end

  def settle(outcome) do
    holder = Process.delete(:holder)

    message =
      if outcome == :applied,
        do: {:applied, "run-1"},
        else: {:apply_failed, "run-1", "GitHub refused."}

    send(holder, {:settle, message})

    receive do
      {:settled, ^holder, _} -> :ok
    end

    read()
  end

  # The MC stopping mid-apply: the server goes, and the apply with it.
  def restart do
    :ok = HalC2.Prop.restart_service(IssueTracker, &drop_holder/0)
    read()
  end

  defp read do
    {:ok, run} = GenServer.call(IssueTracker, {:run, "run-1"})
    run
  end

  defp drop_holder do
    case Process.delete(:holder) do
      nil -> :ok
      holder -> Process.exit(holder, :kill)
    end
  end

  defp proposed_run do
    %{
      "id" => "run-1",
      "action" => "prioritise",
      "repository" => "acme/api",
      "threadId" => "thread-1",
      "status" => "proposed",
      "createdAt" => 1,
      "summary" => "Ranked.",
      "report" => %{"summary" => "Ranked.", "items" => []},
      "done" => [],
      "error" => nil
    }
  end
end
