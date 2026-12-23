defmodule HalC2.AppIconPropTest do
  @moduledoc """
  A state machine over the application icons the MC keeps
  (`HalC2.Attachments.AppIcon`): clients ask for icons, alone or several at once, while
  applications are installed and removed, icon files are deleted, time passes and the
  service restarts.

  The host's search is seen from outside: the property holds a small set of desktop
  entries, and tells a kept answer from a new search by whether it still tells the state
  the host had when it was searched.

  The promise: within an hour an answer, an icon or none, is the one the last search
  gave, whatever was installed since; after an hour, a restart, or the icon's file being
  deleted, the host is searched again; clients asking together all get one answer.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Attachments.AppIcon

  @moduletag timeout: :infinity

  @hour 60 * 60_000
  @apps ~w(draw write play)
  @variables ~w(XDG_DATA_HOME XDG_DATA_DIRS)

  property "an answer is kept for an hour, and only while its icon is there",
    numtests: HalC2.Prop.numtests(300),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      dir = HalC2.Prop.scratch_home("app-icons")
      before = Map.new(@variables, &{&1, System.get_env(&1)})
      for variable <- @variables, do: System.put_env(variable, dir)
      Process.put(:host, dir)
      Process.put(:made, 0)
      Process.put(:now, 0)
      HalC2.Prop.start_services([AppIcon])

      {history, state, result} = run_commands(__MODULE__, cmds)

      HalC2.Prop.stop_services()

      for {variable, value} <- before,
          do: if(value, do: System.put_env(variable, value), else: System.delete_env(variable))

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    end
  end

  # `installed`: each app's icon by the number of its installation. `kept`: what the last
  # search for an app answered, and when.
  def initial_state, do: %{now: 0, next: 1, installed: %{}, files: MapSet.new(), kept: %{}}

  def command(_state) do
    frequency([
      {6, {:call, __MODULE__, :ask, [oneof(@apps), oneof([1, 1, 1, 3])]}},
      {3, {:call, __MODULE__, :install, [oneof(@apps)]}},
      {1, {:call, __MODULE__, :uninstall, [oneof(@apps)]}},
      {2, {:call, __MODULE__, :delete_icon, [oneof(@apps)]}},
      {2, {:call, __MODULE__, :pass, [oneof([1, div(@hour, 2), @hour - 1, @hour])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(state, {:call, _, :install, [app]}), do: state.installed[app] == nil
  def precondition(state, {:call, _, :uninstall, [app]}), do: state.installed[app] != nil

  def precondition(state, {:call, _, :delete_icon, [app]}),
    do: MapSet.member?(state.files, state.installed[app])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :ask, [app, _clients]}),
    do: %{state | kept: Map.put(state.kept, app, answer(state, app))}

  def next_state(state, _result, {:call, _, :install, [app]}),
    do: %{
      state
      | installed: Map.put(state.installed, app, state.next),
        files: MapSet.put(state.files, state.next),
        next: state.next + 1
    }

  # The entry goes; the icon's file stays, as a shared theme's does.
  def next_state(state, _result, {:call, _, :uninstall, [app]}),
    do: %{state | installed: Map.delete(state.installed, app)}

  def next_state(state, _result, {:call, _, :delete_icon, [app]}),
    do: %{state | files: MapSet.delete(state.files, state.installed[app])}

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | kept: %{}}

  def postcondition(state, {:call, _, :ask, [app, clients]}, result) do
    {icon, _at} = answer(state, app)
    result == List.duplicate(icon, clients)
  end

  def postcondition(_state, _call, result), do: result == :ok

  # `{icon, when searched}`: the kept answer while it holds, else the host as it is now.
  defp answer(state, app) do
    case state.kept[app] do
      {icon, at} = kept when state.now < at + @hour ->
        if icon == nil or MapSet.member?(state.files, icon), do: kept, else: search(state, app)

      _ ->
        search(state, app)
    end
  end

  defp search(state, app) do
    icon = state.installed[app]
    {if(MapSet.member?(state.files, icon), do: icon), state.now}
  end

  # --- the calls ---------------------------------------------------------------------

  # Every client's answer, as the installation its icon belongs to.
  def ask(app, clients) do
    now = Process.get(:now)

    1..clients
    |> Enum.map(fn _ ->
      Task.async(fn -> AppIcon.resolve(%{"_tag" => "app-id", "appId" => app}, now) end)
    end)
    |> Task.await_many(30_000)
    |> Enum.map(&(&1 && &1 |> Path.basename(".png") |> String.to_integer()))
  end

  def install(app) do
    made = Process.get(:made) + 1
    Process.put(:made, made)
    icon = Path.join(Process.get(:host), "#{made}.png")
    File.write!(icon, app)
    File.mkdir_p!(Path.dirname(entry(app)))
    File.write!(entry(app), "[Desktop Entry]\nName=#{app}\nIcon=#{icon}\n")
  end

  def uninstall(app), do: File.rm!(entry(app))

  def delete_icon(app) do
    [_, icon] = Regex.run(~r/^Icon=(.+)$/m, File.read!(entry(app)))
    File.rm!(icon)
  end

  def pass(ms) do
    Process.put(:now, Process.get(:now) + ms)
    :ok
  end

  def restart, do: HalC2.Prop.restart_service(AppIcon)

  defp entry(app), do: Path.join([Process.get(:host), "applications", app <> ".desktop"])
end
