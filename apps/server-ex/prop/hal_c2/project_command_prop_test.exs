defmodule HalC2.ProjectCommandPropTest do
  @moduledoc """
  The project commands of the command line (`HalC2.ProjectCommand`) over the project
  streams: three folders are added, renamed, removed and listed, each named by its
  project's id or by its folder in any spelling (`~`, relative, a trailing slash),
  with folders deleted from disk, the streams restarted, and the MC stopped (the
  command then writes the store itself) and started again, in any order.

  The invariants: a folder holds at most one live project, so an add of one that has
  a project is refused; a project is found by its id or its folder whether or not the
  folder still exists; a rename to its own title changes nothing; and the list is
  always exactly the live projects with their titles, whether they were changed by a
  running MC or in a stopped one's store.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  setup do
    saved = for key <- [:port, :home], do: {key, Application.fetch_env(:hal_c2, key)}

    on_exit(fn ->
      :persistent_term.erase({HalC2.Web, :token})

      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  @folders ~w(f1 f2 f3)
  @titles ["Alpha", "Beta"]
  @core [HalC2.Web, HalC2.Shell, HalC2.Streams, HalC2.Store]

  property "the command line keeps one live project per folder, found by any spelling",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("project_command")
            for folder <- @folders, do: File.mkdir_p!(Path.join(home, folder))

            Application.put_env(:hal_c2, :port, 0)
            :persistent_term.erase({HalC2.Web, :token})

            HalC2.Prop.start_services([
              {HalC2.Store, path: HalC2.Store.home_path()},
              HalC2.Streams,
              HalC2.Shell,
              Supervisor.child_spec(HalC2.Web, id: HalC2.Web)
            ])

            listen()
            Process.put(:home, home)

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
              end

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

  # live: folder => title of its live project; gone: folders deleted from disk;
  # running: whether the MC runs (else the command writes the store itself).
  def initial_state, do: %{live: %{}, gone: MapSet.new(), running: true}

  def command(state) do
    ref = oneof([{:id, oneof(@folders)}, {:folder, oneof(@folders), spelling()}])

    frequency([
      {4,
       {:call, __MODULE__, :add,
        [oneof(@folders), oneof([nil | @titles]), spelling(), state.running]}},
      {3, {:call, __MODULE__, :rename, [ref, oneof(@titles ++ @folders), state.running]}},
      {3, {:call, __MODULE__, :remove, [ref, state.running]}},
      {2, {:call, __MODULE__, :list, [state.running]}},
      {1, {:call, __MODULE__, :delete_folder, [oneof(@folders)]}},
      {1, {:call, __MODULE__, :toggle, [state.running]}},
      {1, {:call, __MODULE__, :restart_streams, []}}
    ])
  end

  defp spelling, do: oneof([:absolute, :slash, :relative, :dot, :tilde])

  def precondition(state, {:call, _, :restart_streams, []}), do: state.running
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :add, [folder, title, _, _]}) do
    if addable?(state, folder),
      do: put_in(state, [:live, folder], title || folder),
      else: state
  end

  def next_state(state, _result, {:call, _, :rename, [ref, title, _]}) do
    folder = elem(ref, 1)

    if Map.has_key?(state.live, folder), do: put_in(state, [:live, folder], title), else: state
  end

  def next_state(state, _result, {:call, _, :remove, [ref, _]}),
    do: %{state | live: Map.delete(state.live, elem(ref, 1))}

  def next_state(state, _result, {:call, _, :delete_folder, [folder]}),
    do: %{state | gone: MapSet.put(state.gone, folder)}

  def next_state(state, _result, {:call, _, :toggle, [_]}),
    do: %{state | running: not state.running}

  def next_state(state, _result, _call), do: state

  defp addable?(state, folder),
    do: not Map.has_key?(state.live, folder) and not MapSet.member?(state.gone, folder)

  def postcondition(state, {:call, _, :add, [folder, title, _, _]}, reply) do
    cond do
      Map.has_key?(state.live, folder) ->
        reply == {:error, "An active project already exists for #{path(folder)}."}

      MapSet.member?(state.gone, folder) ->
        match?({:error, _}, reply)

      true ->
        match?({:ok, ["Added " <> line]} when is_binary(line), reply) and
          String.ends_with?(elem(reply, 1) |> hd(), "\t#{title || folder}\t#{path(folder)}")
    end
  end

  def postcondition(state, {:call, _, :rename, [ref, title, _]}, {name, reply}) do
    folder = elem(ref, 1)

    case state.live[folder] do
      nil -> reply == {:error, "No active project was found for #{name}."}
      ^title -> reply == {:ok, ["#{name} is already named #{title}."]}
      _ -> match?({:ok, ["Renamed " <> _]}, reply)
    end
  end

  def postcondition(state, {:call, _, :remove, [ref, _]}, {name, reply}) do
    folder = elem(ref, 1)

    if Map.has_key?(state.live, folder),
      do: match?({:ok, ["Removed " <> _]}, reply),
      else: reply == {:error, "No active project was found for #{name}."}
  end

  def postcondition(state, {:call, _, :list, [_]}, {:ok, lines}) do
    listed = for line <- lines, [_id, title, root] = String.split(line, "\t"), do: {root, title}
    expected = for {folder, title} <- state.live, do: {path(folder), title}
    Enum.sort(listed) == Enum.sort(expected)
  end

  def postcondition(_state, _call, result), do: result in [:ok, true]

  # --- the real thing -----------------------------------------------------------

  def add(folder, title, spelling, running) do
    argv = ["add", spell(folder, spelling)] ++ if(title, do: ["--title", title], else: [])
    command(argv, running)
  end

  def rename(ref, title, running) do
    name = name(ref)
    {name, command(["rename", name, title], running)}
  end

  def remove(ref, running) do
    name = name(ref)
    {name, command(["remove", name], running)}
  end

  def list(running), do: command(["list"], running)

  def delete_folder(folder) do
    File.rm_rf!(path(folder))
    :ok
  end

  # Stops the MC (no MC then answers, so the command writes the store under the
  # home's lock) or starts it again on a fresh port.
  def toggle(running) do
    sup = Process.get({HalC2.Prop, :services})

    if running do
      Enum.each(@core, &(:ok = Supervisor.terminate_child(sup, &1)))
    else
      Application.put_env(:hal_c2, :port, 0)
      Enum.each(Enum.reverse(@core), &({:ok, _} = Supervisor.restart_child(sup, &1)))
      listen()
    end

    :ok
  end

  # Names the port the MC's listener took as the configured one, where local tools look.
  defp listen do
    sup = Process.get({HalC2.Prop, :services})

    for {HalC2.Web, pid, _, _} <- Supervisor.which_children(sup) do
      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
      Application.put_env(:hal_c2, :port, port)
    end
  end

  def restart_streams, do: HalC2.Prop.restart_service(HalC2.Streams)

  # Run as the operator would in their home: through the MC while it runs, else on
  # its store. Which one is the command's own finding; `running` keeps the call shown.
  defp command(argv, _running), do: HalC2.ProjectCommand.run(argv, home(), home())

  # The project's id as the operator would find it, from the command's own list.
  defp name({:id, folder}) do
    {:ok, lines} = HalC2.ProjectCommand.run(["list"], home(), home())

    Enum.find_value(lines, "no-such-id", fn line ->
      [id, _title, root] = String.split(line, "\t")
      if root == path(folder), do: id
    end)
  end

  defp name({:folder, folder, spelling}), do: spell(folder, spelling)

  defp spell(folder, :absolute), do: path(folder)
  defp spell(folder, :slash), do: path(folder) <> "/"
  defp spell(folder, :relative), do: folder
  defp spell(folder, :dot), do: "./#{folder}/"
  defp spell(folder, :tilde), do: "~/#{folder}"

  defp path(folder), do: Path.join(home(), folder)
  defp home, do: Process.get(:home)
end
