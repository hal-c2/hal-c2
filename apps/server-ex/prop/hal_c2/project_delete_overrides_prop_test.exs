defmodule HalC2.ProjectDeleteOverridesPropTest do
  @moduledoc """
  Deleting a project and its `projectSettingsOverrides` entry (`HalC2.Projects`
  over `HalC2.Settings`): two projects and one id that never was a project have
  overrides written for them (as a delete that stopped after tombstoning would
  leave one behind), are updated and are deleted, in any order.

  A sweep as the MC starts (`HalC2.Projects.drop_deleted_overrides/0`, for a
  project removed with the MC stopped, whose delete had no Settings to drop its
  entry) drops the entries of every deleted project and no others.

  The invariant is that a deleted project keeps nothing of its overrides but a
  worktree cleanup rule after any delete of it: the delete that tombstones it
  drops the rest, and a repeated
  delete, though refused as unknown, drops a leftover. An update of a
  deleted project is refused too and drops nothing, and deleting an id that
  never was a project drops nothing either. Restarts of `HalC2.Settings` and
  `HalC2.Streams` between steps change none of that: the overrides and the
  tombstones are read back from disk.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @projects ~w(p1 p2)
  @ids @projects ++ ["nowhere"]

  property "a deleted project keeps only its cleanup rule after any delete of it",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project_delete_overrides")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Settings,
              HalC2.Streams,
              HalC2.Shell
            ])

            for id <- @projects do
              root = Path.join(home, "work-" <> id)
              File.mkdir_p!(root)

              {:ok, _} =
                HalC2.Projects.mutate(%{
                  "type" => "project.create",
                  "projectId" => id,
                  "workspaceRoot" => root
                })
            end

            {history, state, result} = run_commands(__MODULE__, cmds)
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

  # --- model ------------------------------------------------------------------

  # live and deleted: of the projects the case created; overrides: the
  # `projectSettingsOverrides` entries by id.
  def initial_state,
    do: %{live: MapSet.new(@projects), deleted: MapSet.new(), overrides: %{}}

  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :put_override, [oneof(@ids), boolean()]}},
      {4, {:call, __MODULE__, :delete_project, [oneof(@ids)]}},
      {2, {:call, __MODULE__, :update_project, [oneof(@ids)]}},
      {2, {:call, __MODULE__, :read_override, [oneof(@ids)]}},
      {1, {:call, __MODULE__, :sweep, []}},
      {1, {:call, __MODULE__, :restart, [oneof([HalC2.Settings, HalC2.Streams])]}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put_override, [id, cleanup?]}),
    do: put_in(state.overrides[id], entry(cleanup?))

  def next_state(state, _result, {:call, _, :delete_project, [id]}) do
    cond do
      MapSet.member?(state.live, id) ->
        %{
          state
          | live: MapSet.delete(state.live, id),
            deleted: MapSet.put(state.deleted, id),
            overrides: retired(state.overrides, [id])
        }

      MapSet.member?(state.deleted, id) ->
        %{state | overrides: retired(state.overrides, [id])}

      true ->
        state
    end
  end

  def next_state(state, _result, {:call, _, :sweep, []}),
    do: %{state | overrides: retired(state.overrides, state.deleted)}

  def next_state(state, _result, _call), do: state

  def postcondition(_state, {:call, _, :put_override, [_id, cleanup?]}, kept),
    do: kept == entry(cleanup?)

  def postcondition(state, {:call, _, :sweep, []}, overrides),
    do: overrides == retired(state.overrides, state.deleted)

  def postcondition(_state, {:call, _, :restart, [_service]}, result), do: result == :ok

  def postcondition(state, {:call, _, :read_override, [id]}, kept),
    do: kept == state.overrides[id]

  def postcondition(state, {:call, _, :update_project, [id]}, {reply, kept}) do
    refused? = not MapSet.member?(state.live, id)

    reply_ok? =
      if refused?,
        do: reply == {:error, "unknown project #{id}"},
        else: match?({:ok, _}, reply)

    reply_ok? and kept == state.overrides[id]
  end

  def postcondition(state, {:call, _, :delete_project, [id]}, {reply, kept}) do
    left = retired(state.overrides, [id])[id]

    cond do
      MapSet.member?(state.live, id) ->
        match?({:ok, %{"deletedAt" => at}} when is_binary(at), reply) and kept == left

      MapSet.member?(state.deleted, id) ->
        reply == {:error, "unknown project #{id}"} and kept == left

      true ->
        reply == {:error, "unknown project #{id}"} and kept == state.overrides[id]
    end
  end

  defp entry(false), do: %{"defaultAutoPull" => true}
  defp entry(true), do: Map.put(entry(false), "worktreeCleanup", %{"mode" => "off"})

  defp retired(overrides, ids) do
    Enum.reduce(ids, overrides, fn id, acc ->
      case acc[id] do
        %{"worktreeCleanup" => rule} -> Map.put(acc, id, %{"worktreeCleanup" => rule})
        _ -> Map.delete(acc, id)
      end
    end)
  end

  # --- the real thing -----------------------------------------------------------

  def put_override(id, cleanup?) do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        overrides = settings["projectSettingsOverrides"] || %{}
        Map.put(settings, "projectSettingsOverrides", Map.put(overrides, id, entry(cleanup?)))
      end)

    read_override(id)
  end

  def delete_project(id) do
    reply = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => id})
    {reply, read_override(id)}
  end

  def update_project(id) do
    reply =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "title" => "Title #{id}"
      })

    {reply, read_override(id)}
  end

  def sweep do
    :ok = HalC2.Projects.drop_deleted_overrides()
    for id <- @ids, kept = read_override(id), into: %{}, do: {id, kept}
  end

  # A restart keeps the model: what the service had stored must come back.
  def restart(service), do: HalC2.Prop.restart_service(service)

  def read_override(id), do: (HalC2.Settings.settings()["projectSettingsOverrides"] || %{})[id]
end
