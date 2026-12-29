defmodule HalC2.NewThreadFallbackPropTest do
  @moduledoc """
  The model of a new thread nobody chose one for (`HalC2.Orchestration.NewThread`), as a
  project's row in the sidebar shows it (`HalC2.Shell`) and as a create gets it, against a
  model of the readings, the settings and the resets that decide it.

  The promises checked, after readings, resets passing, settings changes and creates in any
  order:

    * at rest the row says exactly what a create gets: the default, or, while the default is
      out of usage, the fallback that can run, with what it replaced and until when;
    * a window's reset passing changes the row though nothing was read, and one timer waits
      for the first reset ahead, none when no fallback is set;
    * the project's own model gives way while the user hides it, and is back once shown;
    * a create that names its model keeps it, whatever is out of usage;
    * a row that did not change is not pushed again.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.NewThread
  alias HalC2.{ProviderUsageLimits, Settings, Shell, Store}

  @moduletag timeout: :infinity

  @project "p1"
  @selections %{
    codex: %{"instanceId" => "codex", "model" => "gpt-5.4"},
    claude: %{"instanceId" => "claudeAgent", "model" => "haiku"},
    gone: %{"instanceId" => "claude-gone", "model" => "haiku"}
  }
  @providers [
    %{"instanceId" => "codex", "models" => [%{"slug" => "gpt-5.4"}]},
    %{"instanceId" => "claudeAgent", "models" => [%{"slug" => "haiku"}]}
  ]
  @instances ~w(codex claudeAgent)
  # Far enough apart that no real clock crosses one: a reset passes by `reset_passes/1`.
  @resets %{near: "2098-01-01T00:00:00Z", far: "2099-01-01T00:00:00Z"}
  @past "2020-01-01T00:00:00Z"

  setup_all do
    HalC2.Prop.trap_real_clis()
  end

  property "a project's row names the model a new thread gets, whatever changes it",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The usage service's table is this case's, which writes the readings itself.
  defp setup_case do
    home = HalC2.Prop.scratch_home("new-thread-fallback")
    :ets.new(ProviderUsageLimits, [:named_table, :public])

    HalC2.Prop.start_services([
      {Store, path: Path.join(home, "hal-c2.sqlite")},
      Settings,
      Shell
    ])

    put_settings(%{"defaultModelSelection" => @selections.codex})
    row = %{"id" => @project, "title" => @project, "defaultModelSelection" => nil}
    Shell.put_row(@project, {"project", row})
    listed()
  end

  defp teardown_case do
    HalC2.Prop.stop_services()
    :ets.delete(ProviderUsageLimits)
    HalC2.Prop.restore_env()
  end

  # --- model ------------------------------------------------------------------

  # default, own (the project's override) and fallback: a key of @selections, or nil;
  # hidden: the keys of the models the user hid; off: the providers turned off for
  # the project; readings: `instance => {used, reset}`, `reset` a key of @resets, nil when
  # the provider names none, or `:past`.
  def initial_state,
    do: %{
      default: :codex,
      own: nil,
      hidden: MapSet.new(),
      fallback: nil,
      off: MapSet.new(),
      readings: %{}
    }

  def command(_state) do
    frequency([
      {6,
       {:call, __MODULE__, :reading,
        [oneof(@instances), oneof([20, 99, 100, 100]), oneof([:near, :far, nil, :past])]}},
      {4, {:call, __MODULE__, :reset_passes, [oneof(Map.keys(@resets))]}},
      {4, {:call, __MODULE__, :set_fallback, [oneof([nil, :claude, :claude, :codex, :gone])]}},
      {2, {:call, __MODULE__, :set_default, [oneof([nil, :codex, :claude])]}},
      {2, {:call, __MODULE__, :set_own, [oneof([nil, :codex, :claude])]}},
      {3, {:call, __MODULE__, :set_hidden, [oneof([:codex, :claude]), boolean()]}},
      {1, {:call, __MODULE__, :set_off, [oneof(@instances), boolean()]}},
      {5, {:call, __MODULE__, :create, []}},
      {2, {:call, __MODULE__, :create_with, [oneof([:codex, :claude])]}},
      {2, {:call, __MODULE__, :nothing_changes, []}},
      {1, {:call, __MODULE__, :upgrade, []}}
    ])
  end

  # The later reset passes only once no window waits for the sooner one.
  def precondition(state, {:call, _, :reset_passes, [:far]}),
    do: not Enum.any?(state.readings, fn {_, {_used, reset}} -> reset == :near end)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :reading, [instance, used, reset]}),
    do: put_in(state.readings[instance], {used, reset})

  def next_state(state, _result, {:call, _, :reset_passes, [reset]}) do
    passed = fn
      {instance, {used, ^reset}} -> {instance, {used, :past}}
      other -> other
    end

    update_in(state.readings, &Map.new(&1, passed))
  end

  def next_state(state, _result, {:call, _, :set_fallback, [fallback]}),
    do: %{state | fallback: fallback}

  def next_state(state, _result, {:call, _, :set_default, [default]}),
    do: %{state | default: default}

  def next_state(state, _result, {:call, _, :set_own, [own]}), do: %{state | own: own}

  def next_state(state, _result, {:call, _, :set_hidden, [key, true]}),
    do: update_in(state.hidden, &MapSet.put(&1, key))

  def next_state(state, _result, {:call, _, :set_hidden, [key, false]}),
    do: update_in(state.hidden, &MapSet.delete(&1, key))

  def next_state(state, _result, {:call, _, :set_off, [instance, true]}),
    do: update_in(state.off, &MapSet.put(&1, instance))

  def next_state(state, _result, {:call, _, :set_off, [instance, false]}),
    do: update_in(state.off, &MapSet.delete(&1, instance))

  def next_state(state, _result, _call), do: state

  # Every call answers `{row, created, due}`: what the row says, what a create gets and
  # when the shell's timer is due, if it has one.
  def postcondition(_state, {:call, _, :create_with, [chosen]}, created),
    do: created == @selections[chosen]

  def postcondition(_state, {:call, _, :nothing_changes, _}, same?), do: same?

  def postcondition(state, call, {row, created, due}) do
    state = next_state(state, nil, call)
    {selection, replaced} = expected(state)

    row == {selection, replaced} and created == selection and due == expected_due(state)
  end

  defp expected(state) do
    default = default(state)
    fallback = state.fallback

    if default != nil and fallback != nil and spent(state, default) != nil and
         on?(state, fallback) and spent(state, fallback) == nil do
      {:until, reset} = spent(state, default)
      replaced = %{"defaultModelSelection" => @selections[default], "resetsAt" => iso(reset)}
      {@selections[fallback], replaced}
    else
      {default && @selections[default], nil}
    end
  end

  # The project's own unless the user hid it, else the default set, each unless its provider
  # is off, else the first provider that is on.
  defp default(state) do
    own = if state.own not in state.hidden, do: state.own

    Enum.find([own, state.default, :codex, :claude], &(&1 != nil and on?(state, &1)))
  end

  defp on?(_state, :gone), do: false
  defp on?(state, key), do: @selections[key]["instanceId"] not in state.off

  defp spent(state, key) do
    case state.readings[@selections[key]["instanceId"]] do
      {used, reset} when used >= 100 and reset != :past -> {:until, reset}
      _ -> nil
    end
  end

  # The first reset ahead of any used-up window, while a fallback is set.
  defp expected_due(%{fallback: nil}), do: nil

  defp expected_due(state) do
    ahead = for {_, {used, reset}} <- state.readings, used >= 100, @resets[reset], do: iso(reset)
    Enum.min(ahead, fn -> nil end)
  end

  defp iso(reset), do: @resets[reset]

  # --- calls ------------------------------------------------------------------

  def reading(instance, used, reset) do
    reported(instance, %{"id" => "primary", "usedPercent" => used, "resetsAt" => at(reset)})
    listed()
    answer()
  end

  defp reported(instance, window),
    do: :ets.insert(ProviderUsageLimits, {instance, %{"windows" => [window]}})

  defp at(:past), do: @past
  defp at(reset), do: @resets[reset]

  # A window's reset comes: its time is over, and the timer that waited for it fires. No
  # reading is taken and nothing else is told to the shell.
  def reset_passes(reset) do
    for {id, %{"windows" => [%{"resetsAt" => at} = window]}} <-
          :ets.tab2list(ProviderUsageLimits),
        at == @resets[reset],
        do: reported(id, %{window | "resetsAt" => @past})

    with {ref, due} <- :sys.get_state(Shell).reset_timer,
         true <- DateTime.to_iso8601(due) == @resets[reset],
         do: send(Shell, {:timeout, ref, :usage_reset})

    answer()
  end

  def set_fallback(key), do: set(%{"fallbackModelSelection" => key && @selections[key]})
  def set_default(key), do: set(%{"defaultModelSelection" => key && @selections[key]})

  def set_own(key) do
    {settings, _version} = Settings.get()
    path = ["projectSettingsOverrides", @project, "defaultModelSelection"]
    set(put_in(settings, Enum.map(path, &Access.key(&1, %{})), key && @selections[key]))
  end

  def set_hidden(key, hidden?) do
    {settings, _version} = Settings.get()
    %{"instanceId" => instance, "model" => model} = @selections[key]
    change = {:hidden, instance, model, hidden?}
    set(Settings.ModelPreferences.apply_changes(settings, [change]))
  end

  def set_off(instance, off?) do
    {settings, _version} = Settings.get()
    path = ["projectSettingsOverrides", @project, "providerInstances", instance]
    access = Enum.map(path, &Access.key(&1, %{}))
    set(put_in(settings, access, %{"enabled" => not off?}))
  end

  defp set(change) do
    put_settings(change)
    listed()
    answer()
  end

  def create, do: answer()

  def create_with(key) do
    %{"projectId" => @project, "modelSelection" => @selections[key]}
    |> NewThread.complete()
    |> Map.fetch!("modelSelection")
  end

  # The same readings and list again.
  def nothing_changes do
    before = Shell.version()
    listed()
    Shell.version() == before
  end

  # The state of the version before the fallback has no timer.
  def upgrade do
    :ok = :sys.suspend(Shell)

    :sys.replace_state(Shell, fn state ->
      with {ref, _due} <- state.reset_timer, do: :erlang.cancel_timer(ref)
      Map.delete(state, :reset_timer)
    end)

    :ok = :sys.change_code(Shell, Shell, nil, nil)
    :ok = :sys.resume(Shell)
    listed()
    answer()
  end

  defp put_settings(change) do
    {settings, version} = Settings.get()
    {:ok, _} = Settings.put(Map.merge(settings, change), version)
  end

  # The shell reads the provider list again whenever a reading or a setting changed. This
  # is that read's answer, with the case's list in place of one the CLIs gave. Then it is
  # left with a read under way that never answers, so none it starts itself does.
  defp listed do
    ref = reading_as(make_ref())
    send(Shell, {:new_thread_providers, ref, @providers})
    :ok = Shell.sync()
    reading_as(make_ref())
  end

  defp reading_as(ref) do
    :sys.replace_state(Shell, &Map.merge(&1, %{providers_read: ref, providers_again: false}))
    ref
  end

  defp answer do
    :ok = Shell.sync()
    {"project", row} = Shell.row(node(), @project)
    created = NewThread.defaults(%{"id" => @project}, @providers)["modelSelection"]
    # A create takes a default no setting names from the row, and asks for the rest anew.
    {:ok, default} = NewThread.row_default(row)
    {^created, _} = NewThread.with_fallback(default, @project, @providers)

    due =
      with {_ref, due} <- :sys.get_state(Shell).reset_timer, do: DateTime.to_iso8601(due)

    {{row["newThreadModelSelection"], row["newThreadFallback"]}, created, due}
  end
end
