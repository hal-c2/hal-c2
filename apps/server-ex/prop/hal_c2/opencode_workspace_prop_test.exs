defmodule HalC2.OpenCodeWorkspacePropTest do
  @moduledoc """
  What OpenCode offers per folder (`HalC2.Acp.OpenCodeWorkspace`), against a model of its
  promise: a read replaces that folder's snapshot with what OpenCode listed there, an
  empty list included; a read that fails says so and keeps the snapshot the folder had;
  one folder's read never touches another's; forgetting what was probed
  (`HalC2.Acp.forget/1`) leaves the snapshots alone; and removing the instance
  (`HalC2.Acp.drop/1`) erases them, a read that was under way then included.

  Reads run on the scripted fake in `test/support/fake_acp_scripted.py`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.OpenCodeWorkspace

  @moduletag timeout: :infinity
  @id "opencode"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @folders [:a, :b]

  # The Shell reads every provider.
  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "folder snapshots follow reads, failures and removals in any order",
    numtests: HalC2.Prop.numtests(20),
    max_size: 15 do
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

  # --- model: folder => the names last listed there -----------------------------

  def initial_state, do: %{}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :read, [oneof(@folders), listing()]}},
      {2, {:call, __MODULE__, :failed_read, [oneof(@folders)]}},
      {2, {:call, __MODULE__, :forget, []}},
      {1, {:call, __MODULE__, :drop, []}},
      {1, {:call, __MODULE__, :drop_during_read, [oneof(@folders), listing()]}}
    ])
  end

  defp listing, do: oneof([[], ["deploy"], ["review"], ["deploy", "review"]])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :read, [folder, names]}),
    do: Map.put(state, folder, names)

  def next_state(_state, _result, {:call, _, drop, _}) when drop in [:drop, :drop_during_read],
    do: %{}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, name, _} = call, {answer, snapshots}) do
    expected = if name in [:failed_read, :drop_during_read], do: :error, else: :ok
    answer == expected and snapshots == next_state(state, nil, call)
  end

  # --- commands -----------------------------------------------------------------

  def read(folder, names) do
    configure(%{"availableCommands" => for(name <- names, do: %{"name" => name})})
    answer(OpenCodeWorkspace.refresh(@id, dir(folder)))
  end

  def failed_read(folder) do
    configure(%{"sessionError" => %{"code" => -32603, "message" => "no"}})
    answer(OpenCodeWorkspace.refresh(@id, dir(folder)))
  end

  def forget, do: answer(HalC2.Acp.forget(@id))
  def drop, do: answer(HalC2.Acp.drop(@id))

  # OpenCode has started and is held before its session, so the read is under way.
  def drop_during_read(folder, names) do
    configure(%{
      "availableCommands" => for(name <- names, do: %{"name" => name}),
      "waitForFileOn" => %{"session/new" => "go"}
    })

    started = Path.join(dir(:fake), "started")
    {_, 0} = System.cmd("mkfifo", [started])
    dir = dir(folder)
    reading = Task.async(fn -> OpenCodeWorkspace.refresh(@id, dir) end)
    HalC2.Test.Fifo.read!(started)
    HalC2.Acp.drop(@id)
    File.write!(Path.join(dir(:fake), "go"), "")
    result = Task.await(reading, 30_000)
    for made <- ["started", "go"], do: File.rm!(Path.join(dir(:fake), made))
    answer(result)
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

  defp configure(config),
    do: File.write!(Path.join(dir(:fake), "config.json"), JSON.encode!(config))

  # --- one case -----------------------------------------------------------------

  defp start_case do
    home = HalC2.Prop.scratch_home("opencode-workspace")
    Process.put(__MODULE__, home)
    for name <- [:fake | @folders], do: File.mkdir_p!(dir(name))
    bin = Path.join(dir(:fake), "opencode")

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{dir(:fake)}'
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
  end

  defp stop_case do
    HalC2.Acp.drop(@id)
    HalC2.Prop.stop_services()
  end
end
