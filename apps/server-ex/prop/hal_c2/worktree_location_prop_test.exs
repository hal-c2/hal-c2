defmodule HalC2.WorktreeLocationPropTest do
  @moduledoc """
  The worktree location (`HalC2.WorktreeLocation`) against a model of every location the
  setting has held. Clients save the document they read, or one that has lost the list of
  earlier locations (a client that does not know the key), `update/1` sets it, and the MC
  restarts. Whatever the order, every usable location ever held stays one of `roots/0`,
  so storage cleanup and the review and workspace checks still own the worktrees made
  there; the default is always first, and `root/0` follows the current setting.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Settings, WorktreeLocation}

  @moduletag timeout: :infinity

  # Usable, a home-relative one, and three this machine refuses: a Windows drive path,
  # a relative one and a filesystem root.
  @locations ["", "/mnt/a/wt", "/mnt/b/wt", "~/wt", "D:\\wt", "rel/wt", "/"]

  property "every location the setting held stays a worktrees root",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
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

  property "a location resolves to an absolute folder that is no filesystem root, or not at all" do
    forall setting <- oneof([oneof(@locations), utf8()]) do
      case WorktreeLocation.resolve(setting) do
        {:ok, dir} ->
          Path.type(dir) == :absolute and not WorktreeLocation.filesystem_root?(dir)

        {:error, detail} ->
          detail =~ "Settings › Storage"
      end
    end
  end

  defp setup do
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    HalC2.Prop.scratch_home("worktree-location")
    HalC2.Prop.start_services([HalC2.Heir, Settings])
  end

  # --- model ------------------------------------------------------------------

  # current: the setting now ("" for the default). held: every non-empty value it held.
  def initial_state, do: %{current: "", held: MapSet.new()}

  def command(_state) do
    frequency([
      {5, {:call, __MODULE__, :put, [location()]}},
      {2, {:call, __MODULE__, :put_forgetting, [location()]}},
      {2, {:call, __MODULE__, :update, [location()]}},
      {1, {:call, __MODULE__, :restart, []}},
      {3, {:call, __MODULE__, :roots, []}}
    ])
  end

  defp location, do: oneof(@locations)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, op, [location]})
      when op in [:put, :put_forgetting, :update] do
    held = if location == "", do: state.held, else: MapSet.put(state.held, location)
    %{state | current: location, held: held}
  end

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, op, [location]}, {roots, root, previous})
      when op in [:put, :put_forgetting, :update] do
    model = %{state | current: location, held: MapSet.put(state.held, location)}

    holds_every_location?(model, roots) and location not in previous and
      root == WorktreeLocation.resolve(location)
  end

  def postcondition(state, {:call, _, _, []}, {roots, root, _previous}),
    do: holds_every_location?(state, roots) and root == WorktreeLocation.resolve(state.current)

  defp holds_every_location?(state, roots) do
    usable = for l <- state.held, {:ok, dir} <- [WorktreeLocation.resolve(l)], do: dir

    hd(roots) == WorktreeLocation.default() and Enum.all?(usable, &(&1 in roots)) and
      roots == Enum.uniq(roots)
  end

  # --- commands ---------------------------------------------------------------

  # A client saving the document it read with the location changed.
  def put(location) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.put(settings, "worktreesDirectory", location), version)
    observe()
  end

  # A client whose copy of the document has no list of earlier locations.
  def put_forgetting(location) do
    {settings, version} = Settings.get()

    doc =
      settings
      |> Map.delete("previousWorktreesDirectories")
      |> Map.put("worktreesDirectory", location)

    {:ok, _} = Settings.put(doc, version)
    observe()
  end

  def update(location) do
    {:ok, _} = Settings.update(&Map.put(&1, "worktreesDirectory", location))
    observe()
  end

  def restart do
    HalC2.Prop.restart_service(Settings)
    observe()
  end

  def roots, do: observe()

  defp observe do
    {WorktreeLocation.roots(), WorktreeLocation.root(),
     List.wrap(Settings.settings()["previousWorktreesDirectories"])}
  end
end
