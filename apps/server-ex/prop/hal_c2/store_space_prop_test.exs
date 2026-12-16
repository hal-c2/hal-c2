defmodule HalC2.StoreSpacePropTest do
  @moduledoc """
  `HalC2.StoreSpace` against a model of the reclaim suggestion. The store's free
  pages grow and shrink, the user dismisses the suggestion, the service reads the
  store again and restarts. The status suggests reclaiming at 1 GiB or more, unless
  it was dismissed and the store holds less than 1 GiB beyond what it held then; a
  store that gave space back below that forgets the dismissal, across restarts too.
  A watcher hears of a status only when it changed.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.StoreSpace

  @moduletag timeout: :infinity

  @gib 1024 * 1024 * 1024
  # Free pages in tenths of a GiB: either side of every threshold.
  @tenths [0, 5, 9, 10, 15, 20, 25, 31]

  property "the suggestion follows the space and the dismissal, and is published on change",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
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

  defp start_case do
    dir = HalC2.Prop.scratch_home("store-space")
    path = Path.join(dir, "hal-c2.sqlite")
    :persistent_term.put({__MODULE__, :free}, 0)

    HalC2.Prop.put_env(:store_space,
      space: fn _ ->
        %{size: 4 * @gib, free: :persistent_term.get({__MODULE__, :free}), vacuum: :none}
      end,
      home: dir,
      release_root: nil,
      managed: false
    )

    HalC2.Prop.start_services([{StoreSpace, path: path}])
    {:ok, _} = StoreSpace.subscribe(self())
  end

  # --- model ------------------------------------------------------------------

  # free: the store's free bytes. dismissed: the free bytes at dismissal, while kept.
  # read: what the service last read, `{free, suggests}`: what its status says.
  def initial_state, do: %{free: 0, dismissed: nil, read: {0, false}}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :set_free, [oneof(@tenths)]}},
      {4, {:call, __MODULE__, :refresh, []}},
      {3, {:call, __MODULE__, :dismiss, []}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :set_free, [tenths]}),
    do: %{state | free: bytes(tenths)}

  def next_state(state, _result, {:call, _, cmd, []}), do: after_read(state, cmd)

  def postcondition(_state, {:call, _, :set_free, _}, result), do: result == :ok

  # A read the watcher hears of only when the status changed; subscribing again after
  # a restart answers the status and sends nothing.
  def postcondition(state, {:call, _, cmd, []}, {status, told}) do
    after_ = after_read(state, cmd)
    {free, suggests} = after_.read
    changed = cmd != :restart and after_.read != state.read

    status["reclaimableBytes"] == free and status["suggestReclaim"] == suggests and
      told == if(changed, do: [status], else: [])
  end

  defp after_read(state, cmd) do
    state = if cmd == :dismiss, do: %{state | dismissed: state.free}, else: state
    state = forget(state)
    %{state | read: {state.free, suggests(state)}}
  end

  defp bytes(tenths), do: div(tenths * @gib, 10)

  # A store that gave space back below the dismissal forgets it.
  defp forget(%{dismissed: d, free: free} = state) when d != nil and free < d,
    do: %{state | dismissed: nil}

  defp forget(state), do: state

  defp suggests(state),
    do: state.free >= @gib and (state.dismissed == nil or state.free >= state.dismissed + @gib)

  # --- commands ---------------------------------------------------------------

  def set_free(tenths) do
    :persistent_term.put({__MODULE__, :free}, bytes(tenths))
    :ok
  end

  def refresh, do: {StoreSpace.status(), drain()}
  def dismiss, do: {StoreSpace.dismiss(), drain()}

  def restart do
    HalC2.Prop.restart_service(StoreSpace)
    drain()
    {:ok, status} = StoreSpace.subscribe(self())
    {status, drain()}
  end

  defp drain do
    receive do
      {:hal_c2_store_space, _, status} -> [status | drain()]
    after
      0 -> []
    end
  end
end
