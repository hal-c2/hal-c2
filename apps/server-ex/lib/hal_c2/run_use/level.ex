defmodule HalC2.RunUse.Level do
  @moduledoc """
  Whether one agent program uses a lot, decided from its samples: pure, and all of it that
  decides anything (`HalC2.RunUse` reads and records).

  A resource is heavy after two samples in a row over its line, and calm again after two in a
  row that are not, so one busy moment neither marks nor clears. The lines are fixed: half of
  the machine's CPU, a quarter of its memory, a quarter of the processes all agents together
  may have. A sample that says nothing of a resource breaks a streak and changes nothing else.

  What a mark says was used is what the sample that crossed the line said, so a mark
  changes at a crossing only.
  """

  @lines %{"cpu" => 1 / 2, "memory" => 1 / 4, "processes" => 1 / 4}
  @samples 2

  @typedoc "What one sample says is used, `{used, total}` for each resource it could read."
  @type reading :: %{optional(String.t()) => {number, number}}
  @typedoc "Each resource's mark, nil while calm, and the samples in a row that disagree with it."
  @type t :: %{optional(String.t()) => {map | nil, non_neg_integer}}
  @typedoc "What is heavy: `%{\"used\", \"total\"}` for each resource, nil when nothing is."
  @type mark :: %{optional(String.t()) => map} | nil

  @doc "The level of a program no sample was taken of."
  @spec new() :: t
  def new, do: %{}

  @doc "`level` after the sample `reading`."
  @spec observe(t, reading) :: t
  def observe(level, reading) do
    Map.new(@lines, fn {resource, line} ->
      {mark, streak} = Map.get(level, resource, {nil, 0})
      {resource, observe(mark, streak, reading[resource], line)}
    end)
  end

  defp observe(mark, _streak, nil, _line), do: {mark, 0}

  defp observe(mark, streak, {used, total}, line) do
    heavy? = used > total * line

    cond do
      heavy? == is_map(mark) -> {mark, 0}
      streak + 1 < @samples -> {mark, streak + 1}
      heavy? -> {%{"used" => used, "total" => total}, 0}
      true -> {nil, 0}
    end
  end

  @doc """
  What is heavy in any of `levels`, a thread's programs: for each resource the program that
  uses the most of it.
  """
  @spec mark([t]) :: mark
  def mark(levels) do
    marks =
      for level <- levels, {resource, {%{} = mark, _streak}} <- level, reduce: %{} do
        marks ->
          Map.update(marks, resource, mark, &Enum.max_by([&1, mark], fn m -> m["used"] end))
      end

    if marks != %{}, do: marks
  end
end
