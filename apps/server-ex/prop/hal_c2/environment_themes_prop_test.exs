defmodule HalC2.EnvironmentThemesPropTest do
  @moduledoc """
  The themes folder against a model: the MC publishes the usable files among the first
  32, in name order, each that still fits in 192 KB; `theme set FILE`
  (`HalC2.EnvironmentThemes.publish/2`) accepts a file exactly when the MC would publish
  it without dropping one it publishes now; and a refused command, or one whose settings
  cannot be written, changes nothing.

  Files arrive by hand (renamed into place, as the guide asks) and by the command, which
  runs without a settings server, as it does beside a live MC. Sizes and the filler files
  reach both caps.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  import HalC2.Prop, only: [explain: 2]
  alias HalC2.EnvironmentThemes

  @moduletag timeout: :infinity

  @ids ~w(a b c d e f g h)
  @max_files 32
  @max_file 32 * 1024
  @max_total 192 * 1024

  property "the command accepts what the MC publishes, and a refusal changes nothing",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        explain(fn -> run(cmds) end, fn -> inspect(cmds, limit: :infinity) end)
      end
    end
  end

  defp run(cmds) do
    dir = HalC2.Prop.scratch_home("themes")

    try do
      HalC2.Prop.put_env(:theme_check_ms, nil)
      File.mkdir_p!(Path.join(dir, "themes"))
      File.mkdir_p!(Path.join(dir, "source"))
      HalC2.Prop.start_services([EnvironmentThemes])

      {history, state, result} = run_commands(__MODULE__, cmds)

      (result == :ok)
      |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
      |> aggregate(command_names(cmds))
    after
      HalC2.Prop.stop_services()
      File.rm_rf!(dir)
    end
  end

  # --- model: the folder's files, `id => kind`, and the default ----------------------

  def initial_state, do: %{files: %{}, default: nil}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :by_hand, [id(), kind()]}},
      {1, {:call, __MODULE__, :fill, [choose(26, 32)]}},
      {2, {:call, __MODULE__, :stock, [choose(4, 6)]}},
      {2, {:call, __MODULE__, :remove, [id()]}},
      {6, {:call, __MODULE__, :publish, [oneof([id(), id(), "grove", "Cap"]), kind()]}},
      {2, {:call, __MODULE__, :publish_unsaved, [id(), kind()]}}
    ])
  end

  defp id, do: oneof(@ids)
  defp kind, do: frequency([{5, :big}, {3, :small}, {1, :invalid}, {1, :too_big}])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :by_hand, [id, kind]}),
    do: put_in(state.files[id], kind)

  def next_state(state, _result, {:call, _, :fill, [count]}),
    do:
      update_in(state.files, &Map.merge(&1, Map.new(fillers(count), fn id -> {id, :invalid} end)))

  def next_state(state, _result, {:call, _, :stock, [count]}),
    do: update_in(state.files, &Map.merge(&1, Map.new(stocked(count), fn id -> {id, :big} end)))

  def next_state(state, _result, {:call, _, :remove, [id]}),
    do: update_in(state.files, &Map.delete(&1, id))

  def next_state(state, _result, {:call, _, :publish, [id, kind]}) do
    if accepts?(state.files, id, kind),
      do: %{files: Map.put(state.files, id, kind), default: id},
      else: state
  end

  def next_state(state, _result, {:call, _, :publish_unsaved, _}), do: state

  def postcondition(state, {:call, _, name, args} = call, {result, unchanged?, seen}) do
    next = next_state(state, result, call)

    outcome =
      case {name, args} do
        {:publish, [id, kind]} ->
          if accepts?(state.files, id, kind),
            do: result == {:ok, id},
            else: match?({:error, _}, result) and unchanged?

        {:publish_unsaved, _} ->
          match?({:error, _}, result) and unchanged?

        _ ->
          true
      end

    outcome and seen == {published(next.files), published(next.files), next.default}
  end

  defp published(files) do
    files
    |> Enum.sort_by(fn {id, _} -> id <> ".json" end)
    |> Enum.take(@max_files)
    |> Enum.reduce({[], 0}, fn {id, kind}, {ids, total} ->
      if kind in [:big, :small] and total + size(kind) <= @max_total,
        do: {ids ++ [id], total + size(kind)},
        else: {ids, total}
    end)
    |> elem(0)
  end

  defp accepts?(files, id, kind) do
    after_ = published(Map.put(files, id, kind))

    # A file too large to be a theme is not replaced either.
    id in @ids and files[id] != :too_big and id in after_ and published(files) -- after_ == []
  end

  # --- the calls ----------------------------------------------------------------------

  def by_hand(id, kind), do: observe(fn -> put_file(id, content(kind)) end)

  def fill(count),
    do: observe(fn -> Enum.each(fillers(count), &put_file(&1, content(:invalid))) end)

  def stock(count),
    do: observe(fn -> Enum.each(stocked(count), &put_file(&1, content(:big))) end)

  def remove(id), do: observe(fn -> File.rm(path(id)) end)

  def publish(id, kind), do: observe(fn -> EnvironmentThemes.publish(source(kind), id) end)

  def publish_unsaved(id, kind) do
    Application.put_env(:hal_c2, :file_rename, fn _tmp, _path -> {:error, :eio} end)
    observe(fn -> EnvironmentThemes.publish(source(kind), id) end)
  after
    Application.delete_env(:hal_c2, :file_rename)
  end

  # The call's result, whether the folder and the settings are as before, and what the
  # MC now reads, publishes and has as its default.
  defp observe(fun) do
    before = snapshot()
    result = fun.()
    unchanged? = snapshot() == before
    EnvironmentThemes.refresh()
    ids = &Enum.map(&1, fn theme -> theme["id"] end)
    {:ok, settings} = HalC2.Settings.saved()

    seen =
      {ids.(EnvironmentThemes.read()), ids.(EnvironmentThemes.current()),
       settings["defaultTheme"]}

    {result, unchanged?, seen}
  end

  defp snapshot do
    themes = Path.join(home(), "themes")

    {Enum.map(Enum.sort(File.ls!(themes)), &{&1, File.read!(Path.join(themes, &1))}),
     File.read(Path.join(home(), "settings.json"))}
  end

  defp home, do: Application.fetch_env!(:hal_c2, :home)
  defp path(id), do: Path.join(home(), "themes/#{id}.json")
  # Fillers sort before the ids, so they use up the slots; the stock is the last ids, so
  # that publishing an earlier one can push one of them out.
  defp fillers(count), do: for(i <- 1..count, do: "0#{100 + i}")
  defp stocked(count), do: Enum.take(@ids, -count)

  defp put_file(id, content) do
    tmp = Path.join(home(), "source/incoming")
    File.write!(tmp, content)
    File.rename!(tmp, path(id))
  end

  defp source(kind) do
    file = Path.join(home(), "source/theme.json")
    File.write!(file, content(kind))
    file
  end

  defp size(:small), do: 200
  defp size(:big), do: 31 * 1024

  defp content(:invalid), do: ~s({"name": )
  defp content(:too_big), do: padded(@max_file + 1)
  defp content(kind), do: padded(size(kind))

  defp padded(bytes) do
    json = ~s({"name":"T","appearance":"dark","canvas":"#101010","accent":"#f80"})
    json <> String.duplicate(" ", bytes - byte_size(json))
  end
end
