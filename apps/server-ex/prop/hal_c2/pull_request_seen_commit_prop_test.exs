defmodule HalC2.PullRequestSeenCommitPropTest do
  @moduledoc """
  A state machine over merges, auto-merge and viewed marks that name the commit the user
  was shown (`expectedHeadSha`), on every host that has them, while the author pushes
  between the read and the action and between the requests of one action, somebody else
  merges, and the host refuses or loses an answer (`HalC2.Test.FakePullRequest`):

  - what the user merges, or arranges to be merged, is the commit they named;
  - `:ok` means that commit is merged, or auto-merge is on for it, and a refusal means it
    is not, and says there are new commits exactly when there are;
  - a file reads as viewed only at a version the user named (what it was at a commit they
    marked it from), and every file that is at the head as it was at the commit they read
    is marked, whatever became of the rest of the batch;
  - a file marked not viewed is not viewed.

  Two pushes no host lets the MC rule out are left out, as `push_waiting/0` before those
  calls: one between Azure's read and its merge, and one between GitHub's answer for the
  head and the mark.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests
  alias HalC2.Test.FakePullRequest, as: Pull

  @moduletag timeout: :infinity
  @paths ["src/a.ex", "src/b.ex", "README.md"]

  property "a merge or a viewed mark is of the commit the user was shown",
    numtests: HalC2.Prop.numtests(80),
    max_size: 24 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            dir = HalC2.Prop.scratch_home("seen-commit")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.PullRequests.Refreshes,
              HalC2.PullRequests.Reads,
              {Pull, files: Map.new(@paths, &{&1, "x"})}
            ])

            Pull.install(dir, &HalC2.Prop.put_env/2, &HalC2.Prop.put_system_env/2)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> cmds end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # `seen` is the commit the user last read, and `named` the commits they marked each file
  # from since it was last unmarked, by host and path; `:any` once a client named none.
  def initial_state, do: %{seen: 1, named: %{}}

  def command(state) do
    frequency([
      {3, {:call, __MODULE__, :push, [changes()]}},
      {3, {:call, __MODULE__, :push_before, [integer(1, 5), changes()]}},
      {3, {:call, __MODULE__, :read_again, []}},
      {1, {:call, __MODULE__, :merge_elsewhere, []}},
      {4, run_call(state)},
      {6,
       {:call, __MODULE__, :mark,
        [
          oneof(["github", "gitlab"]),
          files(),
          seen(state),
          frequency([{5, nil}, {1, :unanswered}])
        ]}}
    ])
  end

  defp run_call(state) do
    let {host, action} <-
          oneof([
            {oneof(["github", "gitlab", "forgejo", "azure-devops"]), "merge"},
            {oneof(["github", "azure-devops"]), "enable-auto-merge"}
          ]) do
      fault = frequency([{4, nil}, {1, :refused}, {1, :lost}])
      # GitHub takes auto-merge only while something is waited for.
      waits? = if action == "merge", do: boolean(), else: true
      {:call, __MODULE__, :run, [host, action, seen(state), fault, waits?]}
    end
  end

  # A client from before the field names no commit.
  defp seen(state), do: frequency([{7, state.seen}, {1, nil}])

  defp changes, do: resize(3, list({oneof(@paths), oneof(["x", "y", nil])}))

  defp files do
    let {first, more} <- {file(), resize(2, list(file()))},
        do: Enum.uniq_by([first | more], &elem(&1, 0))
  end

  defp file, do: {oneof(@paths), frequency([{4, true}, {1, false}])}

  def precondition(_state, _call), do: true

  def next_state(state, head, {:call, _, :read_again, _}), do: %{state | seen: head}

  def next_state(state, _result, {:call, _, :mark, [host, files, seen, _]}),
    do: %{state | named: named(state.named, host, files, seen)}

  def next_state(state, _result, _call), do: state

  defp named(named, host, files, seen) do
    Enum.reduce(files, named, fn
      {path, false}, named -> Map.delete(named, {host, path})
      {path, true}, named when seen == nil -> Map.put(named, {host, path}, :any)
      {path, true}, named -> Map.update(named, {host, path}, [seen], &named_too(&1, seen))
    end)
  end

  defp named_too(:any, _seen), do: :any
  defp named_too(commits, seen), do: [seen | commits]

  def postcondition(_state, {:call, _, :run, [_, action, seen, _, _]}, {reply, before, now}) do
    mine? = now.merged != before.merged
    arranged? = now.auto != before.auto

    cond do
      seen == nil ->
        true

      reply == {:ok, nil} ->
        case {action, now.merged} do
          {_, {commit, _}} -> commit == seen
          {"enable-auto-merge", nil} -> now.auto == seen
          _ -> false
        end

      true ->
        {:error, %{"detail" => detail}} = reply
        moved? = seen != if(now.merged, do: elem(now.merged, 0), else: now.head)
        not mine? and not arranged? and detail =~ "There are new commits" == moved?
    end
  end

  def postcondition(state, {:call, _, :mark, [host, files, seen, fault]}, {reply, marks, now}) do
    named = named(state.named, host, files, seen)
    version = fn commit, path -> now.files[commit][path] end
    same? = &(seen != nil and version.(seen, &1) == version.(now.head, &1))
    unanswered? = host == "gitlab" and fault == :unanswered
    missed = for {path, true} <- files, not same?.(path), do: path

    honest? =
      Enum.all?(marks, fn
        {path, "viewed"} ->
          case named[{host, path}] do
            nil -> false
            :any -> true
            commits -> Enum.any?(commits, &(version.(&1, path) == version.(now.head, path)))
          end

        _ ->
          true
      end)

    done? =
      Enum.all?(files, fn
        {path, false} -> marks[path] in [nil, "unviewed"]
        {path, true} -> unanswered? or not same?.(path) or marks[path] == "viewed"
      end)

    # GitLab's marks are kept here, at the commit the user read, so none is refused for a push.
    told? =
      case reply do
        {:ok, nil} ->
          host == "gitlab" or seen == nil or missed == []

        {:error, %{"detail" => detail}} when host == "github" ->
          missed != [] and Enum.all?(files, fn {path, _} -> detail =~ path == path in missed end)

        {:error, _} ->
          unanswered?
      end

    honest? and done? and told?
  end

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  def push(changes), do: Pull.push(Map.new(changes))

  def push_before(nth, changes) do
    Pull.push_waiting()
    Pull.push_before(nth, Map.new(changes))
  end

  def read_again, do: Pull.state().head
  def merge_elsewhere, do: Pull.merge_elsewhere()

  def run(host, action, seen, fault, waits?) do
    Pull.waits(waits?)
    if host == "azure-devops", do: Pull.push_waiting()
    before = Pull.state()
    input = %{"action" => action, "mergeMethod" => "squash"}
    reply = asking(fault, fn -> PullRequests.run_action(input(host, seen, input)) end)
    {reply, before, Pull.state()}
  end

  def mark(host, files, seen, fault) do
    if host == "github", do: Pull.push_waiting()
    files = for {path, viewed} <- files, do: %{"path" => path, "viewed" => viewed}
    input = input(host, seen, %{"files" => files})
    reply = asking(fault, fn -> PullRequests.set_files_viewed(input) end)
    # The marks are read with nothing moving.
    Pull.push_waiting()
    # Only the marks are read again: what is remembered of the files' versions stays.
    {:ok, nil} = PullRequests.invalidate(%{"filesViewedOnly" => true})
    {:ok, %{"files" => marks}} = PullRequests.files_viewed(Pull.ref(host))
    {reply, Map.new(marks, &{&1["path"], &1["state"]}), Pull.state()}
  end

  defp input(host, nil, more), do: Map.merge(Pull.ref(host), more)

  defp input(host, seen, more),
    do: host |> input(nil, more) |> Map.put("expectedHeadSha", Pull.commit(seen))

  defp asking(fault, fun) do
    Pull.fail(fault)
    reply = fun.()
    Pull.fail(nil)
    reply
  end
end
