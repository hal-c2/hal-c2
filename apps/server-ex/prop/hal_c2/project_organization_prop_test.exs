defmodule HalC2.ProjectOrganizationPropTest do
  @moduledoc """
  A project's pin and archive (`HalC2.Projects`) as clients set them, in any order and
  two at once: pinning, archiving and their opposites, an older client's update that
  names neither, the folder added again by a client and by an import, a delete, and a
  stream restart. The folder has at most one live project. Each update changes what it
  names and nothing else, a client adding the folder of an archived project unarchives
  it and is told whose folder it is, an import leaves the archive standing, a repeated
  pin or archive keeps its time, and the sidebar row says what the project does.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Projects, Streams}

  @moduletag timeout: :infinity

  property "pins and archives follow every change, and only the changes that name them",
    numtests: HalC2.Prop.numtests(150),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project_organization")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell
            ])

            Process.put(:root, Path.join(home, "checkout"))
            File.mkdir_p!(root())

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

  # `live` is the folder's project (`id`, `title`, `pinned`, `archived`) or nil; `next`
  # numbers the ids clients name.
  def initial_state, do: %{live: nil, next: 1}

  def command(%{live: nil} = state),
    do: {:call, __MODULE__, :add, [id(state), boolean()]}

  def command(%{live: %{id: live}} = state) do
    frequency([
      {8, {:call, __MODULE__, :update, [live, change()]}},
      {3, {:call, __MODULE__, :both, [live, pin(), oneof([archive(), title()])]}},
      {2, {:call, __MODULE__, :add_during, [live, id(state), pin()]}},
      {4, {:call, __MODULE__, :add, [id(state), boolean()]}},
      {1, {:call, __MODULE__, :delete, [live]}},
      {1, {:call, __MODULE__, :restart, [live]}}
    ])
  end

  defp id(state), do: "p#{state.next}"
  defp pin, do: let(on <- boolean(), do: %{"pinned" => on})
  defp archive, do: let(on <- boolean(), do: %{"archived" => on})
  defp title, do: let(title <- oneof(["Shop", "Web"]), do: %{"title" => title})

  defp change do
    oneof([
      pin(),
      archive(),
      title(),
      let({pin, archive} <- {pin(), archive()}, do: Map.merge(pin, archive)),
      # Neither is a pin's or an archive's value: both stay as they are.
      %{"pinned" => nil, "archived" => nil}
    ])
  end

  # While shrinking, a call made for a project that is gone (or for none) falls away.
  def precondition(%{live: live}, {:call, _, :add, [id, _]}), do: live == nil or live.id != id
  def precondition(%{live: nil}, _call), do: false
  def precondition(%{live: live}, {:call, _, _, [id | _]}), do: live.id == id

  def next_state(state, _, {:call, _, :add, [id, imported]}),
    do: added(%{state | next: state.next + 1}, id, imported)

  def next_state(state, _, {:call, _, :add_during, [_, id, change]}),
    do: %{state | next: state.next + 1} |> added(id, false) |> changed(change)

  def next_state(state, _, {:call, _, :update, [_, change]}), do: changed(state, change)

  def next_state(state, _, {:call, _, :both, [_, one, other]}),
    do: state |> changed(one) |> changed(other)

  def next_state(state, _, {:call, _, :delete, _}), do: %{state | live: nil}
  def next_state(state, _, {:call, _, :restart, _}), do: state

  defp added(%{live: nil} = state, id, _imported),
    do: %{state | live: %{id: id, title: "checkout", pinned: false, archived: false}}

  defp added(state, _id, true), do: state
  defp added(state, _id, false), do: put_in(state.live.archived, false)

  defp changed(state, change) do
    live =
      for {field, key} <- [title: "title", pinned: "pinned", archived: "archived"],
          change[key] != nil,
          into: state.live,
          do: {field, change[key]}

    %{state | live: live}
  end

  def postcondition(state, call, {reply, before, now}) do
    %{live: expected} = next_state(state, nil, call)

    answered?(state, call, reply) and shown(now) == expected and
      kept?(before, now, "pinnedAt") and kept?(before, now, "archivedAt")
  end

  defp answered?(%{live: %{id: owner}}, {:call, _, :add, _}, reply), do: owned?(reply, owner)

  defp answered?(%{live: %{id: owner}}, {:call, _, :add_during, _}, {reply, {:ok, _}}),
    do: owned?(reply, owner)

  defp answered?(_state, {:call, _, :both, _}, replies),
    do: match?({{:ok, _}, {:ok, _}}, replies)

  defp answered?(_state, {:call, _, :restart, _}, reply), do: reply == :ok
  defp answered?(_state, _call, reply), do: match?({:ok, _}, reply)

  defp owned?({:error, %{"_tag" => "WorkspaceInUse", "projectId" => id}}, owner), do: id == owner
  defp owned?({:error, message}, owner), do: is_binary(message) and message =~ owner
  defp owned?(_reply, _owner), do: false

  # On before and after the call: still the time it was first asked for.
  defp kept?(%{"id" => id} = before, %{"id" => id} = now, field),
    do: before[field] == nil or now[field] == nil or before[field] == now[field]

  defp kept?(_before, _now, _field), do: true

  defp shown(nil), do: nil

  defp shown(project) do
    %{
      id: project["id"],
      title: project["title"],
      pinned: is_binary(project["pinnedAt"]),
      archived: is_binary(project["archivedAt"])
    }
  end

  def add(id, imported) do
    observed(id, fn ->
      if imported,
        do: Projects.mutate(create(id), imported: true),
        else: Projects.mutate_for_client(create(id))
    end)
  end

  def update(id, change), do: observed(id, fn -> Projects.mutate_for_client(edit(id, change)) end)

  # Two clients at once.
  def both(id, one, other), do: at_once(id, edit(id, one), edit(id, other))
  def add_during(live, id, change), do: at_once(live, create(id), edit(live, change))

  def delete(id) do
    observed(id, fn -> Projects.mutate(%{"type" => "project.delete", "projectId" => id}) end)
  end

  def restart(id), do: observed(id, fn -> HalC2.Prop.restart_service(Streams) end)

  defp at_once(id, one, other) do
    observed(id, fn ->
      [one, other]
      |> Enum.map(&Task.async(fn -> Projects.mutate_for_client(&1) end))
      |> Task.await_many(:infinity)
      |> List.to_tuple()
    end)
  end

  # The call's reply, and the folder's project before and after it as stored; a sidebar
  # row that says otherwise is an error of its own.
  defp observed(id, call) do
    before = stored()
    reply = call.()
    now = stored()
    id = if now, do: now["id"], else: id
    Streams.flush_shell(id)

    row =
      case HalC2.Shell.row(node(), id) do
        {"project", %{"deletedAt" => at}} when is_binary(at) -> nil
        {"project", row} -> row
        nil -> nil
      end

    fields = ~w(id title pinnedAt archivedAt)

    if (row && Map.take(row, fields)) == (now && Map.take(now, fields)),
      do: {reply, before, now},
      else: {{:row_differs, row}, before, now}
  end

  defp stored do
    case Projects.stored() do
      [] -> nil
      [project] -> project
    end
  end

  defp create(id), do: %{"type" => "project.create", "projectId" => id, "workspaceRoot" => root()}

  defp edit(id, change),
    do: Map.merge(change, %{"type" => "project.update", "projectId" => id})

  defp root, do: Process.get(:root)
end
