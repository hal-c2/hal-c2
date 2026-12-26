defmodule HalC2.ReviewToolsPropTest do
  @moduledoc """
  The PATH a review gets in place of mise's shims (`HalC2.AgentSandbox.Shim.in_place/2`),
  against what a lookup of each name finds on it before and after. Folders hold shims,
  programs, both or neither; tools hold programs with and without a shim.

  The promise: a program found before the first shim, or beside it, is still the one found;
  a name whose shim was found runs a tool of mise's, its first of that name when all the
  shims are in one folder of nothing else; one no tool is for finds
  the next program of its name, unless its shim is in a folder that stays; and nothing is
  added but tools, nor taken away but folders of shims alone.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.AgentSandbox.Shim

  @moduletag timeout: :infinity

  @names ~w(node npm erl age)

  property "a review finds the programs it found, and mise's tools for the shims",
    numtests: HalC2.Prop.numtests(500) do
    forall {:review, kinds, tools} <- {:review, path(), tools()} do
      folders = kinds |> Enum.with_index() |> Enum.map(&folder/1)

      tools =
        for {names, n} <- Enum.with_index(tools),
            do: %{dir: "/tool#{n}", names: MapSet.new(names)}

      dirs = Shim.in_place(folders, tools)
      holds = Map.new(folders ++ tools, &{&1.dir, &1})

      wrong =
        Enum.reject(@names, &right?(&1, folders, tools, Enum.map(dirs, fn d -> holds[d] end)))

      kept = for f <- folders, not only_shims?(f), do: f.dir
      given = for dir <- dirs, not String.starts_with?(dir, "/tool"), do: dir

      (wrong == [] and given == kept and dirs == Enum.uniq(dirs))
      |> when_fail(IO.inspect(%{folders: folders, tools: tools, dirs: dirs, wrong: wrong}))
      |> collect(Enum.count(folders, &(MapSet.size(&1.shims) > 0)))
    end
  end

  # What each name is in a folder: nothing, a program of its own, or a shim.
  defp path, do: resize(5, list(vector(length(@names), oneof([nil, nil, :own, :shim]))))
  defp tools, do: resize(4, list(non_empty(resize(3, list(oneof(@names))))))

  defp folder({kinds, n}) do
    of = fn kind -> for {name, ^kind} <- Enum.zip(@names, kinds), into: MapSet.new(), do: name end
    %{dir: "/dir#{n}", shims: of.(:shim), own: of.(:own)}
  end

  defp only_shims?(folder), do: MapSet.size(folder.shims) > 0 and MapSet.size(folder.own) == 0

  defp right?(name, folders, tools, after_) do
    first_shims = Enum.find_index(folders, &(MapSet.size(&1.shims) > 0)) || length(folders)
    was = Enum.find_index(folders, &(name in &1.own or name in &1.shims))
    before = was && Enum.at(folders, was)

    now =
      Enum.find(
        after_,
        &(name in (&1[:names] || []) or name in (&1[:own] || []) or name in (&1[:shims] || []))
      )

    tool = Enum.find(tools, &(name in &1.names))

    cond do
      # Found nowhere before: a tool may bring it, and nothing else does.
      before == nil ->
        now == nil or now in tools

      name in before.own and was <= first_shims ->
        now == before

      # Between two folders of shims, a tool placed for the first may have the name too.
      name in before.own ->
        now == before or now in tools

      # Its shim is beside a program that a tool of this name would hide.
      not only_shims?(before) and now == before ->
        tool == nil or hides?(tools, name, before)

      tool != nil and Enum.filter(folders, &(MapSet.size(&1.shims) > 0)) == [before] and
          only_shims?(before) ->
        now == tool

      tool != nil ->
        now in tools

      true ->
        now == nil or name in now.own or name in now.shims
    end
  end

  defp hides?(tools, name, folder),
    do: Enum.any?(tools, &(name in &1.names and not MapSet.disjoint?(&1.names, folder.own)))
end
