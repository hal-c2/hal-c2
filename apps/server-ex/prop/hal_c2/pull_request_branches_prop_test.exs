defmodule HalC2.PullRequestBranchesPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Branches`: two checkouts with two branches
  each, GitHub's answer for a branch changing between open, merged, none and failing,
  readers asking (some fresh, some pooled, several at once), changes forgetting one
  checkout, one pull request or every one, a checkout removed, restarts, and time
  passing. The model checks
  what every reader is promised:

  - GitHub is asked only when nothing is believed for the branch: an open pull request
    is believed for a minute, anything else found for five, and a fresh read asks
    past either, or past one read before a given time;
  - a failure is answered again until its wait passes (20 seconds, doubling with each
    failure in a row up to 15 minutes), fresh or not, and one followed by a long quiet
    starts over;
  - readers asking at once share one read and one answer;
  - a forgotten or removed checkout's branches are asked again, and no other's; a
    forgotten pull request's branches are asked again, and no other's;
  - a repository's open pull requests are held as one answer, believed for 30 seconds,
    and forgotten with any checkout or pull request; a Forgejo repository's pull
    requests (`repository_pull_requests/3`) are held the same way;
  - a pooled look-up matches non-fork open pull requests from the repository's held open
    list without asking per branch, falls back per branch only when no same-repo open
    pull request matches, skips the open list when `fresh:` is set, and returns a pooled
    failure without asking per branch;
  - the last pull request a branch's own read found, or a pooled look-up naming the
    branch's head (`identity:`) matched, is kept past every wait and failure, and given
    back only for the head it was found for, and kept through forgetting its checkout or
    that pull request (which only ask again); a read that finds another or none replaces
    it, and removing its checkout drops it, after which nothing is kept for it;
  - a restart forgets everything held and recovers cleanly.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Branches

  @moduletag timeout: :infinity

  @cwds ["/a", "/b"]
  @branches ["x", "y"]
  @answers [
    {:ok, nil},
    {:ok,
     %{
       "number" => 1,
       "url" => "https://github.com/o/r/pull/1",
       "state" => "open",
       "headIdentity" => "h1"
     }},
    {:ok,
     %{
       "number" => 1,
       "url" => "https://github.com/o/r/pull/1",
       "state" => "merged",
       "headIdentity" => "h1"
     }},
    {:ok,
     %{
       "number" => 2,
       "url" => "https://github.com/O/R/pull/2",
       "state" => "open",
       "headIdentity" => "h2"
     }},
    {:error, {:failed, "offline"}}
  ]
  @open {:open, "github.com", "o/r"}
  @open_answers [
    {:ok, %{pulls: [], complete: true}},
    {:ok,
     %{
       pulls: [
         %{
           "number" => 1,
           "url" => "https://github.com/o/r/pull/1",
           "state" => "open",
           "headRef" => "x",
           "crossRepository" => false
         }
       ],
       complete: false
     }},
    {:ok,
     %{
       pulls: [
         %{
           "number" => 2,
           "url" => "https://github.com/O/R/pull/2",
           "state" => "open",
           "headRef" => "y",
           "crossRepository" => false
         },
         %{
           "number" => 3,
           "url" => "https://github.com/o/r/pull/3",
           "state" => "open",
           "headRef" => "x",
           "crossRepository" => true
         }
       ],
       complete: true
     }},
    {:error, {:failed, "offline"}}
  ]
  @list {:list, "codeberg.org", "o/r"}
  @list_answers [
    {:ok, %{pulls: []}},
    {:ok, %{pulls: [%{"number" => 1, "head" => %{"ref" => "x"}}]}},
    {:error, {:failed, "offline"}}
  ]

  property "each branch's pull request is asked of GitHub once for every reader",
    numtests: HalC2.Prop.numtests(300),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            clock = :atomics.new(1, signed: true)
            answers = :ets.new(:answers, [:public])
            :persistent_term.put({__MODULE__, :world}, {clock, answers, self()})
            Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)

            HalC2.Prop.start_services([
              {Branches, fetch: &fetch/2, fetch_open: &fetch_open/3, fetch_list: &fetch_list/2}
            ])

            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :github_clock)
            :ets.delete(answers)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # GitHub, as the service asks it: tells the test it was asked, then answers once let.
  def fetch(cwd, branch), do: ask({cwd, branch})

  def fetch_open(_cwd, host, repository), do: ask({:open, host, repository})

  def fetch_list(_cwd, remote), do: ask({:list, remote.host, remote.repository})

  defp ask(key) do
    {_, answers, test} = :persistent_term.get({__MODULE__, :world})
    send(test, {:fetching, key, self()})

    receive do
      :answer -> :ok
    end

    case :ets.lookup(answers, key) do
      [{_, answer}] -> answer
      [] -> nothing(key)
    end
  end

  defp nothing(@open), do: {:ok, %{pulls: [], complete: true}}
  defp nothing(@list), do: {:ok, %{pulls: []}}
  defp nothing(_key), do: {:ok, nil}

  # --- model ----------------------------------------------------------------------

  # held: `%{{cwd, branch} => {answer, failures, expires, read}}`; known: `%{{cwd,
  # branch} => pull request}`, the last one a branch's own read found; github: what it
  # answers now. A lookup's `fresh` is false, true, or `{:since, ms}` before now.
  def initial_state, do: %{now: 0, held: %{}, known: %{}, github: %{}}

  def command(_state) do
    frequency([
      {4, {:call, __MODULE__, :lookup, [key(), fresh(), oneof([1, 1, 2, 3])]}},
      {4,
       {:call, __MODULE__, :lookup_pooled,
        [oneof(@cwds), oneof(@branches), fresh(), boolean(), oneof([:none, "h1", "h2"])]}},
      {2, {:call, __MODULE__, :answers, [branch_key(), oneof(@answers)]}},
      {3, {:call, __MODULE__, :answers, [@open, oneof(@open_answers)]}},
      {2, {:call, __MODULE__, :answers, [@list, oneof(@list_answers)]}},
      {1, {:call, __MODULE__, :forget, [oneof([nil | @cwds])]}},
      {1, {:call, __MODULE__, :drop_checkout, [oneof(@cwds)]}},
      {1, {:call, __MODULE__, :forget_pull_request, [oneof([1, 2, 3])]}},
      {1, {:call, __MODULE__, :restart, []}},
      {4, {:call, __MODULE__, :last_known, [branch_key(), oneof(["h1", "h2"])]}},
      {3,
       {:call, __MODULE__, :pass,
        [oneof([1_000, 19_999, 20_000, 40_000, 59_999, 60_000, 300_000, 900_000, 1_800_000])]}}
    ])
  end

  defp fresh, do: oneof([false, true, {:since, oneof([0, 1_000, 30_000])}])

  defp branch_key, do: {oneof(@cwds), oneof(@branches)}

  defp key, do: frequency([{4, branch_key()}, {1, @open}, {1, @list}])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :lookup, [key, fresh?, _n]}) do
    {state, _, _} = step_lookup(state, key, fresh?)
    state
  end

  def next_state(
        state,
        _result,
        {:call, _, :lookup_pooled, [cwd, branch, fresh?, on_read?, identity]}
      ) do
    {state, _, _, _} = step_pooled(state, cwd, branch, fresh?, on_read?, identity)
    state
  end

  def next_state(state, _result, {:call, _, :answers, [key, answer]}),
    do: put_in(state.github[key], answer)

  def next_state(state, _result, {:call, _, :forget, [cwd]}),
    do: %{state | held: Map.reject(state.held, fn {key, _} -> forgotten?(key, cwd) end)}

  # The repository's lists stand: removing a checkout changes nothing on the host.
  def next_state(state, _result, {:call, _, :drop_checkout, [cwd]}) do
    forgotten? = fn {key, _} -> key not in [@open, @list] and forgotten?(key, cwd) end

    %{
      state
      | held: Map.reject(state.held, forgotten?),
        known: Map.reject(state.known, forgotten?)
    }
  end

  def next_state(state, _result, {:call, _, :forget_pull_request, [number]}) do
    held =
      Map.reject(state.held, fn {key, {answer, _, _, _}} ->
        key in [@open, @list] or match?({:ok, %{"number" => ^number}}, answer)
      end)

    %{state | held: held}
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | held: %{}, known: %{}}

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :last_known, _}), do: state

  defp forgotten?(@open, _cwd), do: true
  defp forgotten?(@list, _cwd), do: true
  defp forgotten?({c, _}, cwd), do: cwd in [nil, c]

  defp step_lookup(state, key, fresh) do
    if held?(state, key, fresh) do
      {answer, _, _, _} = state.held[key]
      {state, {answer, false}, 0}
    else
      answer = state.github[key] || nothing(key)
      state = put_in(state.held[key], entry(state, key, answer))
      {%{state | known: known(state.known, key, answer)}, {answer, true}, 1}
    end
  end

  # `{state, answer, {open asked, branch asked}, pulls handed to on_read}`: the call
  # that read the open list hands it whole to `on_read`, which then leaves the matched
  # branch nothing to do (`read?` false); a branch that falls back keeps its own.
  # A match is kept for `last_known` when the reader names the branch's head.
  defp step_pooled(state, cwd, branch, false, on_read?, identity) do
    {state, {open_answer, open_read?}, open_asked} = step_lookup(state, @open, false)

    case open_answer do
      {:ok, %{pulls: pulls}} when is_list(pulls) ->
        notified = if on_read? and open_read?, do: pulls

        case Enum.find(pulls, &(&1["headRef"] == branch and &1["crossRepository"] != true)) do
          %{} = pr ->
            state =
              if identity == :none,
                do: state,
                else: put_in(state.known[{cwd, branch}], Map.put(pr, "headIdentity", identity))

            {state, {{:ok, pr}, open_read? and not on_read?}, {open_asked, 0}, notified}

          nil ->
            {state, branch_result, branch_asked} = step_lookup(state, {cwd, branch}, false)
            {state, branch_result, {open_asked, branch_asked}, notified}
        end

      error ->
        {state, {error, open_read?}, {open_asked, 0}, nil}
    end
  end

  defp step_pooled(state, cwd, branch, fresh, _on_read?, _identity) do
    {state, branch_result, branch_asked} = step_lookup(state, {cwd, branch}, fresh)
    {state, branch_result, {0, branch_asked}, nil}
  end

  defp known(known, @open, _answer), do: known
  defp known(known, @list, _answer), do: known
  defp known(known, key, {:ok, %{} = pr}), do: Map.put(known, key, pr)
  defp known(known, key, {:ok, nil}), do: Map.delete(known, key)
  defp known(known, _key, {:error, _}), do: known

  defp held?(state, key, fresh) do
    case {state.held[key], fresh} do
      {{{:error, _}, _, expires, _}, _} -> expires > state.now
      {{_, _, expires, read}, {:since, ms}} -> expires > state.now and read >= state.now - ms
      {{_, _, expires, _}, fresh?} -> expires > state.now and not fresh?
      {nil, _} -> false
    end
  end

  defp entry(state, _key, {:ok, found} = answer) do
    ttl =
      cond do
        match?(%{pulls: _}, found) -> 30_000
        match?(%{"state" => "open"}, found) -> 60_000
        true -> 300_000
      end

    {answer, 0, state.now + ttl, state.now}
  end

  defp entry(state, key, error) do
    failures =
      case state.held[key] do
        {{:error, _}, failures, expires, _} when expires + 900_000 > state.now -> failures
        _ -> 0
      end + 1

    {error, failures, state.now + min(20_000 * 2 ** (failures - 1), 900_000), state.now}
  end

  def postcondition(state, {:call, _, :lookup, [key, fresh?, n]}, {answers, asked}) do
    {_, expected, expected_asked} = step_lookup(state, key, fresh?)
    asked == expected_asked and answers == List.duplicate(expected, n)
  end

  def postcondition(
        state,
        {:call, _, :lookup_pooled, [cwd, branch, fresh?, on_read?, identity]},
        {result, asked, notified}
      ) do
    {_, expected, expected_asked, expected_notified} =
      step_pooled(state, cwd, branch, fresh?, on_read?, identity)

    asked == expected_asked and result == expected and notified == expected_notified
  end

  def postcondition(state, {:call, _, :last_known, [key, identity]}, result) do
    case state.known[key] do
      %{"headIdentity" => ^identity} = pr -> result == pr
      _ -> result == nil
    end
  end

  # A forget keeps every last pull request found; a removed checkout keeps none of its own.
  def postcondition(state, {:call, _, :forget, _}, known), do: known == state.known
  def postcondition(state, {:call, _, :forget_pull_request, _}, known), do: known == state.known

  def postcondition(state, {:call, _, :drop_checkout, [cwd]}, known),
    do: known == Map.reject(state.known, fn {key, _} -> forgotten?(key, cwd) end)

  def postcondition(_state, {:call, _, :restart, []}, result), do: result == :ok

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  # `n` readers ask at once: every request is in before GitHub answers.
  def lookup(key, fresh, n) do
    fresh =
      case fresh do
        {:since, ms} -> Branches.now() - ms
        fresh? -> fresh?
      end

    message =
      case key do
        @open -> {:lookup, key, fresh, "/a"}
        @list -> {:lookup, key, fresh, {"/a", %{host: "codeberg.org", repository: "o/r"}}}
        {_cwd, _branch} -> {:lookup, key, fresh}
      end

    requests = for _ <- 1..n, do: :gen_server.send_request(Branches, message)

    # Every request above is handled once this sync call returns: a read under way for
    # the branch is the one they all wait on, and GitHub hears of it once.
    asked =
      if Map.has_key?(:sys.get_state(Branches).reading, key) do
        receive do
          {:fetching, _key, pid} -> send(pid, :answer)
        end

        1
      else
        0
      end

    answers = for r <- requests, do: elem(:gen_server.receive_response(r, 5_000), 1)

    # A second read for the same key would be a second ask.
    asked =
      receive do
        {:fetching, _key, pid} ->
          send(pid, :answer)
          asked + 1
      after
        0 -> asked
      end

    # The read's answer is held once its task's reply is handled.
    _ = :sys.get_state(Branches)
    {answers, asked}
  end

  def lookup_pooled(cwd, branch, fresh, on_read?, identity) do
    fresh =
      case fresh do
        {:since, ms} -> Branches.now() - ms
        fresh? -> fresh?
      end

    test = self()

    opts =
      if on_read?, do: [fresh: fresh, on_read: &send(test, {:on_read, &1})], else: [fresh: fresh]

    opts = if identity == :none, do: opts, else: [identity: identity] ++ opts

    task = Task.async(fn -> Branches.lookup_pooled(cwd, "github.com", "o/r", branch, opts) end)

    {answer, asked} = collect_pooled(task, {0, 0})
    _ = :sys.get_state(Branches)

    notified =
      receive do
        {:on_read, pulls} -> pulls
      after
        0 -> nil
      end

    {answer, asked, notified}
  end

  defp collect_pooled(%Task{ref: ref} = task, {open_asked, branch_asked}) do
    receive do
      {:fetching, @open, pid} ->
        send(pid, :answer)
        collect_pooled(task, {open_asked + 1, branch_asked})

      {:fetching, _branch_key, pid} ->
        send(pid, :answer)
        collect_pooled(task, {open_asked, branch_asked + 1})

      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        {answer, {open_asked, branch_asked}}
    end
  end

  def answers(key, answer) do
    {_, answers, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(answers, {key, answer})
  end

  def last_known({cwd, branch}, identity), do: Branches.last_known(cwd, branch, identity)

  # Each answers what is kept afterwards, for the postcondition.
  def forget(cwd) do
    Branches.forget(cwd)
    known()
  end

  def forget_pull_request(number) do
    Branches.forget_pull_request("o/r", number)
    known()
  end

  def drop_checkout(cwd) do
    Branches.drop_checkout(cwd)
    known()
  end

  defp known, do: Map.new(:sys.get_state(Branches).known, fn {key, {_seq, pr}} -> {key, pr} end)

  def restart, do: HalC2.Prop.restart_service(Branches)

  def pass(ms) do
    {clock, _, _} = :persistent_term.get({__MODULE__, :world})
    :atomics.add(clock, 1, ms)
  end
end
