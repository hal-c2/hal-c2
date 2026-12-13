defmodule HalC2.PullRequests.Glob do
  @moduledoc """
  The globs a Forgejo branch protection names its required checks (and its branches)
  with, matched without backtracking blow-up (upstream #26183): `*` and `**` match any
  run of characters, `/` included, and `?` one character. A pattern with a class, a
  choice or an escape (`[`, `]`, `{`, `}`, `\\`) is not evaluable.

  The match resumes only from the latest star it passed, so it takes at most
  pattern length × name length steps, whatever the pattern: a pattern of many stars
  against a long name cannot hold up the process that asks.
  """

  @doc "Whether `pattern` matches `name`: `true`, `false`, or `:unevaluable`."
  def match(pattern, name) when is_binary(pattern) and is_binary(name) do
    if String.contains?(pattern, ["[", "]", "{", "}", "\\"]) do
      :unevaluable
    else
      run(String.to_charlist(pattern), String.to_charlist(name), nil)
    end
  end

  # `star` is where to resume after a mismatch: the pattern after the latest star, and
  # the name from the character that star should swallow next.
  defp run([], [], _star), do: true
  defp run([?* | pattern], name, _star), do: run(pattern, name, {pattern, name})
  defp run([?? | pattern], [_ | name], star), do: run(pattern, name, star)
  defp run([c | pattern], [c | name], star), do: run(pattern, name, star)

  defp run(_pattern, _name, {after_star, [_ | rest]}),
    do: run(after_star, rest, {after_star, rest})

  defp run(_pattern, _name, _star), do: false
end
