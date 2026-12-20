defmodule HalC2.AntigravityInstallRetryPropTest do
  @moduledoc """
  The retry around the Antigravity install's renames and removals
  (`HalC2.Acp.Antigravity.Installation.while_locked/4`), over any run of answers
  from the file system: on Windows a file another process still holds (`:eacces`,
  `:ebusy`, `:eperm`) is tried again, up to `attempts` more times; anything else, and
  every answer off Windows, is the result at once. The call never runs past the
  first answer it returns.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Acp.Antigravity.Installation

  @locked [:eacces, :ebusy, :eperm]

  defp answer,
    do: oneof([:ok, {:error, oneof(@locked)}, {:error, oneof([:enoent, :exdev, :enospc])}])

  property "only a held file on Windows is tried again, and never past the attempts" do
    forall {answers, windows?, attempts} <-
             {non_empty(list(answer())), boolean(), integer(0, 6)} do
      {:ok, calls} = Agent.start_link(fn -> answers end)

      fun = fn ->
        Agent.get_and_update(calls, fn
          [last] -> {last, [last]}
          [next | rest] -> {next, rest}
        end)
      end

      result = Installation.while_locked(fun, windows?, attempts, 0)
      left = Agent.get(calls, &length/1)
      Agent.stop(calls)

      # The model: answers are taken while they are a held file on Windows and
      # attempts remain; the last one taken is the result. The final answer
      # repeats once the list runs out.
      expected_taken =
        answers
        |> Stream.concat(Stream.repeatedly(fn -> List.last(answers) end))
        |> Enum.take(attempts + 1)
        |> Enum.reduce_while(0, fn answer, taken ->
          if windows? and match?({:error, r} when r in @locked, answer) and taken < attempts,
            do: {:cont, taken + 1},
            else: {:halt, taken + 1}
        end)

      expected =
        Enum.at(answers, expected_taken - 1, List.last(answers))

      taken_from_list = min(expected_taken, length(answers) - 1)

      result == expected and left == length(answers) - taken_from_list
    end
  end
end
