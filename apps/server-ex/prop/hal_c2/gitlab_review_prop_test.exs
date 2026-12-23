defmodule HalC2.GitLabReviewPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.GitLabReview`: reviews with any number of
  line comments, with or without a summary, sent and sent again to a GitLab
  (`HalC2.Test.FakeGitLab`) that refuses some requests, loses others before or after it
  carried them out, and gains commits and other people's remarks in between, while the MC
  dies before or after any request. The merge request has room for the user among its
  reviewers, or somebody else is the one it takes. It checks what `pullRequests.submitReview` promises:

  - however often a review is sent, each of its remarks is posted once at most, and
    changes are requested once at most;
  - a new approval is of the commit the review was written on, with every remark of the
    review already on the merge request;
  - `:ok` means every remark is posted and the verdict stands;
  - a failure tells how many remarks are posted, one more at most when it says the last
    may have arrived;
  - an approval of a commit that is not the head any more, or a remark on its lines,
    sends nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.GitLabReview
  alias HalC2.Test.FakeGitLab

  @moduletag timeout: :infinity

  property "a review sent in pieces is never half approved nor posted twice",
    numtests: HalC2.Prop.numtests(150),
    max_size: 18 do
    forall {seat, cmds} <- {boolean(), commands(__MODULE__)} do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            dir = HalC2.Prop.scratch_home("gitlab-review")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")},
              {FakeGitLab, seat: seat}
            ])

            HalC2.Prop.put_env(:glab_command, FakeGitLab.write_cli(dir))
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{seat: seat, cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # The review being sent: its number (its words name it), what is in it, and the commit
  # it was written on; `head` is the merge request's, and `asked` how often changes had
  # been requested when the review was written.
  def initial_state, do: %{n: 0, review: nil, seen: 1, head: 1, asked: 0}

  def command(%{review: nil} = state), do: write_call(state)

  def command(state) do
    frequency([
      {12, {:call, __MODULE__, :submit, [state.n, state.review, state.seen, faults()]}},
      {2, write_call(state)},
      {1, {:call, FakeGitLab, :push, []}},
      {1, {:call, __MODULE__, :read_again, []}},
      {1, {:call, FakeGitLab, :remark, ["ann", oneof(["Nice.", "r#{state.n} remark 1"])]}}
    ])
  end

  defp write_call(state),
    do: {:call, __MODULE__, :write, [state.n + 1, review()]}

  # A review says something unless it approves.
  defp review do
    let {verdict, lines, summary} <-
          {oneof(["approve", "comment", "request-changes"]), integer(0, 3), boolean()} do
      {verdict, lines, summary or (lines == 0 and verdict != "approve")}
    end
  end

  defp faults do
    let faults <-
          resize(
            5,
            list(
              frequency([
                {5, :ok},
                {1, :refused},
                {1, :unsent},
                {1, :lost},
                {1, :dies_before},
                {1, :dies_after}
              ])
            )
          ),
        do: faults
  end

  def precondition(state, {:call, _, :submit, [n, review, seen, _]}),
    do: {n, review, seen} == {state.n, state.review, state.seen}

  def precondition(state, {:call, _, :write, [n, _]}), do: n == state.n + 1
  def precondition(_state, _call), do: true

  def next_state(state, asked, {:call, _, :write, [n, review]}),
    do: %{state | n: n, review: review, seen: state.head, asked: asked}

  def next_state(state, _result, {:call, _, :push, _}), do: %{state | head: state.head + 1}
  def next_state(state, _result, {:call, _, :read_again, _}), do: %{state | seen: state.head}
  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :submit, [n, review, seen, _]}, {result, before, held}) do
    {verdict, lines, _} = review
    stale? = seen != state.head and (verdict == "approve" or lines > 0)
    wanted = bodies(n, review)
    mine = for note <- held.notes, note.author == FakeGitLab.user(), do: note.body
    posted = Enum.count(wanted, &(&1 in mine))
    all? = posted == length(wanted)

    once? = mine == Enum.uniq(mine)
    asked = held.changes_requested - state.asked
    approved_now? = held.approved != nil and before.approved == nil

    once? and asked <= if(verdict == "request-changes", do: 1, else: 0) and
      (not approved_now? or
         (verdict == "approve" and all? and held.approved == "head-#{seen}")) and
      case result do
        _ when stale? ->
          held == before and
            match?({:error, {:failed, "The merge request has moved" <> _}}, result)

        :ok ->
          all? and
            case verdict do
              "approve" -> held.approved != nil
              "request-changes" -> held.standing == "REQUESTED_CHANGES"
              "comment" -> true
            end

        {:error, {_, said}} ->
          told = told(said, length(wanted))
          unsure? = said =~ "It may have arrived all the same."
          told == posted or (unsure? and told + 1 == posted)

        :killed ->
          true
      end
  end

  def postcondition(_state, _call, _result), do: true

  # How many of the review's `all` remarks the user is told are posted.
  defp told(said, all) do
    cond do
      match = Regex.run(~r/(\d+) of the review's/, said) -> String.to_integer(Enum.at(match, 1))
      said =~ ~r/All \d+ of the review's|The review's comment is posted/ -> all
      true -> 0
    end
  end

  # --- commands -------------------------------------------------------------------

  def write(_n, _review), do: FakeGitLab.state().changes_requested
  def read_again, do: :ok

  @doc "Sends the review; a death takes the store with it, as the MC's would."
  def submit(n, review, seen, faults) do
    before = FakeGitLab.state()
    project = %{kind: "gitlab", host: "gitlab.test", repository: "acme/shop", root: home()}
    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        me = self()

        faults
        |> Enum.map(fn
          :dies_before -> {:dies, me, :before}
          :dies_after -> {:dies, me, :after}
          fault -> fault
        end)
        |> FakeGitLab.fail()

        send(test, {me, GitLabReview.submit(project, 7, input(n, review, seen))})
      end)

    result =
      receive do
        {:DOWN, ^ref, _, _, :killed} ->
          # The lock it held is let go of by the same news.
          :sys.get_state(:global_name_server)
          HalC2.Prop.restart_service(HalC2.Store)
          :killed

        {:DOWN, ^ref, _, _, _} ->
          receive do: ({^pid, result} -> result)
      end

    {result, before, FakeGitLab.state()}
  end

  defp home, do: Application.get_env(:hal_c2, :home)

  defp input(n, {verdict, lines, summary?}, seen) do
    %{
      "verdict" => verdict,
      "body" => if(summary?, do: "r#{n} summary", else: ""),
      "commitId" => "head-#{seen}",
      "comments" =>
        for line <- 1..lines//1 do
          %{
            "path" => "src/cart.ts",
            "body" => "r#{n} remark #{line}",
            "position" => %{"kind" => "added", "newLine" => 10 + line}
          }
        end
    }
  end

  defp bodies(n, {_, lines, summary?}) do
    remarks = for line <- 1..lines//1, do: "r#{n} remark #{line}"
    if summary?, do: remarks ++ ["r#{n} summary"], else: remarks
  end
end
