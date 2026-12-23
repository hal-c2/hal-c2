defmodule HalC2.PullRequests.Opened do
  @moduledoc """
  Links the pull requests a thread opened itself, with `source: "created"`: the ones its
  agent's command printed as it created them (`urls/2`, from
  `HalC2.Orchestration.TurnWriter`), and the ones `HalC2.PullRequests.Discovery` finds
  whose head is the thread's worktree commit. A pull request the thread already carries,
  as a tombstone too, is left as it is, so one the user unlinked stays unlinked.
  """

  require Logger

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.StreamState

  # `gh pr create` (or `gh pr new`), and the same in GitLab's, Forgejo's and hub's CLIs.
  @creates ~r/(?:^|[\s;&|(`'"])(?:gh\s+pr\s+(?:create|new)|glab\s+mr\s+(?:create|new)|tea\s+(?:pulls?|pr)\s+create|hub\s+pull-request)\b/

  @doc """
  The pull request URLs a command printed as it created them: `input` runs a create
  command, and a line of its `output` is a pull request URL alone, as `gh pr create`
  prints the one it opened (or the one already open for the branch). A command that only
  reads pull requests, such as `gh pr view`, gives none.
  """
  def urls(input, output) when is_binary(input) and is_binary(output) do
    if Regex.match?(@creates, input) do
      output
      |> String.replace(~r/\e\[[0-9;?]*[A-Za-z]/, "")
      |> String.split(~r/\R/)
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&Links.parse_change_request_url/1)
      |> Enum.uniq()
    else
      []
    end
  end

  def urls(_input, _output), do: []

  # `git push`, with git's own `-C`/`-c` before it, and the stack tools that push.
  @pushes ~r/(?:^|[\s;&|(`'"])(?:git(?:\s+-[cC]\s+\S+)*\s+push|gh\s+stack\s+(?:push|submit)|cafe\s+stack\s+submit|jj\s+git\s+push)(?=$|[\s;&|)`'"])/

  @doc """
  The change that marks `thread`'s open pull requests as pushed to at `at` (`pushedAt`)
  when the command `input` pushes, or nil: which of them it pushed to is not known, and
  what each shows is from before until a read says otherwise
  (`HalC2.Projection.PullRequests.checks_awaited?/1`, upstream #33214).
  """
  def pushed(stream, thread_id, input, at) when is_binary(input) do
    thread = StreamState.get(stream, "thread")[thread_id]
    links = if thread && Regex.match?(@pushes, input), do: Links.of(thread), else: []

    marked =
      Enum.map(links, fn
        %{"source" => "stack-dismissed"} = link -> link
        %{"snapshot" => %{"state" => "open"}} = link -> Map.put(link, "pushedAt", at)
        link -> link
      end)

    if marked != links do
      {kind, id, patch} =
        HalC2.Orchestration.upsert(
          stream,
          "thread",
          thread_id,
          &Map.put(&1, "pullRequests", Links.store(thread, marked))
        )

      # Host state, not activity: it leaves the thread's `updatedAt` where it is.
      {kind, id, Map.put(patch, "q", true)}
    end
  end

  def pushed(_stream, _thread_id, _input, _at), do: nil

  @doc """
  Links each of `urls` that thread `thread_id` does not carry yet. `thread` is the
  thread's entity or sidebar row when the caller holds one, saving a read of its stream;
  the engine refuses the link anyway when the thread got it meanwhile, as a tombstone too.
  """
  def link(thread_id, urls, thread \\ nil) do
    thread = thread || StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id]
    known = thread && MapSet.new(Links.of(thread), &Links.key/1)

    for target <- Enum.flat_map(urls, &target/1) |> Enum.uniq_by(&Links.key/1),
        known != nil and not MapSet.member?(known, Links.key(target)) do
      command =
        Map.merge(target, %{
          "type" => "thread.pull-request.link",
          "commandId" => "server:pr-opened-link:#{HalC2.Environment.uuid4()}",
          "threadId" => thread_id,
          "source" => "created",
          "automatic" => true
        })

      with {:error, reason} <- HalC2.Orchestration.dispatch(command),
           do:
             Logger.warning("could not link #{target["url"]} to #{thread_id}: #{inspect(reason)}")
    end

    :ok
  end

  defp target(url) do
    case Links.parse_change_request_url(url) do
      nil ->
        []

      parsed ->
        [
          %{
            "host" => Map.get(parsed, :authority, parsed.host),
            "repository" => parsed.repository,
            "number" => parsed.number,
            "url" => url
          }
        ]
    end
  end
end
