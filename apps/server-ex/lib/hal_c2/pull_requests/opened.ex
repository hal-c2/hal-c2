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
  alias HalC2.PullRequests.ShellCommands
  alias HalC2.StreamState

  @doc """
  The pull request URLs a command printed as it created them: `input` runs a create
  command (`gh pr create` or `gh pr new`, and the same in GitLab's, Forgejo's and hub's
  CLIs), and a line of its `output` is a pull request URL alone, as those print the one
  they opened (or the one already open for the branch).

  A wrong link is worse than a missing one, so an address that may be another command's is
  not given: one of another host's kind, one whose number the rest of the script names
  (`gh pr view 120 && gh pr create`), and all of them when the script also runs a command
  that may print any pull request, or printed more of them than it runs create commands.
  """
  def urls(input, output) when is_binary(input) and is_binary(output) do
    with [_ | _] = printed <- printed(output),
         commands = Enum.map(ShellCommands.parse(input), &{act(&1), &1}),
         {earlier, [_ | _] = rest} <- Enum.split_while(commands, &(not create?(&1))),
         {creates, later} = Enum.split_with(rest, &create?/1),
         false <- Enum.any?(earlier, &shows_any?/1) or Enum.any?(later, &shows_another?/1) do
      paths = for {{:create, path}, _words} <- creates, do: path
      named = Enum.flat_map(earlier ++ later, &numbers/1)

      created =
        for {url, path, number} <- printed, path in paths, number not in named, do: url

      if length(created) <= length(creates), do: created, else: []
    else
      _ -> []
    end
  end

  def urls(_input, _output), do: []

  # The pull request addresses alone on a line, each once, with the part of their path
  # that tells the CLIs' hosts apart. One with a fragment is a comment's.
  defp printed(output) do
    for line <- output |> String.replace(~r/\e\[[0-9;?]*[A-Za-z]/, "") |> String.split(~r/\R/),
        url = String.trim(line),
        [_, path, number] <- [Regex.run(~r{/(pull|pulls|merge_requests)/([0-9]+)/?\z}, url)],
        Links.parse_change_request_url(url) != nil,
        uniq: true,
        do: {url, path, number}
  end

  # What a command does to pull requests: creates one (whose address has `path`), lists
  # any of them, or acts on the one its arguments name, or the branch's.
  defp act([program | words]) do
    case {Path.basename(program), without_repository(words)} do
      {"gh", ["pr", verb | _]} when verb in ~w(create new) -> {:create, "pull"}
      {"hub", ["pull-request" | _]} -> {:create, "pull"}
      {"glab", ["mr", verb | _]} when verb in ~w(create new) -> {:create, "merge_requests"}
      {"tea", [noun, "create" | _]} when noun in ~w(pulls pull pr) -> {:create, "pulls"}
      {"gh", ["pr", verb | _]} when verb in ~w(list ls status) -> :lists
      {"glab", ["mr", verb | _]} when verb in ~w(list ls) -> :lists
      {cli, [noun | _]} when cli in ~w(gh glab) and noun in ~w(api search) -> :lists
      {"gh", ["pr", _verb | arguments]} -> {:one, arguments}
      {"glab", ["mr", _verb | arguments]} -> {:one, arguments}
      {"tea", [noun | _]} when noun in ~w(pulls pull pr) -> :lists
      {"hub", ["pr" | _]} -> :lists
      _ -> :other
    end
  end

  defp without_repository([flag, _name | rest]) when flag in ~w(-R --repo),
    do: without_repository(rest)

  defp without_repository(["--repo=" <> _ | rest]), do: without_repository(rest)
  defp without_repository([word | rest]), do: [word | without_repository(rest)]
  defp without_repository([]), do: []

  defp create?({act, _words}), do: match?({:create, _}, act)

  # Before the create, the branch's pull request is an older one.
  defp shows_any?({:lists, _words}), do: true
  defp shows_any?({{:one, _arguments}, _words} = command), do: numbers(command) == []
  defp shows_any?(_command), do: false

  # After it, the branch's pull request is the one created; another branch's is not.
  defp shows_another?({{:one, [argument | _]}, _words} = command),
    do: not String.starts_with?(argument, "-") and numbers(command) == []

  defp shows_another?({act, _words}), do: act == :lists

  # The pull request numbers a command names, in the text it carries too.
  defp numbers({act, words}) do
    bare = if match?({:one, _}, act), do: Enum.filter(words, &(&1 =~ ~r/\A[0-9]+\z/)), else: []

    linked =
      Regex.scan(~r{(?:/(?:pulls?|merge_requests)/|[#!])([0-9]+)}, Enum.join(words, "\n"),
        capture: :all_but_first
      )

    bare ++ List.flatten(linked)
  end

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
