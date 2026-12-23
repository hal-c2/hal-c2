defmodule HalC2.OpenCodeWorkspacePropTest do
  @moduledoc """
  What OpenCode offers per folder (`HalC2.Acp.OpenCodeWorkspace`), against a model of its
  promise: a read replaces that folder's snapshot with what OpenCode listed there, an
  empty list included; a read that fails says so and keeps the snapshot the folder had;
  one folder's read never touches another's; of reads that overlap the one that started
  last is kept, whichever ends last; a read that started while the project was trusted is
  not kept once it is not; forgetting what was probed (`HalC2.Acp.forget/1`) leaves the
  snapshots alone; and removing the instance (`HalC2.Acp.drop/1`) erases them, a read that
  was under way then included.

  Reads run on the scripted fake in `test/support/fake_acp_scripted.py`. Folder `:a` is a
  project's, `:b` no project's.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.OpenCodeWorkspace

  @moduletag timeout: :infinity
  @id "opencode"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @folders [:a, :b]
  # Reads that may be under way at once.
  @slots [:first, :second]

  # The Shell reads every provider.
  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "folder snapshots follow reads, failures and removals in any order",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              stop_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model --------------------------------------------------------------------

  # `listed` is folder => the names last kept there, `kept` folder => when that read
  # started, `held` slot => a read under way.
  def initial_state, do: %{listed: %{}, kept: %{}, held: %{}, trusted: true, clock: 0}

  def command(state) do
    # While a read is under way, what can overtake it: a later one, and trust withdrawn.
    held = if(state.held == %{}, do: 1, else: 3)
    folder = oneof(@folders ++ for({_slot, read} <- state.held, _ <- 1..3, do: read.folder))

    frequency([
      {3, {:call, __MODULE__, :read, [folder, listing()]}},
      {1, {:call, __MODULE__, :failed_read, [oneof(@folders)]}},
      {1, {:call, __MODULE__, :forget, []}},
      {1, {:call, __MODULE__, :drop, []}},
      {2 * held, {:call, __MODULE__, :trust, [not state.trusted]}},
      {6, {:call, __MODULE__, :start_read, [oneof(@slots), folder, listing()]}},
      {2 * held, {:call, __MODULE__, :end_read, [oneof(@slots)]}}
    ])
  end

  defp listing, do: oneof([[], ["deploy"], ["review"], ["deploy", "review"]])

  def precondition(state, {:call, _, :start_read, [slot, _, _]}),
    do: not is_map_key(state.held, slot)

  def precondition(state, {:call, _, :end_read, [slot]}), do: is_map_key(state.held, slot)
  def precondition(state, {:call, _, :trust, [trusted]}), do: trusted != state.trusted
  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: state |> expected(call) |> elem(1)

  def postcondition(state, call, {answer, snapshots}) do
    {expected, state} = expected(state, call)
    answer == expected and snapshots == state.listed
  end

  # What a command answers, and the state after it.
  defp expected(state, {:call, _, :read, [folder, names]}) do
    {read, state} = started(state, folder, names)
    ended(state, read)
  end

  defp expected(state, {:call, _, :failed_read, _}), do: {:error, state}

  defp expected(state, {:call, _, :start_read, [slot, folder, names]}) do
    {read, state} = started(state, folder, names)
    {:ok, put_in(state.held[slot], read)}
  end

  defp expected(state, {:call, _, :end_read, [slot]}) do
    {read, held} = Map.pop!(state.held, slot)
    ended(%{state | held: held}, read)
  end

  defp expected(state, {:call, _, :drop, _}) do
    held = Map.new(state.held, fn {slot, read} -> {slot, %{read | dropped: true}} end)
    {:ok, %{state | listed: %{}, kept: %{}, held: held}}
  end

  defp expected(state, {:call, _, :trust, [trusted]}), do: {:ok, %{state | trusted: trusted}}
  defp expected(state, _call), do: {:ok, state}

  defp started(state, folder, names) do
    trusted = folder == :a and state.trusted
    read = %{folder: folder, names: names, at: state.clock, trusted: trusted, dropped: false}
    {read, %{state | clock: state.clock + 1}}
  end

  defp ended(state, %{folder: folder, at: at} = read) do
    cond do
      read.dropped or (read.trusted and not state.trusted) ->
        {:error, state}

      Map.get(state.kept, folder, -1) > at ->
        {:ok, state}

      true ->
        listed = Map.put(state.listed, folder, read.names)
        {:ok, %{state | listed: listed, kept: Map.put(state.kept, folder, at)}}
    end
  end

  # --- commands -----------------------------------------------------------------

  def read(folder, names) do
    fake(offering(names))
    answer(OpenCodeWorkspace.refresh(@id, dir(folder)))
  end

  def failed_read(folder) do
    fake(%{"sessionError" => %{"code" => -32603, "message" => "no"}})
    answer(OpenCodeWorkspace.refresh(@id, dir(folder)))
  end

  def forget, do: answer(HalC2.Acp.forget(@id))
  def drop, do: answer(HalC2.Acp.drop(@id))

  def trust(trusted) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "trusted" => trusted
      })

    answer(:ok)
  end

  # OpenCode has started and is held before its session, so the read is under way.
  def start_read(slot, folder, names) do
    fake = fake(Map.put(offering(names), "waitForFileOn", %{"session/new" => "go"}))
    {_, 0} = System.cmd("mkfifo", [Path.join(fake, "started")])
    dir = dir(folder)
    reading = Task.async(fn -> OpenCodeWorkspace.refresh(@id, dir) end)
    HalC2.Test.Fifo.read!(Path.join(fake, "started"))
    Process.put({__MODULE__, slot}, {fake, reading})
    answer(:ok)
  end

  def end_read(slot) do
    {fake, reading} = Process.delete({__MODULE__, slot})
    File.write!(Path.join(fake, "go"), "")
    answer(Task.await(reading, 30_000))
  end

  defp answer({:error, _}), do: {:error, snapshots()}
  defp answer(_ok), do: {:ok, snapshots()}

  defp snapshots do
    names = Map.new(@folders, &{dir(&1), &1})

    Map.new(OpenCodeWorkspace.all(@id), fn %{"cwd" => cwd, "slashCommands" => commands} ->
      {names[cwd], Enum.map(commands, & &1["name"])}
    end)
  end

  defp dir(name), do: Path.join(Process.get(__MODULE__), Atom.to_string(name))

  defp offering(names), do: %{"availableCommands" => for(name <- names, do: %{"name" => name})}

  # A folder of its own for the next OpenCode that starts, so reads that overlap do not
  # share what they are told to do.
  defp fake(config) do
    fake = Path.join(dir(:fakes), "#{System.unique_integer([:positive])}")
    File.mkdir_p!(fake)
    capabilities = %{"sessionCapabilities" => %{"delete" => %{}}}
    config = Map.put(config, "capabilities", capabilities)
    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
    File.write!(Path.join(dir(:fakes), "next"), fake)
    fake
  end

  # --- one case -----------------------------------------------------------------

  defp start_case do
    home = HalC2.Prop.scratch_home("opencode-workspace")
    Process.put(__MODULE__, home)
    for name <- [:fakes | @folders], do: File.mkdir_p!(dir(name))
    bin = Path.join(dir(:fakes), "opencode")

    File.write!(bin, """
    #!/bin/sh
    FAKE_DIR=$(cat '#{dir(:fakes)}/next')
    export FAKE_DIR
    if [ -p "$FAKE_DIR/started" ]; then echo started > "$FAKE_DIR/started"; fi
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    HalC2.Prop.put_env(:acp_commands, %{@id => [bin]})
    HalC2.Acp.drop(@id)

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell
    ])

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "workspaceRoot" => dir(:a)
      })

    receive do
      {:hal_c2_shell, {:rows, _, [{"p1", _}]}} -> :ok
    after
      30_000 -> raise "the project never reached the Shell"
    end

    # A new project is not trusted until the user says so.
    trust(true)
  end

  defp stop_case do
    for slot <- @slots, Process.get({__MODULE__, slot}), do: end_read(slot)
    HalC2.Acp.drop(@id)
    HalC2.Prop.stop_services()
  end
end
