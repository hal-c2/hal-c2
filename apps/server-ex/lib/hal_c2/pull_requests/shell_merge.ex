defmodule HalC2.PullRequests.ShellMerge do
  @moduledoc """
  Notices an agent merging or closing a pull request from a shell, so its thread settles
  as its turn ends and not a sweep later.

  The command is only what an agent ran, untrusted text that may name a pull request of
  another thread, or none: it settles nothing and says nothing about any pull request. It
  has the ones the thread links read again (`HalC2.PullRequests.Sync.request_links/1`), or its
  branch's when it links none (`HalC2.Orchestration.Settlement.recheck/1`), and what the
  host answers decides.
  """

  alias HalC2.Orchestration.Settlement
  alias HalC2.PullRequests.Sync
  alias HalC2.StreamState

  # Merging and closing in GitHub's, GitLab's and Forgejo's CLIs, by every alias they take.
  # The repository may be named before the verb.
  @closes ~r/(?:^|[\s;&|(`'"\/])(?:gh\s+pr\s+(?:(?:-R|--repo)[\s=]\s*\S+\s+)?(?:merge|close)|glab\s+mr\s+(?:(?:-R|--repo)[\s=]\s*\S+\s+)?(?:merge|accept|close)|tea\s+(?:pulls?|pr)\s+(?:merge|m|close))\b/

  @doc "Whether shell command `input` runs one that merges or closes a pull request."
  def command?(input), do: is_binary(input) and Regex.match?(@closes, input)

  @doc """
  Reads thread `thread_id`'s pull requests again after its command `input` ended, however
  it ended, when it is one that merges or closes them (`command?/1`).
  """
  def ended(thread_id, input) do
    if command?(input) do
      thread = StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id] || %{}
      if Sync.request_links(thread) == 0, do: Settlement.recheck(thread_id)
    end

    :ok
  end
end
