defmodule HalC2.ModelManifestPropTest do
  @moduledoc """
  Which model manifest is in use (`HalC2.ModelManifest`), over any order of manifests
  published (older, newer, edited, not usable), model pickers opened (alone or several
  at once), refreshes by hand, the MC's own coming round, time that passes or is set back, update checks turned off
  and on, and restarts of the MC:

  - an opened picker fetches unless a fetch was tried within five minutes, whatever that
    one found; a refresh by hand always fetches; with update checks off none does;
  - the MC's own fetches unless a download came within the hour, a restart in between or
    not, or a fetch was tried within five minutes;
  - an older manifest than the one in use never replaces it, nor does an unusable one,
    and a restart changes nothing of what is in use;
  - exactly one of the checks that ran is told of a change, and what is to happen before
    it happens once, while the old manifest is still the one in use.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ModelManifest

  @moduletag timeout: :infinity
  @start 1_800_000_000_000
  @five_minutes 300_000
  @hour 3_600_000

  property "the newest usable manifest is fetched, as often as who asks may",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              if result != :ok,
                do: IO.puts(HalC2.Prop.report(cmds, history, state, result))

              result == :ok
            after
              ModelManifest.forget()
              HalC2.Prop.stop_services()
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("model-manifest")
    HalC2.Prop.put_env(:model_manifest_url, Path.join(home, "published.json"))
    HalC2.Prop.put_env(:model_manifest_bundled, manifest({0, "a"}))
    HalC2.Prop.put_env(:model_manifest_now_ms, @start)
    ModelManifest.forget()
    HalC2.Prop.start_services([HalC2.Settings])
  end

  # A manifest is `{edited, variant}`: when, in days around the bundled one, and what it
  # says. `published` is nil while there is none that can be used. `fetched` is when a
  # download last came, and `kept` when the copy on disk did, which a restart reads.
  def initial_state,
    do: %{
      now: @start,
      tried: nil,
      fetched: nil,
      kept: nil,
      used: {0, "a"},
      published: nil,
      on: true
    }

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :publish, [published()]}},
      {5, {:call, __MODULE__, :open_pickers, [integer(1, 3)]}},
      {5, {:call, __MODULE__, :come_round, [integer(1, 3)]}},
      {2, {:call, __MODULE__, :refresh, []}},
      {4, {:call, __MODULE__, :pass, [passed()]}},
      {1, {:call, __MODULE__, :update_checks, [boolean()]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp published, do: oneof([nil, {integer(-1, 4), elements(["a", "b"])}])

  # Seconds short of five minutes or an hour, just as long, and a clock set back.
  defp passed do
    elements([
      1_000,
      120_000,
      @five_minutes - 1,
      @five_minutes,
      @hour - @five_minutes,
      @hour - 1,
      @hour,
      -600_000
    ])
  end

  # --- commands ---------------------------------------------------------------------------

  def publish(nil), do: File.write!(url(), ~s({"version": 2}))
  def publish(made), do: File.write!(url(), JSON.encode!(manifest(made)))

  def open_pickers(count), do: at_once(count, &ModelManifest.check/1)
  def come_round(count), do: at_once(count, &ModelManifest.keep/1)

  defp at_once(count, ask) do
    parent = self()

    results =
      1..count
      |> Enum.map(fn _ -> Task.async(fn -> ask.(before(parent)) end) end)
      |> Task.await_many(10_000)

    {Enum.count(results, &(&1 == :changed)), befores([]), used()}
  end

  def refresh do
    manifest = ModelManifest.refresh(before(self()))
    {manifest == ModelManifest.current(), befores([]), used()}
  end

  def pass(ms) do
    Application.put_env(:hal_c2, :model_manifest_now_ms, now() + ms)
  end

  def update_checks(on) do
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "enableProviderUpdateChecks", on))
    used()
  end

  def restart do
    ModelManifest.forget()
    used()
  end

  # --- the model --------------------------------------------------------------------------

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :publish, [made]}), do: %{state | published: made}
  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :update_checks, [on]}), do: %{state | on: on}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | tried: nil, fetched: state.kept}

  def next_state(state, _result, {:call, _, :open_pickers, _}),
    do: if(due?(state), do: fetched(state), else: state)

  def next_state(state, _result, {:call, _, :come_round, _}),
    do: if(within?(state, :fetched, @hour) or not due?(state), do: state, else: fetched(state))

  def next_state(state, _result, {:call, _, :refresh, []}), do: fetched(state)

  def postcondition(state, {:call, _, name, _} = call, {changed, befores, used})
      when name in [:open_pickers, :come_round] do
    next = next_state(state, nil, call)
    told = if next.used == state.used, do: 0, else: 1
    changed == told and befores == List.duplicate(state.used, told) and used == next.used
  end

  def postcondition(state, {:call, _, :refresh, []} = call, {answered?, befores, used}) do
    next = next_state(state, nil, call)
    told = if next.used == state.used, do: 0, else: 1
    answered? and befores == List.duplicate(state.used, told) and used == next.used
  end

  def postcondition(state, {:call, _, name, _}, used) when name in [:update_checks, :restart],
    do: used == state.used

  def postcondition(_state, _call, _result), do: true

  defp due?(state), do: not within?(state, :tried, @five_minutes)

  defp within?(%{now: now} = state, key, ms),
    do: state[key] != nil and now >= state[key] and now - state[key] < ms

  defp fetched(%{on: false} = state), do: state

  defp fetched(state) do
    state = %{state | tried: state.now}

    case state.published do
      nil ->
        state

      {edited, _} = made when edited >= 0 and edited >= elem(state.used, 0) ->
        %{state | used: made, fetched: state.now, kept: state.now}

      # Older than the one in use, which stays, now known to have been compared with it.
      _older ->
        %{state | fetched: state.now, kept: state.now}
    end
  end

  # --- what the MC is given -----------------------------------------------------------------

  defp url, do: Application.get_env(:hal_c2, :model_manifest_url)
  defp now, do: Application.get_env(:hal_c2, :model_manifest_now_ms)

  defp manifest({edited, variant}) do
    at = ~U[2030-01-02 00:00:00Z] |> DateTime.add(edited, :day) |> DateTime.to_iso8601()
    %{"version" => 1, "updatedAt" => at, "currentModels" => %{"codex" => [variant]}}
  end

  # The manifest in use, as the model names it.
  defp used do
    %{"updatedAt" => at, "currentModels" => %{"codex" => [variant]}} = ModelManifest.current()
    {:ok, time, 0} = DateTime.from_iso8601(at)
    {DateTime.diff(time, ~U[2030-01-02 00:00:00Z], :day), variant}
  end

  defp before(parent), do: fn -> send(parent, {:before, used()}) end

  defp befores(seen) do
    receive do
      {:before, used} -> befores([used | seen])
    after
      0 -> seen
    end
  end
end
