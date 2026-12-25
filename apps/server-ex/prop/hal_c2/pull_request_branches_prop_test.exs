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
    starts over; one a hand refresh meets inside the wait leaves it as it was, except
    that a Forgejo server's rate limit is waited out in full from that answer;
  - readers asking at once share one read and one answer, but a person does not share one
    only a sweep asked for (`HalC2.CommandTurns.background/1`): theirs is a second read;
  - a forgotten or removed checkout's branches are asked again, and no other's; a
    forgotten pull request's branches are asked again, and no other's;
  - a repository's open pull requests are held as one answer, believed for 30 seconds,
    and forgotten with any checkout or pull request; a Forgejo repository's pull
    requests (`repository_pull_requests/3`) are held the same way, one list for each
    server and login, so two servers on one host told apart only by their port never
    share one;
  - which server and login a checkout's Forgejo remote is read as
    (`repository_reader/3`) is held as its list is, keyed by checkout, remote URL and
    repository: a status read of a held list looks no login up, a hand refresh looks
    again, a failed look-up shows the branch as unknown without reading a list, and the
    list read is always the one of the server the remote names, as the login it was
    last found to be;
  - a hand refresh (`fresh: :hand`) asks past every wait, a failure's too, but not a
    Forgejo server's rate limit: until its wait passes neither it nor a forget has the
    list read or the login looked up again;
  - a pooled look-up matches non-fork open pull requests from the repository's held open
    list without asking per branch, falls back per branch only when no same-repo open
    pull request matches, skips the open list when `fresh:` is set, and returns a pooled
    failure without asking per branch;
  - the last pull request a branch's own read found, or a pooled look-up naming the
    branch's head (`identity:`) matched, is kept past every wait and failure, and given
    back only for the head it was found for, and kept through forgetting its checkout or
    that pull request (which only ask again); a read that finds another or none replaces
    it, and removing its checkout drops it, after which nothing is kept for it;
  - a branch's status from a Forgejo list (`ChangeRequests.in_forgejo_list/2` then
    `settle/4`) shows the pull request the list names, and none only when the list was
    read whole; a miss on a list cut short or on a failure, held or new, shows the last
    one found for the head and never replaces it with none;
  - a restart forgets everything held and recovers cleanly.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.Branches
  alias HalC2.SourceControl.ChangeRequests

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
    {:error, {:failed, "offline"}},
    {:error, {:rate_limited, "slow down"}}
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
    {:error, {:failed, "offline"}},
    {:error, {:rate_limited, "slow down"}}
  ]
  # One server's list and another's on the same host, told apart only by the port, each
  # remote's URL, and the server's list read as another login.
  @lists [
    {:list, {"https://codeberg.org:443", {:fj, "me"}}, "o/r"},
    {:list, {"https://codeberg.org:3000", {:fj, "me"}}, "o/r"},
    {:list, {"https://codeberg.org:443", {:tea, "you"}}, "o/r"}
  ]
  @urls %{
    "https://codeberg.org/o/r.git" => "https://codeberg.org:443",
    "https://codeberg.org:3000/o/r.git" => "https://codeberg.org:3000"
  }
  @pull_x %{
    "number" => 4,
    "title" => "Four",
    "html_url" => "https://codeberg.org/o/r/pulls/4",
    "state" => "open",
    "merged" => false,
    "draft" => false,
    "base" => %{"ref" => "main"},
    "head" => %{"ref" => "x"}
  }
  @pull_y %{
    "number" => 5,
    "title" => "Five",
    "html_url" => "https://codeberg.org/o/r/pulls/5",
    "state" => "closed",
    "merged" => true,
    "draft" => false,
    "base" => %{"ref" => "main"},
    "head" => %{"ref" => "y"}
  }
  # The change request each pull above is shown as.
  @change_requests %{
    4 => %{
      "number" => 4,
      "title" => "Four",
      "url" => "https://codeberg.org/o/r/pulls/4",
      "baseRef" => "main",
      "headRef" => "x",
      "state" => "open",
      "isDraft" => false,
      "updatedAt" => nil
    },
    5 => %{
      "number" => 5,
      "title" => "Five",
      "url" => "https://codeberg.org/o/r/pulls/5",
      "baseRef" => "main",
      "headRef" => "y",
      "state" => "merged",
      "isDraft" => false,
      "updatedAt" => nil
    }
  }
  @list_answers [
    {:ok, %{pulls: [], complete: true}},
    {:ok, %{pulls: [], complete: false}},
    {:ok, %{pulls: [@pull_x], complete: true}},
    {:ok, %{pulls: [@pull_x, @pull_y], complete: false}},
    {:error, {:failed, "offline"}},
    {:error, {:rate_limited, "slow down"}}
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
              {Branches,
               fetch: &fetch/2,
               fetch_open: &fetch_open/3,
               fetch_list: &fetch_list/3,
               resolve: &resolve/2}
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

  def fetch_list(_cwd, remote, _deadline),
    do: ask({:list, {remote.api, remote.login}, remote.repository})

  def resolve(cwd, remote), do: ask(reader(cwd, remote.url))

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
  defp nothing({:list, _, _}), do: {:ok, %{pulls: [], complete: true}}
  defp nothing({:reader, _cwd, {url, _}}), do: resolution(url, :own)
  defp nothing(_key), do: {:ok, nil}

  # --- model ----------------------------------------------------------------------

  # held: `%{{cwd, branch} => {answer, failures, expires, read}}`; known: `%{{cwd,
  # branch} => pull request}`, the last one a branch's own read found; github: what it
  # answers now. A lookup's `fresh` is false, true, `{:since, ms}` before now, or
  # `:hand`.
  def initial_state, do: %{now: 0, held: %{}, known: %{}, github: %{}}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :lookup, [key(), hand_fresh(), oneof([1, 1, 2, 3]), takes()]}},
        {2, {:call, __MODULE__, :lookup_with_sweeps, [key(), sweeps()]}},
        {4,
         {:call, __MODULE__, :status,
          [
            oneof(@cwds),
            oneof(@branches),
            oneof(Map.keys(@urls)),
            hand_fresh(),
            oneof([nil, "h1", "h2"])
          ]}},
        {4,
         {:call, __MODULE__, :lookup_pooled,
          [oneof(@cwds), oneof(@branches), hand_fresh(), boolean(), oneof([:none, "h1", "h2"])]}},
        {2, {:call, __MODULE__, :answers, [branch_key(), oneof(@answers)]}},
        {3, {:call, __MODULE__, :answers, [@open, oneof(@open_answers)]}},
        {3, {:call, __MODULE__, :answers, [oneof(@lists), oneof(@list_answers)]}},
        {2,
         {:call, __MODULE__, :resolves,
          [oneof(@cwds), oneof(Map.keys(@urls)), oneof([:own, :other_login, :error, :limited])]}},
        {1, {:call, __MODULE__, :forget, [oneof([nil | @cwds])]}},
        {1, {:call, __MODULE__, :drop_checkout, [oneof(@cwds)]}},
        {1, {:call, __MODULE__, :forget_pull_request, [oneof([1, 2, 3])]}},
        {1, {:call, __MODULE__, :restart, []}},
        {4, {:call, __MODULE__, :last_known, [branch_key(), oneof(["h1", "h2"])]}},
        {3,
         {:call, __MODULE__, :pass,
          [oneof([1_000, 19_999, 20_000, 40_000, 59_999, 60_000, 300_000, 900_000, 1_800_000])]}}
      ] ++ failing(state)
    )
  end

  # What a failure's wait promises shows only to readers of its own key, around its end.
  defp failing(state) do
    around =
      for {key, {{:error, _}, _, expires, _}} <- state.held,
          not match?({:reader, _, _}, key),
          left = max(expires - state.now, 1),
          command <- [
            {:call, __MODULE__, :lookup, [key, oneof([false, :hand]), 1, takes()]},
            {:call, __MODULE__, :pass, [oneof([max(left - 1, 1), left])]},
            {:call, __MODULE__, :answers, [key, {:error, {:rate_limited, "slow down"}}]}
          ],
          do: command

    if around == [], do: [], else: [{12, oneof(around)}]
  end

  # Which of the readers asking at once are sweeps.
  defp sweeps, do: oneof([[true, false], [false, true], [true, true, false], [true, false, true]])

  # How long the host takes to answer a read.
  defp takes, do: frequency([{4, 0}, {1, 1_000}, {1, 20_000}])

  defp fresh, do: oneof([false, true, {:since, oneof([0, 1_000, 30_000])}])

  # A status refreshed by hand asks with `:hand`.
  defp hand_fresh, do: oneof([fresh(), :hand])

  defp branch_key, do: {oneof(@cwds), oneof(@branches)}

  defp key, do: frequency([{4, branch_key()}, {1, @open}, {1, oneof(@lists)}])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :lookup, [key, fresh?, _n, takes]}) do
    {state, _, _} = step_lookup(state, key, fresh?, takes)
    state
  end

  def next_state(state, _result, {:call, _, :lookup_with_sweeps, [key, _sweeps]}) do
    {state, _, _} = step_lookup(state, key, false)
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

  def next_state(state, _result, {:call, _, :status, [cwd, branch, url, fresh?, identity]}) do
    {state, _, _} = step_status(state, cwd, branch, url, fresh?, identity)
    state
  end

  def next_state(state, _result, {:call, _, :resolves, [cwd, url, choice]}),
    do: put_in(state.github[reader(cwd, url)], resolution(url, choice))

  def next_state(state, _result, {:call, _, :answers, [key, answer]}),
    do: put_in(state.github[key], answer)

  def next_state(state, _result, {:call, _, :forget, [cwd]}),
    do: %{
      state
      | held:
          Map.reject(state.held, fn {key, _} ->
            forgotten?(key, cwd) and not slowed?(state, key)
          end)
    }

  # The repository's lists stand: removing a checkout changes nothing on the host.
  def next_state(state, _result, {:call, _, :drop_checkout, [cwd]}) do
    forgotten? = fn {key, _} -> not repository?(key) and forgotten?(key, cwd) end

    %{
      state
      | held: Map.reject(state.held, forgotten?),
        known: Map.reject(state.known, forgotten?)
    }
  end

  def next_state(state, _result, {:call, _, :forget_pull_request, [number]}) do
    held =
      Map.reject(state.held, fn {key, {answer, _, _, _}} ->
        (repository?(key) and not slowed?(state, key)) or
          match?({:ok, %{"number" => ^number}}, answer)
      end)

    %{state | held: held}
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | held: %{}, known: %{}}

  def next_state(state, _result, {:call, _, :pass, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :last_known, _}), do: state

  defp forgotten?({c, _}, cwd), do: cwd in [nil, c]
  defp forgotten?(_repository, _cwd), do: true

  defp repository?(key), do: tuple_size(key) == 3

  # A read answers `takes` after it began, and is believed from then but read as of its start.
  defp step_lookup(state, key, fresh, takes \\ 0) do
    if held?(state, key, fresh) do
      {answer, _, _, _} = state.held[key]
      {state, {answer, false}, 0}
    else
      answer = state.github[key] || nothing(key)
      started = state.now
      state = prune(%{state | now: started + takes})
      state = put_in(state.held[key], entry(state, key, answer, started))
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

  # Each read drops what no longer counts: an answer past its time, a failure past its
  # long quiet too. Who a remote was read as is then looked up again, slowed or not.
  defp prune(state) do
    held =
      Map.reject(state.held, fn {key, {answer, _, expires, _}} ->
        quiet = if match?({:error, _}, answer), do: 900_000, else: 0
        expires + quiet <= state.now and not slowed?(state, key)
      end)

    %{state | held: held}
  end

  defp known(known, {_kind, _, _}, _answer), do: known
  defp known(known, key, {:ok, %{} = pr}), do: Map.put(known, key, pr)
  defp known(known, key, {:ok, nil}), do: Map.delete(known, key)
  defp known(known, _key, {:error, _}), do: known

  # `{state, shown, {looked up, lists read}}`: who the remote is read as, the list as a
  # lookup of it answers (none when the look-up failed), the branch matched in it, and
  # what that leaves shown and kept for the head.
  defp step_status(state, cwd, branch, url, fresh, identity) do
    {state, {resolved, _read?}, looked_up} = step_lookup(state, reader(cwd, url), fresh)

    {state, answer, asked} =
      case resolved do
        {:ok, remote} ->
          list = {:list, {remote.api, remote.login}, remote.repository}
          {state, {answer, _read?}, asked} = step_lookup(state, list, fresh)
          {state, answer, {looked_up, List.duplicate(list, asked)}}

        error ->
          {state, error, {looked_up, []}}
      end

    case {in_list(answer, branch), identity} do
      {:unknown, nil} ->
        {state, nil, asked}

      {:unknown, identity} ->
        shown =
          case state.known[{cwd, branch}] do
            %{"headIdentity" => ^identity} = pr -> pr
            _ -> nil
          end

        {state, shown, asked}

      {found, nil} ->
        {state, found, asked}

      {nil, _identity} ->
        {%{state | known: Map.delete(state.known, {cwd, branch})}, nil, asked}

      {found, identity} ->
        {put_in(state.known[{cwd, branch}], Map.put(found, "headIdentity", identity)), found,
         asked}
    end
  end

  # Only a list read whole says a branch has none.
  defp in_list({:ok, %{pulls: pulls, complete: complete?}}, branch) do
    case Enum.find(pulls, &(&1["head"]["ref"] == branch)) do
      %{"number" => number} -> @change_requests[number]
      nil -> if complete?, do: nil, else: :unknown
    end
  end

  defp in_list({:error, _}, _branch), do: :unknown

  defp held?(state, key, fresh), do: slowed?(state, key) or believed?(state, key, fresh)

  # A Forgejo server that said to slow down is left alone until the wait passes: its list
  # is not read, and who it is read as not looked up.
  defp slowed?(state, {kind, _, _} = key) when kind in [:list, :reader] do
    case state.held[key] do
      {{:error, {:rate_limited, _}}, _, expires, _} ->
        expires > state.now

      {{:ok, %{api: api, login: login, repository: repository}}, _, _, _} ->
        slowed?(state, {:list, {api, login}, repository})

      _ ->
        false
    end
  end

  defp slowed?(_state, _key), do: false

  defp believed?(_state, _key, :hand), do: false

  defp believed?(state, key, fresh) do
    case {state.held[key], fresh} do
      {{{:error, _}, _, expires, _}, _} -> expires > state.now
      {{_, _, expires, read}, {:since, ms}} -> expires > state.now and read >= state.now - ms
      {{_, _, expires, _}, fresh?} -> expires > state.now and not fresh?
      {nil, _} -> false
    end
  end

  defp entry(state, _key, {:ok, found} = answer, started) do
    ttl =
      cond do
        match?(%{pulls: _}, found) or match?(%{api: _}, found) -> 30_000
        match?(%{"state" => "open"}, found) -> 60_000
        true -> 300_000
      end

    {answer, 0, state.now + ttl, started}
  end

  defp entry(state, key, error, started) do
    forgejo_limit? =
      match?({:error, {:rate_limited, _}}, error) and match?({k, _, _} when k != :open, key)

    case state.held[key] do
      {{:error, _}, failures, expires, _} when expires > started and not forgejo_limit? ->
        {error, failures, expires, started}

      {{:error, _}, failures, expires, _} when expires > started ->
        {error, failures, state.now + failure_wait(failures), started}

      {{:error, _}, failures, _, _} ->
        {error, failures + 1, state.now + failure_wait(failures + 1), started}

      _ ->
        {error, 1, state.now + failure_wait(1), started}
    end
  end

  defp failure_wait(failures), do: min(20_000 * 2 ** (failures - 1), 900_000)

  def postcondition(state, {:call, _, :lookup, [key, fresh?, n, takes]}, {answers, asked}) do
    {_, expected, expected_asked} = step_lookup(state, key, fresh?, takes)
    asked == expected_asked and answers == List.duplicate(expected, n)
  end

  # One read for the sweeps ahead of the first person, and one for everyone from then on.
  def postcondition(state, {:call, _, :lookup_with_sweeps, [key, sweeps]}, {answers, asked}) do
    {_, expected, read} = step_lookup(state, key, false)

    asked == read * if(hd(sweeps) and false in sweeps, do: 2, else: 1) and
      answers == List.duplicate(expected, length(sweeps))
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

  # What is kept after is checked whole: a miss the list cannot answer keeps it as it was.
  # Whatever was held, the list read is the remote's own server's.
  def postcondition(
        state,
        {:call, _, :status, [cwd, branch, url, fresh?, identity]},
        {shown, {_looked_up, lists} = asked, known}
      ) do
    {after_state, expected, expected_asked} =
      step_status(state, cwd, branch, url, fresh?, identity)

    shown == expected and asked == expected_asked and known == after_state.known and
      Enum.all?(lists, fn {:list, {api, _login}, _} -> api == @urls[url] end)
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

  # `n` readers ask at once: every request is in before GitHub answers, `takes` later.
  def lookup(key, fresh, n, takes) do
    fresh = real_fresh(fresh)

    # As an MC from before sweeps were told apart asks.
    message =
      case key do
        {_cwd, _branch} -> {:lookup, key, fresh}
        _repository -> {:lookup, key, fresh, reads_in(key)}
      end

    requests = for _ <- 1..n, do: :gen_server.send_request(Branches, message)

    # Every request above is handled once this sync call returns: a read under way for
    # the branch is the one they all wait on, and GitHub hears of it once.
    asked =
      if Map.has_key?(:sys.get_state(Branches).reading, key) do
        receive do
          {:fetching, _key, pid} ->
            pass(takes)
            send(pid, :answer)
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

  # A reader for each of `sweeps`, true for a sweep's, all in before GitHub answers.
  def lookup_with_sweeps(key, sweeps) do
    requests =
      for sweep? <- sweeps,
          do: :gen_server.send_request(Branches, {:lookup, key, false, reads_in(key), sweep?})

    reads = map_size(:sys.get_state(Branches).readers)

    for _ <- 1..reads//1 do
      receive do
        {:fetching, _key, pid} -> send(pid, :answer)
      end
    end

    answers = for r <- requests, do: elem(:gen_server.receive_response(r, 5_000), 1)
    _ = :sys.get_state(Branches)
    {answers, reads}
  end

  # What a read of `key` is made with.
  defp reads_in(@open), do: "/a"
  defp reads_in({:list, _, _} = key), do: {"/a", remote(key), nil}
  defp reads_in({cwd, _branch}), do: cwd

  defp real_fresh({:since, ms}), do: Branches.now() - ms
  defp real_fresh(fresh), do: fresh

  defp remote({:list, {api, login}, repository}),
    do: %{host: "codeberg.org", api: api, login: login, repository: repository}

  defp reader(cwd, url), do: {:reader, cwd, {url, "o/r"}}

  # What the remote at `url` resolves to: its own server as this login (`:own`) or
  # another (`:other_login`, only on the default port's server), or not at all.
  defp resolution(_url, :error), do: {:error, {:unauthenticated, "No matching Forgejo login."}}

  defp resolution(_url, :limited), do: {:error, {:rate_limited, "Forgejo CLI command failed."}}

  defp resolution(url, choice) do
    api = @urls[url]
    login = if choice == :other_login and api =~ ":443", do: {:tea, "you"}, else: {:fj, "me"}

    {:ok,
     %{kind: "forgejo", host: "codeberg.org", repository: "o/r", url: url, api: api, login: login}}
  end

  # A branch's status as `HalC2.Vcs` reads it from a Forgejo list
  # (`ChangeRequests.for_branch/4`): what it shows, how often the remote was looked up
  # and which lists were read, and what is kept afterwards.
  def status(cwd, branch, url, fresh, identity) do
    remote = %{kind: "forgejo", host: "codeberg.org", repository: "o/r", url: url}

    task =
      Task.async(fn ->
        cwd
        |> ChangeRequests.for_branch(remote, branch, fresh: real_fresh(fresh))
        |> then(&Branches.settle(cwd, branch, &1, identity))
      end)

    {shown, asked} = collect_status(task, {0, []})
    _ = :sys.get_state(Branches)
    {shown, asked, known()}
  end

  defp collect_status(%Task{ref: ref} = task, {looked_up, lists}) do
    receive do
      {:fetching, {:reader, _, _}, pid} ->
        send(pid, :answer)
        collect_status(task, {looked_up + 1, lists})

      {:fetching, {:list, _, _} = list, pid} ->
        send(pid, :answer)
        collect_status(task, {looked_up, lists ++ [list]})

      {^ref, shown} ->
        Process.demonitor(ref, [:flush])
        {shown, {looked_up, lists}}
    end
  end

  def resolves(cwd, url, choice) do
    {_, answers, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(answers, {reader(cwd, url), resolution(url, choice)})
  end

  def lookup_pooled(cwd, branch, fresh, on_read?, identity) do
    fresh = real_fresh(fresh)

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
