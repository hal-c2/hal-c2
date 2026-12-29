defmodule HalC2.AntigravitySessionFilesPropTest do
  @moduledoc """
  The folders Antigravity's runtimes unpack into (`HalC2.Acp.Antigravity.SessionFiles`).
  Whatever starts, ends and sweeps come in between, and starts beside a sweep, a folder a
  runtime holds, started here or taken over from an earlier MC (`keep/1`), stays until it is
  released, and a sweep leaves none that nobody holds. Every process has a folder of its own,
  so a folder has one holder: an MC takes a program an earlier one left over once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.Antigravity.SessionFiles

  @moduletag timeout: :infinity
  @profiles ["one", "two"]

  property "a sweep takes every folder no runtime holds, and never one that is held",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            HalC2.Prop.scratch_home("antigravity-session-files")
            HalC2.Prop.start_services([SessionFiles])

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)
              if result != :ok, do: IO.puts(HalC2.Prop.report(cmds, history, state, result))
              result == :ok
            after
              HalC2.Prop.stop_services()
            end
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # `held` is each start's folders; `taken` the folders taken over and not released yet, by
  # profile and name, with the start that holds each; `left` the profiles with folders of a
  # killed MC, by the name each has there.
  def initial_state, do: %{held: [], taken: %{}, left: []}

  def command(state) do
    profile = elements(@profiles)

    frequency(
      [
        {4, {:call, __MODULE__, :start, [profile]}},
        {3, {:call, __MODULE__, :leave, [profile, integer(1, 3)]}},
        {2, {:call, __MODULE__, :take_over, [profile, integer(4, 6)]}},
        {3, {:call, __MODULE__, :sweep, [profile, integer(0, 8)]}}
      ] ++
        if(state.held == [],
          do: [],
          else: [{3, {:call, __MODULE__, :release, [elements(state.held)]}}]
        )
    )
  end

  def precondition(state, {:call, _, :release, [held]}), do: held in state.held

  def precondition(state, {:call, _, :take_over, [profile, n]}),
    do: not is_map_key(state.taken, {profile, n})

  def precondition(_state, _call), do: true

  # A start sweeps its own profile first; the MC's start every profile.
  def next_state(state, result, {:call, _, :start, [profile]}),
    do: %{state | held: [result | state.held], left: gone(state, profile)}

  def next_state(state, _result, {:call, _, :leave, [profile, n]}),
    do: %{state | left: Enum.uniq([{profile, n} | state.left])}

  def next_state(state, result, {:call, _, :take_over, [profile, n]}),
    do: %{
      state
      | held: [result | state.held],
        taken: Map.put(state.taken, {profile, n}, result)
    }

  def next_state(state, result, {:call, _, :sweep, [_profile, _starts]}),
    do: %{state | held: [result | state.held], left: []}

  def next_state(state, _result, {:call, _, :release, [held]}),
    do: %{
      state
      | held: List.delete(state.held, held),
        taken: Map.reject(state.taken, fn {_folder, holder} -> holder == held end)
    }

  defp gone(state, profile), do: Enum.reject(state.left, &match?({^profile, _}, &1))

  def postcondition(state, call, result) do
    next = next_state(state, result, call)
    held = List.flatten(next.held)
    left = for {profile, n} <- next.left, do: folder(profile, n)
    Enum.sort(held ++ left) == Enum.sort(on_disk()) and Enum.uniq(held) == held
  end

  # --- commands: a start answers the folders it holds ----------------------------------

  def start(profile), do: [launch(profile)]

  # Folders of a killed MC's runtimes, which no one holds.
  def leave(profile, n), do: File.mkdir_p!(folder(profile, n))

  def take_over(profile, n) do
    File.mkdir_p!(folder(profile, n))
    SessionFiles.keep(folder(profile, n))
    [folder(profile, n)]
  end

  # The MC's sweep with `starts` runtimes starting beside it.
  def sweep(profile, starts) do
    launches = for _ <- 1..starts//1, do: Task.async(fn -> launch(profile) end)
    :ok = SessionFiles.sweep_leftovers()
    Task.await_many(launches, 30_000)
  end

  def release(dirs), do: Enum.each(dirs, &SessionFiles.release/1)

  defp launch(profile) do
    {:ok, dir} = SessionFiles.runtime_dir(home(profile))
    dir
  end

  defp folder(profile, n), do: Path.join(SessionFiles.temp_dir(home(profile)), "run-#{n}")
  defp home(profile), do: Path.join([HalC2.Paths.data_dir(), "providers/antigravity", profile])

  defp on_disk,
    do: Enum.flat_map(@profiles, &Path.wildcard(SessionFiles.temp_dir(home(&1)) <> "/run-*"))
end
