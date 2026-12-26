defmodule HalC2.PullRequests.SeenCommit do
  @moduledoc """
  The head commit a client was shown (`expectedHeadSha`), which a merge, auto-merge or a
  viewed mark is for: what counts as one, and what the user is told when the pull request
  has moved past it, in the same words for every host.
  """

  @named_files 3

  @doc """
  The commit a client named, or nil when it named none. It goes into a host's command line
  and queries, so anything but a full commit id is refused before a host is asked.
  """
  def named(nil), do: {:ok, nil}

  def named(value) do
    if is_binary(value) and value =~ ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/i,
      do: {:ok, String.downcase(value)},
      else: {:error, "The commit this was read at is not a full commit id."}
  end

  @doc "Whether `head`, as a host reports it, is the commit `seen` (`named/1`)."
  def head?(seen, head), do: is_binary(head) and String.downcase(String.trim(head)) == seen

  @doc "The refusal of a `merge` or `enable-auto-merge` whose pull request moved."
  def refuse("merge"), do: changed("it was not merged")
  def refuse("enable-auto-merge"), do: changed("auto-merge was not turned on")

  @doc "The refusal of the viewed marks of `paths`, which changed since."
  def refuse_marks([_ | _] = paths), do: changed(unmarked(paths))

  @doc "Which of the files at `paths` were not marked, for the end of a sentence."
  def unmarked(paths) do
    {named, rest} = Enum.split(paths, @named_files)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    "#{Enum.join(named, ", ")}#{more} #{if length(paths) == 1, do: "was", else: "were"} not marked viewed"
  end

  defp changed(what),
    do:
      {:error,
       {:changed,
        "There are new commits since you read this, so #{what}. Refresh it before trying again."}}

  @doc """
  What to answer when the host failed `action` on the commit `seen` with `error`, by how
  the pull request is now: `now.()` is `{:ok, merged?, head}`, or anything else when that
  cannot be told, which leaves the host's own error. One merged at that commit is merged,
  whatever the answer to the merge was, and one at another commit was refused for that.
  """
  def settle(error, action, seen, now) do
    case now.() do
      {:ok, merged?, head} when is_binary(head) ->
        cond do
          not head?(seen, head) -> refuse(action)
          merged? -> :ok
          true -> error
        end

      _ ->
        error
    end
  end
end
